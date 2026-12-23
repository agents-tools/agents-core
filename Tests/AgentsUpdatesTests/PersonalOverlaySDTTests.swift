import AgentsCore
import AgentsManifest
import AgentsSkills
import Foundation
import StateTestSupport
import Testing

@testable import AgentsUpdates

@Suite(.functionalFileSystem)
struct PersonalOverlaySDTTests {
  @Test func emptyRestoreDoesNotCreateStateDirectory() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let store = StateStore(scope: .project, environment: f.environment)
    _ = try UpdateOperations.restore(environment: f.environment)
    #expect(!FileManager.default.fileExists(atPath: store.directory.path))
    #expect(
      !FileManager.default.fileExists(
        atPath: store.directory.appendingPathComponent(".agents.lock").path))
  }

  @Test func globalProfileInstallsAndRetiresWithoutRepoLock() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let store = StateStore(scope: .project, environment: f.environment)
    try f.write("{}", at: f.root.appendingPathComponent("pack/review/plugin.json"))
    try f.declare(
      """
      sources: {pack: {path: ../../pack}}
      profiles:
        work:
          when: {path: ["**"]}
          components: [{kind: plugin, mode: host, name: review, source: pack, path: review, agents: [antigravity]}]
      """, scope: .user)
    _ = try UpdateOperations.restore(environment: f.environment)
    let installed = f.project.appendingPathComponent(".agents/local-plugins/review")
    #expect(
      FileManager.default.fileExists(atPath: installed.appendingPathComponent("plugin.json").path))
    #expect(!FileManager.default.fileExists(atPath: store.declarationURL.path))
    #expect(!FileManager.default.fileExists(atPath: store.resolvedURL.path))
    #expect(try store.readCheckoutState()?.bundles.first?.owners == [.personal])
    try f.declare("profiles: {}", scope: .user)
    _ = try UpdateOperations.restore(environment: f.environment)
    #expect(!FileManager.default.fileExists(atPath: installed.path))
    let manifest = f.project.appendingPathComponent(".agents/plugins.json")
    if FileManager.default.fileExists(atPath: manifest.path) {
      #expect(!String(decoding: try Data(contentsOf: manifest), as: UTF8.self).contains("review"))
    }
  }

  @Test func malformedProfilePreservesExistingPersonalDeployment() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let store = StateStore(scope: .project, environment: f.environment)
    try f.write("{}", at: f.root.appendingPathComponent("pack/review/plugin.json"))
    try f.write(
      """
      version: 1
      sources: {pack: {path: ../pack}}
      components: [{kind: plugin, mode: host, name: review, source: pack, path: review, agents: [antigravity]}]
      """, at: store.localDeclarationURL)
    _ = try UpdateOperations.restore(environment: f.environment)
    let installed = f.project.appendingPathComponent(".agents/local-plugins/review/plugin.json")
    let before = try Data(contentsOf: installed)
    let ownership = try Data(contentsOf: store.installedStateURL)
    try f.declare("profiles: [broken]", scope: .user)
    #expect(throws: (any Error).self) { try UpdateOperations.restore(environment: f.environment) }
    #expect(try Data(contentsOf: installed) == before)
    #expect(try Data(contentsOf: store.installedStateURL) == ownership)
  }

  @Test func missingDeclarationErrorSurvivesPersonalProfile() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let store = StateStore(scope: .project, environment: f.environment)
    try f.write("version: 1\n", at: store.resolvedURL)
    try f.declare("profiles: {work: {when: {path: ['**']}}}", scope: .user)
    #expect(throws: CoreError.missingDeclaration(store.declarationURL.path)) {
      try UpdateOperations.restore(environment: f.environment)
    }
  }

  @Test(arguments: [
    (ProfileWhenClause(has: ["absent", "one.txt"]), true),
    (ProfileWhenClause(hasAll: ["one.txt", "absent"]), false),
    (ProfileWhenClause(hasAll: ["one.txt", "two.txt"]), true),
    (ProfileWhenClause(has: ["one.txt"], not: .init(has: ["two.txt"])), false),
    (ProfileWhenClause(has: ["one.txt"], not: .init(has: ["absent"])), true),
  ]) func matcherTruthTable(row: (ProfileWhenClause, Bool)) throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    try f.write("one", at: f.project.appendingPathComponent("one.txt"))
    try f.write("two", at: f.project.appendingPathComponent("two.txt"))
    let tree = try GitWorktreeResolver(checkoutRoot: f.project)
    let profile = ProfileDeclaration(name: "test", when: [row.0], components: [])
    #expect(try ProfileMatcher.match(profile, in: tree, homeDirectory: f.home).matched == row.1)
  }

  @Test func matcherRejectsRecursiveHasAndEscapingSymlink() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let tree = try GitWorktreeResolver(checkoutRoot: f.project)
    for clause in [ProfileWhenClause(has: ["**/file"]), ProfileWhenClause(hasAll: ["**/file"])] {
      let profile = ProfileDeclaration(name: "test", when: [clause], components: [])
      #expect(throws: CoreError.self) {
        try ProfileMatcher.match(profile, in: tree, homeDirectory: f.home)
      }
    }
    try FileManager.default.createSymbolicLink(
      at: f.project.appendingPathComponent("escape"), withDestinationURL: f.home)
    let profile = ProfileDeclaration(name: "test", when: [.init(has: ["escape"])], components: [])
    #expect(throws: CoreError.self) {
      try ProfileMatcher.match(profile, in: tree, homeDirectory: f.home)
    }
  }
}

