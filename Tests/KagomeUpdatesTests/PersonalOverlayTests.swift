import Foundation
import KagomeCore
import KagomeSkills
import StateTestSupport
import Testing

@testable import KagomeUpdates

@Suite(.functionalFileSystem)
struct PersonalOverlayTests {
  @Test func noOpAndPersonalRetirement() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    _ = try UpdateOperations.restore(environment: env)
    #expect(!FileManager.default.fileExists(atPath: store.stateDirectory.path))
    try f.skill(
      path: f.root.appendingPathComponent("pack/skills/demo"), name: "demo", description: "A skill")
    try f.write(
      """
      version: 1
      sources: {pack: {path: ../pack}}
      components: [{kind: skills, source: pack, select: [demo], agents: [codex], mode: copy}]
      """, at: store.localDeclarationURL)
    _ = try UpdateOperations.restore(environment: env, offline: true)
    #expect(!FileManager.default.fileExists(atPath: store.resolvedURL.path))
    #expect(!FileManager.default.fileExists(atPath: store.declarationURL.path))
    let state = try #require(try store.readCheckoutState())
    #expect(state.version == 1)
    #expect(state.deploymentOwners.values.first == [.personal])
    let installed = try #require(try SkillOperations.listManaged(environment: env).first)
    #expect(installed.isInstalled)
    try FileManager.default.removeItem(at: store.localDeclarationURL)
    _ = try UpdateOperations.restore(environment: env, pure: true)
    #expect(FileManager.default.fileExists(atPath: installed.path))
    _ = try UpdateOperations.restore(environment: env)
    #expect(!FileManager.default.fileExists(atPath: installed.path))
  }

  @Test func profileConflictAndLocalResolution() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    try f.declare(
      """
      profiles:
        a:
          when: {path: ["**"]}
          components: [{kind: plugin, mode: host, name: demo, pluginId: demo@work, agents: [cursor]}]
        b:
          when: {path: ["**"]}
          components: [{kind: plugin, mode: host, name: demo, pluginId: demo@work, agents: [cursor], enabled: false}]
      """, scope: .user)
    #expect(try UpdateOperations.explain(environment: env).conflicts.count == 1)
    #expect(throws: (any Error).self) { try UpdateOperations.restore(environment: env) }
    let store = StateStore(scope: .project, environment: env)
    try f.write(
      """
      version: 1
      components: [{kind: plugin, mode: host, name: demo, pluginId: demo@work, agents: [cursor]}]
      """, at: store.localDeclarationURL)
    let report = try UpdateOperations.explain(environment: env)
    #expect(report.components.first?.provenance.contains("overriddenByLocal") == true)
    #expect(report.conflicts.isEmpty)
    _ = try UpdateOperations.restore(environment: env)
    #expect(
      try HostPluginExecutor.inspect(agents: [.cursor], environment: env).first?.drift == .current)
  }
}

extension PersonalOverlayTests {
  @Test func lockPurityAndLocalSkillEdit() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    try f.skill(
      path: f.root.appendingPathComponent("pack/skills/demo"), name: "demo", description: "A skill")
    try f.declare("sources: {pack: {path: ../pack}}")
    try f.write(
      "version: 1\n# preserve me\ndisableProfiles: ['*']\n", at: store.localDeclarationURL)
    _ = try UpdateOperations.withPreparedUpdate(environment: env) { try $0.apply() }
    let lock = try Data(contentsOf: store.resolvedURL)
    let result = try SkillOperations.add(
      .init(source: "pack", agents: [.codex], skillNames: ["demo"], mode: .copy, environment: env),
      localOverlay: true)
    #expect(result.editedPath?.lastPathComponent == "facet.local.yaml")
    let text = try String(contentsOf: store.localDeclarationURL, encoding: .utf8)
    #expect(text.contains("# preserve me"))
    #expect(!text.contains("sources:"))
    #expect(try Data(contentsOf: store.resolvedURL) == lock)
    _ = try UpdateOperations.withPreparedUpdate(environment: env) { try $0.apply() }
    #expect(try Data(contentsOf: store.resolvedURL) == lock)
    try SkillOperations.remove(skillNames: ["demo"], environment: env, localOverlay: true)
    #expect(try SkillOperations.listManaged(environment: env).isEmpty)
  }

  @Test(arguments: [true, false]) func receiptRetirement(_ drift: Bool) throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    try f.write(
      """
      version: 1
      sources: {pack: {path: ../pack}}
      components: [{kind: plugin, mode: host, name: review, source: pack, path: review, agents: [antigravity]}]
      """, at: store.localDeclarationURL)
    let source = f.root.appendingPathComponent("pack/review")
    try f.write("{}", at: source.appendingPathComponent("plugin.json"))
    try f.write("junk", at: source.appendingPathComponent(".DS_Store"))
    try f.write(String(repeating: "A", count: 128000), at: source.appendingPathComponent("data"))
    _ = try UpdateOperations.restore(environment: env)
    let copy = f.project.appendingPathComponent(".agents/local-plugins/review")
    #expect(!FileManager.default.fileExists(atPath: copy.appendingPathComponent(".DS_Store").path))
    #expect(try Data(contentsOf: store.installedStateURL).count < 10000)
    #expect(try store.readCheckoutState()?.bundles.count == 1)
    try f.write("junk", at: copy.appendingPathComponent("Thumbs.db"))
    #expect(try !UpdateOperations.preview(.restore(), environment: env).hasChanges)
    if drift { try f.write("user", at: copy.appendingPathComponent("my-file")) }
    try FileManager.default.removeItem(at: source)
    try FileManager.default.removeItem(at: store.localDeclarationURL)
    let cache = AcquisitionCache(environment: env)
    _ = try cache.apply(cache.preview(.clean))
    let retired = try UpdateOperations.restore(environment: env)
    #expect(FileManager.default.fileExists(atPath: copy.path) == drift)
    #expect(retired.report.driftedOrphans.isEmpty == !drift)
  }

  @Test func staticCodexToggleAndTrackedGuard() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    try f.codexBundle("curated/github/1")
    let config = f.project.appendingPathComponent(".codex/config.toml")
    try f.write(
      """
      version: 1
      components: [{kind: plugin, mode: host, name: github, pluginId: github@curated, agents: [codex], enabled: false}]
      """, at: store.localDeclarationURL)
    try f.write("[plugins.\"github@curated\"]\nenabled = true\n", at: config)
    try FixtureGit.run(f.project, ["add", ".codex/config.toml"])
    #expect(throws: (any Error).self) { try UpdateOperations.restore(environment: env) }
    try FixtureGit.run(f.project, ["rm", "--cached", ".codex/config.toml"])
    _ = try UpdateOperations.restore(environment: env, offline: true)
    #expect(try String(contentsOf: config, encoding: .utf8).contains("false"))
    try FileManager.default.removeItem(at: store.localDeclarationURL)
    _ = try UpdateOperations.restore(environment: env)
    #expect(try String(contentsOf: config, encoding: .utf8).contains("true"))
  }
}

