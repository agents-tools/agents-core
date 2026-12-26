import CPlatform
import Foundation
import KagomeManifest
import StateTestSupport
import Synchronization
import Testing

@testable import KagomeCore

@Suite("State transactions")
struct StateTransactionTests {
  @Test(.enabled(if: geteuid() != 0))
  func anchoredJournalPersistenceRechecksScopeReadPermission() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = StateStore(scope: .project, environment: RuntimeEnvironment(projectDirectory: root))
    let anchor = try store.captureExistingProjectRoot()
    try store.withLock(existingRoot: anchor) {
      let context = try #require(TransactionLockContext.current(store))
      let directory = try #require(try context.durablyAdmittedScope())
      let journal = try TransactionJournal(
        id: UUID(), scope: directory.identity, roots: [:], entries: [], containers: [])
      let session = TransactionSession(journal: journal, directory: directory, parents: []) { _ in
        Issue.record("a journal write began without scope read permission")
      }

      try #require(chmod(directory.url.path, 0o300) == 0)
      defer { #expect(chmod(directory.url.path, 0o700) == 0) }
      try #require(platform_access(directory.descriptor, ".", W_OK | X_OK) == 0)
      #expect(throws: FileSystem.permissionDenied(at: directory.url)) {
        try session.persist(.created)
      }
      #expect(try directory.info(TransactionJournal.fileName) == nil)
      #expect(try directory.info(TransactionJournal.incompleteFileName) == nil)
    }
  }

  @Test(.functionalFileSystem) func recoveringACacheJournalDoesNotCommitTheCombinedOutcome() throws
  {
    let fixture = try TransactionFixture()
    let combined = TransactionOutcome()
    let parent = fixture.store.deploymentDirectory.appendingPathComponent("artifact-content")
    let moved = fixture.root.appendingPathComponent("displaced-cache")
    try fixture.store.withLock {
      let transaction = FileTransaction(store: fixture.store) { step in
        if step == TransactionCheckpoint.persisted(.committed, .terminal, .renamed).name {
          try FileManager.default.moveItem(at: parent, to: moved)
          throw CoreError.invalidState("cache cleanup interrupted")
        }
      }
      try transaction.replace(
        parent.appendingPathComponent("pruned"),
        with: .copy(fixture.root.appendingPathComponent("new")))
      #expect(throws: CoreError.invalidState("cache cleanup interrupted")) {
        try transaction.commit()
      }
      #expect(
        FileManager.default.fileExists(
          atPath:
            fixture.store.stateDirectory.appendingPathComponent("transaction.json").path))
      try FileManager.default.moveItem(at: moved, to: parent)
      #expect(try FileTransaction.recover(store: fixture.store, outcome: combined))
      #expect(combined.disposition == .unchanged)
      #expect(
        try String(contentsOf: parent.appendingPathComponent("pruned/SKILL.md"), encoding: .utf8)
          == "new")
    }
  }

  @Test(.functionalFileSystem) func failuresAtEveryCheckpointRecoverOneGeneration() async throws {
    try #require(!DirectoryHandle.usesStrictSynchronization)
    let template = try TransactionFixture()
    defer { withExtendedLifetime(template) {} }
    let seed = template.root
    var checkpoints: [String] = []
    do {
      let fixture = try TransactionFixture(copying: seed)
      try fixture.commit { checkpoints.append($0) }
    }
    #expect(checkpoints.contains(TransactionCheckpoint.phase(.committed).name))
    try await withThrowingTaskGroup(of: Void.self) { group in
      for failure in Set(checkpoints).sorted() {
        group.addTask {
          let fixture = try TransactionFixture(copying: seed)
          var committed = false
          #expect(throws: CoreError.invalidState("injected failure")) {
            try fixture.commit { step in
              if step == TransactionCheckpoint.persisted(.committed, .terminal, .renamed).name {
                committed = true
              }
              if step == failure { throw CoreError.invalidState("injected failure") }
            }
          }
          try fixture.check(committed: committed)
          #expect(
            !FileManager.default.fileExists(
              atPath: fixture.store.stateDirectory.appendingPathComponent("transaction.json").path))
        }
      }
      try await group.waitForAll()
    }
  }

  @Test(
    .functionalFileSystem,
    arguments: [
      TransactionCheckpoint.progress(0, .applied).name,
      TransactionCheckpoint.persisted(.committed, .terminal, .renamed).name,
    ])
  func killedWriterIsReportedToReadersAndRecoveredByTheNextWriter(_ step: String) throws {
    try checkReaderAndNextWriterAfterInterruption(at: step)
  }

  @Test(
    .functionalFileSystem,
    .enabled(if: ProcessInfo.processInfo.environment["AGENTS_PUBLICATION_MATRIX"] == "full"),
    arguments: [
      TransactionCheckpoint.phase(.preparing).name,
      TransactionCheckpoint.persisted(.preparing, .created, .renamed).name,
      TransactionCheckpoint.progress(0, .ready).name,
      TransactionCheckpoint.progress(4, .ready).name,
      TransactionCheckpoint.progress(0, .publishing).name,
      TransactionCheckpoint.progress(1, .applied).name,
      TransactionCheckpoint.progress(2, .applied).name,
      TransactionCheckpoint.progress(3, .applied).name,
      TransactionCheckpoint.progress(4, .applied).name,
      TransactionCheckpoint.progress(5, .applied).name,
      TransactionCheckpoint.publication(5, .exchanged).name,
      TransactionCheckpoint.publication(0, .exchanged).name,
      TransactionCheckpoint.persisted(.applying, .entry(0, .publishing), .renamed).name,
      TransactionCheckpoint.phase(.committed).name, TransactionCheckpoint.containerRemoved(0).name,
    ])
  func exhaustiveReaderPublicationTests(_ step: String) throws {
    try checkReaderAndNextWriterAfterInterruption(at: step)
  }

  private func checkReaderAndNextWriterAfterInterruption(at step: String) throws {
    let fixture = try TransactionFixture()
    let child = try stateTestProcess(
      root: fixture.root, arguments: ["crash", step], functionalSync: true)
    defer { terminateProcess(child) }
    try ProcessWait.marker(
      fixture.root.appendingPathComponent("ready"), child: child, root: fixture.root)
    try ProcessWait.stopped(child, root: fixture.root)
    // At every interruption point the replaced installation still has a directory entry.
    #expect(
      FileManager.default.fileExists(
        atPath: fixture.root.appendingPathComponent(".agents/skills/target/SKILL.md").path))
    terminateProcess(child)
    #expect(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL)
    let beforeRead = try FileSnapshot.read(at: fixture.root)
    #expect(throws: pendingRecovery) { try fixture.store.loadResolved() }
    #expect(try FileSnapshot.read(at: fixture.root) == beforeRead)
    #expect(throws: CoreError.transactionRecovered(fixture.store.stateDirectory.path)) {
      try fixture.store.withLock {}
    }
    let committed = [
      TransactionCheckpoint.persisted(.committed, .terminal, .renamed),
      .phase(.committed), .containerRemoved(0),
    ].map(\.name)
    try fixture.check(committed: committed.contains(step))
  }

  @Test(.functionalFileSystem) func serializesSeparateWriterProcesses() throws {
    let fixture = try TransactionFixture()
    let children = try (0..<4).map {
      try stateTestProcess(
        root: fixture.root, arguments: ["writer", "writer-\($0)"], functionalSync: true)
    }
    for child in children {
      try ProcessWait.exit(child, root: fixture.root)
      #expect(child.terminationStatus == 0)
    }
    #expect(try fixture.store.loadDeclaration().sources.count == 20)
  }

}