extension PersonalOverlaySDTTests {
  @Test func lockBytesSurvivePersonalEditsAndPureOperations() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    try f.skill(
      path: f.root.appendingPathComponent("pack/skills/demo"), name: "demo", description: "demo")
    try f.declare("sources: {pack: {path: ../pack}}")
    _ = try UpdateOperations.withPreparedUpdate(environment: env) { try $0.apply() }
    let lock = try Data(contentsOf: store.resolvedURL)
    try f.declare(
      "profiles: {work: {when: {path: ['**']}, components: [{kind: plugin, mode: host, name: demo, pluginId: demo@work, agents: [cursor]}]}}",
      scope: .user)
    _ = try UpdateOperations.restore(environment: env)
    #expect(try Data(contentsOf: store.resolvedURL) == lock)
    try f.declare(
      "profiles: {work: {when: {path: ['**']}, components: [{kind: plugin, mode: host, name: demo, pluginId: demo@work, agents: [cursor], enabled: false}]}}",
      scope: .user)
    _ = try UpdateOperations.restore(environment: env)
    #expect(try Data(contentsOf: store.resolvedURL) == lock)
    _ = try SkillOperations.add(
      .init(source: "pack", agents: [.codex], skillNames: ["demo"], mode: .copy, environment: env),
      localOverlay: true)
    #expect(try Data(contentsOf: store.resolvedURL) == lock)
    let state = try Data(contentsOf: store.installedStateURL)
    let skill = f.project.appendingPathComponent(".agents/skills/demo/SKILL.md")
    let skillBefore = try Data(contentsOf: skill)
    _ = try UpdateOperations.restore(environment: env, pure: true)
    _ = try ScopeAuditOperations.audit(environment: env, pure: true)
    let pure = try UpdateOperations.explain(pure: true, environment: env)
    #expect(pure.components.allSatisfy { $0.owners == [.repository] })
    #expect(try Data(contentsOf: store.installedStateURL) == state)
    #expect(try Data(contentsOf: skill) == skillBefore)
    #expect(try Data(contentsOf: store.resolvedURL) == lock)
    try SkillOperations.remove(skillNames: ["demo"], environment: env, localOverlay: true)
    #expect(try Data(contentsOf: store.resolvedURL) == lock)
  }

  @Test func declarationWithoutLockRetainsRepositoryDeployment() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    try f.skill(
      path: f.root.appendingPathComponent("pack/skills/demo"), name: "demo", description: "demo")
    try f.declare(
      "sources: {pack: {path: ../pack}}\ncomponents: [{kind: skills, source: pack, select: [demo], agents: [codex], mode: copy}]"
    )
    _ = try UpdateOperations.withPreparedUpdate(environment: env) { try $0.apply() }
    let repoSkill = f.project.appendingPathComponent(".agents/skills/demo/SKILL.md")
    let before = try Data(contentsOf: repoSkill)
    try FileManager.default.removeItem(at: store.resolvedURL)
    try f.declare(
      "profiles: {work: {when: {path: ['**']}, components: [{kind: plugin, mode: host, name: demo, pluginId: demo@work, agents: [cursor]}]}}",
      scope: .user)
    _ = try UpdateOperations.restore(environment: env)
    try f.declare("profiles: {}", scope: .user)
    _ = try UpdateOperations.restore(environment: env)
    #expect(try Data(contentsOf: repoSkill) == before)
    #expect(!FileManager.default.fileExists(atPath: store.resolvedURL.path))
  }

  @Test func matcherReportsSortedRemoteAndGlobClauses() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    try FixtureGit.run(f.project, ["remote", "add", "zeta", "https://example.com/team/one.git"])
    try FixtureGit.run(f.project, ["remote", "add", "alpha", "https://example.com/team/two.git"])
    try f.declare(
      "profiles: {work: {when: {remote: ['**example.com/team/**']}, components: []}}", scope: .user)
    let report = try UpdateOperations.explain(environment: f.environment)
    let predicate = try #require(report.profiles.first?.match.clauses.first?.predicates.first)
    #expect(predicate.matched)
    #expect(predicate.remoteName == "alpha")
    let tree = try GitWorktreeResolver(checkoutRoot: f.project)
    let canonical = tree.checkoutRoot.path
    let parent = tree.checkoutRoot.deletingLastPathComponent().path
    let clauses = [
      ProfileWhenClause(path: [parent + "/projec?"]),
      ProfileWhenClause(path: [parent + "/**/project"]), ProfileWhenClause(path: ["~/project"]),
    ]
    for (index, clause) in clauses.enumerated() {
      let profile = ProfileDeclaration(name: "p", when: [clause], components: [])
      let home = index == 2 ? tree.checkoutRoot.deletingLastPathComponent() : f.home
      #expect(
        try ProfileMatcher.match(profile, in: tree, homeDirectory: home).matched,
        "path \(canonical), clause \(index)")
    }
    let orProfile = ProfileDeclaration(
      name: "p", when: [.init(path: ["/no/match"]), .init(path: [canonical])], components: [])
    #expect(try ProfileMatcher.match(orProfile, in: tree, homeDirectory: f.home).matched)
  }

  @Test func linkedCheckoutMatchesBothRootsAndRejectsConflictingOverlay() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    try FixtureGit.run(f.project, ["commit", "--allow-empty", "-m", "fixture"])
    let linked = f.root.appendingPathComponent("linked")
    try FixtureGit.run(f.project, ["worktree", "add", "--detach", linked.path])
    let tree = try GitWorktreeResolver(checkoutRoot: linked)
    for path in [tree.primaryRoot.path, tree.checkoutRoot.path] {
      let positive = ProfileDeclaration(name: "p", when: [.init(path: [path])], components: [])
      let negative = ProfileDeclaration(
        name: "p", when: [.init(path: ["**"], not: .init(path: [path]))], components: [])
      #expect(try ProfileMatcher.match(positive, in: tree, homeDirectory: f.home).matched)
      #expect(try !ProfileMatcher.match(negative, in: tree, homeDirectory: f.home).matched)
    }
    try f.write("version: 1\n", at: f.project.appendingPathComponent(".agent/agents.local.yaml"))
    try f.write("version: 1\n", at: linked.appendingPathComponent(".agent/agents.local.yaml"))
    var env = f.environment
    env.projectDirectory = linked
    #expect(throws: CoreError.self) { try UpdateOperations.restore(environment: env) }
  }

  @Test func trackedLocalOverlayAndBrokenBacklinkAreRejected() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let store = StateStore(scope: .project, environment: f.environment)
    try f.write("version: 1\n", at: store.localDeclarationURL)
    try FixtureGit.run(f.project, ["add", ".agent/agents.local.yaml"])
    #expect(throws: CoreError.self) { try UpdateOperations.restore(environment: f.environment) }
    try FixtureGit.run(f.project, ["commit", "-m", "fixture"])
    let linked = f.root.appendingPathComponent("linked")
    try FixtureGit.run(f.project, ["worktree", "add", "--detach", linked.path])
    let marker = try String(contentsOf: linked.appendingPathComponent(".git"), encoding: .utf8)
    let admin = URL(
      fileURLWithPath: marker.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(
        of: "gitdir: ", with: ""))
    try f.write(
      f.project.appendingPathComponent(".git").path + "\n",
      at: admin.appendingPathComponent("gitdir"))
    #expect(throws: CoreError.self) { try GitWorktreeResolver(checkoutRoot: linked) }
  }

  @Test(arguments: [false, true]) func profileCollisionsFailInEitherOrder(_ reversed: Bool) throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let a =
      "a: {when: {path: ['**']}, components: [{kind: plugin, mode: host, name: demo, pluginId: demo@work, agents: [cursor]}]}"
    let b =
      "b: {when: {path: ['**']}, components: [{kind: plugin, mode: host, name: demo, pluginId: demo@work, agents: [cursor], enabled: false}]}"
    try f.declare("profiles: {\(reversed ? b + ", " + a : a + ", " + b)}", scope: .user)
    #expect(try UpdateOperations.explain(environment: f.environment).conflicts.count == 1)
    #expect(throws: (any Error).self) { try UpdateOperations.restore(environment: f.environment) }
  }

  @Test(arguments: ["work", "*"]) func localDisableProfilesSuppressesMatchingProfile(
    _ disabled: String
  ) throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    try f.declare(
      "profiles: {work: {when: {path: ['**']}, components: [{kind: plugin, mode: host, name: demo, pluginId: demo@work, agents: [cursor]}]}}",
      scope: .user)
    let store = StateStore(scope: .project, environment: f.environment)
    try f.write("version: 1\ndisableProfiles: ['\(disabled)']\n", at: store.localDeclarationURL)
    let report = try UpdateOperations.explain(environment: f.environment)
    #expect(report.profiles.first?.disabled == true)
    #expect(report.components.isEmpty)
  }

  @Test func localContradictionWithRepositoryFails() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    try f.declare(
      "components: [{kind: plugin, mode: host, name: demo, pluginId: demo@work, agents: [cursor]}]")
    let store = StateStore(scope: .project, environment: f.environment)
    try f.write(
      "version: 1\ncomponents: [{kind: plugin, mode: host, name: demo, pluginId: demo@work, agents: [cursor], enabled: false}]\n",
      at: store.localDeclarationURL)
    #expect(!((try UpdateOperations.explain(environment: f.environment)).conflicts.isEmpty))
    #expect(throws: (any Error).self) { try UpdateOperations.restore(environment: f.environment) }
  }
}

