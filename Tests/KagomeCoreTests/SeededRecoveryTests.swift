import Foundation
import StateTestSupport
import Testing

@testable import KagomeCore

@Suite("Recovery from recorded filesystem states", .functionalFileSystem)
struct SeededRecoveryTests {
  struct Scenario: Sendable, CustomTestStringConvertible {
    enum Distribution: String, Sendable {
      case construction, prepared, exchanged, deleted, created, returned, withdrawn
    }

    let phase: TransactionJournal.Phase
    let progress: TransactionJournal.Progress
    let distribution: Distribution
    var disposing = false
    var finalized = false
    var missingSlot = false

    var testDescription: String {
      ([phase.rawValue, progress.rawValue, distribution.rawValue]
        + (disposing ? ["disposing"] : []) + (finalized ? ["finalized"] : [])
        + (missingSlot ? ["missing slot"] : [])).joined(separator: ", ")
    }

    static let cases: [Self] = [
      .init(phase: .preparing, progress: .queued, distribution: .construction),
      .init(phase: .preparing, progress: .ready, distribution: .prepared),
      .init(phase: .applying, progress: .publishing, distribution: .prepared),
      .init(phase: .applying, progress: .publishing, distribution: .exchanged),
      .init(phase: .applying, progress: .publishing, distribution: .deleted),
      .init(phase: .applying, progress: .restoring, distribution: .exchanged),
      .init(phase: .applying, progress: .restoring, distribution: .prepared),
      .init(phase: .applying, progress: .restoring, distribution: .deleted),
      .init(phase: .applying, progress: .restoring, distribution: .returned),
      .init(phase: .applying, progress: .restoring, distribution: .created),
      .init(phase: .applying, progress: .restoring, distribution: .withdrawn),
      .init(phase: .committed, progress: .applied, distribution: .exchanged),
      .init(
        phase: .committed, progress: .applied, distribution: .exchanged, disposing: true,
        missingSlot: true),
      .init(phase: .rolledBack, progress: .restored, distribution: .withdrawn),
      .init(
        phase: .rolledBack, progress: .restored, distribution: .withdrawn, disposing: true,
        missingSlot: true),
      .init(
        phase: .committed, progress: .applied, distribution: .exchanged, disposing: true,
        finalized: true),
      .init(phase: .applying, progress: .restoring, distribution: .exchanged, missingSlot: true),
    ]
  }

  @Test(arguments: Scenario.cases)
  func recoversFromRecordedDistribution(_ scenario: Scenario) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let project = root.resolvingSymlinksInPath()
    let store = StateStore(
      scope: .project,
      environment: RuntimeEnvironment(
        projectDirectory: project, homeDirectory: root.appendingPathComponent("home"),
        environment: [:]))
    try FileManager.default.createDirectory(
      at: store.stateDirectory, withIntermediateDirectories: true)
    let scope = try #require(try store.openDirectoryIfPresent())
    let parent = try DirectoryHandle(at: project)
    let id = UUID()
    let name = TransactionJournal.containerName(id: id, index: 0)
    let containerURL = project.appendingPathComponent(name)
    let container = try parent.createPrivateDirectory(name)
    let target = project.appendingPathComponent("AGENTS.md")
    let originalURL = project.appendingPathComponent("old")
    let stagedURL = project.appendingPathComponent("new")
    let decoy = project.appendingPathComponent("decoy")
    let old = Data("old generation".utf8)
    let new = Data("new generation".utf8)
    try makeFile(old, mode: 0o640, at: originalURL)
    try makeFile(new, mode: 0o750, at: stagedURL)
    try makeFile(Data("foreign".utf8), mode: 0o600, at: decoy)
    let preimage = try #require(try FileSnapshot.read(at: originalURL))
    let staged = try #require(try FileSnapshot.read(at: stagedURL))
    let external = try #require(try FileSnapshot.read(at: decoy))

