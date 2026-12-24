import AgentsCore
import AgentsInstructions
import AgentsManifest
import AgentsSkills
import Components
import Foundation

struct RequiredRoutes: Error {
  let routes: Set<NativeTargetRoute>
  var installations: [String: SkillInstallationTarget] = [:]
}

/// State and physical targets admitted together for a single attempt under the scope lock.
final class ScopeAdmission {
  static func store(scope: InstallScope, environment: RuntimeEnvironment) -> StateStore {
    var environment = environment
    if scope == .project {
      environment.projectDirectory = environment.projectDirectory.resolvingSymlinksInPath()
    }
    return StateStore(scope: scope, environment: environment)
  }

  static func hasNoCheckoutState(_ baseline: StatePrecondition, store: StateStore) throws -> Bool {
    try baseline.bytes(for: store.declarationURL) == nil
      && baseline.bytes(for: store.resolvedURL) == nil
      && baseline.bytes(for: store.installedStateURL) == nil
      && baseline.bytes(for: store.watchURL) == nil
  }

  let store: StateStore
  let baseline: StatePrecondition
  let sourcePolicy: SourcePolicySnapshot
  let organizationPolicy: OrganizationPolicySnapshot
  let previous: ResolvedLedger
  let state: CheckoutState?
  let deployed: ResolvedLedger
  let hasLock: Bool
  let roots: [String: URL]
  let watch: WatchState
  private(set) var overlay: EffectivePlan

  func resolveSkillSelections(
    repository: ResolvedLedger, using resolve: @escaping EffectivePlan.SkillResolver
  ) throws {
    guard overlay.needsSkillResolution else { return }
    let resolved = try EffectivePlan(
      store: store, repository: declaration, pure: false,
      locked: repository, resolveSkills: resolve)
    guard resolved.fingerprint == overlay.fingerprint else {
      throw CoreError.invalidState("Overlay inputs changed during skill resolution.")
    }
    try resolved.requireValid()
    overlay = resolved
  }
  let declaration: Declaration
  let lockedIntent: ResolvedLedger
  let admitted: Set<NativeTargetRoute>
  let installations: [String: SkillInstallationTarget]
  let importInputs: [TargetPrecondition]

  init(
    _ intent: ExecutionIntent, store: StateStore, admitted: Set<NativeTargetRoute>,
    installations: [String: SkillInstallationTarget],
    organizationPolicy: OrganizationPolicySnapshot,
    lockOnly: Bool
  ) throws {
    self.store = store
    self.organizationPolicy = organizationPolicy
    self.admitted = admitted
    self.installations = installations
    sourcePolicy = try SourcePolicySnapshot(store: store)
    try organizationPolicy.admit()
    try organizationPolicy.validate()
    let addition = intent.discovery?.addition
    try addition?.destination.validate(in: store)
    switch addition?.source {
    case .catalog(let preparation): importInputs = try preparation.validate()
    case .importing(let preparation):
      try preparation.requireSourcePolicy(sourcePolicy.effective)
      importInputs = try preparation.capture()
    case .direct, nil: importInputs = []
    }
    baseline = try StatePrecondition(store: store)
    previous = try store.readLedger(prepared: baseline)
    state = try store.readCheckoutState(prepared: baseline)
    var applied = state?.appliedLedger ?? previous
    applied.pendingDeployment = nil
    deployed = applied
    hasLock = try baseline.bytes(for: store.resolvedURL) != nil
    roots = store.ledgerRoots(recordedIn: previous).merging(
      store.ledgerRoots(recordedIn: deployed), uniquingKeysWith: { first, _ in first })
    do {
      declaration = try store.readDeclaration(prepared: baseline)
    } catch is ManifestFailure
      where intent.restoring
      && previous.pendingDeployment == nil && previous.marketplaceGraph == nil
      && (previous.marketplacePackages ?? []).isEmpty && !organizationPolicy.evaluator.active
    {
      // Standalone components restore from their locked inputs. Package and
      // organization admission still require a readable declaration.
      declaration = Declaration()
    }
    overlay = try EffectivePlan(
      store: store, repository: declaration, pure: intent.options.pure || lockOnly,
      locked: intent.restoring ? previous : nil)
    try overlay.requireValid()
    let pending = previous.pendingDeployment
    if pending != nil, !intent.deployPendingMarketplace, !lockOnly {
      throw MarketplaceError.pendingDeployment
    }
    lockedIntent = try pending?.desired(in: previous) ?? previous
    try intent.marketplace?.graphChange?.validate(
      baseline, policy: sourcePolicy, organizationPolicy: organizationPolicy, store: store)
    try MarketplaceChanges.validate(
      declaration, matching: lockedIntent, in: store,
      allowingGraphReconciliation: intent.marketplace?.graphChange != nil)
    watch = try store.readWatch(prepared: baseline)
  }