extension PersonalOverlaySDTTests {
  @Test func sharedOwnersRetainRepositoryAgentAfterProfileRetirement() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    try f.skill(
      path: f.root.appendingPathComponent("pack/skills/demo"), name: "demo", description: "demo")
    try f.declare(
      "sources: {pack: {path: ../pack}}\ncomponents: [{kind: skills, source: pack, select: [demo], agents: [codex], mode: copy}]"
    )
    try f.declare(
      "sources: {pack: {path: ../../pack}}\nprofiles: {work: {when: {path: ['**']}, components: [{kind: skills, source: pack, select: [demo], agents: [codex, claude-code], mode: copy}]}}",
      scope: .user)
    _ = try UpdateOperations.withPreparedUpdate(environment: env) { try $0.apply() }
    let report = try UpdateOperations.explain(environment: env)
    #expect(
      report.components.contains {
        $0.agents.contains(.codex) && Set($0.owners) == [.repository, .personal]
      })
    let codex = f.project.appendingPathComponent(".agents/skills/demo/SKILL.md")
    let claude = f.project.appendingPathComponent(".claude/skills/demo/SKILL.md")
    #expect(FileManager.default.fileExists(atPath: codex.path))
    #expect(FileManager.default.fileExists(atPath: claude.path))
    try f.declare("profiles: {}", scope: .user)
    _ = try UpdateOperations.restore(environment: env)
    #expect(FileManager.default.fileExists(atPath: codex.path))
    #expect(!FileManager.default.fileExists(atPath: claude.path))
    #expect(try store.readCheckoutState()?.deploymentOwners.values.contains([.repository]) == true)
  }

  @Test func localOverridesConflictingProfile() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    try f.declare(
      "profiles: {work: {when: {path: ['**']}, components: [{kind: plugin, mode: host, name: demo, pluginId: demo@work, agents: [cursor], enabled: false}]}}",
      scope: .user)
    let store = StateStore(scope: .project, environment: f.environment)
    try f.write(
      "version: 1\ncomponents: [{kind: plugin, mode: host, name: demo, pluginId: demo@work, agents: [cursor]}]\n",
      at: store.localDeclarationURL)
    let report = try UpdateOperations.explain(environment: f.environment)
    #expect(report.conflicts.isEmpty)
    #expect(report.components.contains { $0.provenance.contains("overriddenByLocal") })
    _ = try UpdateOperations.restore(environment: f.environment)
  }

  @Test func profileDefersOnlyOverlappingAgentToRepository() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    try f.skill(
      path: f.root.appendingPathComponent("first/skills/demo"), name: "demo", description: "repo")
    try f.skill(
      path: f.root.appendingPathComponent("second/skills/demo"), name: "demo",
      description: "personal")
    try f.declare(
      "sources: {repo: {path: ../first}}\ncomponents: [{kind: skills, source: repo, select: [demo], agents: [codex], mode: copy}]"
    )
    try f.declare(
      "sources: {personal: {path: ../../second}}\nprofiles: {work: {when: {path: ['**']}, components: [{kind: skills, source: personal, select: [demo], agents: [codex, claude-code], mode: copy}]}}",
      scope: .user)
    let report = try UpdateOperations.explain(environment: f.environment)
    #expect(report.conflicts.isEmpty)
    #expect(
      report.components.contains {
        $0.agents.contains(.codex) && $0.provenance.contains("deferredToRepo")
      })
    #expect(
      report.components.contains {
        $0.agents.contains(.claudeCode) && $0.owners.contains(.personal)
      })
    _ = try UpdateOperations.withPreparedUpdate(environment: f.environment) { try $0.apply() }
    #expect(
      try String(
        contentsOf: f.project.appendingPathComponent(".agents/skills/demo/SKILL.md"),
        encoding: .utf8
      ).contains("repo"))
    #expect(
      try String(
        contentsOf: f.project.appendingPathComponent(".claude/skills/demo/SKILL.md"),
        encoding: .utf8
      ).contains("personal"))
  }

  @Test(arguments: [false, true]) func bundleReceiptRetiresWithoutSourceOrCache(_ edited: Bool)
    throws
  {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let source = f.root.appendingPathComponent("pack/review")
    try f.write("{}", at: source.appendingPathComponent("plugin.json"))
    try f.declare(
      "sources: {pack: {path: ../../pack}}\nprofiles: {work: {when: {path: ['**']}, components: [{kind: plugin, mode: host, name: review, source: pack, path: review, agents: [antigravity]}]}}",
      scope: .user)
    _ = try UpdateOperations.restore(environment: env)
    let installed = f.project.appendingPathComponent(".agents/local-plugins/review")
    if edited { try f.write("user", at: installed.appendingPathComponent("user.txt")) }
    try FileManager.default.removeItem(at: source)
    let cache = AcquisitionCache(environment: env)
    _ = try cache.apply(cache.preview(.clean))
    try f.declare("profiles: {}", scope: .user)
    let result = try UpdateOperations.restore(environment: env)
    #expect(FileManager.default.fileExists(atPath: installed.path) == edited)
    #expect(result.report.driftedOrphans.isEmpty == !edited)
    if edited {
      #expect(
        try String(contentsOf: installed.appendingPathComponent("user.txt"), encoding: .utf8)
          == "user")
    }
    let manifest = f.project.appendingPathComponent(".agents/plugins.json")
    if !edited && FileManager.default.fileExists(atPath: manifest.path) {
      #expect(!String(decoding: try Data(contentsOf: manifest), as: UTF8.self).contains("review"))
    }
  }

  @Test func metadataOnDeployedAndSourceBundlesDoesNotCauseDrift() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let source = f.root.appendingPathComponent("pack/review")
    try f.write("{}", at: source.appendingPathComponent("plugin.json"))
    let store = StateStore(scope: .project, environment: f.environment)
    try f.write(
      "version: 1\nsources: {pack: {path: ../pack}}\ncomponents: [{kind: plugin, mode: host, name: review, source: pack, path: review, agents: [antigravity]}]\n",
      at: store.localDeclarationURL)
    _ = try UpdateOperations.restore(environment: f.environment)
    let installed = f.project.appendingPathComponent(".agents/local-plugins/review")
    for directory in [source, installed] {
      try f.write("junk", at: directory.appendingPathComponent(".DS_Store"))
      try f.write("junk", at: directory.appendingPathComponent("._meta"))
    }
    #expect(try !UpdateOperations.preview(.restore(), environment: f.environment).hasChanges)
  }

  @Test func offlineBlocksRemoteHostCommandsAndAllowsLocalBundle() async throws {
    let f = try HostPluginFixture()
    try f.declare(
      "components: [{kind: plugin, name: remote, agents: [claude-code], pluginId: remote@work, marketplace: org/repo}, {kind: plugin, mode: host, name: local, agents: [antigravity], source: '.', path: live}]"
    )
    try f.write("{}", at: f.project.appendingPathComponent("live/plugin.json"))
    let previews = try HostPluginExecutor.preview(offline: true, environment: f.environment)
    #expect(
      previews.contains { $0.status.diagnostic?.contains("Offline") == true && $0.commands.isEmpty }
    )
    let runner = RecordingHostRunner { _, _ in .failed }
    let results = try await HostPluginExecutor.sync(
      apply: true, offline: true, environment: f.environment, runner: runner)
    #expect(results.contains { $0.status.agent == .claudeCode && $0.outcome == .unsupported })
    #expect(results.contains { $0.status.agent == .antigravity && $0.status.drift == .current })
    #expect(await runner.calls.isEmpty)
  }
}

