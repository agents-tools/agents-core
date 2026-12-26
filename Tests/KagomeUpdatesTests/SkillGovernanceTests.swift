import Foundation
import KagomeCore
import KagomeUpdates
import Testing

@Suite("Deterministic skill governance", .functionalFileSystem)
struct SkillGovernanceTests {
  @Test func budgetsAndPluginCollisionsUseEachHostsPrivateUserSkills() throws {
    let fixture = try HostPluginFixture()
    let config = fixture.root.appendingPathComponent("config")
    var environment = fixture.environment
    environment.environment["XDG_CONFIG_HOME"] = config.path
    let home = fixture.home
    let cursor = home.appendingPathComponent(".cursor/skills/review")
    try fixture.skill(path: cursor, name: "cursor-review", description: "Cursor skill")
    let cursorOnly = try SkillGovernance.inspect(scope: .user, environment: environment)
    #expect(cursorOnly.skillBudgets?.map(\.agent) == [.cursor])
    #expect(cursorOnly.skillBudgets?.first?.skills == 1)

    let codex = home.appendingPathComponent(".codex/skills/review")
    let claude = home.appendingPathComponent(".claude/skills/review")
    let antigravity = home.appendingPathComponent(".gemini/config/skills/review")
    try fixture.skill(path: codex, name: "review", description: "Codex skill")
    try fixture.skill(path: claude, name: "vendor:review", description: "Claude skill")
    try fixture.skill(path: antigravity, name: "review", description: "Antigravity skill")
    try fixture.skill(
      path: home.appendingPathComponent(".gemini/skills/review"), name: "gemini-review",
      description: "Gemini skill")
    try fixture.skill(
      path: config.appendingPathComponent("opencode/skills/review"), name: "opencode-review",
      description: "OpenCode skill")
    let codexPlugin = home.appendingPathComponent(".codex/plugins/cache/curated/github/1")
    try fixture.codexBundle("curated/github/1")
    try fixture.write(
      "[plugins.\"github@curated\"]\n", at: home.appendingPathComponent(".codex/config.toml"))
    let claudePlugin = home.appendingPathComponent(".claude/plugins/cache/work/vendor/1")
    try fixture.write(
      #"{"plugins":{"vendor@work":[{"scope":"user","installPath":"\#(claudePlugin.path)"}]}}"#,
      at: home.appendingPathComponent(".claude/plugins/installed_plugins.json"))
    try fixture.write(
      #"{"enabledPlugins":{"vendor@work":true}}"#,
      at: home.appendingPathComponent(".claude/settings.json"))
    let antigravityPlugin = home.appendingPathComponent(".gemini/config/plugins/vendor")
    try fixture.write(
      #"{"name":"vendor"}"#, at: antigravityPlugin.appendingPathComponent("plugin.json"))
    for plugin in [codexPlugin, claudePlugin, antigravityPlugin] {
      try fixture.skill(
        path: plugin.appendingPathComponent("skills/review"), name: "review",
        description: "Plugin skill")
    }

    let report = try SkillGovernance.inspect(scope: .user, environment: environment)
    #expect(report.skillBudgets?.map(\.agent) == AgentID.allCases)
    #expect(report.skillBudgets?.map(\.skills) == [1, 1, 1, 1, 1, 2])
    let listingContents = [
      "reviewCodex skill",
      "vendor:reviewClaude skill",
      "cursor-reviewCursor skill",
      "gemini-reviewGemini skill",
      "opencode-reviewOpenCode skill",
      "reviewAntigravity skillvendor:reviewPlugin skill",
    ]
    let listingSizes = listingContents.map { $0.utf8.count }
    #expect(report.skillBudgets?.map(\.utf8Bytes) == listingSizes)
    let collisions = report.checks.filter { $0.collision != nil }
    #expect(collisions.map(\.agent) == [.codex, .claudeCode, .antigravity])
    #expect(
      collisions.compactMap(\.collision) == [.divergentTarget, .divergentTarget, .basenameOverlap])
    #expect(
      collisions.compactMap(\.path)
        == [codex, claude, antigravity].map {
          $0.appendingPathComponent("SKILL.md").path
        })
  }

  @Test func comparesParsedNamesAndPhysicalFilesAgainstDefaultEnabledPlugins() throws {
    let fixture = try HostPluginFixture()
    let plugin = fixture.home.appendingPathComponent(".gemini/config/plugins/wrong-directory")
    try fixture.write(#"{"name":"pdf"}"#, at: plugin.appendingPathComponent("plugin.json"))
    let pluginSkill = plugin.appendingPathComponent("skills/different-leaf")
    try fixture.skill(path: pluginSkill, name: "review", description: "PDF")
    try fixture.skill(
      path: fixture.project.appendingPathComponent(".agents/skills/one"), name: "review",
      description: "Standalone")
    try fixture.skill(
      path: fixture.home.appendingPathComponent(".agents/skills/two"), name: "pdf:review",
      description: "Shared")
    let aliased = fixture.project.appendingPathComponent(".agents/skills/alias")
    try FileManager.default.createSymbolicLink(at: aliased, withDestinationURL: pluginSkill)
    let before = try FileHash.folderHash(fixture.root)
    let full = try SkillGovernance.inspect(
      agents: [.antigravity], environment: fixture.environment)
    #expect(full.checks.filter { $0.collision == .basenameOverlap }.count == 2)
    #expect(full.checks.filter { $0.collision == .divergentTarget }.count == 1)
    #expect(full.checks.allSatisfy { $0.agent == .antigravity && $0.status == .warning })
    #expect(full.skillBudgets?.first?.skills == 2)
    #expect(
      try SkillGovernance.inspect(agents: [.antigravity], environment: fixture.environment) == full)
    #expect(try FileHash.folderHash(fixture.root) == before)
    #expect(
      try SkillGovernance.inspect(agents: [.codex], environment: fixture.environment)
        .checks.allSatisfy { $0.collision == nil })
  }

  @Test func codexReadbackClassifiesRealpathAliasesAndDivergentCollisions() throws {
    let fixture = try HostPluginFixture()
    let plugin = fixture.home.appendingPathComponent(".codex/plugins/cache/curated/github/1")
    try fixture.codexBundle("curated/github/1")
    let pluginSkill = plugin.appendingPathComponent("skills/vendor-file")
    try fixture.skill(path: pluginSkill, name: "shared", description: "Plugin")
    let config = fixture.home.appendingPathComponent(".codex/config.toml")
    try fixture.write(#"[plugins."github@curated"]"# + "\n", at: config)
    let project = fixture.project.appendingPathComponent(".agents/skills")
    let user = fixture.home.appendingPathComponent(".codex/skills")
    try fixture.skill(
      path: project.appendingPathComponent("local-different"), name: "shared",
      description: "Project winner")
    try FileManager.default.createSymbolicLink(
      at: project.appendingPathComponent("local-same"),
      withDestinationURL: pluginSkill)
    try FileManager.default.createSymbolicLink(at: user, withDestinationURL: project)
    let report = try SkillGovernance.inspect(agents: [.codex], environment: fixture.environment)
    #expect(report.checks.compactMap(\.collision) == [.divergentTarget, .sameTarget])
    #expect(report.skillBudgets?.first?.utf8Bytes == ("shared" + "Project winner").utf8.count)
    #expect(report.skillBudgets?.first?.skills == 1)

    try fixture.write(#"[plugins."github@curated"]"# + "\nenabled = false\n", at: config)
    #expect(
      try SkillGovernance.inspect(agents: [.codex], environment: fixture.environment).checks.isEmpty
    )
  }

  @Test func claudeScopePrecedenceAndBudgetSkipInternalSkillsAndOpaqueSelfCollision() throws {
    let fixture = try HostPluginFixture(variables: ["SLASH_COMMAND_TOOL_CHAR_BUDGET": "12"])
    let claude = fixture.home.appendingPathComponent(".claude")
    let local = fixture.project.appendingPathComponent(".claude")
    let plugin = claude.appendingPathComponent("plugins/cache/work/vendor/1")
    try fixture.skill(
      path: plugin.appendingPathComponent("skills/vendor-name"), name: "vendor",
      description: "Vendé")
    try fixture.write(
      """
      {"plugins":{"vendor@work":[{"scope":"user","installPath":"\(plugin.path)"}]}}
      """, at: claude.appendingPathComponent("plugins/installed_plugins.json"))
    try fixture.write(
      #"{"enabledPlugins":{"vendor@work":false}}"#,
      at: claude.appendingPathComponent("settings.json"))
    try fixture.write(
      #"{"enabledPlugins":{"vendor@work":true}}"#,
      at: local.appendingPathComponent("settings.local.json"))
    let opaque = local.appendingPathComponent("skills/generated")
    try fixture.write(
      #"{"name":"generated"}"#, at: opaque.appendingPathComponent(".claude-plugin/plugin.json"))
    try fixture.skill(path: opaque, name: "both", description: "Root")
    try fixture.skill(
      path: opaque.appendingPathComponent("skills/another-name"), name: "both",
      description: "Child")
    try fixture.skill(
      path: local.appendingPathComponent("skills/internal"), name: "private",
      description: "Excluded", extra: "metadata: {internal: true}\n")

    let report = try SkillGovernance.inspect(
      agents: [.claudeCode], environment: fixture.environment)
    #expect(report.checks.compactMap(\.collision).isEmpty)
    #expect(report.checks.map(\.id) == ["skill-listing-budget"])
    let budget = try #require(report.skillBudgets?.first)
    #expect(budget.skills == 3)
    #expect(budget.advisoryThreshold == 12)
    #expect(
      budget.utf8Bytes
        == ("both" + "Root" + "generated:both" + "Child" + "vendor:vendor" + "Vendé").utf8.count)
    #expect(budget.estimate.contains("Estimated"))
  }

  @Test func unverifiedReadbackDoesNotInventAnEffectivePluginState() throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: github, pluginId: github@curated, agents: [codex]}
      """)
    try fixture.write(
      "[bad config", at: fixture.project.appendingPathComponent(".codex/config.toml"))
    let report = try SkillGovernance.inspect(agents: [.codex], environment: fixture.environment)
    #expect(report.hostPlugins.first?.drift == .unverified)
    #expect(report.hostPlugins.first?.effectiveEnabled == nil)
    #expect(report.hostPlugins.first?.installed == nil)
    #expect(report.checks.map(\.id) == ["host-plugin-unverified"])
    #expect(report.skillBudgets == nil)
  }

  @Test func emptyScopesOmitBudgetFromCodableGovernanceReport() throws {
    let fixture = try HostPluginFixture()
    let report = try SkillGovernance.inspect(environment: fixture.environment)
    #expect(report.checks.isEmpty)
    #expect(!report.recoveryPending)
    #expect(
      !String(decoding: try JSONEncoder().encode(report), as: UTF8.self).contains("skillBudgets"))
  }
}

extension SkillGovernanceTests {
  @Test func claudeUsesManifestNamespaceAndHonorsDisabledDefault() throws {
    let fixture = try HostPluginFixture()
    let claude = fixture.home.appendingPathComponent(".claude")
    let bundle = claude.appendingPathComponent("plugins/cache/work/marketplace-id/1")
    try fixture.write(
      #"{"name":"tools","defaultEnabled":false}"#,
      at: bundle.appendingPathComponent(".claude-plugin/plugin.json"))
    try fixture.skill(
      path: bundle.appendingPathComponent("skills/review"), name: "review",
      description: "Plugin review")
    try fixture.write(
      #"{"plugins":{"marketplace-id@work":[{"scope":"user","installPath":"\#(bundle.path)"}]}}"#,
      at: claude.appendingPathComponent("plugins/installed_plugins.json"))
    let standalone = fixture.project.appendingPathComponent(".claude/skills")
    try fixture.skill(
      path: standalone.appendingPathComponent("review"), name: "review", description: "Standalone")
    let agents: [AgentID] = [.claudeCode]
    let disabled = try HostPluginExecutor.inspect(agents: agents, environment: fixture.environment)
    #expect(disabled.first?.name == "tools")
    #expect(disabled.first?.effectiveEnabled == false)
    let before = try SkillGovernance.inspect(agents: agents, environment: fixture.environment)
    #expect(before.skillBudgets?.first?.skills == 1)

    try fixture.write(
      #"{"enabledPlugins":{"marketplace-id@work":true}}"#,
      at: claude.appendingPathComponent("settings.json"))
    let enabled = try SkillGovernance.inspect(agents: agents, environment: fixture.environment)
    #expect(enabled.checks.compactMap(\.collision).isEmpty)
    #expect(enabled.skillBudgets?.first?.skills == 2)
    #expect(
      enabled.skillBudgets?.first?.utf8Bytes
        == ("review" + "Standalone" + "tools:review" + "Plugin review").utf8.count)

    try fixture.skill(
      path: standalone.appendingPathComponent("exact"), name: "tools:review", description: "Exact")
    let exact = try SkillGovernance.inspect(agents: agents, environment: fixture.environment)
    #expect(exact.checks.compactMap(\.collision).contains(.divergentTarget))
    #expect(exact.skillBudgets?.first?.skills == 2)
  }

  @Test(arguments: [nil, true] as [Bool?])
  func claudeMarketplaceDefaultPrecedesManifestAndPlansEnable(_ manifestDefault: Bool?) async throws
  {
    let fixture = try HostPluginFixture()
    let claude = fixture.home.appendingPathComponent(".claude")
    let bundle = claude.appendingPathComponent("plugins/cache/work/review/1")
    let catalog = claude.appendingPathComponent("plugins/marketplaces/work")
    let manifest =
      #"{"name":"tools""# + (manifestDefault == true ? #","defaultEnabled":true"# : "") + "}"
    try fixture.write(manifest, at: bundle.appendingPathComponent(".claude-plugin/plugin.json"))
    try fixture.skill(
      path: bundle.appendingPathComponent("skills/review"), name: "review", description: "Review")
    try fixture.write(
      #"{"plugins":{"review@work":[{"scope":"user","installPath":"\#(bundle.path)"}]}}"#,
      at: claude.appendingPathComponent("plugins/installed_plugins.json"))
    try fixture.write(
      #"{"work":{"source":{"source":"github","repo":"team/work","path":"catalogs/marketplace.json"},"installLocation":"\#(catalog.path)"}}"#,
      at: claude.appendingPathComponent("plugins/known_marketplaces.json"))
    try fixture.write(
      #"{"name":"work","plugins":[{"name":"review","defaultEnabled":false}]}"#,
      at: catalog.appendingPathComponent("catalogs/marketplace.json"))
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: review, pluginId: review@work, agents: [claude-code]}
      """, scope: .user)
    let inventory = try HostPluginExecutor.inspect(
      scope: .user, agents: [.claudeCode], environment: fixture.environment)
    #expect(inventory.first?.installed == true)
    #expect(inventory.first?.explicitEnabled == nil)
    #expect(inventory.first?.effectiveEnabled == false)
    let doctor = try SkillGovernance.inspect(
      scope: .user, agents: [.claudeCode], environment: fixture.environment)
    #expect(doctor.skillBudgets == nil)
    let runner = RecordingHostRunner { _, _ in .failed }
    let preview = try await HostPluginExecutor.sync(
      scope: .user, agents: [.claudeCode], environment: fixture.environment, runner: runner)
    #expect(preview.first?.status.drift == .enablement)
    #expect(
      preview.first?.preview.commands == [
        ["claude", "plugin", "enable", "review@work", "--scope", "user"]
      ])
    #expect(await runner.calls.isEmpty)
  }

  @Test func antigravityIncludesPersonalInventoryAndRecursivelyInheritedExcludes() throws {
    let fixture = try HostPluginFixture()
    let personal = fixture.home.appendingPathComponent(".gemini/config")
    try fixture.write(
      #"{"entries":[{"path":"external/review"}]}"#,
      at: personal.appendingPathComponent("plugins.json"))
    let bundle = personal.appendingPathComponent("external/review")
    try fixture.write(#"{"name":"personal"}"#, at: bundle.appendingPathComponent("plugin.json"))
    try fixture.skill(
      path: bundle.appendingPathComponent("skills/review"), name: "review",
      description: "Personal")
    let agents: [AgentID] = [.antigravity]
    let user = try HostPluginExecutor.inspect(
      scope: .user, agents: agents, environment: fixture.environment)
    #expect(user.first?.installed == true)
    #expect(user.first?.effectiveEnabled == true)
    #expect(user.first?.locations.map(\.path) == [bundle.path])

    try fixture.write(
      #"{"inherits":[{"path":"parent.json"}]}"#,
      at: fixture.project.appendingPathComponent(".agents/plugins.json"))
    try fixture.write(
      #"{"inherits":[{"path":"ancestor.json"}]}"#,
      at: fixture.project.appendingPathComponent("parent.json"))
    try fixture.write(
      #"{"exclude":["review"]}"#, at: fixture.project.appendingPathComponent("ancestor.json"))
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: review, pluginId: review, agents: [antigravity]}
      """)
    let project = try SkillGovernance.inspect(agents: agents, environment: fixture.environment)
    #expect(project.hostPlugins.first?.diagnostic?.contains("--scope user") == true)
    #expect(project.hostPlugins.first?.drift == .unsupported)
    #expect(project.skillBudgets == nil)
  }
}

extension SkillGovernanceTests {
  @Test(arguments: ["directory", "file"])
  func claudeGovernanceScansLiveDirectoryMarketplaceSkills(_ kind: String) throws {
    let fixture = try HostPluginFixture()
    let bundle = try fixture.declareClaudePlugin(selection: .user, kind: kind)
    let cached = fixture.home.appendingPathComponent(".claude/plugins/cache/work/review/1")
    try fixture.write(
      #"{"name":"cached","version":"1"}"#,
      at: cached.appendingPathComponent(".claude-plugin/plugin.json"))
    try fixture.skill(
      path: cached.appendingPathComponent("skills/old"), name: "old", description: "Cached")
    try fixture.skill(
      path: bundle.appendingPathComponent("skills/fresh"), name: "fresh", description: "Live")
    try fixture.writeClaudeRows([
      fixture.claudeRow(.user, installed: kind == "directory" ? bundle : cached, version: "1")
    ])
    let standalone = fixture.project.appendingPathComponent(".claude/skills/fresh")
    try fixture.skill(path: standalone, name: "live:fresh", description: "Standalone")
    let report = try SkillGovernance.inspect(
      scope: .user, agents: [.claudeCode], environment: fixture.environment)
    #expect(report.hostPlugins.first?.drift == .current)
    if kind == "directory" {
      let collision = try #require(report.checks.first)
      #expect(collision.collision == .divergentTarget)
      #expect(collision.relatedPath == bundle.appendingPathComponent("skills/fresh/SKILL.md").path)
      #expect(report.skillBudgets?.first?.skills == 1)
    } else {
      #expect(report.checks.isEmpty)
      #expect(report.skillBudgets?.first?.skills == 2)
    }
  }

  @Test func doctorReportsAndClearsContentDriftAcrossSync() async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareExternalAntigravityBundle()
    let runner = RecordingHostRunner { _, _ in .failed }
    func doctor() throws -> SkillGovernanceReport {
      try SkillGovernance.inspect(agents: [.antigravity], environment: fixture.environment)
    }
    func sync() async throws -> HostPluginOutcome? {
      try await HostPluginExecutor.sync(
        agents: [.antigravity], apply: true, environment: fixture.environment,
        runner: runner
      ).first?.outcome
    }
    let missing = try #require(try doctor().checks.first)
    #expect(missing.id == "host-plugin-missing")
    #expect(missing.message == "Host plugin 'review' is not installed.")
    #expect(try await sync() == .installed)
    try fixture.skill(
      path: source.appendingPathComponent("skills/read"), name: "read", description: "Added")
    let stale = try #require(try doctor().checks.first { $0.id == "host-plugin-content" })
    #expect(stale.status == .warning)
    #expect(stale.message == "The installed plugin does not match its declared bundle.")
    #expect(try await sync() == .updated)
    #expect(try doctor().checks.isEmpty)
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [true, false])
  func doctorDescribesExpectedPluginEnablement(_ desired: Bool) throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: github, pluginId: github@curated, agents: [codex], enabled: \(desired)}
      """, scope: .user)
    try fixture.codexBundle("curated/github/1")
    try fixture.write(
      "[plugins.\"github@curated\"]\nenabled = \(!desired)\n",
      at: fixture.home.appendingPathComponent(".codex/config.toml"))
    let doctor = try SkillGovernance.inspect(
      scope: .user, agents: [.codex], environment: fixture.environment)
    let drift = try #require(doctor.checks.first)
    #expect(drift.id == "host-plugin-enablement")
    #expect(drift.message == "Host plugin 'github' should be \(desired ? "enabled" : "disabled").")
  }
}

