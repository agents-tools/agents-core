import AgentsCore
import AgentsInstructions
import AgentsManifest
import AgentsSkills
import Components
import Foundation

public struct ScopeAudit: Sendable {
  public let scope: InstallScope
  public let inspection: ScopeInspection
  public let skills: DoctorReport
  public let instructions: InstructionDoctorReport
  public var overlay: ExplainReport? = nil
  public let hostPlugins: [HostPluginStatus]

  /// Includes recovery in the other scope consulted for instruction diagnostics.
  public var pendingRecovery: Bool {
    inspection.recovery.pending
      || instructions.diagnostics.contains {
        $0.kind == .pendingRecovery || $0.kind == .unresolvedTransaction
      }
  }
}

public enum ScopeAuditOperations {
  public static func audit(
    scope: InstallScope = .project, agents: [AgentID]? = nil,
    environment: RuntimeEnvironment = .init(), includeHostPlugins: Bool = false,
    includeUnmanagedHostPlugins: Bool = true, pure: Bool = false
  ) throws -> ScopeAudit {
    let store = StateStore(scope: scope, environment: environment)
    let other = try InstructionOperations.otherScope(for: store)
    let plugins =
      includeHostPlugins
      ? PluginInventory(store: store, agents: agents, includeUnmanaged: includeUnmanagedHostPlugins)
      : nil
    return try observe(
      store, plugins: plugins, pure: pure, diagnosing: true,
      pending: { recovery in
        ScopeAudit(
          scope: scope, inspection: UpdateOperations.pendingInspection(store, recovery),
          skills: SkillOperations.recoveryReport(store: store, recovery: recovery),
          instructions: InstructionOperations.recoveryReport(
            store: store, recovery: recovery, other: other),
          hostPlugins: [])
      },
      { observation in
        let hasLock = try observation.baseline.bytes(for: store.resolvedURL) != nil
        return ScopeAudit(
          scope: scope, inspection: try UpdateOperations.inspection(observation),
          skills: try SkillOperations.doctor(
            store: store, agents: agents, declaration: observation.declaration,
            ledger: observation.ledger, state: observation.state, hasLock: hasLock),
          instructions: try InstructionOperations.doctor(
            store: store, declaration: observation.declaration,
            ledger: observation.ledger, checkout: observation.state, hasLock: hasLock, other: other),
          overlay: observation.overlay, hostPlugins: try plugins?.statuses(observation) ?? [])
      })
  }

  public static func inspectHostPlugins(
    scope: InstallScope = .project, agents: [AgentID]? = nil,
    environment: RuntimeEnvironment = .init(), includeUnmanaged: Bool = true, pure: Bool = false
  ) throws -> [HostPluginStatus] {
    let store = StateStore(scope: scope, environment: environment)
    let plugins = PluginInventory(store: store, agents: agents, includeUnmanaged: includeUnmanaged)
    return try observe(
      store, plugins: plugins, pure: pure, pending: { throw CoreError.recoveryPending($0.message) },
      plugins.statuses)
  }

  struct Observation {
    let store: StateStore
    let baseline: StatePrecondition
    let document: DeclarationDocument?
    let declaration: Declaration
    let ledger: ResolvedLedger
    let state: CheckoutState?
    var overlay: ExplainReport? = nil
    let pluginTargets: [HostPluginTarget]
    let installations: [String: SkillInstallationTarget]
    var applied: ResolvedLedger { state?.appliedLedger ?? ledger }
  }