extension PersonalOverlaySDTTests {
  @Test func linkedLocalSkillEditPreservesCommentAndUserAlias() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    try FixtureGit.run(f.project, ["commit", "--allow-empty", "-m", "fixture"])
    let linked = f.root.appendingPathComponent("linked")
    try FixtureGit.run(f.project, ["worktree", "add", "--detach", linked.path])
    try f.skill(
      path: f.root.appendingPathComponent("pack/skills/demo"), name: "demo", description: "demo")
    try f.declare("sources: {pack: {path: ../../pack}}", scope: .user)
    let primary = StateStore(scope: .project, environment: f.environment)
    try f.write("version: 1\n# retain comment\n", at: primary.localDeclarationURL)
    var env = f.environment
    env.projectDirectory = linked
    let result = try SkillOperations.add(
      .init(source: "pack", agents: [.codex], skillNames: ["demo"], mode: .copy, environment: env),
      localOverlay: true)
    #expect(result.editedPath?.path == primary.localDeclarationURL.path)
    let text = try String(contentsOf: primary.localDeclarationURL, encoding: .utf8)
    #expect(text.contains("# retain comment"))
    #expect(!text.contains("sources:"))
    #expect(
      !FileManager.default.fileExists(
        atPath: linked.appendingPathComponent(".agent/agents.local.yaml").path))
    #expect(throws: CoreError.self) {
      try SkillOperations.add(
        .init(
          source: "pack", agents: [.codex], skillNames: ["demo"], scope: .user, mode: .copy,
          environment: env), localOverlay: true)
    }
  }

  @Test func claudePersonalScopeDefaultsLocalAndRejectsProject() async throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let request = HostPluginAddRequest(
      selector: .marketplace(pluginId: "demo@work"), agents: [.claudeCode], sync: false)
    let result = try await HostPluginExecutor.add(
      request, environment: f.environment, localOverlay: true)
    #expect(result.declaration.claudeScope == .local)
    let store = StateStore(scope: .project, environment: f.environment)
    let local = try String(contentsOf: store.localDeclarationURL, encoding: .utf8)
    let document = try DeclarationDocument(
      bytes: Array(local.utf8), identity: .init(store.localDeclarationURL.path), role: .localOverlay
    )
    let declaration = try ManifestProjection.declaration(of: document, environment: f.environment)
    guard case .plugin(.host(let plugin)) = declaration.components.first else {
      Issue.record("Expected the local host plugin declaration")
      return
    }
    #expect(plugin.claudeScope == .local)
    let invalid = HostPluginAddRequest(
      selector: .marketplace(pluginId: "other@work"), agents: [.claudeCode], claudeScope: .project,
      sync: false)
    await #expect(throws: CoreError.self) {
      try await HostPluginExecutor.add(invalid, environment: f.environment, localOverlay: true)
    }
    #expect(try String(contentsOf: store.localDeclarationURL, encoding: .utf8) == local)
  }

  @Test func trackedCodexConfigCannotBeMutatedByPersonalOverlay() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    try f.codexBundle("curated/github/1")
    let config = f.project.appendingPathComponent(".codex/config.toml")
    try f.write("[plugins.\"github@curated\"]\nenabled = true\n", at: config)
    try FixtureGit.run(f.project, ["add", ".codex/config.toml"])
    let before = try Data(contentsOf: config)
    let store = StateStore(scope: .project, environment: f.environment)
    try f.write(
      "version: 1\ncomponents: [{kind: plugin, mode: host, name: github, pluginId: github@curated, agents: [codex], enabled: false}]\n",
      at: store.localDeclarationURL)
    #expect(throws: CoreError.self) { try UpdateOperations.restore(environment: f.environment) }
    #expect(try Data(contentsOf: config) == before)
  }
}

