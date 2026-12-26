import Foundation
import KagomeManifest
import StateTestSupport
import Testing

@testable import KagomeCore

@Suite("Declaration state", .functionalFileSystem)
struct DeclarationStateTests {
  @Test func failedFinalValidationAfterDraftBatchesPreservesStateAndTargets() throws {
    let fixture = try ScopeFixture()
    let store = fixture.store
    let declaration = Declaration(
      sources: ["s": SourceDeclaration(kind: .local, location: "missing")],
      components: (0..<101).map {
        .subagent(
          name: "a\($0)", description: "d",
          prompt: .file(ResourceDeclaration(path: "x.md", source: "s")))
      })
    try store.save(declaration: declaration, resolved: ResolvedState())
    try Data("installed content".utf8).write(
      to: fixture.root.appendingPathComponent("installed-target"))
    let previous = try store.loadDeclaration()
    var next = previous
    next.sourceDeclarations = []
    next.components = Array(previous.components.suffix(1))
    let baseline = try StatePrecondition(store: store)
    let before = try FileHash.folderHash(fixture.root)
    #expect(throws: ManifestFailure.self) {
      try store.planDeclaration(next, replacing: previous, prepared: baseline)
    }
    #expect(try FileHash.folderHash(fixture.root) == before)
    #expect(try store.loadDeclaration() == previous)
    #expect(try store.loadResolved() == ResolvedState())
  }

  @Test func stateWithoutADeclarationStopsEveryAccessWithoutWriting() throws {
    let fixture = try ScopeFixture()
    let store = fixture.store
    try FileManager.default.createDirectory(
      at: store.stateDirectory, withIntermediateDirectories: true)
    try StateStore.encodeState(ResolvedState()).write(to: store.resolvedURL)
    let missing = CoreError.missingDeclaration(store.declarationURL.path)
    let before = try FileHash.folderHash(fixture.root)
    #expect(throws: missing) { try store.loadDeclaration() }
    #expect(throws: missing) { try store.loadManifest() }
    #expect(throws: missing) { try store.loadResolved() }
    #expect(throws: missing) { try store.readDeclaration() }
    #expect(throws: missing) { try store.withLock {} }
    #expect(throws: missing) {
      try store.save(declaration: Declaration(agents: [.codex]), resolved: ResolvedState())
    }
    #expect(try FileHash.folderHash(fixture.root) == before)

    // A writer that already owns the scope lock recovers first, then reaches the same rule.
    FileManager.default.createFile(atPath: fixture.scopeLock.path, contents: nil)
    let locked = try FileHash.folderHash(fixture.root)
    #expect(throws: missing) { try store.withLock { _ = try store.readDeclaration() } }
    #expect(throws: missing) {
      try store.save(declaration: Declaration(agents: [.codex]), resolved: ResolvedState())
    }
    #expect(try FileHash.folderHash(fixture.root) == locked)
  }

  @Test func scopeWithoutStateIsEmptyAndADeclarationAloneIsComplete() throws {
    let fixture = try ScopeFixture()
    let store = fixture.store
    let before = try FileHash.folderHash(fixture.root)
    #expect(try store.loadDeclaration() == Declaration())
    #expect(try store.loadManifest() == nil)
    #expect(try store.loadResolved() == ResolvedState())
    #expect(try FileHash.folderHash(fixture.root) == before)

    let bytes = manifestText("defaultAgents: [\"cursor\"]\n")
    try FileManager.default.createDirectory(
      at: store.stateDirectory, withIntermediateDirectories: true)
    try bytes.write(to: store.declarationURL)
    let declared = try FileHash.folderHash(fixture.root)
    #expect(try store.loadDeclaration() == Declaration(agents: [.cursor]))
    #expect(try store.loadManifest()?.bytes == Array(bytes))
    #expect(try store.loadResolved() == ResolvedState())
    #expect(try FileHash.folderHash(fixture.root) == declared)
    #expect(try store.withLock { try store.readDeclaration() } == Declaration(agents: [.cursor]))
  }

  @Test func completeDeclarationReadsKeepSymbolicIntentWithoutDeploymentSideEffects() throws {
    let fixture = try ScopeFixture()
    let store = fixture.store
    try FileManager.default.createDirectory(
      at: store.stateDirectory, withIntermediateDirectories: true)
    let bytes = manifestText(
      """
      sources: {"remote": {"url": "https://does-not-exist.invalid/repo.git"}}
      components: [{"kind": "mcpServer", "name": "tools", "transport": {"kind": "stdio", "executable": "program-does-not-exist"}}, {"kind": "hook", "name": "hook", "event": "sessionStart", "run": {"executable": "program-does-not-exist"}}, {"kind": "subagent", "name": "agent", "description": "d", "prompt": {"file": {"path": "missing.md", "source": "remote"}}}]
      groups: {"unused": {"components": [{"kind": "ignore", "name": "i", "patterns": [], "condition": {"agents": []}}]}}
      """)
    try bytes.write(to: store.declarationURL)
    let before = try FileHash.folderHash(fixture.root)
    let declaration = try store.loadDeclaration()
    #expect(declaration.components.map(\.kind) == [.mcpServer, .hook, .subagent])
    #expect(declaration.groups.map(\.name) == ["unused"])
    #expect(
      declaration.sources["remote"]?.environment
        == SourceEnvironment(
          projectDirectory: store.environment.projectDirectory,
          homeDirectory: store.environment.homeDirectory))
    #expect(try store.loadManifest()?.bytes == Array(bytes))
    #expect(try store.readDeclaration() == declaration)
    #expect(try FileHash.folderHash(fixture.root) == before)
  }

  /// A writer interrupted after moving the declaration aside leaves lock state without a
  /// declaration. Readers report the pending recovery without touching any file, and the next
  /// writer recovers before the missing-declaration rule applies.
  @Test func pendingRecoveryPrecedesTheMissingDeclarationRule() throws {
    let fixture = try ScopeFixture()
    let store = fixture.store
    try store.save(declaration: Declaration(agents: [.cursor]), resolved: ResolvedState())
    struct Interrupted: Error {}
    let transaction = FileTransaction(store: store) { point in
      if point == TransactionCheckpoint.progress(0, .applied).name || point.hasPrefix("recovery.") {
        throw Interrupted()
      }
    }
    try transaction.delete(store.declarationURL)
    #expect(throws: Interrupted.self) { try transaction.commit() }
    try FileManager.default.removeItem(at: fixture.scopeLock)
    let journal = store.stateDirectory.appendingPathComponent(TransactionJournal.fileName)
    let recorded = try #require(try FileSnapshot.read(at: journal))
    #expect(!FileManager.default.fileExists(atPath: store.declarationURL.path))
    #expect(FileManager.default.fileExists(atPath: store.resolvedURL.path))
    let before = try FileHash.folderHash(fixture.root)

    #expect(throws: pendingRecovery) { try store.loadDeclaration() }
    #expect(throws: pendingRecovery) { try store.loadManifest() }
    #expect(throws: pendingRecovery) { try store.loadResolved() }
    #expect(try FileSnapshot.read(at: journal) == recorded)
    #expect(try FileHash.folderHash(fixture.root) == before)

    #expect(throws: CoreError.transactionRecovered(store.stateDirectory.path)) {
      try store.withLock {}
    }
    #expect(try store.loadDeclaration() == Declaration(agents: [.cursor]))
    #expect(!FileManager.default.fileExists(atPath: journal.path))
  }

  /// Planning from a declaration that the prepared document no longer projects to is a stale
  /// preparation, and nothing is planned over the other writer's intent.
  @Test func planningFromAnotherGenerationIsAStalePreparation() throws {
    let fixture = try ScopeFixture()
    let store = fixture.store
    try store.save(declaration: Declaration(agents: [.cursor]), resolved: ResolvedState())
    let baseline = try StatePrecondition(store: store)
    #expect(
      throws: CoreError.invalidState(
        "declaration changed during preparation: \(store.declarationURL.path)")
    ) {
      try store.planDeclaration(
        Declaration(agents: [.codex]), replacing: Declaration(), prepared: baseline)
    }
    #expect(
      try store.planDeclaration(
        Declaration(agents: [.cursor]), replacing: Declaration(agents: [.cursor]),
        prepared: baseline) == nil)
  }

  /// A first add killed after publishing the lock but before its commit is recovered by the
  /// next writer; neither readers nor writers report a missing declaration.
  @Test func interruptedFirstCreationIsPendingRecoveryNotAMissingDeclaration() throws {
    let fixture = try StateOperationFixture(.freshSkillAdd)
    let store = fixture.store
    terminateProcess(
      try fixture.pause("skill-add", at: TransactionCheckpoint.publication(2, .created).name))
    #expect(FileManager.default.fileExists(atPath: store.resolvedURL.path))
    #expect(throws: pendingRecovery) { try store.loadDeclaration() }
    #expect(throws: pendingRecovery) { try store.loadResolved() }
    #expect(throws: CoreError.transactionRecovered(store.stateDirectory.path)) {
      try store.withLock {}
    }
    try fixture.check(committed: false)
  }

  @Test func stateTransactionsAcceptOnlyTheCurrentStateFiles() throws {
    let fixture = try ScopeFixture()
    let paths = TransactionPaths(store: fixture.store)
    #expect(try paths.path(for: fixture.store.declarationURL) == "config/facet.yaml")
    for name in ["facet.yaml", "facet.lock"] {
      #expect(try paths.components("config/" + name).descendants == [name])
    }
    for name in ["other.json", "facet.yaml.new"] {
      #expect(throws: CoreError.unsafePath("unmanaged scope transaction path")) {
        try paths.components("state/" + name)
      }
    }
  }
}

private final class ScopeFixture {
  let root: URL
  let store: StateStore
  var scopeLock: URL { store.stateDirectory.appendingPathComponent("scope.lock") }

  init() throws {
    root = try temporaryDirectory()
    store = StateStore(
      scope: .project,
      environment: RuntimeEnvironment(
        projectDirectory: root, homeDirectory: root.appendingPathComponent("home"),
        environment: [:]))
  }

  deinit { removeTemporaryDirectory(root) }
}