    var entry = TransactionJournal.Entry(
      path: "instructions-project/AGENTS.md", action: .install, preimage: preimage,
      parentIdentity: try parent.identity, container: 0, staged: staged, progress: scenario.progress
    )
    func move(_ source: URL, to slot: TransactionSlot) throws {
      try FileManager.default.moveItem(
        at: source, to: containerURL.appendingPathComponent(slot.name(0)))
    }
    var expectedTarget: FileSnapshot?
    var expectedSlot: (TransactionSlot, FileSnapshot)?
    switch scenario.distribution {
    case .construction:
      entry.staged = nil
      try FileManager.default.moveItem(at: originalURL, to: target)
      try move(stagedURL, to: .work)
      expectedTarget = preimage
      expectedSlot = (.work, staged)
    case .prepared:
      try FileManager.default.moveItem(at: originalURL, to: target)
      try move(stagedURL, to: .exchanged)
      expectedTarget = preimage
      expectedSlot = (.exchanged, staged)
    case .exchanged:
      try FileManager.default.moveItem(at: stagedURL, to: target)
      try move(originalURL, to: .exchanged)
      expectedTarget = staged
      expectedSlot = (.exchanged, preimage)
    case .deleted, .returned:
      entry.action = .delete
      entry.staged = nil
      if scenario.distribution == .deleted {
        try move(originalURL, to: .deleted)
        expectedSlot = (.deleted, preimage)
      } else {
        try FileManager.default.moveItem(at: originalURL, to: target)
        expectedTarget = preimage
      }
    case .created, .withdrawn:
      entry.preimage = nil
      if scenario.distribution == .created {
        try FileManager.default.moveItem(at: stagedURL, to: target)
        expectedTarget = staged
      } else {
        try move(stagedURL, to: .withdrawn)
        expectedSlot = (.withdrawn, staged)
      }
    }
    let terminal = scenario.phase == .committed || scenario.phase == .rolledBack
    let containerEvidence = TransactionJournal.Container(
      entry: 0, name: name, identity: try container.objectIdentity,
      disposal: terminal ? try FileSnapshot.read(at: containerURL) : nil)
    let journal = TransactionJournal(
      id: id, scope: try scope.identity, roots: ["instructions-project": try parent.identity],
      phase: scenario.phase, entries: [entry], containers: [containerEvidence],
      disposing: scenario.disposing, finalized: scenario.finalized)
    if scenario.finalized {
      try FileManager.default.removeItem(at: containerURL)
    } else if scenario.missingSlot, let (slot, _) = expectedSlot {
      try FileManager.default.removeItem(at: containerURL.appendingPathComponent(slot.name(0)))
    }
    let primary = store.stateDirectory.appendingPathComponent(TransactionJournal.fileName)
    let incomplete = store.stateDirectory.appendingPathComponent(
      TransactionJournal.incompleteFileName)
    if scenario.finalized {
      try StateStore.encode(journal).write(to: incomplete)
    } else {
      try StateStore.encode(journal).write(to: primary)
    }

    #expect(try FileSnapshot.read(at: target) == expectedTarget)
    if !scenario.finalized && !scenario.missingSlot, let (slot, snapshot) = expectedSlot {
      #expect(
        try FileSnapshot.read(at: containerURL.appendingPathComponent(slot.name(0))) == snapshot)
    }

    try FileLock.withLock(at: store.stateDirectory.appendingPathComponent("scope.lock")) {
      () throws -> Void in
      let outcome = TransactionOutcome()
      outcome.journalID = journal.id
      if scenario.missingSlot && !scenario.disposing {
        for _ in 0..<2 {
          #expect(throws: CoreError.self) {
            try FileTransaction.recover(store: store, outcome: outcome)
          }
          #expect(outcome.disposition == .recoveryRequired)
          #expect(outcome.recoveryPending)
          #expect(try FileSnapshot.read(at: target) == expectedTarget)
          #expect(try FileSnapshot.read(at: containerURL)?.identity == containerEvidence.identity)
          #expect(try scope.info(TransactionJournal.fileName) != nil)
        }
      } else {
        let committed = scenario.phase == .committed
        #expect(try FileTransaction.recover(store: store, outcome: outcome))
        #expect(outcome.disposition == (committed ? .committed : .unchanged))
        #expect(!outcome.recoveryPending)
        let expected = committed ? staged : entry.preimage
        #expect(try FileSnapshot.read(at: target) == expected)
        if expected != nil { #expect(try Data(contentsOf: target) == (committed ? new : old)) }
        #expect(try FileSnapshot.read(at: containerURL) == nil)
        #expect(!FileManager.default.fileExists(atPath: primary.path))
        #expect(!FileManager.default.fileExists(atPath: incomplete.path))
        #expect(try !FileTransaction.recover(store: store))
      }
      #expect(try FileSnapshot.read(at: decoy) == external)
      #expect(try FileSnapshot.read(at: root.appendingPathComponent("home")) == nil)
      #expect(try parent.info(SharedResource.metadataName) == nil)
    }
  }

  private func makeFile(_ bytes: Data, mode: Int, at url: URL) throws {
    try bytes.write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
  }
}