extension PersonalOverlaySDTTests {
  @Test func disabledCodexStillDetectsContentAndAmbiguousCache() throws {
    let f = try HostPluginFixture()
    _ = try f.declareVendorBundle(for: .codex, enabled: false)
    try f.codexBundle("work/review/1")
    let first = try #require(
      HostPluginExecutor.preview(scope: .user, agents: [.codex], environment: f.environment).first)
    #expect(first.status.drift == .content)
    try f.codexBundle("work/review/2")
    let ambiguous = try #require(
      HostPluginExecutor.preview(scope: .user, agents: [.codex], environment: f.environment).first)
    #expect(ambiguous.status.drift == .unverified)
    #expect(
      ambiguous.status.diagnostic
        == "Multiple cached versions exist for this Codex plugin; freshness could not be verified.")
    #expect(ambiguous.commands.isEmpty)
  }

  @Test(arguments: [false, true]) func disabledClaudeRefreshNeverUninstalls(_ converges: Bool)
    async throws
  {
    let f = try HostPluginFixture()
    let source = try f.declareClaudePlugin(selection: .user)
    try f.declare(
      "sources: {pack: {path: ./pack}}\ncomponents: [{kind: plugin, mode: host, name: review, source: pack, path: review, agents: [claude-code], enabled: false}]",
      scope: .user)
    let installed = f.home.appendingPathComponent(".claude/plugins/cache/work/review/1")
    try f.write(
      "{\"name\":\"old\",\"version\":\"1\"}",
      at: installed.appendingPathComponent(".claude-plugin/plugin.json"))
    try f.writeClaudeRows([f.claudeRow(.user, installed: installed, version: "1")])
    let settings = f.home.appendingPathComponent(".claude/settings.json")
    let disabled = #"{"enabledPlugins":{"review@work":false}}"#
    try f.write(disabled, at: settings)
    let runner = RecordingHostRunner { argv, _ in
      do {
        switch argv[2] {
        case "update":
          if converges {
            try FileManager.default.removeItem(at: installed)
            try FileManager.default.copyItem(at: source, to: installed)
          }
        case "disable": try f.write(disabled, at: settings)
        default: return .failed
        }
        return .success
      } catch {
        Issue.record(error)
        return .failed
      }
    }
    let preview = try #require(
      HostPluginExecutor.preview(
        scope: .user, agents: [.claudeCode], offline: true, environment: f.environment
      ).first)
    #expect(preview.status.drift == .content)
    let result = try #require(
      await HostPluginExecutor.sync(
        scope: .user, agents: [.claudeCode], apply: true, offline: true, environment: f.environment,
        runner: runner
      ).first)
    #expect(result.outcome == (converges ? .updated : .failed))
    #expect(result.commandsRun.contains { $0.contains("update") })
    #expect(!result.commandsRun.contains { $0.contains("uninstall") })
    #expect(result.status.effectiveEnabled == false)
    if !converges { #expect(result.diagnostic?.contains("Bump the plugin version") == true) }
  }
}

