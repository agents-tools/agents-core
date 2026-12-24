import AgentsCore
import AgentsManifest
import AgentsSkills
import Components
import Foundation

extension ReconcilePlanStage.Deployment {
  /// Lower the personal graph while the repository's replay session is still borrowed.
  func withPersonal<T>(_ body: (Self) throws -> T) throws -> T {
    guard !scope.overlay.personal.components.isEmpty else { return try body(self) }
    var environment = scope.store.environment
    environment.offlinePins = intent.restoresOffline
    let store = StateStore(scope: .project, environment: environment)
    let roots = scope.roots
    let prior = scope.state?.appliedLedger ?? ResolvedLedger()
    let binding = DocumentIdentity(scope.overlay.report.localOverlayPath.path)
    let impact = try LedgerImpact(
      ledger: prior, roots: roots, kinds: [], names: [], updating: false)
    let platform = EffectivePlan.platform
    let policy = scope.sourcePolicy.effective
    let organizationPolicy = scope.organizationPolicy
    func link<Result>(
      _ declaration: Declaration,
      _ action: (LinkedComponents, SourceResolutionSession) throws -> Result
    ) throws -> Result {
      try ComponentLinker.withLinkedComponents(
        declaration: declaration, identity: binding, role: .localOverlay, store: store,
        platform: platform,
        preserving: intent.restoring ? impact.pins : [:],
        directPins: intent.restoring ? impact.directPins : [:], retaining: prior,
        sourcePolicy: policy, organization: organization.evaluator,
        admitOrganization: organizationPolicy.admit, acquisitions: acquisitions,
        excludedHosts: intent.filter.excludedHosts, action)
    }
    try scope.resolveSkillSelections(repository: next) { query in
      try link(query) { linked, _ in linked.components.map { $0.key.name } }
    }
    let candidate = scope.overlay.personal
    guard !candidate.components.isEmpty else { return try body(self) }
    return try link(candidate) { linked, session in
      let locations = try GraphLinkStage.sourceLocations(
        linked, declaration: candidate, store: store)
      let frozen = try LedgerFreeze.freezeWithSources(
        linked, session: session, locations: .init(sources: locations), limits: .standard)
      let native = try DeploymentConstruction.lowerNative(
        linked: linked, frozen: frozen, scope: .project, platform: platform)
      try scope.requireRoutes(for: native)
      let complete = try DeploymentConstruction.complete(
        native, linked: linked, store: store, previous: prior, platform: platform, roots: roots,
        session: session)
      try policy.require(complete.ledger, store: store, roots: roots)
      let originals = try linked.components.flatMap { c -> [TargetPrecondition] in
        if case .skill(_, .edit, _) = c.payload { return [] }
        return try c.resources.filter { $0.snapshot.revision == "live" }.map {
          try TargetPrecondition(session.resource(snapshot: $0.snapshot, path: $0.path))
        }
      }
      return try LedgerReplay.withPreparedLowerings(
        complete.ledger, store: store, roots: roots, limits: .standard, sourcePolicy: policy,
        requireRecordedTransport: organization.evaluator.requiresRecordedGitOrigin,
        acquisitions: acquisitions, previous: prior, borrowed: session
      ) { sealed, outputs, files, _ in
        var graph = self
        graph.repositoryDesired = next
        let combined = try CheckoutReconciler.merge(
          sealed, into: next,
          priorArtifacts: Dictionary(uniqueKeysWithValues: outputs.map { ($0.name, $0) }))
        graph.next = combined.0
        graph.artifacts += combined.1
        graph.resources = .init(
          files: resources.files.merging(files.files) { first, _ in first },
          snapshotRoots: resources.snapshotRoots.merging(files.snapshotRoots) { first, _ in first })
        graph.legacy = try scope.admit(graph.next, selection: selection, intent: intent)
        graph.decisionInputs += complete.inputs
        graph.originalInputs += originals
        return try body(graph)
      }
    }
  }
}

final class CheckoutOwnership {
  let graph: ReconcilePlanStage.Deployment
  let previous: ResolvedLedger
  let protected: ResolvedLedger
  let personal: Bool

