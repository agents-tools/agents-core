import Foundation
import KagomeCore
import KagomeInstructions
import KagomeSkills
import KagomeUpdates
import StateTestSupport
import Testing

@testable import Components

@Suite("Checkout reconciliation")
struct WorktreeReconciliationTests {
  @Test(arguments: [InstallScope.user, .project])
  func linkedPinSurvivesCacheDeletion(_ scope: InstallScope) throws {
    let fixture = try UpdateFixture(scope: scope, source: .realGit)
    try fixture.install(mode: .link, agents: [.codex])
    let file = fixture.target().appendingPathComponent("SKILL.md")
    let expected = try Data(contentsOf: file)
    let deployed = fixture.store.deploymentDirectory
    #expect(
      file.resolvingSymlinksInPath().path.hasPrefix(deployed.resolvingSymlinksInPath().path + "/"))
    #if os(macOS)
      #expect(
        try deployed.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
          != true)
    #endif
    try FileManager.default.removeItem(at: fixture.store.cacheDirectory)
    #expect(try Data(contentsOf: file) == expected)
    #expect(try fixture.store.readCheckoutState() != nil)
  }

  @Test(arguments: [false, true])
  func coldLinkedWorktreeCreatesCheckoutState(restore: Bool) async throws {
    let f = try UpdateFixture(source: .realGit)
    try f.write(
      "---\nname: retired\ndescription: obsolete\n---\nOld\n",
      to: f.repo.appendingPathComponent("skills/retired/SKILL.md"))
    try f.commit()
    let project = f.root.appendingPathComponent("project")
    let linked = f.root.appendingPathComponent("linked")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
    try FixtureGit.initialize(project, branch: "master")
    var environment = f.environment
    environment.projectDirectory = project
    let author = StateStore(scope: .project, environment: environment)
    var declaration = Declaration(
      sources: ["external": .init(kind: .local, location: f.repo.path)],
      skills: ["external": .init(select: .all, agents: [.codex], mode: .link)])
    try author.save(declaration: declaration, ledger: ResolvedLedger())
    _ = try UpdateOperations.withPreparedUpdate(environment: environment) { try $0.apply() }
    if !restore {
      try declaration.setSkills([
        "external": .init(select: .names(["demo"]), agents: [.codex], mode: .link)
      ])
      try author.save(declaration: declaration, ledger: author.readLedger())
    }
    try FixtureGit.run(project, ["add", "facet.yaml", "facet.lock"])
    try FixtureGit.run(project, ["commit", "-m", "locked external skill"])
    try FixtureGit.run(project, ["worktree", "add", "-b", "consumer", linked.path])
    environment.projectDirectory = linked
    let store = StateStore(scope: .project, environment: environment)
    let lock = try f.bytes(store.resolvedURL)
    #expect(try f.bytes(store.declarationURL) == f.bytes(author.declarationURL))
    try #require(!FileManager.default.fileExists(atPath: store.cacheDirectory.path))
    if restore {
      _ = try UpdateOperations.restore(environment: environment)
    } else {
      let review = try UpdateOperations.previewLifecycle(intent: .update, environment: environment)
      #expect(!FileManager.default.fileExists(atPath: store.cacheDirectory.path))
      guard case .completed(let result) = await UpdateOperations.perform(review) else {
        Issue.record("Unexpected duplicate lifecycle confirmation")
        return
      }
      _ = try result.package.result.get()
    }
    let state = try #require(try store.readCheckoutState())
    #expect(state.appliedLedger == (try store.readLedger()))
    if restore { #expect(try f.bytes(store.resolvedURL) == lock) }
    let skills = AgentRegistry.installSkillsDirectory(
      for: .codex, scope: .project, environment: environment)
    #expect(
      try f.bytes(skills.appendingPathComponent("demo/SKILL.md"))
        == f.bytes(f.repo.appendingPathComponent("skills/demo/SKILL.md")))
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: skills.path).contains("retired")
        == restore)
  }

  @Test func missingLockDoesNotAuthorizeRetirement() throws {
    let f = try UpdateFixture(source: .local)
    try f.install(agents: [.codex])
    let target = f.target()
    let bytes = try Data(contentsOf: target.appendingPathComponent("SKILL.md"))
    try FileManager.default.removeItem(at: f.store.resolvedURL)

    _ = try UpdateOperations.restore(environment: f.environment, offline: true)

    #expect(try Data(contentsOf: target.appendingPathComponent("SKILL.md")) == bytes)
  }

  @Test func emptyLockAuthorizesRetirementAndRestoreIsIdempotent() throws {
    let f = try UpdateFixture(source: .local)
    try f.install(agents: [.codex])
    let target = f.target()
    try f.store.save(declaration: Declaration(), ledger: ResolvedLedger())
    let before = try Data(contentsOf: f.store.installedStateURL)

    let preview = try UpdateOperations.preview(
      .restore(), environment: f.environment)
    #expect(preview.pruned.contains { $0.path == target.path })
    #expect(try Data(contentsOf: f.store.installedStateURL) == before)
    #expect(FileManager.default.fileExists(atPath: target.path))

    _ = try UpdateOperations.restore(environment: f.environment, offline: true)
    #expect(!FileManager.default.fileExists(atPath: target.path))
    let state = try Data(contentsOf: f.store.installedStateURL)
    let inode =
      try FileManager.default.attributesOfItem(atPath: f.store.installedStateURL.path)[
        .systemFileNumber] as? NSNumber
    let second = try UpdateOperations.preview(
      .restore(), environment: f.environment)
    #expect(!second.hasChanges)
    #expect(second.pruned.isEmpty)
    _ = try UpdateOperations.restore(environment: f.environment, offline: true)
    #expect(try Data(contentsOf: f.store.installedStateURL) == state)
    #expect(
      try FileManager.default.attributesOfItem(atPath: f.store.installedStateURL.path)[
        .systemFileNumber] as? NSNumber == inode)
  }

  @Test func offlineRetirementDoesNotRequireDeletedLocalSource() throws {
    let f = try UpdateFixture(source: .local)
    try f.install(agents: [.codex])
    let target = f.target()
    try f.store.save(declaration: Declaration(), ledger: ResolvedLedger())
    try FileManager.default.removeItem(at: f.repo)

    let preview = try UpdateOperations.preview(
      .restore(offline: true), environment: f.environment)
    #expect(preview.pruned.contains { $0.path == target.path })
    _ = try UpdateOperations.restore(environment: f.environment, offline: true)
    #expect(!FileManager.default.fileExists(atPath: target.path))
  }

  @Test func mergedEmptyLockRetiresInstalledSkillAcrossWorktrees() throws {
    let f = try UpdateFixture(source: .local)
    try f.install(agents: [.codex])
    let target = f.target()
    try f.write(
      ".agents/.facet/\n.agents/\n.claude/\nAGENTS.md\nCLAUDE.md\nhome/\nlinked/\n",
      to: f.root.appendingPathComponent(".gitignore"))
    _ = try ProcessRunner.run(
      "/usr/bin/env",
      arguments: [
        "git", "-c", "gc.auto=0", "-c", "maintenance.auto=false", "init", "-b", "master",
        f.root.path,
      ])
    _ = try FixtureGit.run(f.root, ["config", "gc.auto", "0"])
    _ = try FixtureGit.run(f.root, ["config", "maintenance.auto", "false"])
    _ = try FixtureGit.run(f.root, ["config", "user.name", "Fixture"])
    _ = try FixtureGit.run(f.root, ["config", "user.email", "fixture@example.invalid"])
    _ = try FixtureGit.run(f.root, ["add", "."])
    _ = try FixtureGit.run(f.root, ["commit", "-m", "initial"])
    let linked = f.root.appendingPathComponent("linked")
    _ = try FixtureGit.run(f.root, ["worktree", "add", "-b", "remove", linked.path])
    var environment = f.environment
    environment.projectDirectory = linked
    let linkedStore = StateStore(scope: .project, environment: environment)
    try linkedStore.save(declaration: Declaration(), ledger: ResolvedLedger())
    _ = try FixtureGit.run(linked, ["add", "facet.yaml", "facet.lock"])
    _ = try FixtureGit.run(linked, ["commit", "-m", "remove skill"])
    _ = try FixtureGit.run(f.root, ["merge", "--ff-only", "remove"])

    let before = try Data(contentsOf: target.appendingPathComponent("SKILL.md"))
    let preview = try UpdateOperations.preview(
      .restore(), environment: f.environment)
    #expect(preview.pruned.contains { $0.path == target.path })
    #expect(try Data(contentsOf: target.appendingPathComponent("SKILL.md")) == before)
    _ = try UpdateOperations.restore(environment: f.environment, offline: true)
    #expect(!FileManager.default.fileExists(atPath: target.path))
    #expect(
      try !UpdateOperations.preview(.restore(), environment: f.environment)
        .hasChanges)
  }

  @Test func retiredEmbeddedCommandDoesNotLeaveDanglingContentObjects() throws {
    let f = try UpdateFixture(source: .empty)
    try f.store.save(
      declaration: Declaration(components: [
        .command(
          name: "review", description: "Review", prompt: .literal("Embedded body"),
          agents: [.claudeCode])
      ]), ledger: ResolvedLedger())
    _ = try f.apply()
    let before = try UpdateOperations.inspect(environment: f.environment)
    let target = try #require(before.deployments.first?.location)
    #expect(try String(contentsOf: target, encoding: .utf8).contains("Embedded body"))
    try f.store.save(declaration: Declaration(), ledger: ResolvedLedger())
    let preview = try UpdateOperations.preview(
      .restore(), environment: f.environment)
    #expect(preview.pruned.contains { $0.path == target.path })
    _ = try UpdateOperations.restore(environment: f.environment, offline: true)
    #expect(!FileManager.default.fileExists(atPath: target.path))
    #expect(try UpdateOperations.inspect(environment: f.environment).orphanedDeployments.isEmpty)
  }

  @Test func minimalIgnoredCacheKeepsRestoredLockPortableAndGitClean() throws {
    let f = try UpdateFixture(source: .local)
    try f.store.save(
      declaration: Declaration(
        sources: ["fixture": .init(kind: .local, location: f.repo.path)],
        skills: ["fixture": .init(select: .all, agents: [.codex], mode: .copy)]),
      ledger: ResolvedLedger())
    _ = try f.apply()
    #expect(try f.store.readLedger().nativeAuthorities == nil)
    try f.write(
      ".agents/.facet/\n.agents/skills/\n.claude/skills/\n",
      to: f.root.appendingPathComponent(".gitignore"))
    _ = try ProcessRunner.run(
      "/usr/bin/env",
      arguments: [
        "git", "-c", "gc.auto=0", "-c", "maintenance.auto=false", "init", "-b", "master",
        f.root.path,
      ])
    _ = try FixtureGit.run(f.root, ["config", "gc.auto", "0"])
    _ = try FixtureGit.run(f.root, ["config", "maintenance.auto", "false"])
    _ = try FixtureGit.run(f.root, ["config", "user.name", "Fixture"])
    _ = try FixtureGit.run(f.root, ["config", "user.email", "fixture@example.invalid"])
    _ = try FixtureGit.run(f.root, ["add", "."])
    _ = try FixtureGit.run(f.root, ["commit", "-m", "lock"])
    try FileManager.default.removeItem(at: f.target())
    _ = try UpdateOperations.restore(environment: f.environment, offline: true)
    #expect(try FixtureGit.run(f.root, ["status", "--porcelain"]) == "")
    #expect(try f.store.readLedger().nativeAuthorities == nil)
    #expect(
      FileManager.default.fileExists(atPath: f.target().appendingPathComponent("SKILL.md").path))
  }

  @Test func allFamiliesConvergeAfterLinkedWorktreeRemoval() throws {
    let f = try UpdateFixture(source: .local)
    let root = f.root
    let own = root.appendingPathComponent("skills/own/SKILL.md")
    let linkSource = root.appendingPathComponent("link-source")
    let linkedSkill = linkSource.appendingPathComponent("skills/linked/SKILL.md")
    try f.write("---\nname: own\ndescription: Own\n---\nOwn\n", to: own)
    try f.write("---\nname: linked\ndescription: Linked\n---\nLinked\n", to: linkedSkill)
    let mcp = root.appendingPathComponent(".mcp.json")
    let settings = root.appendingPathComponent(".claude/settings.json")
    let claude = root.appendingPathComponent("CLAUDE.md")
    let ignore = root.appendingPathComponent(".cursorignore")
    try f.write("{\"mcpServers\":{\"user\":{\"command\":\"user-server\"}}}\n", to: mcp)
    try f.write("{\"userSetting\":true}\n", to: settings)
    try f.write("User notes\n", to: claude)
    try f.write("user-pattern\n", to: ignore)
    try f.write(
      ".agents/.facet/\n.agents/skills/\n.agents/rules/\n.claude/skills/\n.cursor/rules/\nAGENTS.md\nhome/\nworktree-a/\nworktree-b/\n",
      to: root.appendingPathComponent(".gitignore"))
    let declaration = Declaration(
      sources: [
        "copy": .init(kind: .local, location: f.repo.path),
        "link": .init(kind: .local, location: linkSource.path),
      ],
      instructions: .init(agents: [.codex, .claudeCode, .antigravity], sections: ["copy:rules"]),
      components: [
        .skills(source: ".", .init(select: .names(["own"]), agents: [.codex], mode: .edit)),
        .skills(source: "copy", .init(select: .names(["demo"]), agents: [.codex], mode: .copy)),
        .skills(source: "link", .init(select: .names(["linked"]), agents: [.codex], mode: .link)),
        .command(
          name: "rule", description: "", prompt: .literal("Managed rule"), agents: [.cursor]),
        .mcpServer(
          name: "managed", transport: .stdio(.init(executable: "managed-server")),
          agents: [.claudeCode]),
        .hook(
          name: "managed-hook", event: .native("SessionStart"),
          run: .init(executable: "managed-hook"), agents: [.claudeCode]),
        .ignore(name: "managed-ignore", patterns: ["managed-pattern"], agents: [.cursor]),
      ])
    try f.store.save(declaration: declaration, ledger: ResolvedLedger())
    _ = try ProcessRunner.run(
      "/usr/bin/env",
      arguments: [
        "git", "-c", "gc.auto=0", "-c", "maintenance.auto=false", "init", "-b", "master", root.path,
      ])
    _ = try FixtureGit.run(root, ["config", "gc.auto", "0"])
    _ = try FixtureGit.run(root, ["config", "maintenance.auto", "false"])
    _ = try FixtureGit.run(root, ["config", "user.name", "Fixture"])
    _ = try FixtureGit.run(root, ["config", "user.email", "fixture@example.invalid"])
    _ = try FixtureGit.run(root, ["add", "."])
    _ = try FixtureGit.run(root, ["commit", "-m", "user baseline"])
    _ = try f.apply()
    let rule = try #require(
      UpdateOperations.inspect(environment: f.environment).deployments.first {
        $0.location.path.contains("/.agents/rules/")
      }?.location)
    #expect(FileManager.default.fileExists(atPath: rule.path))
    #expect(try f.store.readLedger().nativeAuthorities == nil)
    _ = try FixtureGit.run(root, ["add", "facet.lock"])
    _ = try FixtureGit.run(root, ["commit", "-m", "lock managed components"])
    let skills = f.target().deletingLastPathComponent()
    let unmanaged = skills.appendingPathComponent("user-directory")
    let live = skills.appendingPathComponent("user-live")
    let dangling = skills.appendingPathComponent("user-dangling")
    let outside = root.appendingPathComponent("user-source")
    try FileManager.default.createDirectory(at: unmanaged, withIntermediateDirectories: false)
    try f.write("user bytes", to: unmanaged.appendingPathComponent("note"))
    try f.write("external bytes", to: outside.appendingPathComponent("note"))
    try FileManager.default.createSymbolicLink(at: live, withDestinationURL: outside)
    try FileManager.default.createSymbolicLink(
      at: dangling, withDestinationURL: root.appendingPathComponent("missing-user"))
    let userInodes = try [unmanaged, live, dangling].map {
      try #require(
        FileManager.default.attributesOfItem(atPath: $0.path)[.systemFileNumber] as? NSNumber)
    }
    let a = root.appendingPathComponent("worktree-a")
    _ = try FixtureGit.run(root, ["worktree", "add", "-b", "remove-all", a.path])
    var aEnvironment = f.environment
    aEnvironment.projectDirectory = a
    let aStore = StateStore(scope: .project, environment: aEnvironment)
    try FileManager.default.removeItem(at: a.appendingPathComponent("skills/own"))
    try aStore.save(declaration: Declaration(), ledger: ResolvedLedger())
    _ = try UpdateOperations.withPreparedUpdate(environment: aEnvironment) { try $0.apply() }
    _ = try FixtureGit.run(
      a, ["add", "-A", "facet.yaml", "facet.lock", "skills/own"])
    _ = try FixtureGit.run(a, ["commit", "-m", "remove managed components"])
    _ = try FixtureGit.run(root, ["merge", "--ff-only", "remove-all"])
    let before = try [mcp, settings, claude, ignore, f.store.installedStateURL].map {
      try Data(contentsOf: $0)
    }
    let skillDoctor = try SkillOperations.doctor(environment: f.environment)
    #expect(
      skillDoctor.checks.contains { $0.id == "unmanaged-broken-link" && $0.path == dangling.path })
    for (name, id) in [
      ("own", "stale-broken-link"), ("linked", "stale-link"), ("demo", "stale-managed-entry"),
    ] {
      #expect(
        skillDoctor.checks.contains {
          $0.id == id && $0.path.map { URL(fileURLWithPath: $0).lastPathComponent == name } == true
        })
    }
    let instructionDoctor = try InstructionOperations.doctor(environment: f.environment)
    #expect(
      instructionDoctor.diagnostics.contains {
        $0.message == "stale-managed-region" && $0.path == claude
      })
    let inspection = try UpdateOperations.inspect(environment: f.environment)
    #expect(
      Set(inspection.orphanedDeployments.map(\.status)).isSuperset(of: [
        "stale-broken-link", "stale-link", "stale-managed-entry", "stale-managed-region",
      ]))
    let preview = try UpdateOperations.preview(
      .restore(), environment: f.environment)
    let prunedPaths = Set(preview.pruned.map(\.path))
    for path in [
      skills.appendingPathComponent("own"), skills.appendingPathComponent("linked"),
      skills.appendingPathComponent("demo"), mcp, settings, claude, ignore,
    ] {
      #expect(prunedPaths.contains(path.path))
    }
    #expect(
      try [mcp, settings, claude, ignore, f.store.installedStateURL].map {
        try Data(contentsOf: $0)
      } == before)
    _ = try UpdateOperations.restore(environment: f.environment, offline: true)
    #expect(!FileManager.default.fileExists(atPath: rule.path))
    for name in ["own", "demo", "linked"] {
      #expect(!FileManager.default.fileExists(atPath: skills.appendingPathComponent(name).path))
    }
    #expect(
      try String(contentsOf: unmanaged.appendingPathComponent("note"), encoding: .utf8)
        == "user bytes")
    #expect(
      try String(contentsOf: live.appendingPathComponent("note"), encoding: .utf8)
        == "external bytes")
    #expect(
      try FileManager.default.destinationOfSymbolicLink(atPath: dangling.path)
        == root.appendingPathComponent("missing-user").path)
    #expect(
      try [unmanaged, live, dangling].map {
        try #require(
          FileManager.default.attributesOfItem(atPath: $0.path)[.systemFileNumber] as? NSNumber)
      } == userInodes)
    #expect(try String(contentsOf: mcp, encoding: .utf8).contains("user-server"))
    #expect(try !String(contentsOf: mcp, encoding: .utf8).contains("managed-server"))
    #expect(try String(contentsOf: settings, encoding: .utf8).contains("userSetting"))
    #expect(try !String(contentsOf: settings, encoding: .utf8).contains("managed-hook"))
    #expect(try String(contentsOf: claude, encoding: .utf8).contains("User notes"))
    #expect(try !String(contentsOf: claude, encoding: .utf8).contains("@AGENTS.md"))
    #expect(try String(contentsOf: ignore, encoding: .utf8).contains("user-pattern"))
    #expect(try !String(contentsOf: ignore, encoding: .utf8).contains("managed-pattern"))
    #expect(try f.store.readLedger().nativeAuthorities == nil)
    #expect(try UpdateOperations.inspect(environment: f.environment).orphanedDeployments.isEmpty)
    let after = try [mcp, settings, claude, ignore, f.store.installedStateURL].map {
      try Data(contentsOf: $0)
    }
    let postInodes = try [mcp, settings, claude, ignore, f.store.installedStateURL].map {
      try #require(
        FileManager.default.attributesOfItem(atPath: $0.path)[.systemFileNumber] as? NSNumber)
    }
    #expect(
      try !UpdateOperations.preview(.restore(), environment: f.environment)
        .hasChanges)
    _ = try UpdateOperations.restore(environment: f.environment, offline: true)
    #expect(
      try [mcp, settings, claude, ignore, f.store.installedStateURL].map {
        try #require(
          FileManager.default.attributesOfItem(atPath: $0.path)[.systemFileNumber] as? NSNumber)
      } == postInodes)
    #expect(
      try [mcp, settings, claude, ignore, f.store.installedStateURL].map {
        try Data(contentsOf: $0)
      } == after)
    let b = root.appendingPathComponent("worktree-b")
    _ = try FixtureGit.run(root, ["worktree", "add", "-b", "cold", b.path])
    var bEnvironment = f.environment
    bEnvironment.projectDirectory = b
    _ = try UpdateOperations.restore(environment: bEnvironment, offline: true)
    #expect(
      try [".mcp.json", ".claude/settings.json", "CLAUDE.md", ".cursorignore"].map {
        try Data(contentsOf: b.appendingPathComponent($0))
      } == Array(after.prefix(4)))
  }

  @Test func missingLockDoesNotMarkCheckoutDeploymentsStale() throws {
    let f = try UpdateFixture(source: .local)
    try f.install(agents: [.codex, .claudeCode])
    #expect(try f.store.readCheckoutState() != nil)
    try FileManager.default.removeItem(at: f.store.resolvedURL)
    let skillDoctor = try SkillOperations.doctor(environment: f.environment)
    #expect(!skillDoctor.checks.contains { $0.id.hasPrefix("stale-") })
    let instructionDoctor = try InstructionOperations.doctor(environment: f.environment)
    #expect(!instructionDoctor.diagnostics.contains { $0.message.hasPrefix("stale-") })
    #expect(try UpdateOperations.inspect(environment: f.environment).orphanedDeployments.isEmpty)
    #expect(FileManager.default.fileExists(atPath: f.target().path))
  }

  @Test func malformedCheckoutStateIsRejectedBeforeScopeLockCreation() throws {
    let f = try UpdateFixture(source: .empty)
    try FileManager.default.createDirectory(
      at: f.store.cacheDirectory, withIntermediateDirectories: true)
    let malformed = Data("{malformed".utf8)
    try malformed.write(to: f.store.installedStateURL)
    let lock = f.store.stateDirectory.appendingPathComponent("scope.lock")
    #expect(!FileManager.default.fileExists(atPath: lock.path))
    #expect(throws: (any Error).self) {
      try UpdateOperations.withPreparedUpdate(environment: f.environment) { try $0.apply() }
    }
    #expect(!FileManager.default.fileExists(atPath: lock.path))
    #expect(try Data(contentsOf: f.store.installedStateURL) == malformed)
  }

  private func gitNativeFixture() throws -> (UpdateFixture, RuntimeEnvironment) {
    let f = try UpdateFixture(source: .empty)
    _ = try ProcessRunner.run(
      "/usr/bin/env",
      arguments: [
        "git", "-c", "gc.auto=0", "-c", "maintenance.auto=false", "init", "-b", "master",
        f.repo.path,
      ])
    _ = try FixtureGit.run(f.repo, ["config", "gc.auto", "0"])
    _ = try FixtureGit.run(f.repo, ["config", "maintenance.auto", "false"])
    _ = try FixtureGit.run(f.repo, ["config", "user.name", "Fixture"])
    _ = try FixtureGit.run(f.repo, ["config", "user.email", "fixture@example.invalid"])
    try f.write("Old Git prompt\n", to: f.repo.appendingPathComponent("prompt.md"))
    _ = try FixtureGit.run(f.repo, ["add", "."])
    _ = try FixtureGit.run(f.repo, ["commit", "-m", "old"])
    var environment = f.environment
    environment.gitSourceOverride = nil
    let declaration = Declaration(
      sources: ["producer": .init(kind: .local, location: f.repo.path)],
      components: [
        .command(
          name: "old", description: "Review",
          prompt: .file(.init(path: "prompt.md", source: "producer")), agents: [.claudeCode])
      ])
    try f.store.save(declaration: declaration, ledger: ResolvedLedger())
    _ = try UpdateOperations.withPreparedUpdate(environment: environment) { try $0.apply() }
    let ledger = try f.store.readLedger()
    try #require(ledger.resources.values.contains { $0.kind == .git })
    return (f, environment)
  }

  private func clearGitFixtureCaches(_ f: UpdateFixture) throws {
    let cache = AcquisitionCache(environment: f.environment)
    #expect(try cache.apply(cache.preview(.clean)).isComplete)
    for directory in [
      f.store.deploymentDirectory.appendingPathComponent("materialized"),
      f.store.cacheDirectory.appendingPathComponent("git/mirrors"),
    ] {
      if FileManager.default.fileExists(atPath: directory.path) {
        try FileManager.default.removeItem(at: directory)
      }
      #expect(!FileManager.default.fileExists(atPath: directory.path))
    }
  }

  @Test func onlineUpdateReacquiresPriorGitNativeResource() throws {
    let (f, environment) = try gitNativeFixture()
    let old = try UpdateOperations.inspect(environment: environment)
    let target = try #require(old.deployments.first?.location)
    #expect(try String(contentsOf: target, encoding: .utf8).contains("Old Git prompt"))
    try clearGitFixtureCaches(f)
    try f.write("New Git prompt\n", to: f.repo.appendingPathComponent("prompt.md"))
    _ = try FixtureGit.run(f.repo, ["add", "."])
    _ = try FixtureGit.run(f.repo, ["commit", "-m", "new"])
    let result = try UpdateOperations.withPreparedUpdate(environment: environment) {
      try $0.apply()
    }
    #expect(result.report.driftedOrphans.isEmpty)
    let after = try String(contentsOf: target, encoding: .utf8)
    #expect(after.contains("New Git prompt"))
    #expect(!after.contains("Old Git prompt"))
    try #require(try f.store.readCheckoutState()).appliedLedger.validate()
  }

  @Test func offlineRetirementDoesNotAliasNewLoweringWhenGitSourceIsMissing() throws {
    let (f, environment) = try gitNativeFixture()
    let oldLedger = try #require(try f.store.readCheckoutState()).appliedLedger
    let oldLowering = try #require(
      oldLedger.lowerings.first { $0.format == "agents/claude-components" })
    let desired = try UpdateFixture(source: .empty)
    let declaration = Declaration(components: [
      .command(
        name: "new", description: "Review", prompt: .literal("New native content"),
        agents: [.claudeCode])
    ])
    try desired.store.save(declaration: declaration, ledger: ResolvedLedger())
    _ = try desired.apply()
    let desiredLedger = try desired.store.readLedger()
    let newLowering = try #require(
      desiredLedger.lowerings.first { $0.format == "agents/claude-components" })
    try #require(oldLowering.id == newLowering.id)
    try f.store.save(declaration: declaration, ledger: desiredLedger)
    try FileManager.default.removeItem(at: f.repo)
    try clearGitFixtureCaches(f)
    _ = try UpdateOperations.restore(environment: environment, offline: true)
    let state = try #require(try f.store.readCheckoutState())
    try state.appliedLedger.validate()
    let inspection = try UpdateOperations.inspect(environment: environment)
    let newComponent = try #require(inspection.components.first { $0.name == "new" })
    let deployment = try #require(
      inspection.deployments.first { $0.ownerRecords.contains(newComponent.record) })
    #expect(deployment.status == .current)
    #expect(
      try String(contentsOf: deployment.location, encoding: .utf8).contains("New native content"))
    let applied = state.appliedLedger
    let actualLowering = try #require(
      applied.lowerings.first { lowering in
        lowering.inputs.contains { applied.components[$0]?.name == "new" }
      })
    #expect(!actualLowering.artifacts.isEmpty)
    try LedgerReplay.withPriorOutputs(
      applied, store: f.store, roots: f.store.ledgerRoots(recordedIn: applied),
      lowerings: [actualLowering.id], retired: [], offline: true, sourcePolicy: .init()
    ) { artifacts, missing in
      #expect(missing.isEmpty)
      let replayedDigests = try artifacts.map { try $0.digest(limits: .standard) }
      #expect(replayedDigests == actualLowering.artifacts)
    }
  }

}