extension PersonalOverlayTests {
  @Test func sharedOwnershipAndDoctor() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    try f.skill(
      path: f.root.appendingPathComponent("pack/skills/demo"), name: "demo", description: "A skill")
    let declaration =
      "components: [{kind: skills, source: pack, select: [demo], agents: [codex], mode: copy}]"
    try f.declare("sources: {pack: {path: ../pack}}\n" + declaration)
    try f.write("version: 1\n" + declaration, at: store.localDeclarationURL)
    _ = try UpdateOperations.withPreparedUpdate(environment: env) { try $0.apply() }
    let both: Set<LayerOwner> = [.personal, .repository]
    #expect(try store.readCheckoutState()?.deploymentOwners.values.first == both)
    _ = try UpdateOperations.restore(environment: env, pure: true)
    #expect(try store.readCheckoutState()?.deploymentOwners.values.first == both)
    try FileManager.default.removeItem(at: store.localDeclarationURL)
    _ = try UpdateOperations.restore(environment: env)
    #expect(try store.readCheckoutState()?.deploymentOwners.values.first == [.repository])
    try f.write("version: 1\n" + declaration, at: store.localDeclarationURL)
    try f.declare("sources: {pack: {path: ../pack}}")
    _ = try UpdateOperations.withPreparedUpdate(environment: env) { try $0.apply() }
    #expect(try store.readCheckoutState()?.deploymentOwners.values.first == [.personal])
    let installed = try #require(try SkillOperations.listManaged(environment: env).first)
    try f.write("user", at: URL(fileURLWithPath: installed.path).appendingPathComponent("user"))
    let doctor = try ScopeAuditOperations.audit(environment: env)
    #expect(doctor.overlay?.warnings.contains { $0.contains("Personal deployment") } == true)
    #expect(doctor.overlay?.warnings.contains { $0.contains("facet.local.yaml") } == true)
    #expect(
      try ScopeAuditOperations.audit(environment: env, pure: true).overlay?.warnings.isEmpty == true
    )
  }

  @Test func linkedLocalEditUsesPrimaryAndCheckoutState() async throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    try FixtureGit.run(f.project, ["commit", "--allow-empty", "-m", "fixture"])
    let linked = f.root.appendingPathComponent("linked")
    try FixtureGit.run(f.project, ["worktree", "add", "--detach", linked.path])
    var env = f.environment
    env.projectDirectory = linked
    let result = try await HostPluginExecutor.add(
      .init(selector: .marketplace(pluginId: "demo@team"), agents: [.cursor]), environment: env,
      localOverlay: true)
    #expect(result.ok)
    let primary = StateStore(scope: .project, environment: f.environment)
    let store = StateStore(scope: .project, environment: env)
    #expect(try Data(contentsOf: primary.localDeclarationURL).count > 0)
    #expect(!FileManager.default.fileExists(atPath: store.localDeclarationURL.path))
    #expect(!FileManager.default.fileExists(atPath: store.resolvedURL.path))
    #expect(try store.readCheckoutState()?.deploymentOwners.values.first == [.personal])
    #expect(try primary.readCheckoutState() == nil)
    let report = try UpdateOperations.explain(environment: env)
    #expect(report.primaryRoot?.path == PathSafety.realPath(f.project.path))
    _ = try await HostPluginExecutor.remove(
      .init(target: "demo", cleanup: .uninstall), environment: env, localOverlay: true)
    #expect(try store.readCheckoutState()?.deploymentOwners.isEmpty == true)
  }
}