final class TransactionFixture {
  let root: URL
  let store: StateStore
  init(copying seed: URL? = nil) throws {
    let files = FileManager.default
    root = try FixtureDirectory.path(prefix: "agents-tests-")
    store = StateStore(
      scope: .project,
      environment: RuntimeEnvironment(
        projectDirectory: root,
        homeDirectory: root.appendingPathComponent("home"), environment: [:]))
    do {
      if let seed {
        try files.copyItem(at: seed, to: root)
        return
      }
      try files.createDirectory(at: root, withIntermediateDirectories: false)
      try store.save(declaration: Declaration(), resolved: ResolvedState())
      try Data("old instructions".utf8).write(to: root.appendingPathComponent("AGENTS.md"))
      for name in [
        ".agents/skills/target", "new", ".agents/.facet/deployed/artifact-content/pruned",
      ] {
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(directory.lastPathComponent.utf8).write(
          to: directory.appendingPathComponent("SKILL.md"))
      }
    } catch {
      removeTemporaryDirectory(root)
      throw error
    }
  }
  deinit { removeTemporaryDirectory(root) }
  func commit(checkpoint: @escaping (String) throws -> Void) throws {
    try store.withLock {
      var ledger = ResolvedLedger()
      ledger.sources["local:/new"] = LedgerSource(kind: .local, revision: "live")
      let transaction = FileTransaction(store: store, checkpoint: checkpoint)
      try transaction.replace(
        root.appendingPathComponent(".agents/skills/target"),
        with: .copy(root.appendingPathComponent("new")))
      try transaction.replace(
        store.declarationURL, with: .data(manifestText("defaultAgents: [\"codex\"]\n")))
      try transaction.replace(
        store.resolvedURL,
        with: .data(
          StateStore.encode(ledger)))
      try transaction.delete(
        root.appendingPathComponent(".agents/.facet/deployed/artifact-content/pruned"))
      try transaction.replace(
        root.appendingPathComponent(".claude/skills/created"),
        with: .link(root.appendingPathComponent("new")))
      try transaction.replace(
        root.appendingPathComponent("AGENTS.md"), with: .data(Data("new instructions".utf8)))
      try transaction.commit()
    }
  }
  /// Recovers as the next writer would, then compares the selected generation.
  func check(committed: Bool) throws {
    do { try store.withLock {} } catch CoreError.transactionRecovered {}
    #expect(
      try Data(contentsOf: root.appendingPathComponent("AGENTS.md"))
        == Data((committed ? "new instructions" : "old instructions").utf8))
    #expect(
      try String(
        contentsOf: root.appendingPathComponent(".agents/skills/target/SKILL.md"), encoding: .utf8)
        == (committed ? "new" : "target"))
    #expect(try store.loadDeclaration().agents == (committed ? [.codex] : nil))
    #expect(try store.loadLedger().sources.isEmpty == !committed)
    #expect(
      FileManager.default.fileExists(
        atPath: root.appendingPathComponent(".claude/skills/created/SKILL.md").path) == committed)
    #expect(
      FileManager.default.fileExists(
        atPath: root.appendingPathComponent(".agents/.facet/deployed/artifact-content/pruned").path)
        == !committed)
  }
}

extension StateTransactionTests {
  @Test(
    .functionalFileSystem, arguments: ["transaction.new", "transaction.json"],
    ["partial journal", #"{"version":4}"#])
  func retainsUnreadableJournal(_ name: String, _ contents: String) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = StateStore(scope: .project, environment: RuntimeEnvironment(projectDirectory: root))
    try store.save(declaration: Declaration(), resolved: ResolvedState())
    let before = try Data(contentsOf: store.resolvedURL)
    let staging = store.stateDirectory.appendingPathComponent(name)
    try Data(contents.utf8).write(to: staging)
    #expect(throws: CoreError.self) { try store.withLock {} }
    #expect(try Data(contentsOf: store.resolvedURL) == before)
    #expect(try Data(contentsOf: staging) == Data(contents.utf8))
  }

  @Test(
    .functionalFileSystem,
    arguments: [
      "{broken",
      "{\"id\":\"00000000-0000-0000-0000-000000000000\",\"phase\":\"committed\",\"entries\":[],\"directories\":[],\"discarded\":true}",
    ])
  func corruptJournalDoesNotChangeState(_ json: String) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = StateStore(scope: .project, environment: RuntimeEnvironment(projectDirectory: root))
    try store.save(declaration: Declaration(), resolved: ResolvedState())
    let before = try Data(contentsOf: store.resolvedURL)
    let journal = store.stateDirectory.appendingPathComponent("transaction.json")
    try Data(json.utf8).write(to: journal)
    #expect { try store.loadResolved() } throws: { error in
      guard case CoreError.recoveryPending(let message) = error else { return false }
      return message.hasPrefix(TransactionRecoveryDiagnostic.conflictMessage)
    }
    #expect { try store.withLock {} } throws: { error in
      if json == "{broken" {
        return error as? CoreError == .invalidState("invalid ledger JSON")
      }
      return error as? CoreError
        == .invalidState(
          "transaction journal was written by another version; recover it with the version that wrote it (journal version: missing)"
        )
    }
    #expect(try Data(contentsOf: store.resolvedURL) == before)
    #expect(try Data(contentsOf: journal) == Data(json.utf8))
  }
}

extension StateTransactionTests {
  private func waitFor(_ marker: String, root: URL, child: Process) throws {
    try ProcessWait.marker(root.appendingPathComponent(marker), child: child, root: root)
  }