  init(graph: ReconcilePlanStage.Deployment, missingRestore: Bool) throws {
    self.graph = graph
    let scope = graph.scope
    let state = scope.state
    var applied = scope.deployed
    let pure = graph.intent.options.pure
    let hasPersonal =
      state?.deploymentOwners.values.contains { $0.contains(.personal) } == true
      || state?.bundles.contains { $0.owners.contains(.personal) } == true
      || state?.vendorPlugins.isEmpty == false
    personal = !pure && (hasPersonal || graph.repositoryDesired != nil)
    if graph.selection.shouldPrune(graph.intent), let state, !state.bundles.isEmpty,
      graph.selection.kinds?.contains(.plugin) ?? true,
      graph.selection.agents?.contains(.antigravity) ?? true
    {
      let wanted = Set(
        graph.next.components.values.filter { $0.isHostPlugin(for: [.antigravity]) }.map(
          \.hostTargetID))
      let retiring = Set(
        state.bundles.compactMap { receipt -> String? in
          let name = (receipt.destinationPath as NSString).lastPathComponent
          guard !wanted.contains(name),
            Self.selected(.antigravity, id: name, graph: graph),
            !(pure && receipt.owners.contains(.personal)),
            !(missingRestore && receipt.owners.contains(.repository))
          else { return nil }
          return name
        })
      if !retiring.isEmpty {
        let names = applied.components.values.filter {
          $0.isHostPlugin(for: [.antigravity]) && retiring.contains($0.hostTargetID)
        }.map(\.name)
        applied = try CheckoutReconciler.releasingProjectPlugins(
          applied, names: Set(names), agents: [.antigravity])
      }
    }
    guard (pure && hasPersonal) || missingRestore else {
      previous = applied
      protected = ResolvedLedger()
      return
    }
    let preserved = Set(
      applied.lowerings.filter { lowering in
        lowering.deployments.contains { id in
          let owners = state?.deploymentOwners[id] ?? [.repository]
          let stillWanted =
            graph.next.deployments.contains { $0.id == id }
            || graph.next.lowerings.contains { $0.id == lowering.id }
          return
            (pure && owners.contains(.personal) && (!owners.contains(.repository) || !stillWanted))
            || (missingRestore && owners.contains(.repository))
        }
      }.map(\.id))
    let selected = Set(applied.lowerings.map(\.id)).subtracting(preserved)
    previous =
      try selected.isEmpty
      ? ResolvedLedger() : CheckoutReconciler.slice(applied, lowerings: selected)
    protected =
      try preserved.isEmpty
      ? ResolvedLedger() : CheckoutReconciler.slice(applied, lowerings: preserved)
  }

  func owners(for deployment: LedgerDeployment, in ledger: ResolvedLedger) -> Set<LayerOwner> {
    let repository = graph.repositoryDesired ?? graph.next
    let overlay = graph.scope.overlay
    let prior = graph.scope.state
    var owners = Set<LayerOwner>()
    for id in deployment.owners {
      guard let component = ledger.components[id], graph.next.components[id] != nil else {
        continue
      }
      owners.insert(repository.components[id] == nil ? .personal : .repository)
      if deployment.recipients.contains(where: {
        overlay.shared.contains(.init(kind: component.kind, name: component.name, agent: $0))
      }) {
        owners.formUnion([.repository, .personal])
      }
    }
    if owners.isEmpty || graph.intent.options.pure,
      let old = prior?.appliedLedger.deployments.first(where: {
        $0.target == deployment.target && $0.route == deployment.route
          && $0.owners == deployment.owners
      })
    {
      owners.formUnion(prior?.deploymentOwners[old.id] ?? [.repository])
    }
    return owners.isEmpty ? [.repository] : owners
  }

  func checkout(_ reconciliation: ReconcileCoordinator, prepared: CheckoutState? = nil) throws
    -> CheckoutState
  {
    var state = try reconciliation.checkoutState(previous: previous)
    let old = graph.scope.state
    if !protected.lowerings.isEmpty {
      let retained = try CheckoutReconciler.merge(
        protected, into: state.appliedLedger, priorArtifacts: [:]
      ).0
      state.appliedLedger = retained
    }
    state.deploymentOwners = Dictionary(
      uniqueKeysWithValues: state.appliedLedger.deployments.map { deployment in
        let preserved = protected.deployments.first {
          $0.target == deployment.target && $0.owners == deployment.owners
        }
        let layers =
          preserved.flatMap { old?.deploymentOwners[$0.id] }
          ?? owners(for: deployment, in: state.appliedLedger)
        return (deployment.id, layers)
      })
    for index in state.driftedOrphans.indices {
      let orphan = state.driftedOrphans[index]
      if let d = previous.deployments.first(where: {
        $0.owners.contains { previous.components[$0]?.name == orphan.name }
      }) {
        state.driftedOrphans[index].owners = old?.deploymentOwners[d.id] ?? [.repository]
      }
    }
    if let prepared {
      state.vendorPlugins = prepared.vendorPlugins
      state.bundles = prepared.bundles
      state.driftedOrphans = prepared.driftedOrphans
      state.appliedLedger = try CheckoutReconciler.slice(
        state.appliedLedger, lowerings: Set(prepared.appliedLedger.lowerings.map(\.id)))
      state.deploymentOwners = prepared.deploymentOwners
      return state
    }
    state.vendorPlugins = old?.vendorPlugins ?? []
    try reconcilePlugins(reconciliation, state: &state)
    return state
  }

  func checkTargets(_ reconciliation: ReconcileCoordinator, checkout: CheckoutState) throws {
    guard personal, let resolver = graph.scope.overlay.resolver else { return }
    for change in reconciliation.changes where change.changed {
      let owners =
        change.retired
        ? graph.scope.state?.deploymentOwners[change.deployment.id]
        : checkout.deploymentOwners[change.deployment.id]
          ?? self.owners(for: change.deployment, in: reconciliation.ledger)
      guard owners == [.personal], let path = try resolver.relativeTarget(change.url) else {
        continue
      }
      var ownedLink = false
      if change.deployment.route == "agents/skill",
        let prior = previous.deployments.first(where: {
          $0.route == change.deployment.route && $0.target == change.deployment.target
        })
      {
        let evidence = try TargetPrecondition(change.url)
        ownedLink =
          try evidence.isSymbolicLink
          && SkillLifecycle.ownsSkill(
            prior, in: previous, evidence: evidence, store: graph.scope.store,
            roots: graph.scope.roots)
      }
      try resolver.requireUntrackedTarget(path, ownedSkillLink: ownedLink)
    }
  }
}
