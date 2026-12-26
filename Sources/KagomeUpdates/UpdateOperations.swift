import Foundation
import KagomeCore
import KagomeInstructions
import KagomeManifest

struct RequiredBindingProvider: RuntimeBindingProvider {
  func value(for binding: String, environment: RuntimeEnvironment) throws -> Data {
    throw CoreError.invalidState("this materialization requires a runtime binding provider")
  }
}

public enum UpdateOperations {
  public static func preview(
    _ request: ExecutionIntent = .update(), scope: InstallScope = .project,
    environment: RuntimeEnvironment = RuntimeEnvironment()
  ) throws -> CombinedUpdateReport {
    try preview(request, scope: scope, environment: environment, checkpoint: { _ in })
  }

  package static func preview(
    _ request: ExecutionIntent = .update(), scope: InstallScope = .project,
    environment: RuntimeEnvironment = RuntimeEnvironment(),
    checkpoint: @escaping (String) throws -> Void
  ) throws -> CombinedUpdateReport {
    try withPreview(request, scope: scope, environment: environment, checkpoint: checkpoint) {
      plan, _, _ in plan.report
    }
  }

  static func previewInstructionOutputs(
    scope: InstallScope, environment: RuntimeEnvironment
  ) throws -> CombinedUpdateReport {
    let store = StateStore(scope: scope, environment: environment)
    let organization = try OrganizationPolicySnapshot(store: store)
    return try GitAcquisitionCaptures.withCaptures { acquisitions in
      try withReadPlan(store: store) { admitted, installations in
        try UpdatePlan.withPlan(
          request: ExecutionIntent.update(.init(kinds: [.instructions])), store: store,
          admitted: admitted,
          installations: installations, checkpoint: { _ in }, provider: RequiredBindingProvider(),
          organizationPolicy: organization, acquisitions: acquisitions,
          instructionPreview: { $0 },
          { _ in throw CoreError.invalidState("instruction output preview requires compilation") })
      }
    }
  }

  static func previewWithOwnership(
    _ request: ExecutionIntent, scope: InstallScope, environment: RuntimeEnvironment,
    organizationPolicy: OrganizationPolicySnapshot? = nil
  ) throws -> (
    CombinedUpdateReport, String?, Set<NativeTargetRoute>, [String: SkillInstallationTarget]
  ) {
    try withPreview(
      request, scope: scope, environment: environment, organizationPolicy: organizationPolicy
    ) { plan, routes, installations in
      do {
        try plan.requireOwnership()
        return (plan.report, nil, routes, installations)
      } catch {
        return (plan.report, String(describing: error), routes, installations)
      }
    }
  }

  static func withPreview<Result>(
    _ request: ExecutionIntent, scope: InstallScope, environment: RuntimeEnvironment,
    checkpoint: @escaping (String) throws -> Void = { _ in },
    organizationPolicy: OrganizationPolicySnapshot? = nil,
    acquisitions: GitAcquisitionCaptures? = nil,
    _ body: (UpdatePlan, Set<NativeTargetRoute>, [String: SkillInstallationTarget]) throws -> Result
  ) throws -> Result {
    let store = ScopeAdmission.store(scope: scope, environment: environment)
    try request.discovery?.addition?.destination.validate(in: store)
    let organization =
      try organizationPolicy
      ?? OrganizationPolicySnapshot(
        store: store, offline: request.restoresOffline)
    let captures = acquisitions ?? GitAcquisitionCaptures()
    let result = try withReadPlan(store: store) { admitted, installations in
      try UpdatePlan.withPlan(
        request: request, store: store, admitted: admitted, installations: installations,
        checkpoint: checkpoint, provider: RequiredBindingProvider(),
        organizationPolicy: organization, acquisitions: captures
      ) { try body($0, admitted, installations) }
    }
    if acquisitions == nil { try captures.cleanup() }
    return result
  }

  static func withMarketplaceLockPlan<Result>(
    _ request: ExecutionIntent, store: StateStore, organizationPolicy: OrganizationPolicySnapshot,
    _ body: (MarketplaceLockPlan) throws -> Result
  ) throws -> Result {
    try GitAcquisitionCaptures.withCaptures { acquisitions in
      let plan = try withReadPlan(store: store) { admitted, installations in
        try UpdatePlan.withPlan(
          request: request, store: store, admitted: admitted, installations: installations,
          checkpoint: { _ in }, provider: RequiredBindingProvider(),
          organizationPolicy: organizationPolicy, acquisitions: acquisitions,
          marketplaceLock: { $0 }
        ) { _ in throw CoreError.invalidState("a lock-only write requires a marketplace resolution")
        }
      }
      return try body(plan)
    }
  }

  /// Holds admitted locks and borrowed resources through this synchronous, same-thread closure.
  public static func withPreparedUpdate<Result>(
    _ request: ExecutionIntent = .update(), scope: InstallScope = .project,
    environment: RuntimeEnvironment = RuntimeEnvironment(),
    bindingProvider: (any RuntimeBindingProvider)? = nil,
    _ body: (PreparedUpdate) throws -> Result
  ) throws -> Result {
    try prepare(
      request, scope: scope, environment: environment, checkpoint: { _ in },
      provider: bindingProvider ?? RequiredBindingProvider(), body)
  }

  package static func withPreparedUpdate<Result>(
    _ request: ExecutionIntent = .update(), scope: InstallScope = .project,
    environment: RuntimeEnvironment = RuntimeEnvironment(),
    checkpoint: @escaping (String) throws -> Void,
    _ body: (PreparedUpdate) throws -> Result
  ) throws -> Result {
    try prepare(
      request, scope: scope, environment: environment, checkpoint: checkpoint,
      provider: RequiredBindingProvider(), body)
  }

  static func withDomainUpdate<Result>(
    _ request: ExecutionIntent, scope: InstallScope, environment: RuntimeEnvironment,
    checkpoint: @escaping (String) throws -> Void = { _ in },
    acquisitions: GitAcquisitionCaptures = .init(),
    _ body: (PreparedUpdate) throws -> Result
  ) throws -> Result {
    do {
      return try prepare(
        request, scope: scope, environment: environment, checkpoint: checkpoint,
        provider: RequiredBindingProvider(), acquisitions: acquisitions, body)
    } catch let error as UpdateApplyError {
      if case .unchanged = error.disposition { throw error.underlyingError }
      throw error
    }
  }

  static func declarationSnapshot(_ store: StateStore) throws -> (Declaration, String) {
    try store.withReadLock {
      let document = try store.declarationDocument(prepared: nil)
      return (try store.readDeclaration(), document?.digest ?? "absent")
    }
  }

  public static func restore(
    scope: InstallScope = .project, environment: RuntimeEnvironment = RuntimeEnvironment(),
    bindingProvider: (any RuntimeBindingProvider)? = nil, offline: Bool = false, pure: Bool = false
  ) throws -> UpdateApplyResult {
    try withPreparedUpdate(
      ExecutionIntent.restore(offline: offline, options: .init(pure: pure)), scope: scope,
      environment: environment,
      bindingProvider: bindingProvider
    ) { try $0.apply() }
  }
}