  private func abandon(
    _ fixture: TransactionFixture,
    at step: String = TransactionCheckpoint.progress(2, .applied).name,
    scope: InstallScope = .project
  ) throws {
    let child = try stateTestProcess(
      root: fixture.root, arguments: ["crash", step, "--scope", scope.rawValue],
      functionalSync: !DirectoryHandle.usesStrictSynchronization)
    defer { terminateProcess(child) }
    try waitFor("ready", root: fixture.root, child: child)
    terminateProcess(child)
  }

  @Test(arguments: [InstallScope.project, .user])
  func replayedDeletionSyncsParentBeforeTerminalPhase(_ scope: InstallScope) throws {
    try #require(DirectoryHandle.usesStrictSynchronization)
    let fixture = try TransactionFixture()
    var environment = fixture.store.environment
    environment.environment["CLAUDE_CONFIG_DIR"] =
      fixture.root.appendingPathComponent("configured-claude").path
    let store = StateStore(scope: scope, environment: environment)
    if scope == .user { try store.save(declaration: Declaration(), resolved: ResolvedState()) }
    let declaration = try Data(contentsOf: store.declarationURL)
    let resolved = try Data(contentsOf: store.resolvedURL)
    let projectState = try Data(contentsOf: fixture.store.resolvedURL)
    let target = AgentRegistry.installSkillsDirectory(
      for: .claudeCode, scope: scope, environment: environment
    ).appendingPathComponent("created")
    try abandon(fixture, at: TransactionCheckpoint.progress(4, .applied).name, scope: scope)
    try #require(FileManager.default.fileExists(atPath: target.path))

    let recovery = try stateTestProcess(
      root: fixture.root,
      arguments: [
        "recover", TransactionCheckpoint.restoration(4, .withdrawn).name, "--scope",
        scope.rawValue,
      ])
    defer { terminateProcess(recovery) }
    try waitFor("recovery-ready", root: fixture.root, child: recovery)
    #expect(try DirectoryHandle(at: target.deletingLastPathComponent()).info("created") == nil)
    terminateProcess(recovery)
    #expect(recovery.terminationReason == .uncaughtSignal)

    var steps: [String] = []
    #expect(throws: CoreError.transactionRecovered(store.stateDirectory.path)) {
      try store.withLock(checkpoint: { steps.append($0) }, {})
    }
    #expect(!steps.contains(TransactionCheckpoint.restoration(4, .withdrawn).name))
    let synced = try #require(
      steps.firstIndex(of: TransactionCheckpoint.restoration(4, .synced).name))
    let terminal = try #require(
      steps.firstIndex(of: TransactionCheckpoint.persisted(.rolledBack, .terminal, .renamed).name))
    let disposal = try #require(steps.firstIndex(of: TransactionCheckpoint.disposalIntent.name))
    #expect(synced < terminal && terminal < disposal)
    #expect(try Data(contentsOf: store.declarationURL) == declaration)
    #expect(try Data(contentsOf: store.resolvedURL) == resolved)
    #expect(try Data(contentsOf: fixture.store.resolvedURL) == projectState)
    #expect(try store.loadResolved() == ResolvedState())
    #expect(try DirectoryHandle(at: target.deletingLastPathComponent()).info("created") == nil)
    #expect(
      !FileManager.default.fileExists(
        atPath: store.stateDirectory.appendingPathComponent("transaction.json").path))
    let remaining = try FileManager.default.contentsOfDirectory(
      atPath: target.deletingLastPathComponent().path)
    #expect(remaining == (scope == .user ? [SharedResource.metadataName] : []))
    if scope == .user {
      let route = try NativeTargetRoute.named(.claudeSkillPlugin, scope: scope, name: "created")
      try store.withReadLock(footprint: [route]) {
        let reservation = try TransactionLockContext.current(store).requiredResource().reservation()
        #expect(reservation == nil)
      }
    }
  }

  @Test(
    .functionalFileSystem,
    arguments: [
      TransactionCheckpoint.restoration(2, .exchanged).name,
      TransactionCheckpoint.progress(0, .restored).name,
      TransactionCheckpoint.persisted(.rolledBack, .terminal, .renamed).name,
      TransactionCheckpoint.phase(.rolledBack).name,
      TransactionCheckpoint.containerRemoved(0).name,
    ])
  func interruptedRecoverySerializesCompetingReader(_ point: String) throws {
    let fixture = try TransactionFixture()
    try abandon(fixture)
    let recovery = try stateTestProcess(
      root: fixture.root, arguments: ["recover", point], functionalSync: true)
    defer { terminateProcess(recovery) }
    try waitFor("recovery-ready", root: fixture.root, child: recovery)
    let reader = try stateTestProcess(
      root: fixture.root, arguments: ["read", ""], functionalSync: true)
    defer { terminateProcess(reader) }
    try waitFor("reader-started", root: fixture.root, child: reader)
    Thread.sleep(forTimeInterval: 0.05)
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.root.appendingPathComponent("reader-finished").path))
    terminateProcess(recovery)
    try waitFor("reader-finished", root: fixture.root, child: reader)
    try ProcessWait.exit(reader, root: fixture.root)
    #expect(reader.terminationStatus == 0)
    try fixture.check(committed: false)
  }

  @Test(arguments: [
    TransactionCheckpoint.journalSynced.name, TransactionCheckpoint.containerRemoved(0).name,
  ])
  func committedRecoverySyncsObservedMarkerBeforeCleanup(_ point: String) throws {
    try #require(DirectoryHandle.usesStrictSynchronization)
    let fixture = try TransactionFixture()
    try abandon(fixture, at: TransactionCheckpoint.persisted(.committed, .terminal, .renamed).name)
    let recovery = try stateTestProcess(root: fixture.root, arguments: ["recover", point])
    defer { terminateProcess(recovery) }
    try waitFor("recovery-ready", root: fixture.root, child: recovery)
    if point == TransactionCheckpoint.journalSynced.name {
      let names = try FileManager.default.contentsOfDirectory(
        atPath: fixture.root.appendingPathComponent(".agents/skills").path)
      #expect(names.contains { $0.hasPrefix(".agents-") })
    }
    terminateProcess(recovery)
    #expect(throws: CoreError.transactionRecovered(fixture.store.stateDirectory.path)) {
      try fixture.store.withLock {}
    }
    try fixture.check(committed: true)
  }

  @Test(.functionalFileSystem) func rejectsForgedPathsBeforeAnyRecoveryMutation() throws {
    let fixture = try TransactionFixture()
    try abandon(fixture)
    let journalURL = fixture.store.stateDirectory.appendingPathComponent("transaction.json")
    let original = try Data(contentsOf: journalURL)
    let before = try FileSnapshot.read(at: fixture.root)
    let victim = fixture.root.appendingPathComponent("Documents/victim")
    try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: true)
    try Data("keep".utf8).write(to: victim.appendingPathComponent("sentinel"))
    let maliciousPaths = [
      victim.path, "file://" + victim.path, "state/../../Documents/victim", "state/cache/../victim",
      "config/facet.yaml/child", "codex/../victim", "codex/other/child", "unknown/victim",
      "deployment/artifact-content/../../victim",
    ]
    for path in maliciousPaths {
      var json = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
      var entries = try #require(json["entries"] as? [[String: Any]])
      entries[entries.count - 1]["path"] = path
      json["entries"] = entries
      let bytes = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
      try bytes.write(to: journalURL)
      let snapshot = try FileSnapshot.read(at: fixture.root)
      let expected: CoreError
      if path.contains("..") || path.hasPrefix("/") || path.hasPrefix("file://") {
        expected = .invalidState("invalid scope-relative transaction path")
      } else if path.hasPrefix("state/") || path.hasPrefix("config/") {
        expected = .unsafePath("unmanaged scope transaction path")
      } else {
        expected = .unsafePath("unmanaged installation transaction path")
      }
      #expect(throws: expected) { try fixture.store.withLock {} }
      #expect(try FileSnapshot.read(at: fixture.root) == snapshot)
    }
    var directories = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
    directories["directories"] = [victim.absoluteString]
    try JSONSerialization.data(withJSONObject: directories).write(to: journalURL)
    let directorySnapshot = try FileSnapshot.read(at: fixture.root)
    #expect { try fixture.store.withLock {} } throws: { error in
      guard case CoreError.invalidState(let reason) = error else { return false }
      return reason.contains("unknown state field: directories")
    }
    #expect(try FileSnapshot.read(at: fixture.root) == directorySnapshot)
    // The absolute-parent counterexample is rejected as a foreign schema, too.
    let forged =
      #"{"id":"00000000-0000-0000-0000-000000000000","phase":"applying","entries":[{"parent":""#
      + victim.deletingLastPathComponent().absoluteString
      + #"","name":"victim","existed":false,"replacement":false}],"directories":[]}"#
    try Data(forged.utf8).write(to: journalURL)
    #expect(
      throws: CoreError.invalidState(
        "transaction journal was written by another version; recover it with the version that wrote it (journal version: missing)"
      )
    ) { try fixture.store.withLock {} }
    #expect(
      try String(contentsOf: victim.appendingPathComponent("sentinel"), encoding: .utf8) == "keep")
    try FileManager.default.removeItem(at: victim.deletingLastPathComponent())
    try original.write(to: journalURL)
    #expect(try FileSnapshot.read(at: fixture.root) == before)
    #expect(throws: CoreError.transactionRecovered(fixture.store.stateDirectory.path)) {
      try fixture.store.withLock {}
    }
  }

  @Test(.functionalFileSystem) func rejectsOverlappingJournalDestinationsBeforeRollback() throws {
    let fixture = try TransactionFixture()
    try abandon(fixture)
    let pin = fixture.store.deploymentDirectory.appendingPathComponent("materialized/source/pin")
    try FileManager.default.createDirectory(at: pin, withIntermediateDirectories: true)
    try Data("keep".utf8).write(to: pin.appendingPathComponent("sentinel"))
    let url = fixture.store.stateDirectory.appendingPathComponent("transaction.json")
    var journal = try StateStore.decode(Data(contentsOf: url), as: TransactionJournal.self)
    for path in ["deployment/materialized/source", "deployment/materialized/source/pin"] {
      let target = fixture.store.deploymentDirectory.appendingPathComponent(
        String(path.dropFirst("deployment/".count)))
      let parent = try DirectoryHandle(at: target.deletingLastPathComponent())
      journal.entries.append(
        .init(
          path: path, action: .delete, preimage: try FileSnapshot.read(at: target),
          parentIdentity: try parent.identity, container: 0, progress: .ready))
    }
    try StateStore.encode(journal).write(to: url)
    let before = try FileSnapshot.read(at: fixture.root)
    #expect { try fixture.store.withLock {} } throws: { error in
      guard case CoreError.invalidState(let reason) = error else { return false }
      return reason.contains("deployment/materialized/source/pin: overlapping destinations")
    }
    #expect(try FileSnapshot.read(at: fixture.root) == before)
  }

  @Test(.functionalFileSystem) func rejectsCopiedJournalWithoutTouchingEitherLocation() throws {
    let fixture = try TransactionFixture()
    try abandon(fixture)
    let container = try temporaryDirectory()
    defer { removeTemporaryDirectory(container) }
    let copy = container.appendingPathComponent("copy")
    try FileManager.default.copyItem(at: fixture.root, to: copy)
    let originalHash = try FileSnapshot.read(at: fixture.root)
    let copyHash = try FileSnapshot.read(at: copy)
    let store = StateStore(scope: .project, environment: RuntimeEnvironment(projectDirectory: copy))
    #expect(throws: CoreError.self) { try store.withLock {} }
    #expect(try FileSnapshot.read(at: fixture.root) == originalHash)
    #expect(try FileSnapshot.read(at: copy) == copyHash)
  }

  @Test(.functionalFileSystem, arguments: ["journal", "incompleteJournal", "cache", "agent"])
  func rejectsSymlinkedRecoveryPaths(_ component: String) throws {
    let fixture = try TransactionFixture()
    try abandon(fixture)
    let original: URL
    switch component {
    case "journal":
      original = fixture.store.stateDirectory.appendingPathComponent("transaction.json")
    case "incompleteJournal":
      original = fixture.store.stateDirectory.appendingPathComponent("transaction.new")
      try Data("incomplete".utf8).write(to: original)
    case "cache":
      original = fixture.store.deploymentDirectory.appendingPathComponent("artifact-content")
    default: original = fixture.root.appendingPathComponent(".agents/skills")
    }
    let external = fixture.root.appendingPathComponent("external")
    try FileManager.default.moveItem(at: original, to: external)
    try FileManager.default.createSymbolicLink(at: original, withDestinationURL: external)
    let snapshot = try FileSnapshot.read(at: fixture.root)
    #expect { try fixture.store.withLock {} } throws: { error in
      if component == "agent" {
        return error as? CoreError == .invalidState("transaction root identity changed")
      }
      guard case CoreError.unsafePath(let reason) = error else { return false }
      return reason.contains(
        component == "journal" || component == "incompleteJournal"
          ? "cannot open file" : "unsafe directory")
    }
    #expect(try FileSnapshot.read(at: fixture.root) == snapshot)
  }

  @Test(.functionalFileSystem) func journalEncodingAndDuplicateKeysCannotBypassRecoveryValidation()
    throws
  {
    let fixture = try TransactionFixture()
    try abandon(fixture)
    let url = fixture.store.stateDirectory.appendingPathComponent("transaction.json")
    let original = try Data(contentsOf: url)
    let json = String(decoding: original, as: UTF8.self)
    let duplicate = json.replacingOccurrences(
      of: "\"phase\" : \"applying\"", with: "\"phase\" : \"committed\", \"phase\" : \"applying\"")
    #expect(duplicate != json)
    for text in [json, duplicate] {
      let encodings = [
        Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8), text.data(using: .utf16)!,
        text.data(using: .utf16BigEndian)!, text.data(using: .utf32)!,
        Data(text.utf8) + Data(" {}".utf8),
      ]
      for bytes in encodings {
        try bytes.write(to: url)
        let snapshot = try FileSnapshot.read(at: fixture.root)
        #expect { try fixture.store.withLock {} } throws: { error in
          guard case CoreError.invalidState = error else { return false }
          return true
        }
        #expect(try FileSnapshot.read(at: fixture.root) == snapshot)
      }
    }
    try Data(duplicate.utf8).write(to: url)
    #expect(throws: CoreError.invalidState("duplicate ledger key")) {
      try fixture.store.withLock {}
    }
    try original.write(to: url)
    #expect(throws: CoreError.transactionRecovered(fixture.store.stateDirectory.path)) {
      try fixture.store.withLock {}
    }
    try fixture.check(committed: false)
  }

  @Test(arguments: [false, true])
  func scopeCreationSyncsParentBeforeAllowingTargets(_ anchored: Bool) throws {
    try #require(DirectoryHandle.usesStrictSynchronization)
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    try FileManager.default.createDirectory(
      at: root.appendingPathComponent(".claude/skills"), withIntermediateDirectories: true)
    let child = try stateTestProcess(
      root: root, arguments: ["create-scope", FileLock.ancestryCheckpoint(.created(depth: 0))])
    defer { terminateProcess(child) }
    try waitFor("ready", root: root, child: child)
    #expect(
      !FileManager.default.fileExists(atPath: root.appendingPathComponent("lock-acquired").path))
    terminateProcess(child)
    // The interrupted creator's entry must receive a successful parent barrier before lock creation.
    let scope = root.appendingPathComponent(".agents/.facet")
    let parent = try DirectoryHandle(
      at: scope.deletingLastPathComponent().resolvingSymlinksInPath()
    ).objectIdentity
    let synchronizedBeforeLock = Mutex(false)
    var steps: [String] = []
    let state = StateStore(
      scope: .project, environment: RuntimeEnvironment(projectDirectory: root, homeDirectory: root))
    let anchor = try state.captureExistingProjectRoot()
    let lock = scope.appendingPathComponent("scope.lock")
    if anchored, geteuid() != 0 {
      try #require(chmod(scope.path, 0o500) == 0)
      defer { _ = chmod(scope.path, 0o700) }
      #expect(throws: FileSystem.permissionDenied(at: scope.resolvingSymlinksInPath())) {
        try state.withLock(existingRoot: anchor) { Issue.record("admitted inaccessible state") }
      }
      #expect(!FileManager.default.fileExists(atPath: lock.path))
    }
    try DirectoryHandle.$synchronizationObserver.withValue(
      DirectoryHandle.SynchronizationObserver(didSynchronizeDescriptor: { descriptor in
        var attributes = stat()
        if fstat(descriptor, &attributes) == 0, FileObjectIdentity(attributes) == parent,
          !FileManager.default.fileExists(atPath: lock.path)
        {
          synchronizedBeforeLock.withLock { $0 = true }
        }
      }),
      operation: {
        try #require(DirectoryHandle.usesStrictSynchronization)
        if anchored {
          try state.withLock(checkpoint: { steps.append($0) }, existingRoot: anchor) {
            #expect(synchronizedBeforeLock.withLock { $0 })
            let held = try TransactionLockContext.current(state)?.durablyAdmittedScope()
            #expect(held != nil)
          }
          try state.withReadLock {
            let held = try TransactionLockContext.current(state)?.durablyAdmittedScope()
            #expect(held == nil)
          }
        } else {
          try FileLock.withLock(at: lock, checkpoint: { steps.append($0) }) {
            #expect(synchronizedBeforeLock.withLock { $0 })
          }
        }
      })
    #expect(steps.isEmpty)
    let new = root.appendingPathComponent("new/ancestry/.agents")
    try FileLock.withLock(
      at: new.appendingPathComponent("scope.lock"), checkpoint: { steps.append($0) },
      {
        for depth in 0...2 {
          let created = try #require(
            steps.firstIndex(of: FileLock.ancestryCheckpoint(.created(depth: depth))))
          let synced = try #require(
            steps.firstIndex(of: FileLock.ancestryCheckpoint(.synced(depth: depth))))
          #expect(created < synced)
        }
        #expect(steps.count == 6)
      })
  }
}

