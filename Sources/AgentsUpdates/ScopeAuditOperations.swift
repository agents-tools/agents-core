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
    includeUnmanagedHostPlugins: Bool = true
  ) throws -> ScopeAudit {
    let store = StateStore(scope: scope, environment: environment)
    let other = try InstructionOperations.otherScope(for: store)
    let plugins =
      includeHostPlugins
      ? PluginInventory(store: store, agents: agents, includeUnmanaged: includeUnmanagedHostPlugins)
      : nil
    return try observe(
      store, plugins: plugins,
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
          hostPlugins: try plugins?.statuses(observation) ?? [])
      })
  }

  public static func inspectHostPlugins(
    scope: InstallScope = .project, agents: [AgentID]? = nil,
    environment: RuntimeEnvironment = .init(), includeUnmanaged: Bool = true
  ) throws -> [HostPluginStatus] {
    let store = StateStore(scope: scope, environment: environment)
    let plugins = PluginInventory(store: store, agents: agents, includeUnmanaged: includeUnmanaged)
    return try observe(
      store, plugins: plugins, pending: { throw CoreError.recoveryPending($0.message) },
      plugins.statuses)
  }

  struct Observation {
    let store: StateStore
    let baseline: StatePrecondition
    let document: DeclarationDocument?
    let declaration: Declaration
    let ledger: ResolvedLedger
    let state: CheckoutState?
    let pluginTargets: [HostPluginTarget]
    let installations: [String: SkillInstallationTarget]
    var applied: ResolvedLedger { state?.appliedLedger ?? ledger }
  }

  static func observe<T>(
    _ store: StateStore, plugins: PluginInventory? = nil,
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
        let state = try store.readCheckoutState(prepared: baseline)
        let applied = state?.appliedLedger ?? ledger
        var routes = try DeploymentConstruction.routes(ledger).union(
          DeploymentConstruction.routes(applied))
        let required = try SkillLifecycle.installationTargets(ledger, store: store).merging(
          SkillLifecycle.installationTargets(applied, store: store),
          uniquingKeysWith: { first, _ in first })
        let document = try store.declarationDocument(prepared: baseline)
        let declaration =
          try document.map {
            try ManifestProjection.declaration(of: $0, environment: store.environment)
          } ?? Declaration()
        let targets =
          try plugins.map {
            try HostPluginTarget.load(
              declaration: declaration, ledger: ledger, store: store, agents: $0.agents)
          } ?? []
        for target in targets where target.issue == nil {
          if target.agent == .codex {
            routes.insert(store.scope == .project ? .codexMCPProject : .codexMCPUser)
          }
          if target.bundle != nil, let route = try target.userBundleRoute() {
            routes.insert(route)
          }
        }
        guard routes.isSubset(of: admitted),
          Set(required.keys).isSubset(of: Set(installations.keys))
        else { throw RequiredRoutes(routes: routes, installations: required) }
        let result = try project(
          Observation(
            store: store, baseline: baseline, document: document,
            declaration: declaration, ledger: ledger, state: state, pluginTargets: targets,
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
