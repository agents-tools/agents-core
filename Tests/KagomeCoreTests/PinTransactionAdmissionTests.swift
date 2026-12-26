import Foundation
import StateTestSupport
import Testing

@testable import KagomeCore

@Suite("Pin transaction admission", .functionalFileSystem)
struct PinTransactionAdmissionTests {
  @Test func streamingEvidenceMatchesBufferedSnapshot() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let tree = root.appendingPathComponent("tree")
    try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: false)
    try Data("content".utf8).write(to: tree.appendingPathComponent("file"))
    try FileManager.default.createSymbolicLink(
      atPath: tree.appendingPathComponent("link").path, withDestinationPath: "file")
    let parent = try DirectoryHandle(at: root)
    let snapshot = try #require(try FileSnapshot.read("tree", from: parent))
    #expect(try FileSnapshot.read("tree", from: parent, streaming: snapshot.identity) == snapshot)
  }

  @Test func retiresAnOrdinaryPinWithAFileLargerThanTheBufferedLimit() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = fixtureStore(root)
    let pin = SourceCache(store: store).materializedURL(
      sourceID: "local:/fixture", revision: String(repeating: "a", count: 40))
    try FileManager.default.createDirectory(at: pin, withIntermediateDirectories: true)
    try sparseFile(
      at: pin.appendingPathComponent("large"),
      bytes: UInt64(LedgerLimits.standard.resourceBytes) + 1)
    #expect(throws: CoreError.self) { try TargetPrecondition(pin) }
    let expected = try TargetPrecondition(materializedPin: pin, store: store)
    #expect(expected.exists)
    let transaction = FileTransaction(store: store)
    try transaction.delete(pin, expecting: expected)
    try transaction.commit()
    #expect(!FileManager.default.fileExists(atPath: pin.path))
  }

  @Test(arguments: [false, true])
  func preparedExchangeHasOnlyOneTerminalSlot(_ undo: Bool) throws {
    var limits = LedgerLimits.standard
    limits.resourceBytes = 128 * 1024
    try FileSnapshot.$captureLimits.withValue(limits) {
      let root = try temporaryDirectory()
      defer { removeTemporaryDirectory(root) }
      let store = fixtureStore(root)
      try FileManager.default.createDirectory(
        at: store.stateDirectory, withIntermediateDirectories: true)
      try sparseFile(at: store.resolvedURL, bytes: 70 * 1024)
      let original = try FileSnapshot.read(at: store.resolvedURL)
      var reached = false
      let transaction = FileTransaction(store: store) { point in
        if point == TransactionCheckpoint.progress(0, .ready).name {
          let folder = try #require(
            FileManager.default.contentsOfDirectory(atPath: store.configDirectory.path).first {
              $0.hasPrefix(".agents-")
            })
          let names = try FileManager.default.contentsOfDirectory(
            atPath: store.configDirectory.appendingPathComponent(folder).path)
          #expect(names == [TransactionSlot.exchanged.name(0)])
        }
        if undo && point == TransactionCheckpoint.commitValidated.name {
          reached = true
          throw CoreError.invalidState("interrupt before commit")
        }
      }
      try transaction.replace(
        store.resolvedURL,
        with: .prepared { workspace in
          let file = workspace.appendingPathComponent("replacement")
          try sparseFile(at: file, bytes: 70 * 1024, prefix: 42)
          return file
        })
      if undo {
        #expect(throws: CoreError.invalidState("interrupt before commit")) {
          try transaction.commit()
        }
        #expect(reached)
        #expect(try FileSnapshot.read(at: store.resolvedURL) == original)
      } else {
        try transaction.commit()
        #expect(try FileSnapshot.read(at: store.resolvedURL)?.digest != original?.digest)
      }
      #expect(
        !FileManager.default.fileExists(
          atPath: store.stateDirectory.appendingPathComponent("transaction.json").path))
    }
  }

  @Test func jointlyOversizedDisposalSlotsFailBeforePublishing() throws {
    var limits = LedgerLimits.standard
    limits.resourceBytes = 128 * 1024
    try FileSnapshot.$captureLimits.withValue(limits) {
      let root = try temporaryDirectory()
      defer { removeTemporaryDirectory(root) }
      let store = fixtureStore(root)
      try FileManager.default.createDirectory(
        at: store.stateDirectory, withIntermediateDirectories: true)
      let payload = root.appendingPathComponent("payload")
      try sparseFile(at: payload, bytes: 70 * 1024)
      var beganPublishing = false
      let transaction = FileTransaction(store: store) { point in
        if point.hasPrefix("publish.") { beganPublishing = true }
      }
      try transaction.replace(store.declarationURL, with: .copy(payload))
      try transaction.replace(store.resolvedURL, with: .copy(payload))
      #expect(throws: CoreError.self) { try transaction.commit() }
      #expect(!beganPublishing)
      #expect(!FileManager.default.fileExists(atPath: store.declarationURL.path))
      #expect(!FileManager.default.fileExists(atPath: store.resolvedURL.path))
    }
  }

  @Test func rollbackPreservesMultipleExternallyChangedTargets() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = fixtureStore(root)
    try FileManager.default.createDirectory(
      at: store.stateDirectory, withIntermediateDirectories: true)
    let targets = [store.declarationURL, store.resolvedURL, store.installedStateURL]
    for target in targets { try sparseFile(at: target, bytes: 42 * 1024) }
    var limits = LedgerLimits.standard
    limits.resourceBytes = 128 * 1024
    var recordedConflicts = 0
    let transaction = FileTransaction(store: store) { point in
      if point == TransactionCheckpoint.commitValidated.name {
        for target in targets { try Data("outside change".utf8).write(to: target) }
        throw CoreError.invalidState("interrupt before commit")
      }
      if point.hasPrefix("recovery.journal.applying.entry."),
        point.hasSuffix(".conflict.renamed")
      {
        recordedConflicts += 1
      }
    }
    for target in targets { try transaction.replace(target, with: .data(Data("new".utf8))) }
    #expect(throws: CoreError.self) {
      try FileSnapshot.$captureLimits.withValue(limits) { try transaction.commit() }
    }
    let bytes = try Data(
      contentsOf: store.stateDirectory.appendingPathComponent("transaction.json"))
    try LedgerAdmission.check(bytes, limits: .standard)
    let journal = try JSONDecoder().decode(TransactionJournal.self, from: bytes)
    #expect(journal.entries.filter { $0.conflict != nil }.count == 3)
    #expect(recordedConflicts == 3)
    for target in targets { #expect(try Data(contentsOf: target) == Data("outside change".utf8)) }
  }

  @Test func disposalIntentEditPreservesEveryDisplacedSibling() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = fixtureStore(root)
    let pin = SourceCache(store: store).materializedURL(
      sourceID: "local:/fixture", revision: String(repeating: "a", count: 40))
    try FileManager.default.createDirectory(at: pin, withIntermediateDirectories: true)
    let first = Data("first".utf8)
    try first.write(to: pin.appendingPathComponent("a-first"))
    try Data("original".utf8).write(to: pin.appendingPathComponent("z-last"))
    let journalURL = store.stateDirectory.appendingPathComponent(TransactionJournal.fileName)
    let edited = Data("external".utf8)
    var displaced: URL?
    let outcome = TransactionOutcome()
    let transaction = FileTransaction(store: store, outcome: outcome) { point in
      if point == TransactionCheckpoint.disposalIntent.name {
        let journal = try FileTransaction.readJournal(Data(contentsOf: journalURL))
        let container = pin.deletingLastPathComponent().appendingPathComponent(
          journal.containers[journal.entries[0].container].name)
        let moved = container.appendingPathComponent(TransactionSlot.deleted.name(0))
        try edited.write(to: moved.appendingPathComponent("z-last"))
        displaced = moved
      }
    }
    try transaction.delete(pin, expecting: TargetPrecondition(materializedPin: pin, store: store))
    #expect(throws: CoreError.self) { try transaction.commit() }
    let moved = try #require(displaced)
    #expect(try Data(contentsOf: moved.appendingPathComponent("a-first")) == first)
    #expect(try Data(contentsOf: moved.appendingPathComponent("z-last")) == edited)
    #expect(outcome.terminal == .committed && outcome.recoveryPending)
    let journal = try FileTransaction.readJournal(Data(contentsOf: journalURL))
    #expect(journal.disposing && journal.entries[0].conflict != nil)
  }

  @Test(arguments: [false, true])
  func equivalentDeferredLedgerKeepsItsPreimageDuringCommitAndRollback(_ undo: Bool) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = fixtureStore(root)
    try FileManager.default.createDirectory(
      at: store.stateDirectory, withIntermediateDirectories: true)
    try Data("ledger".utf8).write(to: store.resolvedURL)
    let original = try TargetPrecondition(store.resolvedURL)
    var skipped = false
    let transaction = FileTransaction(store: store) { point in
      if point == TransactionCheckpoint.progress(1, .skipped).name { skipped = true }
      if undo && point == TransactionCheckpoint.commitValidated.name {
        throw CoreError.invalidState("interrupt before commit")
      }
    }
    try transaction.replace(store.declarationURL, with: .data(Data("declaration".utf8)))
    try transaction.stageResolvedLedger(expecting: original) { nil }
    if undo {
      #expect(throws: CoreError.invalidState("interrupt before commit")) {
        try transaction.commit()
      }
    } else {
      try transaction.commit()
    }
    #expect(skipped)
    #expect(try FileSnapshot.read(at: store.resolvedURL) == original.snapshot)
    #expect(FileManager.default.fileExists(atPath: store.declarationURL.path) == !undo)
  }

  @Test(arguments: ["sealing", "commit marker", "committed recovery"])
  func skippedLedgerDetectsAnExternalReplacement(_ boundary: String) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = fixtureStore(root)
    try FileManager.default.createDirectory(
      at: store.stateDirectory, withIntermediateDirectories: true)
    try Data("ledger".utf8).write(to: store.resolvedURL)
    let original = try TargetPrecondition(store.resolvedURL)
    let outcome = TransactionOutcome()
    let injection =
      switch boundary {
      case "sealing": TransactionCheckpoint.progress(1, .applied).name
      case "commit marker": TransactionCheckpoint.persisted(.committed, .terminal, .written).name
      default: TransactionCheckpoint.phase(.committed).name
      }
    let replacement = Data("external ledger".utf8)
    var injected = false
    let transaction = FileTransaction(store: store, outcome: outcome) { point in
      guard point == injection else { return }
      try replacement.write(to: store.resolvedURL, options: .atomic)
      injected = true
      if boundary == "committed recovery" { throw CoreError.invalidState("interrupt cleanup") }
    }
    try transaction.stageResolvedLedger(expecting: original) { nil }
    try transaction.replace(store.declarationURL, with: .data(Data("declaration".utf8)))
    #expect(throws: CoreError.self) { try transaction.commit() }
    #expect(injected)
    #expect(try Data(contentsOf: store.resolvedURL) == replacement)
    let journalURL = store.stateDirectory.appendingPathComponent("transaction.json")
    if boundary == "committed recovery" {
      let journal = try FileTransaction.readJournal(Data(contentsOf: journalURL))
      #expect(journal.phase == .committed && journal.entries[0].conflict != nil)
      #expect(outcome.recoveryPending)
    } else {
      #expect(outcome.terminal == .rolledBack)
      #expect(!FileManager.default.fileExists(atPath: store.declarationURL.path))
      #expect(!FileManager.default.fileExists(atPath: journalURL.path))
    }
  }

  @Test func encodedJournalAdmissionRejectsBeforePublishing() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = fixtureStore(root)
    try FileManager.default.createDirectory(
      at: store.stateDirectory, withIntermediateDirectories: true)
    let original = Data("original".utf8)
    try original.write(to: store.declarationURL)
    var limits = LedgerLimits.standard
    limits.encodedBytes = 4_096
    var ready = false
    var published = false
    let transaction = FileTransaction(store: store) { point in
      if point == TransactionCheckpoint.preconditions.name {
        let bytes = try Data(
          contentsOf: store.stateDirectory.appendingPathComponent("transaction.json"))
        try LedgerAdmission.check(bytes, limits: limits)
        let journal = try FileTransaction.readJournal(bytes)
        #expect(journal.phase == .preparing && journal.entries[0].progress == .ready)
        ready = true
      }
      if point.hasPrefix("publish.") { published = true }
    }
    try transaction.replace(store.declarationURL, with: .data(Data("replacement".utf8)))
    #expect(throws: CoreError.invalidState("ledger encoding or byte budget")) {
      try transaction.commit(journalAdmissionLimits: limits)
    }
    #expect(ready && !published)
    #expect(try Data(contentsOf: store.declarationURL) == original)
  }

  @Test func rollbackPersistsBoundedMultibyteConflict() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = fixtureStore(root)
    try FileManager.default.createDirectory(
      at: store.stateDirectory, withIntermediateDirectories: true)
    let reason = String(repeating: "é界🙂", count: 300)
    let transaction = FileTransaction(store: store) { point in
      if point == TransactionCheckpoint.commitValidated.name {
        throw CoreError.invalidState("interrupt before commit")
      }
      if point == "recovery." + TransactionCheckpoint.restoration(0, .validated).name {
        throw CoreError.invalidState(reason)
      }
    }
    try transaction.replace(store.declarationURL, with: .data(Data("replacement".utf8)))
    #expect(throws: CoreError.self) { try transaction.commit() }
    let bytes = try Data(
      contentsOf: store.stateDirectory.appendingPathComponent("transaction.json"))
    let journal = try FileTransaction.readJournal(bytes)
    let persisted = try #require(journal.entries[0].conflict?.reason)
    #expect(persisted.utf8.count <= TransactionJournal.Conflict.reasonBytes)
    #expect(persisted.utf8.count > 1_000 && persisted.contains("é界🙂"))
  }

  @Test func admittedNearLimitJournalPersistsBothRollbackConflicts() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = fixtureStore(root)
    try FileManager.default.createDirectory(
      at: store.stateDirectory, withIntermediateDirectories: true)
    let targets = [store.declarationURL, store.resolvedURL]
    for target in targets { try Data("original".utf8).write(to: target) }
    var limits = LedgerLimits.standard
    limits.encodedBytes = 17 * 1024
    let reason = String(repeating: "\u{0}", count: TransactionJournal.Conflict.reasonBytes)
    let journalURL = store.stateDirectory.appendingPathComponent(TransactionJournal.fileName)
    var reachedCommitValidation = false
    var persisted = 0
    let transaction = FileTransaction(store: store) { point in
      if point == TransactionCheckpoint.commitValidated.name {
        reachedCommitValidation = true
        throw CoreError.invalidState("interrupt before commit")
      }
      if targets.indices.contains(where: {
        point == "recovery." + TransactionCheckpoint.restoration($0, .validated).name
      }) {
        throw CoreError.invalidState(reason)
      }
      if point.hasPrefix("recovery.journal.applying.entry."), point.hasSuffix(".conflict.renamed") {
        try LedgerAdmission.check(Data(contentsOf: journalURL), limits: limits)
        persisted += 1
      }
    }
    for target in targets { try transaction.replace(target, with: .data(Data("next".utf8))) }
    #expect(throws: CoreError.self) { try transaction.commit(journalAdmissionLimits: limits) }
    try #require(reachedCommitValidation)
    let bytes = try Data(contentsOf: journalURL)
    try LedgerAdmission.check(bytes, limits: limits)
    #expect(limits.encodedBytes - bytes.count < 3 * 1024)
    let journal = try FileTransaction.readJournal(bytes)
    #expect(journal.phase == .applying)
    #expect(journal.entries.compactMap(\.conflict).count == targets.count)
    #expect(persisted == targets.count)
  }

  @Test func materializedPinRequiresTheEntireObjectID() {
    let prefix = "deployment/materialized/fixture-" + String(repeating: "b", count: 64) + "/"
    let oid = String(repeating: "a", count: 40)
    #expect(TransactionPaths.isMaterializedPin(prefix + oid))
    #expect(!TransactionPaths.isMaterializedPin(prefix + oid + "\n"))
  }

  @Test func slotDepthAndSurvivingDirectoryModeAreChecked() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = fixtureStore(root)
    let pin = SourceCache(store: store).materializedURL(
      sourceID: "local:/fixture", revision: String(repeating: "b", count: 40))
    var last = pin
    for _ in 0..<31 { last.appendPathComponent("depth") }
    try FileManager.default.createDirectory(at: last, withIntermediateDirectories: true)
    let evidence = try TargetPrecondition(materializedPin: pin, store: store)
    var beganPublishing = false
    let transaction = FileTransaction(store: store) { point in
      if point.hasPrefix("publish.") { beganPublishing = true }
    }
    try transaction.delete(pin, expecting: evidence)
    #expect(throws: CoreError.self) { try transaction.commit() }
    #expect(!beganPublishing)
    #expect(FileManager.default.fileExists(atPath: last.path))
    let directory = try DirectoryHandle(at: root)
    try directory.makeDirectory("modes")
    let initial = try #require(try FileSnapshot.read("modes", from: directory))
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("modes").path)
    let edited = try #require(try FileSnapshot.read("modes", from: directory))
    #expect(!initial.containsRemaining(edited))
  }

  private func fixtureStore(_ root: URL) -> StateStore {
    StateStore(
      scope: .project,
      environment: RuntimeEnvironment(projectDirectory: root, homeDirectory: root, environment: [:])
    )
  }

  private func sparseFile(at url: URL, bytes: UInt64, prefix: UInt8 = 0) throws {
    try Data([prefix]).write(to: url)
    let file = try FileHandle(forWritingTo: url)
    defer { try? file.close() }
    try file.truncate(atOffset: bytes)
  }
}