extension StateTransactionTests {
  @Test(.functionalFileSystem, arguments: [false, true], [".agents", ".cursor"])
  func userTransactionsRejectRootsThatAliasAnotherSkillDirectory(
    _ symlink: Bool, _ reserved: String
  ) throws {
    let fixture = try TransactionFixture()
    var environment = fixture.store.environment
    let blocked = environment.homeDirectory.appendingPathComponent(reserved + "/skills")
    let target: URL
    if symlink {
      target = environment.homeDirectory.appendingPathComponent(".codex/skills")
      try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(
        at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      try FileManager.default.createSymbolicLink(at: target, withDestinationURL: blocked)
    } else {
      environment.environment["CODEX_HOME"] = blocked.deletingLastPathComponent().path
      target = blocked
    }

    let store = StateStore(scope: .user, environment: environment)
    let paths = TransactionPaths(store: store)
    let refused = CoreError.unsafePath(
      reserved == ".agents"
        ? "user skill installation aliases the shared skills directory"
        : "user skill installation aliases another host's skills directory")
    let installation = try store.skillInstallationTarget(for: .codex, named: "demo")
    #expect(throws: refused) {
      try paths.path(for: installation.url, installation: installation)
    }
    #expect(throws: refused) { try paths.path(for: target.appendingPathComponent("demo")) }
    #expect(throws: refused) { try paths.rootURL("codex") }
    #expect(!FileManager.default.fileExists(atPath: blocked.appendingPathComponent("demo").path))
  }

