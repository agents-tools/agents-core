import Foundation

/// Tracks the generation established by its own journal, not preparatory cache publications.
package final class TransactionOutcome {
  package enum Disposition { case unchanged, committed, recoveryRequired }
  private var reportedDisposition: Disposition = .unchanged
  package var disposition: Disposition {
    get { terminal == .committed ? .committed : reportedDisposition }
    set {
      reportedDisposition = newValue
      if newValue == .recoveryRequired { recoveryPending = true }
    }
  }
  package enum Terminal { case committed, rolledBack }
  package private(set) var terminal: Terminal?
  package var recoveryPending = false
  var journalID: UUID?

  // Expanding the requested footprint reacquires the lock for the same preparation.
  // Only discount ancestry that still matches the first lock admission.
  private var createdScope:
    (url: URL, before: DirectoryAccessEvidence, admitted: DirectoryAccessEvidence)?

  func preserveScopeAncestry(in context: TransactionLockContext, at url: URL) throws {
    if let createdScope {
      guard createdScope.url.path == url.path,
        try DirectoryAccessEvidence.capture(at: url) == createdScope.admitted
      else { throw CoreError.invalidState("scope ancestry changed during preparation") }
      context.createdAncestry.append((url, createdScope.before))
    } else if let (_, before) = context.createdAncestry.first(where: { $0.0.path == url.path }) {
      createdScope = (url, before, try DirectoryAccessEvidence.capture(at: url))
    }
  }

  package var publicationStarted = false

  func recordTerminal(_ phase: TransactionJournal.Phase) {
    guard phase == .committed || phase == .rolledBack else { return }
    terminal = phase == .committed ? .committed : .rolledBack
    disposition = phase == .committed ? .committed : .unchanged
  }

  func requireRecovery() {
    recoveryPending = true
    if terminal == nil { disposition = .recoveryRequired }
  }

  package init() {}
}
