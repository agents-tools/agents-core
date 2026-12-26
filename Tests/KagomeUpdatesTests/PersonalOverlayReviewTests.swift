import Foundation
import KagomeCore
import KagomeManifest
import KagomeSkills
import StateTestSupport
import Testing

@testable import KagomeUpdates

@Suite(.functionalFileSystem)
struct PersonalOverlayReviewTests {
  @Test func coldLockIsNeverAnEmptyCheckout() throws {
    let f = try HostPluginFixture()
    let store = StateStore(scope: .project, environment: f.environment)
    #expect(try ScopeAdmission.hasNoCheckoutState(StatePrecondition(store: store), store: store))
    try f.write("{}", at: store.resolvedURL)
    #expect(try !ScopeAdmission.hasNoCheckoutState(StatePrecondition(store: store), store: store))
    #expect(throws: CoreError.missingDeclaration(store.declarationURL.path)) {
      try UpdateOperations.restore(environment: f.environment)
    }
  }

  @Test func checkoutAliasUsesPhysicalTrackedTarget() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let alias = f.root.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: f.project)
    let resolver = try GitWorktreeResolver(checkoutRoot: alias)
    #expect(try resolver.relativeTarget(f.home.appendingPathComponent(".claude.json")) == nil)
    #expect(
      try resolver.relativeTarget(alias.appendingPathComponent("missing/leaf")) == "missing/leaf")
    var env = f.environment
    env.projectDirectory = alias
    let store = StateStore(scope: .project, environment: env)
    try f.write(
      "version: 1\nsources: {mine: {path: ../pack}}\ncomponents: [{kind: skills, source: mine, select: [demo], agents: [codex], mode: copy}]",
      at: store.localDeclarationURL)
    try f.skill(
      path: f.root.appendingPathComponent("pack/skills/demo"), name: "demo", description: "My skill"
    )
    _ = try UpdateOperations.restore(environment: env)
    let path = ".agents/skills/demo"
    try FixtureGit.run(f.project, ["add", "-f", path])
    let report = try UpdateOperations.explain(environment: env)
    #expect(report.conflicts.contains { $0.contains("Git-tracked target: " + path) })
  }

  @Test func wildcardOwnersAreConcrete() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    for name in ["repo", "mine"] {
      try f.skill(
        path: f.root.appendingPathComponent("\(name)/skills/\(name)"), name: name,
        description: "A skill")
    }
    try f.declare(
      "sources: {repo: {path: ../repo}}\ncomponents: [{kind: skills, source: repo, select: all, agents: [codex], mode: copy}]"
    )
    try f.write(
      "version: 1\nsources: {mine: {path: ../mine}}\ncomponents: [{kind: skills, source: mine, select: all, agents: [codex], mode: copy}]",
      at: store.localDeclarationURL)
    _ = try UpdateOperations.withPreparedUpdate(environment: env) { try $0.apply() }
    let state = try #require(try store.readCheckoutState())
    #expect(state.deploymentOwners.count == 2)
    for d in state.appliedLedger.deployments {
      let component = try #require(d.owners.first)
      let name = state.appliedLedger.components[component]?.name
      #expect(state.deploymentOwners[d.id] == (name == "repo" ? [.repository] : [.personal]))
    }
    try f.skill(
      path: f.root.appendingPathComponent("mine/skills/repo"), name: "repo", description: "Other")
    #expect(try !UpdateOperations.explain(environment: env).conflicts.isEmpty)
  }

  @Test func repoWildcardCannotGrantPersonalSkillTrackedWrites() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    for name in ["repo", "mine"] {
      try f.skill(
        path: f.root.appendingPathComponent("\(name)/skills/\(name)"), name: name,
        description: "A skill")
    }
    try f.declare(
      "sources: {repo: {path: ../repo}}\ncomponents: [{kind: skills, source: repo, select: all, agents: [codex], mode: copy}]"
    )
    try f.write(
      "version: 1\nsources: {mine: {path: ../mine}}\ncomponents: [{kind: skills, source: mine, select: [mine], agents: [codex], mode: copy}]",
      at: store.localDeclarationURL)
    _ = try UpdateOperations.withPreparedUpdate(environment: env) { try $0.apply() }
    try FixtureGit.run(f.project, ["add", "-f", ".agents/skills/mine"])
    try FileManager.default.removeItem(at: store.localDeclarationURL)
    #expect(throws: CoreError.self) { try UpdateOperations.restore(environment: env) }
    #expect(
      FileManager.default.fileExists(
        atPath: f.project.appendingPathComponent(".agents/skills/mine/SKILL.md").path))
  }

  @Test func profileWildcardYieldsOnlyConcreteOverlap() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    try f.skill(
      path: f.root.appendingPathComponent("repo/skills/shared"), name: "shared", description: "Repo"
    )
    for name in ["shared", "extra"] {
      try f.skill(
        path: f.root.appendingPathComponent("mine/skills/" + name), name: name,
        description: "Personal")
    }
    try f.declare(
      "sources: {repo: {path: ../repo}}\ncomponents: [{kind: skills, source: repo, select: [shared], agents: [codex], mode: copy}]"
    )
    try f.declare(
      """
      sources: {mine: {path: ../../../mine}}
      profiles:
        work:
          when: {path: ['**']}
          components: [{kind: skills, source: mine, select: all, agents: [codex], mode: copy}]
      """, scope: .user)
    let report = try UpdateOperations.explain(environment: env)
    #expect(
      report.components.first { $0.name == "shared" }?.provenance.contains("deferredToRepo") == true
    )
    _ = try UpdateOperations.withPreparedUpdate(environment: env) { try $0.apply() }
    let state = try #require(try store.readCheckoutState())
    #expect(state.deploymentOwners.values.contains([.personal]))
    #expect(state.deploymentOwners.values.contains([.repository]))
    #expect(try store.readLedger().components.values.map(\.name) == ["shared"])
  }

  @Test func sharedRouteKeepsAdditionalRecipients() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    try f.skill(
      path: f.root.appendingPathComponent("pack/skills/demo"), name: "demo", description: "A skill")
    try f.declare(
      "sources: {pack: {path: ../pack}}\ncomponents: [{kind: skills, source: pack, select: [demo], agents: [codex], mode: copy}]"
    )
    try f.write(
      "version: 1\ncomponents: [{kind: skills, source: pack, select: [demo], agents: [cursor], mode: copy}]",
      at: store.localDeclarationURL)
    _ = try UpdateOperations.withPreparedUpdate(environment: env) { try $0.apply() }
    let state = try #require(try store.readCheckoutState())
    #expect(Set(state.appliedLedger.deployments.flatMap(\.recipients)) == [.codex, .cursor])
    #expect(try store.readLedger().deployments.flatMap(\.recipients) == [.codex])
    #expect(state.deploymentOwners.values.allSatisfy { $0 == [.repository, .personal] })
  }

  @Test func pureRetainsSharedBundle() throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    try f.write("{}", at: f.root.appendingPathComponent("pack/review/plugin.json"))
    let component =
      "components: [{kind: plugin, mode: host, name: review, source: pack, path: review, agents: [antigravity]}]"
    try f.declare("sources: {pack: {path: ../pack}}\n" + component)
    try f.write("version: 1\n" + component, at: store.localDeclarationURL)
    _ = try UpdateOperations.withPreparedUpdate(environment: env) { try $0.apply() }
    #expect(try store.readCheckoutState()?.bundles.first?.owners == [.repository, .personal])
    _ = try UpdateOperations.restore(environment: env, pure: true)
    #expect(try store.readCheckoutState()?.bundles.first?.owners == [.repository, .personal])
  }

  @Test(arguments: ["groups: {pack: {}}", "uses: []"])
  func localGroupsRejected(_ key: String) throws {
    #expect(throws: ManifestFailure.self) {
      try DeclarationDocument(
        bytes: Array(("version: 1\n" + key).utf8), identity: .init("facet.local.yaml"),
        role: .localOverlay)
    }
  }

  @Test func aliasedBundleDisableAndRetirement() async throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    try f.write("{}", at: f.root.appendingPathComponent("pack/review/plugin.json"))
    try f.write(
      "version: 1\nsources: {pack: {path: ../pack}}\ncomponents: [{kind: plugin, mode: host, name: alias, source: pack, path: review, agents: [antigravity]}]",
      at: store.localDeclarationURL)
    _ = try UpdateOperations.restore(environment: env)
    let disabled = try await HostPluginExecutor.remove(
      .init(target: "alias", cleanup: .disable), environment: env, localOverlay: true)
    #expect(disabled.hostResults.first?.outcome == .disabled)
    #expect(disabled.remainingDeclaration?.enabled == false)
    #expect(try store.readCheckoutState()?.bundles.first?.excluded == true)
    let copy = f.project.appendingPathComponent(".agents/local-plugins/review")
    #expect(FileManager.default.fileExists(atPath: copy.path))
    _ = try await HostPluginExecutor.remove(
      .init(target: "alias", cleanup: .uninstall), environment: env, localOverlay: true)
    #expect(try store.readCheckoutState()?.bundles.isEmpty == true)
    #expect(!FileManager.default.fileExists(atPath: copy.path))
  }

  @Test func aliasRetiresCodexTable() async throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    try f.codexBundle("curated/github/1")
    try f.write(
      "version: 1\ncomponents: [{kind: plugin, mode: host, name: alias, pluginId: github@curated, agents: [codex]}]",
      at: store.localDeclarationURL)
    _ = try UpdateOperations.restore(environment: env)
    #expect(try store.readCheckoutState()?.vendorPlugins.count == 1)
    _ = try await HostPluginExecutor.remove(
      .init(target: "alias", cleanup: .uninstall), environment: env, localOverlay: true)
    #expect(try store.readCheckoutState()?.vendorPlugins.isEmpty == true)
    let config = f.project.appendingPathComponent(".codex/config.toml")
    #expect(try !String(contentsOf: config, encoding: .utf8).contains("github@curated"))
  }

  @Test(arguments: ["edit", "link"]) func personalLinkRetires(_ mode: String) throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    try f.skill(
      path: f.root.appendingPathComponent("pack/skills/demo"), name: "demo", description: "A skill")
    try f.write(
      "version: 1\nsources: {pack: {path: ../pack}}\ncomponents: [{kind: skills, source: pack, select: [demo], agents: [codex], mode: \(mode)}]",
      at: store.localDeclarationURL)
    _ = try UpdateOperations.restore(environment: env)
    let link = f.project.appendingPathComponent(".agents/skills/demo")
    _ = try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
    try FileManager.default.removeItem(at: store.localDeclarationURL)
    _ = try UpdateOperations.restore(environment: env)
    #expect(throws: (any Error).self) {
      try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
    }
  }

  @Test func claudeMarketplaceIDDetectsSameVersionDrift() throws {
    let f = try HostPluginFixture()
    let source = try f.declareClaudePlugin(selection: .user)
    try f.declare(
      "components: [{kind: plugin, mode: host, name: review, pluginId: review@work, marketplace: '\(source.deletingLastPathComponent().path)', agents: [claude-code]}]",
      scope: .user)
    let installed = f.home.appendingPathComponent(".claude/plugins/cache/work/review/1")
    try f.write(
      #"{"name":"old","version":"1"}"#,
      at: installed.appendingPathComponent(".claude-plugin/plugin.json"))
    try f.writeClaudeRows([f.claudeRow(.user, installed: installed, version: "1")])
    let preview = try #require(
      HostPluginExecutor.preview(scope: .user, agents: [.claudeCode], environment: f.environment)
        .first)
    #expect(preview.status.drift == .content, "\(preview.status)")
    #expect(preview.commands.contains { $0.contains("update") })
  }

  @Test func trackedCursorEditLeavesNoOverlay() async throws {
    let f = try HostPluginFixture()
    try FixtureGit.initialize(f.project)
    let env = f.environment
    let store = StateStore(scope: .project, environment: env)
    try f.write("{}", at: f.project.appendingPathComponent(".cursor/settings.json"))
    try FixtureGit.run(f.project, ["add", ".cursor/settings.json"])
    await #expect(throws: CoreError.self) {
      try await HostPluginExecutor.add(
        .init(selector: .marketplace(pluginId: "demo@team"), agents: [.cursor], sync: false),
        environment: env, localOverlay: true)
    }
    #expect(!FileManager.default.fileExists(atPath: store.localDeclarationURL.path))
  }
}