  @Test(.functionalFileSystem) func userRecoveryBindsConfiguredTargetsAndPreservesProjectState()
    throws
  {
    let fixture = try TransactionFixture()
    let projectBefore = try Data(contentsOf: fixture.store.resolvedURL)
    var environment = fixture.store.environment
    let configured = fixture.root.appendingPathComponent("configured-claude")
    environment.environment["CLAUDE_CONFIG_DIR"] = configured.path
    let store = StateStore(scope: .user, environment: environment)
    try store.save(declaration: Declaration(), resolved: ResolvedState())
    let shared = environment.homeDirectory.appendingPathComponent(".agents/skills/demo")
    #expect(throws: CoreError.unsafePath("transaction destination is outside managed paths")) {
      try TransactionPaths(store: store).path(for: shared)
    }
    let targets = [
      environment.homeDirectory.appendingPathComponent(".cursor/skills/demo"),
      configured.appendingPathComponent("skills/demo"),
    ]
    for target in targets {
      try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
      try Data("original".utf8).write(to: target.appendingPathComponent("SKILL.md"))
    }
    let before = try Data(contentsOf: store.resolvedURL)
    let route = try NativeTargetRoute.named(.claudeSkillPlugin, scope: .user, name: "demo")
    #expect(throws: CoreError.invalidState("interrupted user write")) {
      try store.withLock(footprint: [route]) {
        let transaction = FileTransaction(store: store) { step in
          if step == TransactionCheckpoint.publication(3, .exchanged).name {
            let journal = try String(
              contentsOf: store.stateDirectory.appendingPathComponent("transaction.json"),
              encoding: .utf8)
            #expect(!journal.contains(fixture.root.path))
            throw CoreError.invalidState("interrupted user write")
          }
        }
        for target in targets {
          try transaction.replace(target, with: .copy(fixture.root.appendingPathComponent("new")))
        }
        try transaction.replace(
          store.declarationURL, with: .data(manifestText("defaultAgents: [\"codex\"]\n")))
        var ledger = ResolvedLedger()
        ledger.sources["local:/new"] = LedgerSource(kind: .local, revision: "live")
        try transaction.replace(store.resolvedURL, with: .data(StateStore.encode(ledger)))
        try transaction.commit()
      }
    }
    for target in targets {
      #expect(
        try String(contentsOf: target.appendingPathComponent("SKILL.md"), encoding: .utf8)
          == "original")
    }
    #expect(try Data(contentsOf: store.resolvedURL) == before)
    #expect(try Data(contentsOf: fixture.store.resolvedURL) == projectBefore)
    #expect(try store.loadDeclaration().agents == nil)
  }
}