extension PersonalOverlayTests {
  @Test(arguments: [false, true])
  func userRelativeProfileBundleInstallsAndRetires(profileSource: Bool) throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    try f.write("{}", at: f.root.appendingPathComponent("pack/review/plugin.json"))
    let source = "sources: {pack: {path: ../../../pack}}"
    try f.declare(
      """
      \(profileSource ? "" : source)
      profiles:
        work:
          when: {path: ["**"]}
          \(profileSource ? source : "")
          components: [{kind: plugin, mode: host, name: review, source: pack, path: review, agents: [antigravity]}]
      """, scope: .user)
    let destination = f.project.appendingPathComponent(".agents/local-plugins/review")
    _ = try UpdateOperations.restore(environment: env)
    #expect(
      try String(contentsOf: destination.appendingPathComponent("plugin.json"), encoding: .utf8)
        == "{}")
    let previews = try HostPluginExecutor.preview(agents: [.antigravity], environment: env)
    #expect(previews.first?.status.drift == .current)
    try f.declare("profiles: {}", scope: .user)
    _ = try UpdateOperations.restore(environment: env)
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    #expect(!FileManager.default.fileExists(atPath: store.resolvedURL.path))
    #expect(!FileManager.default.fileExists(atPath: store.localDeclarationURL.path))
  }

  @Test func linkedOverlayPreservesPrimaryAndCheckoutRoots() async throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    try FixtureGit.run(f.project, ["commit", "--allow-empty", "-m", "fixture"])
    let linked = f.root.appendingPathComponent("linked")
    try FixtureGit.run(f.project, ["worktree", "add", "--detach", linked.path])
    var env = f.environment
    env.projectDirectory = linked
    let primary = StateStore(scope: .project, environment: f.environment)
    try f.write("{}", at: f.project.appendingPathComponent("pack/review/plugin.json"))
    try f.write("{}", at: linked.appendingPathComponent("checkout/plugin.json"))
    try f.write(
      """
      version: 1
      sources: {pack: {path: ./pack}}
      components: [{kind: plugin, mode: host, name: review, source: pack, path: review, agents: [antigravity]}]
      """, at: primary.localDeclarationURL)
    _ = try UpdateOperations.restore(environment: env)
    #expect(
      FileManager.default.fileExists(
        atPath: linked.appendingPathComponent(".agents/local-plugins/review/plugin.json").path))
    let added = try await HostPluginExecutor.add(
      .init(
        selector: .bundle(source: ".", path: "checkout"), agents: [.antigravity], name: "checkout"),
      environment: env, localOverlay: true)
    #expect(added.ok)
    let status = try HostPluginExecutor.inspect(
      agents: [.antigravity], environment: env, includeUnmanaged: false)
    #expect(status.count == 2)
    #expect(status.allSatisfy { $0.drift == .current })
    let authored = try String(contentsOf: primary.localDeclarationURL, encoding: .utf8)
    #expect(authored.contains("path: ./pack"))
    #expect(!authored.contains(f.root.path))
  }
}

extension PersonalOverlayTests {
  @Test func localEditKeepsUserAndProjectAliasesWithIdenticalSpellingDistinct() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    let user = StateStore(scope: .user, environment: env)
    try f.declare("sources: {shared: {path: ./pack}}", scope: .user)
    try f.declare("sources: {repo: {path: ./pack}}")
    try f.skill(
      path: user.configDirectory.appendingPathComponent("pack/skills/demo"), name: "demo",
      description: "User skill")
    try f.write("{}", at: f.project.appendingPathComponent("pack/review/plugin.json"))
    try f.write(
      """
      version: 1
      components: [{kind: plugin, mode: host, name: review, source: repo, path: review, agents: [antigravity]}]
      """, at: store.localDeclarationURL)
    _ = try SkillOperations.add(
      .init(
        source: "shared", agents: [.codex], skillNames: ["demo"], mode: .copy, environment: env),
      localOverlay: true)
    _ = try UpdateOperations.restore(environment: env)
    let skills = try SkillOperations.listManaged(environment: env)
    #expect(skills.first?.isInstalled == true)
    let statuses = try HostPluginExecutor.inspect(
      agents: [.antigravity], environment: env, includeUnmanaged: false)
    #expect(statuses.first?.drift == .current)
    let authored = try String(contentsOf: store.localDeclarationURL, encoding: .utf8)
    #expect(!authored.contains("sources:"))
    #expect(!authored.contains(f.root.path))
    try SkillOperations.remove(skillNames: ["demo"], environment: env, localOverlay: true)
    #expect(try SkillOperations.listManaged(environment: env).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: store.resolvedURL.path))
  }
}
