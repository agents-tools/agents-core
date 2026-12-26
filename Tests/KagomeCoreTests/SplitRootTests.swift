import Foundation
import KagomeManifest
import StateTestSupport
import Testing

@testable import KagomeCore

@Suite(.functionalFileSystem)
struct SplitRootTests {
  @Test func rejectsRelocatedStateSymlinksBeforeCreatingTheScopeLock() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let checkout = root.appendingPathComponent("checkout")
    let alias = root.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: checkout)
    for location in [alias, alias.appendingPathComponent("nested")] {
      let environment = RuntimeEnvironment(
        projectDirectory: root.appendingPathComponent("project"),
        homeDirectory: root.appendingPathComponent("home"),
        environment: ["KAGOME_STATE_HOME": location.path])
      _ = try environment.resolvedPaths()
      let store = StateStore(scope: .user, environment: environment)
      #expect(throws: CoreError.self) { try store.withLock {} }
      #expect(
        !FileManager.default.fileExists(atPath: checkout.appendingPathComponent("scope.lock").path))
      #expect(try FileManager.default.contentsOfDirectory(atPath: checkout.path).isEmpty)
    }
  }

  @Test(arguments: [
    ".AGENTS", ".agent\u{017F}", ".AGENTS/.FACET/DEPLOYED", ".agent\u{017F}/.facet/deployed",
  ])
  func missingProjectRootsRespectVolumeCaseSensitivity(_ relative: String) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let project = root.appendingPathComponent("checkout")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
    let sensitive = try? project.resourceValues(forKeys: [
      .volumeSupportsCaseSensitiveNamesKey
    ]).volumeSupportsCaseSensitiveNames
    let cache = project.appendingPathComponent(relative)
    let environment = RuntimeEnvironment(
      projectDirectory: project, homeDirectory: root.appendingPathComponent("home"),
      environment: ["KAGOME_CACHE_HOME": cache.path])
    if sensitive == false {
      #expect(throws: KagomePathError.overlap("cache", "project")) {
        try environment.resolvedPaths()
      }
    } else {
      #expect(try environment.resolvedPaths().cacheDirectory.path == cache.path)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: project.path).isEmpty)
  }

  @Test(arguments: [InstallScope.user, .project])
  func rejectsUserRootsOverlappingProjectStorage(_ scope: InstallScope) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let project = root.appendingPathComponent("checkout")
    let alias = root.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: project)
    for (name, path) in [
      ("KAGOME_CACHE_HOME", project.appendingPathComponent(".agents/.facet/deployed")),
      ("KAGOME_STATE_HOME", project.appendingPathComponent(".agents/.facet")),
      ("KAGOME_DATA_HOME", alias.appendingPathComponent(".agents/.facet/cache")),
      ("KAGOME_CONFIG_HOME", alias.appendingPathComponent(".agents")),
    ] {
      let environment = RuntimeEnvironment(
        projectDirectory: project, homeDirectory: root.appendingPathComponent("home"),
        environment: [name: path.path])
      let store = StateStore(scope: scope, environment: environment)
      #expect(throws: KagomePathError.self) { try environment.resolvedPaths() }
      #expect(throws: KagomePathError.self) { try store.withLock {} }
      #expect(throws: KagomePathError.self) { try store.loadLedger() }
    }
    #expect(!FileManager.default.fileExists(atPath: project.appendingPathComponent(".agents").path))
  }

  #if os(macOS)
    @Test(arguments: [InstallScope.user, .project])
    func recoversPhysicalMirrorsUnderSystemAliases(_ scope: InstallScope) throws {
      let root = URL(fileURLWithPath: "/tmp/\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      defer { removeTemporaryDirectory(root) }
      let environment = RuntimeEnvironment(
        projectDirectory: root.appendingPathComponent("checkout"),
        homeDirectory: root.appendingPathComponent("home"), environment: [:])
      let store = StateStore(scope: scope, environment: environment)
      let mirror = store.cacheDirectory.appendingPathComponent("git/mirrors/example.git")
      try FixtureGit.run(root, ["init", "--bare", "--initial-branch=main", mirror.path])
      try FixtureGit.run(mirror, ["config", "maintenance.auto", "false"])
      try FixtureGit.run(mirror, ["config", "gc.auto", "0"])
      try FixtureGit.run(mirror, ["remote", "add", "origin", "https://example.org/example.git"])
      let cache = SourceCache(store: store)
      try store.withLock {
        for path in [
          mirror, store.cacheDirectory.appendingPathComponent("git/mirrors/missing.git"),
          store.deploymentDirectory.appendingPathComponent("materialized"),
        ] {
          let canonical = KagomePaths.canonicalProspectivePath(path)
          #expect(canonical != path.path)
          try cache.validatePath(URL(fileURLWithPath: canonical, isDirectory: true))
        }
        #expect(throws: CoreError.self) { try cache.validatePath(root) }
        try cache.beginGitReferenceUpdate()
        #expect(try cache.recoverGitReferences())
        #expect(try !cache.recoverGitReferences())
      }
    }
  #endif

  @Test func freshCheckoutReadsTheLedgerBeforeCreatingState() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = StateStore(
      scope: .project,
      environment: RuntimeEnvironment(projectDirectory: root, homeDirectory: root, environment: [:])
    )
    try Data("version: 1\n".utf8).write(to: store.declarationURL)
    try ResolvedLedgerCodec.encode(ResolvedLedger(), limits: .standard).write(to: store.resolvedURL)
    #expect(try store.loadLedger() == ResolvedLedger())
    try Data("malformed".utf8).write(to: store.resolvedURL)
    #expect(throws: (any Error).self) { try store.loadLedger() }
    try store.withContentAuditLedger(root: DirectoryHandle(at: root)) { ledger in
      #expect(ledger == nil)
    }
    #expect(!FileManager.default.fileExists(atPath: store.stateDirectory.path))
  }

  @Test func splitPublicationRetainsLocalUndoAcrossCacheEviction() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let env = RuntimeEnvironment(
      projectDirectory: root, homeDirectory: root,
      environment: [
        "KAGOME_CONFIG_HOME": root.appendingPathComponent("config").path,
        "KAGOME_STATE_HOME": root.appendingPathComponent("private/state").path,
        "KAGOME_DATA_HOME": root.appendingPathComponent("data").path,
      ])
    let store = StateStore(scope: .user, environment: env)
    let artifact = try SourceCache(store: store).artifactURL(
      digest: "sha256:" + String(repeating: "a", count: 64))
    let state = CheckoutState(appliedLedger: ResolvedLedger())
    try store.withLock {
      let transaction = FileTransaction(store: store)
      try transaction.replace(store.declarationURL, with: .data(Data("version: 1\n".utf8)))
      try transaction.replace(artifact, with: .data(Data("retained".utf8)))
      try transaction.replace(store.installedStateURL, with: .data(state.encoded()))
      try transaction.commit()
    }
    let link = root.appendingPathComponent("linked")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: artifact)
    try FileManager.default.createDirectory(
      at: store.cacheDirectory, withIntermediateDirectories: true)
    let fault = CoreError.invalidState("interrupted publication")
    try store.withLock {
      let transaction = FileTransaction(store: store) { point in
        if point == TransactionCheckpoint.commitValidated.name {
          let journal = try StateStore.decode(
            Data(contentsOf: store.stateDirectory.appendingPathComponent("transaction.json")),
            as: TransactionJournal.self)
          #expect(journal.version == 2)
          #expect(Set(journal.roots.keys) == ["state", "config", "deployment"])
          #expect(journal.containers.count == 3)
          try FileManager.default.removeItem(at: store.cacheDirectory)
          throw fault
        }
      }
      try transaction.replace(
        store.declarationURL, with: .data(Data("version: 1\n# changed\n".utf8)))
      try transaction.delete(artifact)
      try transaction.delete(store.installedStateURL)
      #expect(throws: fault) { try transaction.commit() }
    }
    #expect(try Data(contentsOf: link) == Data("retained".utf8))
    #expect(try store.readCheckoutState() == state)
    #expect(try Data(contentsOf: store.declarationURL) == Data("version: 1\n".utf8))
    #expect(!FileManager.default.fileExists(atPath: store.cacheDirectory.path))
  }
}