extension StateTransactionTests {
  @Test(.functionalFileSystem, arguments: [false, true])
  func observedProjectCannotBeRecreatedOrReplacedBeforeAdmission(_ replace: Bool) throws {
    let parent = try temporaryDirectory()
    defer { removeTemporaryDirectory(parent) }
    let project = parent.appendingPathComponent("project")
    let moved = parent.appendingPathComponent("moved")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
    let store = StateStore(
      scope: .project, environment: RuntimeEnvironment(projectDirectory: project))
    let before = try FileSnapshot.read(at: parent)
    let observed = try store.captureExistingProjectRoot()
    #expect(try FileSnapshot.read(at: parent) == before)
    try FileManager.default.moveItem(at: project, to: moved)
    if replace {
      try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
    }
    #expect(throws: (any Error).self) {
      try store.withLock(existingRoot: observed) { Issue.record("stale root admitted") }
    }
    #expect(!FileManager.default.fileExists(atPath: project.appendingPathComponent(".agents").path))
    #expect(!FileManager.default.fileExists(atPath: moved.appendingPathComponent(".agents").path))
    #expect(FileManager.default.fileExists(atPath: project.path) == replace)
  }

  @Test(.functionalFileSystem, arguments: [false, true])
  func observedProjectMovementStopsPublication(_ replace: Bool) throws {
    let parent = try temporaryDirectory()
    defer { removeTemporaryDirectory(parent) }
    let project = parent.appendingPathComponent("project")
    let moved = parent.appendingPathComponent("moved")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
    let target = project.appendingPathComponent("AGENTS.md")
    try Data("preimage".utf8).write(to: target)
    let store = StateStore(
      scope: .project, environment: RuntimeEnvironment(projectDirectory: project))
    let observed = try store.captureExistingProjectRoot()
    let outcome = TransactionOutcome()
    #expect(throws: (any Error).self) {
      try store.withLock(outcome: outcome, existingRoot: observed) {
        let transaction = FileTransaction(store: store, outcome: outcome) { point in
          if point == TransactionCheckpoint.publication(0, .validated).name {
            try FileManager.default.moveItem(at: project, to: moved)
            if replace {
              try FileManager.default.createDirectory(
                at: project, withIntermediateDirectories: false)
            }
          }
        }
        try transaction.replace(target, with: .data(Data("replacement".utf8)))
        try transaction.commit()
      }
    }
    #expect(
      try Data(contentsOf: moved.appendingPathComponent("AGENTS.md")) == Data("preimage".utf8))
    #expect(
      !FileManager.default.fileExists(atPath: project.appendingPathComponent("AGENTS.md").path))
    #expect(FileManager.default.fileExists(atPath: project.path) == replace)
    #expect(outcome.publicationStarted && outcome.recoveryPending)
    #expect(outcome.disposition == .recoveryRequired)
    if replace { try FileManager.default.removeItem(at: project) }
    try FileManager.default.moveItem(at: moved, to: project)
    #expect(throws: CoreError.transactionRecovered(store.stateDirectory.path)) {
      try store.withLock {}
    }
    #expect(try Data(contentsOf: target) == Data("preimage".utf8))
  }

  @Test(.functionalFileSystem, arguments: [false, true])
  func terminalEvidenceSurvivesFailedDisposalRecovery(_ committed: Bool) throws {
    let fixture = try TransactionFixture()
    let parent = fixture.root.appendingPathComponent(".agents/skills")
    let displaced = fixture.root.appendingPathComponent("displaced-skills")
    let outcome = TransactionOutcome()
    let stop =
      committed
      ? TransactionCheckpoint.phase(.committed).name
      : TransactionCheckpoint.progress(0, .applied).name
    #expect(throws: CoreError.invalidState("interrupted transaction")) {
      try fixture.store.withLock(outcome: outcome) {
        let transaction = FileTransaction(store: fixture.store, outcome: outcome) { point in
          if point == stop {
            try FileManager.default.moveItem(at: parent, to: displaced)
            throw CoreError.invalidState("interrupted transaction")
          }
        }
        try transaction.replace(
          parent.appendingPathComponent("target"),
          with: .copy(fixture.root.appendingPathComponent("new")))
        try transaction.commit()
      }
    }
    #expect(outcome.publicationStarted && outcome.recoveryPending)
    #expect(outcome.disposition == (committed ? .committed : .recoveryRequired))
    #expect(outcome.terminal == (committed ? .committed : nil))
    #expect(
      try Data(contentsOf: displaced.appendingPathComponent("target/SKILL.md")) == Data("new".utf8))
    #expect(
      FileManager.default.fileExists(
        atPath: fixture.store.stateDirectory.appendingPathComponent(TransactionJournal.fileName)
          .path))
    let nextOperation = TransactionOutcome()
    #expect(throws: (any Error).self) {
      try fixture.store.withLock(outcome: nextOperation) {
        Issue.record("pending recovery admitted a new operation")
      }
    }
    #expect(!nextOperation.publicationStarted && nextOperation.terminal == nil)
    #expect(nextOperation.disposition == .recoveryRequired && nextOperation.recoveryPending)
    try FileManager.default.moveItem(at: displaced, to: parent)
    #expect(throws: CoreError.transactionRecovered(fixture.store.stateDirectory.path)) {
      try fixture.store.withLock(outcome: outcome) {}
    }
    #expect(outcome.terminal == (committed ? .committed : .rolledBack))
    #expect(!outcome.recoveryPending)
    #expect(
      try Data(contentsOf: parent.appendingPathComponent("target/SKILL.md"))
        == Data((committed ? "new" : "target").utf8))
  }

  @Test(.functionalFileSystem) func stagingRollbackDoesNotClaimPublication() throws {
    let fixture = try TransactionFixture()
    let outcome = TransactionOutcome()
    try fixture.store.withLock(outcome: outcome) {
      let transaction = FileTransaction(store: fixture.store, outcome: outcome) { point in
        if point == TransactionCheckpoint.stage(0, .constructed).name {
          throw CoreError.invalidState("stop staging")
        }
      }
      try transaction.replace(
        fixture.root.appendingPathComponent("AGENTS.md"), with: .data(Data("new".utf8)))
      #expect(throws: CoreError.invalidState("stop staging")) { try transaction.commit() }
    }
    #expect(!outcome.publicationStarted && !outcome.recoveryPending)
    #expect(outcome.terminal == .rolledBack && outcome.disposition == .unchanged)
    #expect(
      try Data(contentsOf: fixture.root.appendingPathComponent("AGENTS.md"))
        == Data("old instructions".utf8))
  }
}

