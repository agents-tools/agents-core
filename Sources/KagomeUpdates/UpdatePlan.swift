import Components
import Foundation
import KagomeCore
import KagomeInstructions
import KagomeManifest
import KagomeSkills

/// The composition plan borrows both source/replay resources and the admitted writer scope.
final class UpdatePlan {
  private let transaction: TransactionCommitStage
  var report: CombinedUpdateReport { transaction.plan.report }
  var admission: ReconcilePlanStage.Admission { transaction.plan.admission }

  func requireOwnership() throws { try transaction.plan.reconciliation.requireOwnership() }
  func apply(outcome: TransactionOutcome) throws -> UpdateApplyResult {
    try transaction.apply(outcome: outcome)
  }
  func recover(outcome: TransactionOutcome) { transaction.recover(outcome: outcome) }

  private init(transaction: TransactionCommitStage) {
    self.transaction = transaction
  }

  static func withPlan<T>(
    request: ExecutionIntent, store: StateStore, admitted: Set<NativeTargetRoute>,
    installations: [String: SkillInstallationTarget],
    checkpoint: @escaping (String) throws -> Void, provider: any RuntimeBindingProvider,
    organizationPolicy: OrganizationPolicySnapshot, acquisitions: GitAcquisitionCaptures,
    marketplaceLock: ((MarketplaceLockPlan) throws -> T)? = nil,
    instructionPreview: ((CombinedUpdateReport) throws -> T)? = nil,
    _ body: (UpdatePlan) throws -> T
  ) throws -> T {
    let scope = try ScopeAdmission(
      request, store: store, admitted: admitted, installations: installations,
      organizationPolicy: organizationPolicy, lockOnly: marketplaceLock != nil)
    return try GraphLinkStage.withGraph(
      request, scope: scope, acquisitions: acquisitions, instructionsOnly: instructionPreview != nil
    ) { graph in
      try ReconcilePlanStage.withPlan(
        graph, checkpoint: checkpoint, marketplaceLock: marketplaceLock,
        instructionPreview: instructionPreview
      ) { plan in
        let transaction = TransactionCommitStage(
          plan: plan, checkpoint: checkpoint, provider: provider)
        return try body(UpdatePlan(transaction: transaction))
      }
    }
  }
}