  static func observe<T>(
    _ store: StateStore, plugins: PluginInventory? = nil,
    pure: Bool = false, diagnosing: Bool = false,
    pending: @escaping (TransactionRecoveryDiagnostic) throws -> T,
    _ project: (Observation) throws -> T
  ) throws -> T {
    try ScopeAdmission.withFootprint { admitted, installations in
      try store.withReadLock(
        onPendingRecovery: { try pending(FileTransaction.recoveryDiagnostic(store: store)) },
        footprint: admitted, installations: Array(installations.values)
      ) {
        let baseline = try StatePrecondition(store: store)
        let ledger = try store.readLedger(prepared: baseline)
        var state = try store.readCheckoutState(prepared: baseline)
        if pure, let current = state {
          let repository = current.appliedLedger.lowerings.filter { lowering in
            !lowering.deployments.allSatisfy { current.deploymentOwners[$0] == [.personal] }
          }
          state = try CheckoutState(
            appliedLedger: CheckoutReconciler.slice(
              current.appliedLedger, lowerings: Set(repository.map(\.id))),
            driftedOrphans: current.driftedOrphans.filter { $0.owners.contains(.repository) })
          state?.bundles = current.bundles.filter { $0.owners.contains(.repository) }
        }
        let applied = state?.appliedLedger ?? ledger
        var routes = try DeploymentConstruction.routes(ledger).union(
          DeploymentConstruction.routes(applied))
        let required = try SkillLifecycle.installationTargets(ledger, store: store).merging(
          SkillLifecycle.installationTargets(applied, store: store),
          uniquingKeysWith: { first, _ in first })
        let document = try store.declarationDocument(prepared: baseline)
        var declaration =
          try document.map {
            try ManifestProjection.declaration(of: $0, environment: store.environment)
          } ?? Declaration()
        var report: ExplainReport?
        if plugins != nil || diagnosing {
          do {
            let plan = try EffectivePlan(
              store: store, repository: declaration, pure: pure, diagnostics: diagnosing)
            report = plan.report
            if !diagnosing { try plan.requireValid() }
            if plan.report.conflicts.isEmpty { declaration = plan.effective }
          } catch {
            guard diagnosing else { throw error }
            report = ExplainReport(
              checkoutRoot: store.environment.projectDirectory, primaryRoot: nil, pure: pure,
              repositoryManifestPresent: document != nil,
              localOverlayPath: store.localDeclarationURL, localOverlayStatus: "invalid",
              conflicts: [String(describing: error)])
          }
        }
        let targets =
          try plugins.map {
            try HostPluginTarget.load(
              declaration: declaration, ledger: ledger, store: store, agents: $0.agents)
          } ?? []
        for target in targets where target.issue == nil {
          if target.agent == .codex {
            routes.insert(store.scope == .project ? .codexMCPProject : .codexMCPUser)
          }
          routes.formUnion(try target.fileRoutes())
        }
        guard routes.isSubset(of: admitted),
          Set(required.keys).isSubset(of: Set(installations.keys))
        else { throw RequiredRoutes(routes: routes, installations: required) }
        if diagnosing && !pure, let state {
          let roots = store.ledgerRoots(recordedIn: applied)
          for d in applied.deployments where state.deploymentOwners[d.id] == [.personal] {
            let path = try d.target.resolve(roots: roots).path
            let observed = try ReconcileCoordinator.inspectDeployment(
              d, ledger: applied, store: store, roots: roots, applied: applied, offline: true)
            if observed.status != "current" {
              report?.warnings.append("Personal deployment " + path + " is " + observed.status)
            } else if let names = report?.components,
              !names.contains(where: { entry in
                d.owners.contains {
                  applied.components[$0]?.kind == entry.kind
                    && (entry.name == "*" || entry.name == "instructions"
                      || applied.components[$0]?.name == entry.name)
                }
              })
            {
              report?.warnings.append("Personal deployment is pending retirement at " + path)
            }
          }
          for receipt in state.bundles where receipt.owners.contains(.personal) {
            let target = URL(fileURLWithPath: receipt.destinationPath)
            if (try? HostPluginBundleTree.installedDigest(at: target)) != receipt.bundleDigest {
              report?.warnings.append("Personal bundle has drifted at " + receipt.destinationPath)
            }
          }
          for orphan in state.driftedOrphans where orphan.owners.contains(.personal) {
            report?.warnings.append(
              "Personal deployment retained at " + orphan.path + " — " + orphan.reason)
          }
        }
        let result = try project(
          Observation(
            store: store, baseline: baseline, document: document,
            declaration: declaration, ledger: ledger, state: state, overlay: report,
            pluginTargets: targets,
            installations: installations))
        try baseline.validate()
        return result
      }
    }
  }
}

struct PluginInventory {
  let agents: [AgentID]?
  let includeUnmanaged: Bool
  // Project installs can also change user settings. Capture both decisions before scope admission.
  let userReceipt: Result<Void, Error>
  let userMutation: Result<Void, Error>

  init(store: StateStore, agents: [AgentID]?, includeUnmanaged: Bool) {
    self.agents = agents
    self.includeUnmanaged = includeUnmanaged
    let codex = agents?.contains(.codex) ?? true
    if codex && store.scope == .project {
      let user = StateStore(scope: .user, environment: store.environment)
      let checks = Result {
        try user.withReadLock(footprint: [.codexMCPUser]) {
          try HostPluginConfigurationRoute.codex.checkAdmittedReceipt(
            store: user, forMutation: false)
          return Result {
            try HostPluginConfigurationRoute.codex.checkAdmittedReceipt(
              store: user, forMutation: true)
          }
        }
      }
      userReceipt = checks.map { _ in () }
      userMutation = checks.flatMap { $0 }
    } else {
      userReceipt = .success(())
      userMutation = .success(())
    }
  }

  func statuses(_ observation: ScopeAuditOperations.Observation) throws -> [HostPluginStatus] {
    try HostPluginExecutor.inspect(observation: observation, inventory: self)
  }
}