extension PinTransactionAdmissionTests {
  @Test func ordinaryPinIsTheOnlyStreamingPreimageRole() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = fixtureStore(root)
    let pin = SourceCache(store: store).materializedURL(
      sourceID: "local:/fixture", revision: String(repeating: "a", count: 40))
    try FileManager.default.createDirectory(at: pin, withIntermediateDirectories: true)
    let target = try TargetPrecondition(materializedPin: pin, store: store)
    let original = try #require(target.snapshot)
    let logical = try TransactionPaths(store: store).path(for: pin)
    var entry = TransactionJournal.Entry(
      path: logical, action: .delete, preimage: original, parentIdentity: "", container: 0)
    #expect(entry.streamingPreimage == original.identity)
    entry.path = "deployment/materialized/" + pin.lastPathComponent
    #expect(entry.streamingPreimage == nil)
    entry.path = logical
    entry.security.preimage = .privateMaterialization
    #expect(entry.streamingPreimage == nil)
    entry.security.preimage = .ordinary
    entry.security.preimageAccess = try DirectoryHandle(at: pin).accessEvidence()
    #expect(entry.streamingPreimage == nil)
    entry.security.preimageAccess = nil
    entry.security.preimageTreeAccess = []
    #expect(entry.streamingPreimage == nil)
  }

  @Test(arguments: [true, false])
  func streamingReadRejectsChangedFileGeneration(_ grows: Bool) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let url = root.appendingPathComponent("large")
    let size = 128 * 1024
    try sparseFile(at: url, bytes: UInt64(size))
    let parent = try DirectoryHandle(at: root)
    let stat = try #require(try parent.info("large"))
    let file = try FileHandle(forWritingTo: url)
    defer { try? file.close() }
    var wrote = false
    #expect(throws: CoreError.self) {
      try parent.readChunks("large", matching: stat, maximumBytes: size) { _ in
        if !wrote {
          wrote = true
          try file.truncate(atOffset: UInt64(grows ? size + 1 : 1))
        }
      }
    }
    #expect(wrote)
  }
}