extension PersonalOverlaySDTTests {
  @Test func sharedSkillPathDefersPersonalDefinitionToRepository() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    try f.skill(
      path: f.root.appendingPathComponent("first/skills/demo"), name: "demo",
      description: "repository")
    try f.skill(
      path: f.root.appendingPathComponent("second/skills/demo"), name: "demo",
      description: "personal")
    try f.declare(
      "sources: {repo: {path: ../first}}\ncomponents: [{kind: skills, source: repo, select: [demo], agents: [codex], mode: copy}]"
    )
    try f.declare(
      "sources: {personal: {path: ../../second}}\nprofiles: {work: {when: {path: ['**']}, components: [{kind: skills, source: personal, select: [demo], agents: [antigravity], mode: copy}]}}",
      scope: .user)
    let plan = try UpdateOperations.explain(environment: f.environment)
    #expect(plan.conflicts.isEmpty)
    #expect(plan.components.contains { $0.provenance.contains("deferredToRepo") })
    #expect(
      !plan.components.contains { $0.agents.contains(.antigravity) && $0.owners == [.personal] })
    _ = try UpdateOperations.withPreparedUpdate(environment: f.environment) { try $0.apply() }
    #expect(
      try String(
        contentsOf: f.project.appendingPathComponent(".agents/skills/demo/SKILL.md"),
        encoding: .utf8
      ).contains("repository"))
  }

  @Test func disabledCodexSyncRefreshesAndRemainsDisabled() async throws {
    let f = try HostPluginFixture()
    let source = try f.declareVendorBundle(for: .codex, enabled: false)
    try f.codexBundle("work/review/1")
    let cached = f.home.appendingPathComponent(".codex/plugins/cache/work/review/1")
    let config = f.home.appendingPathComponent(".codex/config.toml")
    let before = try #require(
      HostPluginExecutor.preview(scope: .user, agents: [.codex], environment: f.environment).first)
    #expect(before.status.drift == .content)
    #expect(before.status.effectiveEnabled == false)
    let runner = RecordingHostRunner { _, _ in
      do {
        try FileManager.default.removeItem(at: cached)
        try FileManager.default.copyItem(at: source, to: cached)
        return .success
      } catch {
        Issue.record(error)
        return .failed
      }
    }
    let result = try #require(
      await HostPluginExecutor.sync(
        scope: .user, agents: [.codex], apply: true, environment: f.environment, runner: runner
      ).first)
    #expect(result.outcome == .updated)
    #expect(result.status.drift == .current)
    #expect(result.status.effectiveEnabled == false)
    #expect(try String(contentsOf: config, encoding: .utf8).contains("enabled = false"))
    #expect(
      try Data(contentsOf: cached.appendingPathComponent(".codex-plugin/plugin.json"))
        == Data(contentsOf: source.appendingPathComponent(".codex-plugin/plugin.json")))
  }

  @Test func disabledCursorDoesNotRefreshStaleBundle() async throws {
    let f = try HostPluginFixture()
    try f.declare(
      "components: [{kind: plugin, mode: host, name: local, source: '.', path: bundle, enabled: false, agents: [cursor]}]",
      scope: .user)
    try f.write(
      "{\"name\":\"review\"}",
      at: f.home.appendingPathComponent(".agents/bundle/.cursor-plugin/plugin.json"))
    let preview = try #require(
      HostPluginExecutor.preview(scope: .user, agents: [.cursor], environment: f.environment).first)
    #expect(preview.fileChanges.isEmpty)
    #expect(preview.commands.isEmpty)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try #require(
      await HostPluginExecutor.sync(
        scope: .user, agents: [.cursor], apply: true, environment: f.environment, runner: runner
      ).first)
    #expect(result.outcome == .unchanged)
    #expect(result.status.installed == false)
    #expect(await runner.calls.isEmpty)
    #expect(
      !FileManager.default.fileExists(
        atPath: f.home.appendingPathComponent(".cursor/plugins/local/review").path))
  }
}