extension StateTransactionTests {
  @Test(.functionalFileSystem, arguments: [false, true])
  func localSkillInitializationUsesTheSameJournalAtAnExistingAnchor(_ named: Bool) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = StateStore(scope: .project, environment: RuntimeEnvironment(projectDirectory: root))
    let before = try FileSnapshot.read(at: root)
    let observation = try store.captureExistingProjectRoot()
    let target = try store.skillInitializationTarget(named: named ? "new-skill" : nil)
    #expect(try FileSnapshot.read(at: root) == before)
    let outcome = TransactionOutcome()
    try store.withLock(outcome: outcome, existingRoot: observation) {
      #expect(throws: CoreError.self) {
        try FileTransaction(store: store).replace(target.file, with: .data(Data("unadmitted".utf8)))
      }
      let transaction = FileTransaction(store: store, outcome: outcome)
      try transaction.initializeSkill(target, bytes: Data("skill template".utf8))
      try transaction.commit()
    }
    #expect(outcome.terminal == .committed && !outcome.recoveryPending)
    #expect(try Data(contentsOf: target.file) == Data("skill template".utf8))
    #expect(throws: CoreError.self) {
      try store.skillInitializationTarget(named: named ? "new-skill" : nil)
    }
    for name in ["../escape", ".", "a/b", "UPPER"] {
      #expect(throws: CoreError.self) { try store.skillInitializationTarget(named: name) }
    }
  }

  @Test(.functionalFileSystem) func localSkillInitializationRollbackRetainsTheRecordedAbsence()
    throws
  {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = StateStore(scope: .project, environment: RuntimeEnvironment(projectDirectory: root))
    let observed = try store.captureExistingProjectRoot()
    let target = try store.skillInitializationTarget(named: "new-skill")
    let outcome = TransactionOutcome()
    try store.withLock(outcome: outcome, existingRoot: observed) {
      let transaction = FileTransaction(store: store, outcome: outcome) { point in
        if point == TransactionCheckpoint.publication(0, .created).name {
          throw CoreError.invalidState("skill publication interrupted")
        }
      }
      try transaction.initializeSkill(target, bytes: Data("template".utf8))
      #expect(throws: CoreError.invalidState("skill publication interrupted")) {
        try transaction.commit()
      }
    }
    #expect(
      outcome.publicationStarted && outcome.terminal == .rolledBack && !outcome.recoveryPending)
    #expect(!FileManager.default.fileExists(atPath: target.file.path))
    #expect(
      !FileManager.default.fileExists(
        atPath: store.stateDirectory.appendingPathComponent(TransactionJournal.fileName).path))
  }
}

extension StateTransactionTests {
  @Test(.functionalFileSystem) func localSkillInitializationCannotFollowAChildLink() throws {
    let parent = try temporaryDirectory()
    defer { removeTemporaryDirectory(parent) }
    let root = parent.appendingPathComponent("project")
    let outside = parent.appendingPathComponent("outside")
    for directory in [root, outside] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }
    try FileManager.default.createSymbolicLink(
      at: root.appendingPathComponent("linked"), withDestinationURL: outside)
    let store = StateStore(scope: .project, environment: RuntimeEnvironment(projectDirectory: root))
    let observed = try store.captureExistingProjectRoot()
    let target = try store.skillInitializationTarget(named: "linked")
    #expect(throws: (any Error).self) {
      try store.withLock(existingRoot: observed) {
        let transaction = FileTransaction(store: store)
        try transaction.initializeSkill(target, bytes: Data("template".utf8))
        try transaction.commit()
      }
    }
    #expect(
      !FileManager.default.fileExists(atPath: outside.appendingPathComponent("SKILL.md").path))
  }
}

extension StateTransactionTests {
  @Test(.functionalFileSystem) func explicitlySelectedLocalDirectoryRetainsItsExactSpelling() throws
  {
    let parent = try temporaryDirectory()
    defer { removeTemporaryDirectory(parent) }
    let store = StateStore(
      scope: .project, environment: RuntimeEnvironment(projectDirectory: parent))
    let observed = try store.captureExistingProjectRoot()
    let target = try store.skillInitializationTarget(inChildDirectory: "Selected Skill")
    try store.withLock(existingRoot: observed) {
      let transaction = FileTransaction(store: store)
      try transaction.initializeSkill(target, bytes: Data("template".utf8))
      try transaction.commit()
    }
    #expect(target.file.deletingLastPathComponent().lastPathComponent == "Selected Skill")
    #expect(try Data(contentsOf: target.file) == Data("template".utf8))
    for name in ["", ".", "..", "../outside", "a/b", "a\\b"] {
      #expect(throws: CoreError.self) {
        try store.skillInitializationTarget(inChildDirectory: name)
      }
    }
  }
}