  private func routes(for graphs: [ResolvedLedger]) throws -> Set<NativeTargetRoute> {
    try graphs.reduce(into: Set<NativeTargetRoute>()) {
      $0.formUnion(try DeploymentConstruction.routes($1))
    }
  }

  func requireRoutes(for native: ResolvedLedger) throws {
    let routes = try routes(for: [previous, deployed, native])
    guard routes.isSubset(of: admitted) else { throw RequiredRoutes(routes: routes) }
  }

  func admit(_ wanted: ResolvedLedger, selection: ResolvedSelection, intent: ExecutionIntent) throws
    -> [SkillLinkAudit.Finding]
  {
    // The applied graph retains the ownership closure of unresolved orphans.
    let graphs = [previous, deployed, wanted]
    var routes = try routes(for: graphs)
    for bundle in state?.bundles ?? [] {
      routes.insert(.antigravityPluginsProject)
      routes.insert(
        try .named(
          .antigravityLocalPlugin, scope: .project,
          name: (bundle.destinationPath as NSString).lastPathComponent))
    }
    for removal in intent.hostRemovals { routes.formUnion(try removal.target.fileRoutes()) }
    var required = [String: SkillInstallationTarget]()
    for graph in graphs {
      required.merge(
        try SkillLifecycle.installationTargets(graph, store: store),
        uniquingKeysWith: { first, _ in first })
    }
    guard routes.isSubset(of: admitted) else {
      throw RequiredRoutes(routes: routes, installations: required)
    }
    var legacy = [SkillLinkAudit.Finding]()
    if hasLock && selection.shouldPrune(intent) && (selection.kinds?.contains(.skills) ?? true) {
      let nativePaths = try Set(
        routes.filter(\.isContainer).map { try store.nativeTarget(for: $0).url.path })
      legacy = try SkillLinkAudit.scan(store: store, ledgers: graphs, declaration: declaration)
        .filter {
          $0.isPrunable && !nativePaths.contains($0.url.path)
            && (selection.agents?.contains($0.agent) ?? true)
            && (selection.names.isEmpty || selection.names.contains($0.url.lastPathComponent))
            && selection.selectedIdentities == nil
        }
      for link in legacy {
        let target = try store.skillInstallationTarget(
          for: link.agent, named: link.url.lastPathComponent)
        required[target.ledgerRoot + "/" + link.url.lastPathComponent] = target
      }
    }
    guard Set(required.keys).isSubset(of: Set(installations.keys)) else {
      throw RequiredRoutes(routes: routes, installations: required)
    }
    return legacy
  }

  /// Release the entire lock set before retrying with the newly discovered targets.
  static func withFootprint<Result>(
    routes: Set<NativeTargetRoute> = [], targets: [String: SkillInstallationTarget] = [:],
    retry: () -> Bool = { true },
    _ attempt: (Set<NativeTargetRoute>, [String: SkillInstallationTarget]) throws -> Result
  ) throws -> Result {
    var admitted = routes
    var installations = targets
    while true {
      do { return try attempt(admitted, installations) } catch let required as RequiredRoutes
        where retry()
      {
        admitted.formUnion(required.routes)
        installations.merge(required.installations, uniquingKeysWith: { _, next in next })
      }
    }
  }
}

extension UpdateOperations {
  static func withReadPlan<Result>(
    store: StateStore,
    _ body: (Set<NativeTargetRoute>, [String: SkillInstallationTarget]) throws -> Result
  ) throws -> Result {
    try ScopeAdmission.withFootprint { admitted, installations in
      return try store.withReadLock(
        footprint: admitted, installations: Array(installations.values)
      ) {
        try body(admitted, installations)
      }
    }
  }