extension SkillGovernanceTests {
  @Test(arguments: [false, true])
  func cursorLocalPluginSkillsUsePlainNamesAndNativeScanRoots(_ customSkills: Bool) throws {
    let fixture = try HostPluginFixture()
    let plugin = fixture.home.appendingPathComponent(".cursor/plugins/local/vendor")
    let settings = customSkills ? #", "skills":["./extra/review","./extra/other"]"# : ""
    try fixture.write(
      #"{"name":"vendor"\#(settings)}"#,
      at: plugin.appendingPathComponent(".cursor-plugin/plugin.json"))
    let directory = customSkills ? "extra" : "skills"
    let pluginReview = plugin.appendingPathComponent(directory + "/review")
    try fixture.skill(path: pluginReview, name: "review", description: "Plugin review")
    try fixture.skill(
      path: plugin.appendingPathComponent(customSkills ? "extra/other/one" : "skills/one"),
      name: "plugin-only",
      description: "Plugin only")
    if customSkills {
      try fixture.skill(
        path: plugin.appendingPathComponent("skills/not-declared"), name: "ignored",
        description: "An undeclared default-directory skill")
    }
    let project = fixture.project.appendingPathComponent(".cursor/skills/review")
    let user = fixture.home.appendingPathComponent(".cursor/skills/user")
    try fixture.skill(path: project, name: "review", description: "Project review")
    try fixture.skill(path: user, name: "user-only", description: "User skill")
    let userAlias = fixture.home.appendingPathComponent(".cursor/skills/alias")
    try FileManager.default.createSymbolicLink(at: userAlias, withDestinationURL: pluginReview)
    let cached = fixture.home.appendingPathComponent(".cursor/plugins/cache/curated/cached/1")
    try fixture.write(#"{"name":"cached"}"#, at: cached.appendingPathComponent("plugin.json"))
    try fixture.skill(
      path: cached.appendingPathComponent("skills/cached"), name: "cached",
      description: "Unknown enablement")

    let report = try SkillGovernance.inspect(agents: [.cursor], environment: fixture.environment)
    let collisions = report.checks.filter { $0.collision != nil }
    #expect(Set(collisions.compactMap(\.collision)) == [.sameTarget, .divergentTarget])
    #expect(collisions.count == 2)
    let pluginFile = try #require(
      PathSafety.realPath(pluginReview.appendingPathComponent("SKILL.md").path))
    #expect(
      collisions.compactMap { $0.relatedPath.flatMap(PathSafety.realPath) } == [
        pluginFile, pluginFile,
      ])
    #expect(collisions.allSatisfy { $0.message.contains("plugin skill 'review'") })
    let budget = try #require(report.skillBudgets?.first)
    #expect(budget.agent == .cursor && budget.skills == 3)
    #expect(
      budget.utf8Bytes == "reviewProject reviewuser-onlyUser skillplugin-onlyPlugin only".utf8.count
    )
  }
}
