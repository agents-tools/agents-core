import Foundation
import StateTestSupport
import Testing

@testable import AgentsCore

@Suite(.functionalFileSystem) struct GitWorktreeTests {
  @Test func relativeTargetRequiresAChildEntry() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    try FixtureGit.initialize(root, branch: "main")
    let resolver = try GitWorktreeResolver(checkoutRoot: root)
    #expect(try resolver.relativeTarget(root) == nil)
    for name in [".", ".."] {
      #expect(try resolver.relativeTarget(root.appendingPathComponent(name)) == nil)
    }
    #expect(try resolver.relativeTarget(root.appendingPathComponent("entry")) == "entry")
  }

  @Test(arguments: [false, true])
  func userTransactionDoesNotRequireClaudeProject(_ malformed: Bool) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let project = root.appendingPathComponent("project")
    if malformed {
      try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
      try Data("invalid".utf8).write(to: project.appendingPathComponent(".git"))
    }
    let store = StateStore(
      scope: .user,
      environment: .init(
        projectDirectory: project, homeDirectory: root, environment: [:]))
    let file = store.cacheDirectory.appendingPathComponent("artifact-content/settings.local.json")
    let bytes = Data("{}".utf8)
    try store.withLock {
      let transaction = FileTransaction(store: store)
      try transaction.replace(file, with: .data(bytes))
      try transaction.commit()
    }
    #expect(try Data(contentsOf: file) == bytes)
    #expect(FileManager.default.fileExists(atPath: project.path) == malformed)
  }

  @Test func userTransactionRejectsResolvedClaudeProjectAlias() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let project = root.appendingPathComponent(".agents/cache/materialized")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let store = StateStore(
      scope: .user,
      environment: .init(projectDirectory: project, homeDirectory: root, environment: [:]))
    let settings = project.appendingPathComponent(".claude/settings.local.json")
    let error = try #require(throws: CoreError.self) {
      try TransactionPaths(store: store).path(for: settings)
    }
    #expect(String(describing: error).contains("native target belongs to another scope"))
  }

  @Test func claudeLocalAuthorityFollowsOnlyVerifiedWorktrees() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let primary = root.appendingPathComponent("main")
    let linked = root.appendingPathComponent("linked")
    #expect(try claudeLocalSettingsRoot(for: root) == root)
    #expect(hasExclusiveClaudeLocalOwnership(of: root))
    try FileManager.default.createSymbolicLink(
      at: root.appendingPathComponent(".git"), withDestinationURL: primary)
    #expect(throws: CoreError.self) { try claudeLocalSettingsRoot(for: root) }
    #expect(!hasExclusiveClaudeLocalOwnership(of: root))
    try FixtureGit.initialize(primary, branch: "main")
    try FixtureGit.run(primary, ["commit", "--allow-empty", "-m", "fixture"])
    #expect(hasExclusiveClaudeLocalOwnership(of: primary))
    try FixtureGit.run(primary, ["worktree", "add", "--detach", linked.path])
    #expect(!hasExclusiveClaudeLocalOwnership(of: primary))
    #expect(!hasExclusiveClaudeLocalOwnership(of: linked))
    let store = StateStore(
      scope: .project,
      environment: .init(projectDirectory: linked, homeDirectory: root, environment: [:]))
    let route = NativeTargetRoute.claudeSettingsLocal
    #expect(route.shared && route.permits(.project) && !route.permits(.user))
    let relative = ".claude/settings.local.json"
    try store.withLock(footprint: [route]) {
      let target = try store.nativeTarget(for: route)
      #expect(target.url.path == primary.appendingPathComponent(relative).path)
      let transaction = FileTransaction(store: store)
      try transaction.replace(target.url, with: .data(Data("{}".utf8)))
      try transaction.commit()
    }
    let resolver = try GitWorktreeResolver(checkoutRoot: linked)
    try resolver.requireUntrackedPrimaryTarget(relative)
    try FixtureGit.run(primary, ["add", relative])
    #expect(throws: CoreError.self) { try resolver.requireUntrackedPrimaryTarget(relative) }
    try resolver.requireUntrackedTarget(relative)
  }

  @Test func linkedCheckoutInheritsOnlyUntrackedPrimaryOverlay() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let primary = root.appendingPathComponent("main")
    let linked = root.appendingPathComponent("linked")
    try FixtureGit.initialize(primary)
    try Data().write(to: primary.appendingPathComponent("settings"))
    try FixtureGit.run(primary, ["add", "settings"])
    try FixtureGit.run(primary, ["commit", "-m", "fixture"])
    try FixtureGit.run(primary, ["remote", "add", "z", "ssh://git@Example.com:2222/org/repo.git"])
    try FixtureGit.run(primary, ["remote", "add", "a", "git@Example.com:org/repo.git"])
    try FixtureGit.run(primary, ["worktree", "add", "--detach", linked.path])
    let resolver = try GitWorktreeResolver(checkoutRoot: linked)
    #expect(resolver.primaryRoot.path == PathSafety.realPath(primary.path))
    #expect(
      resolver.remotes.map(\.identity) == ["example.com/org/repo", "example.com:2222/org/repo"])
    #expect(try resolver.localDeclarationBytes() == nil)
    #expect(throws: CoreError.self) { try resolver.requireUntrackedTarget("settings") }
    try resolver.requireUntrackedTarget("*.json")
    let bytes = Data("version: 1\n".utf8)
    func write(_ base: URL) throws {
      try FileManager.default.createDirectory(
        at: base.appendingPathComponent(".agent"), withIntermediateDirectories: false)
      try bytes.write(to: base.appendingPathComponent(".agent/agents.local.yaml"))
    }
    try write(primary)
    #expect(try resolver.localDeclarationBytes() == bytes)
    try write(linked)
    #expect(throws: CoreError.self) { try resolver.localDeclarationBytes() }
    try FixtureGit.run(primary, ["add", ".agent/agents.local.yaml"])
    let main = try GitWorktreeResolver(checkoutRoot: primary)
    #expect(throws: CoreError.self) { try main.localDeclarationBytes() }
    let backlink = primary.appendingPathComponent(".git/worktrees/linked/gitdir")
    try Data(primary.appendingPathComponent(".git").path.utf8).write(to: backlink)
    #expect(throws: CoreError.self) { try GitWorktreeResolver(checkoutRoot: linked) }
  }

  @Test func profileMatcherReportsRemoteAndPrimaryExclusion() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let main = root.appendingPathComponent("main")
    let linked = root.appendingPathComponent("linked")
    try FixtureGit.initialize(main)
    try FixtureGit.run(main, ["commit", "--allow-empty", "-m", "fixture"])
    try FixtureGit.run(main, ["remote", "add", "origin", "git@Example.com:org/repo.git"])
    try FixtureGit.run(main, ["worktree", "add", "--detach", linked.path])
    let checkout = try GitWorktreeResolver(checkoutRoot: linked)
    for name in ["App.xcodeproj", "plugins/one", ".claude-plugin/marketplace.json"] {
      try FileManager.default.createDirectory(
        at: linked.appendingPathComponent(name), withIntermediateDirectories: true)
    }
    let profile = ProfileDeclaration(
      name: "dev",
      when: [
        .init(path: ["~/l?nked"], not: .init(path: ["~/main"])),
        .init(
          path: ["~/**/main"], remote: ["example.com/**"], has: ["missing", "*.xcodeproj"],
          hasAll: ["plugins/*", ".claude-plugin/marketplace.json"]),
      ], components: [])
    let result = try ProfileMatcher.match(profile, in: checkout, homeDirectory: root)
    #expect(result.matched)
    #expect(result.clauses.map(\.matched) == [false, true])
    #expect(result.clauses[1].predicates.compactMap(\.remoteName) == ["origin"])
    try FileManager.default.createSymbolicLink(
      at: linked.appendingPathComponent("out"), withDestinationURL: main)
    for pattern in ["**", "../main", "plugins/*/*", "/etc", "out"] {
      let invalid = ProfileDeclaration(name: "bad", when: [.init(has: [pattern])], components: [])
      #expect(throws: CoreError.self) {
        try ProfileMatcher.match(invalid, in: checkout, homeDirectory: root)
      }
    }
  }
}

extension GitWorktreeTests {
  @Test func overlayTransactionIsProjectOnlyAndRejectsTrackedFiles() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    try FixtureGit.initialize(root)
    let environment = RuntimeEnvironment(
      projectDirectory: root, homeDirectory: root, environment: [:])
    let store = StateStore(scope: .project, environment: environment)
    let user = StateStore(scope: .user, environment: environment)
    let payload = Data("version: 1\n".utf8)
    #expect(throws: CoreError.self) {
      try FileTransaction(store: user).replace(user.localDeclarationURL, with: .data(payload))
    }
    try store.withLock(createIfMissing: true) {
      let transaction = FileTransaction(store: store)
      try transaction.replace(store.localDeclarationURL, with: .data(payload))
      try transaction.commit()
    }
    #expect(try GitWorktreeResolver(checkoutRoot: root).localDeclarationBytes() == payload)
    try FixtureGit.run(root, ["add", ".agent/agents.local.yaml"])
    #expect(throws: CoreError.self) {
      try FileTransaction(store: store).replace(store.localDeclarationURL, with: .data(Data()))
    }
  }
}