extension PersonalOverlaySDTTests {
  @Test func inheritedGitHookEnvironmentCannotHijackWorktree() throws {
    let marker = "AGENTS_SDT_HOOK_CHECKOUT"
    if let checkout = ProcessInfo.processInfo.environment[marker] {
      let tree = try GitWorktreeResolver(checkoutRoot: URL(fileURLWithPath: checkout))
      #expect(tree.checkoutRoot.path == PathSafety.realPath(checkout))
      #expect(tree.primaryRoot.path == PathSafety.realPath(checkout))
      return
    }
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let other = f.root.appendingPathComponent("other")
    try FixtureGit.initialize(other)
    let scratch = f.root.appendingPathComponent("swiftpm-scratch")
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    let original = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
      .appendingPathComponent(".build")
    for name in try FileManager.default.contentsOfDirectory(atPath: original.path)
    where !name.contains("lock") {
      try FileManager.default.createSymbolicLink(
        at: scratch.appendingPathComponent(name),
        withDestinationURL: original.appendingPathComponent(name))
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = [
      "swift", "test", "--disable-sandbox", "--skip-build", "--scratch-path", scratch.path,
      "--filter", "PersonalOverlaySDTTests.inheritedGitHookEnvironmentCannotHijackWorktree",
    ]
    var environment = ProcessInfo.processInfo.environment
    environment[marker] = f.project.path
    environment["GIT_DIR"] = other.appendingPathComponent(".git").path
    environment["GIT_WORK_TREE"] = other.path
    environment["GIT_COMMON_DIR"] = other.appendingPathComponent(".git").path
    process.environment = environment
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    #expect(process.terminationStatus == 0, "Child output: \(text)")
    #expect(text.contains("Test run with 1 test"), "Child output: \(text)")
  }
}