extension StateTransactionTests {
  @Test func durableRollbackTerminalSurvivesLossOfScopeReachability() throws {
    let fixture = try TransactionFixture()
    let moved = fixture.root.deletingLastPathComponent().appendingPathComponent(
      fixture.root.lastPathComponent + "-moved")
    defer { removeTemporaryDirectory(moved) }
    let observed = try fixture.store.captureExistingProjectRoot()
    let outcome = TransactionOutcome()
    #expect(throws: CoreError.invalidState("stop publication")) {
      try fixture.store.withLock(outcome: outcome, existingRoot: observed) {
        let transaction = FileTransaction(store: fixture.store, outcome: outcome) { point in
          if point == TransactionCheckpoint.publication(0, .exchanged).name {
            throw CoreError.invalidState("stop publication")
          }
          if point == "recovery." + TransactionCheckpoint.phase(.rolledBack).name {
            try FileManager.default.moveItem(at: fixture.root, to: moved)
            throw CoreError.invalidState("scope moved after durable rollback")
          }
        }
        try transaction.replace(
          fixture.root.appendingPathComponent("AGENTS.md"), with: .data(Data("replacement".utf8)))
        try transaction.commit()
      }
    }
    #expect(
      outcome.publicationStarted && outcome.terminal == .rolledBack && outcome.recoveryPending)
    #expect(
      try Data(contentsOf: moved.appendingPathComponent("AGENTS.md"))
        == Data("old instructions".utf8))
    #expect(!FileManager.default.fileExists(atPath: fixture.root.path))
    try FileManager.default.moveItem(at: moved, to: fixture.root)
    #expect(throws: CoreError.transactionRecovered(fixture.store.stateDirectory.path)) {
      try fixture.store.withLock(outcome: outcome) {}
    }
    #expect(outcome.terminal == .rolledBack && !outcome.recoveryPending)
  }
}

extension StateTransactionTests {
  @Test(.functionalFileSystem) func hostTogglePublicationPreservesAConcurrentCodexSettingsWriter()
    throws
  {
    let fixture = try TransactionFixture()
    let store = fixture.store
    let config = store.environment.projectDirectory.appendingPathComponent(".codex/config.toml")
    try FileManager.default.createDirectory(
      at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
    let original = Data("model = 'first'\n".utf8)
    let concurrent = Data("model = 'new'\n".utf8)
    let toggle = Data("[plugins.'test@local']\nenabled = false\n".utf8)
    try original.write(to: config)
    #expect(throws: CoreError.self) {
      try HostPluginConfigurationRoute.codex.edit(store: store, maximumFileBytes: 4096) { before in
        #expect(before == original)
        try concurrent.write(to: config, options: .atomic)
        return original + toggle
      }
    }
    #expect(try Data(contentsOf: config) == concurrent)
    try HostPluginConfigurationRoute.codex.edit(store: store, maximumFileBytes: 4096) { before in
      #expect(before == concurrent)
      return concurrent + toggle
    }
    #expect(try Data(contentsOf: config) == concurrent + toggle)
  }
}

extension StateTransactionTests {
  @Test(.functionalFileSystem) func hostTogglePreservesInPlaceEditsAfterExchange() throws {
    let fixture = try TransactionFixture()
    let store = fixture.store
    let config = fixture.root.appendingPathComponent(".codex/config.toml")
    try FileManager.default.createDirectory(
      at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
    let original = Data("model = 'first'\n".utf8)
    let concurrent = Data("model = 'concurrent'\n".utf8)
    let displaced = Data("model = 'also concurrent'\n".utf8)
    try original.write(to: config)
    let originalHandle = try FileHandle(forUpdating: config)
    defer { try? originalHandle.close() }
    var exchanged = false
    #expect(throws: (any Error).self) {
      try HostPluginConfigurationRoute.codex.edit(
        store: store, maximumFileBytes: 4096,
        checkpoint: { point in
          guard point == TransactionCheckpoint.publication(0, .exchanged).name else { return }
          exchanged = true
          let current = try FileHandle(forWritingTo: config)
          defer { try? current.close() }
          try current.truncate(atOffset: 0)
          try current.write(contentsOf: concurrent)
          try originalHandle.truncate(atOffset: 0)
          try originalHandle.write(contentsOf: displaced)
        },
        transform: { _ in Data("[plugins.'demo@test']\nenabled = false\n".utf8) })
    }
    #expect(exchanged)
    #expect(try Data(contentsOf: config) == concurrent)
    let diagnostic = FileTransaction.recoveryDiagnostic(store: store)
    #expect(diagnostic.requiresOwner)
    #expect(throws: CoreError.recoveryPending(diagnostic.message)) { try store.loadLedger() }
    #expect(throws: CoreError.self) { try store.withLock {} }
    #expect(try Data(contentsOf: config) == concurrent)
    try originalHandle.seek(toOffset: 0)
    #expect(try originalHandle.readToEnd() == displaced)
    let files = try #require(
      FileManager.default.enumerator(
        at: fixture.root, includingPropertiesForKeys: [.isRegularFileKey]))
    #expect(files.compactMap { $0 as? URL }.contains { (try? Data(contentsOf: $0)) == displaced })
  }

  @Test(.functionalFileSystem) func interruptedHostToggleRestoresDisplacedSettingsFromJournal()
    throws
  {
    let fixture = try TransactionFixture()
    let store = fixture.store
    let config = fixture.root.appendingPathComponent(".codex/config.toml")
    try FileManager.default.createDirectory(
      at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
    let original = Data("model = 'first'\n".utf8)
    try original.write(to: config)
    let child = try stateTestProcess(
      root: fixture.root,
      arguments: [
        "host-toggle-publication", TransactionCheckpoint.publication(0, .exchanged).name,
      ], functionalSync: true)
    defer { terminateProcess(child) }
    try ProcessWait.marker(
      fixture.root.appendingPathComponent("ready"), child: child, root: fixture.root)
    try ProcessWait.stopped(child, root: fixture.root)
    #expect(try Data(contentsOf: config) != original)
    terminateProcess(child)
    #expect(throws: pendingRecovery) { try store.loadLedger() }
    #expect(throws: CoreError.transactionRecovered(store.stateDirectory.path)) {
      try store.withLock {}
    }
    #expect(try Data(contentsOf: config) == original)
    #expect(
      !FileManager.default.fileExists(
        atPath: store.stateDirectory.appendingPathComponent("transaction.json").path))
  }
}