  package static func prepare<Result>(
    _ request: ExecutionIntent, scope: InstallScope, environment: RuntimeEnvironment,
    checkpoint: @escaping (String) throws -> Void, provider: any RuntimeBindingProvider,
    completion: ((TransactionOutcome) -> Void)? = nil,
    admittedRoutes: Set<NativeTargetRoute> = [],
    admittedInstallations: [String: SkillInstallationTarget] = [:],
    admittedOrganizationPolicy: OrganizationPolicySnapshot? = nil,
    expectedFingerprint: String? = nil,
    existingRoot: ExistingProjectRoot? = nil,
    acquisitions: GitAcquisitionCaptures = .init(),
    _ body: (PreparedUpdate) throws -> Result
  ) throws -> Result {
    let store = ScopeAdmission.store(scope: scope, environment: environment)
    try request.discovery?.addition?.destination.validate(in: store)
    let outcome = TransactionOutcome()
    defer { completion?(outcome) }
    var delivered = false
    var returned = false
    var admitted = admittedRoutes
    var installations = admittedInstallations
    let organization =
      try admittedOrganizationPolicy
      ?? OrganizationPolicySnapshot(
        store: store, offline: request.restoresOffline)
    if scope == .project {
      let empty = try store.withReadLock(
        onPendingRecovery: { false },
        {
          let baseline = try StatePrecondition(store: store)
          let declaration: Declaration
          do {
            declaration = try store.readDeclaration(prepared: baseline)
          } catch is ManifestFailure
            where request.restoring
          { declaration = Declaration() }
          let overlay = try EffectivePlan(
            store: store, repository: declaration, pure: request.options.pure,
            locked: request.restoring ? store.readLedger(prepared: baseline) : nil)
          try overlay.requireValid()
          return try request.operation == .restore && overlay.personal.components.isEmpty
            && ScopeAdmission.hasNoCheckoutState(baseline, store: store)
        })
      if empty {
        return try withPreview(
          request, scope: scope, environment: environment, organizationPolicy: organization,
          acquisitions: acquisitions
        ) { plan, _, _ in
          guard !plan.report.hasChanges else {
            throw CoreError.invalidState("Checkout changed during preparation.")
          }
          let prepared = PreparedUpdate(plan: plan, outcome: outcome)
          defer { prepared.invalidate() }
          return try body(prepared)
        }
      }
    }
    var preflight: ReconcilePlanStage.Admission?
    if expectedFingerprint != nil || OrganizationPolicySnapshot.configured(store) {
      do {
        preflight = try withPreview(
          request, scope: scope, environment: environment, organizationPolicy: organization,
          acquisitions: acquisitions
        ) { plan, routes, targets in
          admitted.formUnion(routes)
          installations.merge(targets, uniquingKeysWith: { _, selected in selected })
          return plan.admission
        }
      } catch let error as CoreError {
        guard case .recoveryPending = error, expectedFingerprint == nil else { throw error }
        // The ordinary writer owns pending recovery and reports that the command must be retried.
      }
    }
    if let expectedFingerprint, preflight?.fingerprint != expectedFingerprint {
      throw CoreError.invalidState("marketplace deployment changed; refresh the preview")
    }
    let validatePreflight: () throws -> Void = { try preflight?.validate() }
    let canRetry = { !delivered }
    do {
      return try ScopeAdmission.withFootprint(
        routes: admitted, targets: installations, retry: canRetry
      ) { admitted, installations in
        try validatePreflight()
        let result = try store.withLock(
          checkpoint: checkpoint, outcome: outcome, footprint: admitted,
          installations: Array(installations.values), existingRoot: existingRoot,
          beforeScopeLock: validatePreflight
        ) {
          try UpdatePlan.withPlan(
            request: request, store: store, admitted: admitted, installations: installations,
            checkpoint: checkpoint, provider: provider, organizationPolicy: organization,
            acquisitions: acquisitions
          ) { plan in
            if let preflight, plan.report.displayedFingerprint != preflight.fingerprint {
              throw CoreError.invalidState(
                "update inputs changed after organization policy admission")
            }
            do {
              try plan.requireOwnership()
            } catch let error as InstructionError {
              throw UpdateApplyError(outcome: outcome, underlyingError: error)
            }
            let update = PreparedUpdate(plan: plan, outcome: outcome)
            defer { update.invalidate() }
            delivered = true
            let result = try body(update)
            returned = true
            return result
          }
        }
        try acquisitions.cleanup()
        return result
      }
    } catch let error as UpdateApplyError {
      throw error
    } catch {
      guard returned else { throw error }
      throw UpdateApplyError(outcome: outcome, underlyingError: error)
    }
  }
}
