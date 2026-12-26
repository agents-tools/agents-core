import Foundation
import KagomeCore
import StateTestSupport
import Testing

@testable import KagomeCore
@testable import KagomeUpdates

@Suite(.functionalFileSystem)
struct OpenWorldAndCleanBaselineSDTTests {
  @Test(arguments: [
    (#""futureField2027":"x""#, "advisory", "unconverted"),
    (#""labels":["one","two"]"#, "advisory", "unconverted"),
    (#""alphaCustom":{"run":"command"}"#, "blocking", "unconverted"),
    (#""apiKey":"sk-CANARY""#, "blocking", "credentialBinding"),
    (#""metadata":{"apiToken":"sk-CANARY"}"#, "blocking", "credentialBinding"),
  ])
  func importTranslationTruthTable(_ field: String, _ severity: String, _ code: String) throws {
    let fixture = try UpdateFixture()
    let root = fixture.root.appendingPathComponent("producer")
    let document = ".claude-plugin/plugin.json"
    try fixture.write(#"{"name":"producer",\#(field)}"#, to: root.appendingPathComponent(document))
    try fixture.write(
      "---\nname: helper\ndescription: Help\n---\nBody\n",
      to: root.appendingPathComponent("skills/helper/SKILL.md"))
    let report = try SourceImportOperations.inspect(
      format: "claudePluginV1", root: root, document: document)
    let diagnostic = try #require(
      report.diagnostics.first { $0.severity == severity && $0.code == code })
    #expect(!String(describing: diagnostic).contains("CANARY"))
    let scope = try UpdateOperations.inspect(environment: fixture.environment)
    if severity == "advisory" {
      let request = try report.updateRequest(in: scope)
      _ = try UpdateOperations.withPreparedUpdate(request, environment: fixture.environment) {
        try $0.apply()
      }
      #expect(
        try UpdateOperations.inspect(environment: fixture.environment).components.compactMap(\.name)
          == ["helper"])
    } else {
      #expect(throws: (any Error).self) { try report.updateRequest(in: scope) }
    }
  }

  @Test func advisoryBeforeMalformedExecutableStillBlocksImport() throws {
    let fixture = try UpdateFixture()
    let root = fixture.root.appendingPathComponent("producer")
    let document = ".claude-plugin/plugin.json"
    try fixture.write(
      #"{"name":"producer","alpha":"ok","hooks":false,"mcpServers":false}"#,
      to: root.appendingPathComponent(document))
    let report = try SourceImportOperations.inspect(
      format: "claudePluginV1", root: root, document: document)
    #expect(report.diagnostics.contains { $0.severity == "advisory" })
    #expect(report.diagnostics.contains { $0.severity == "blocking" && $0.code == "unconverted" })
    let scope = try UpdateOperations.inspect(environment: fixture.environment)
    #expect(throws: (any Error).self) { try report.updateRequest(in: scope) }
  }

  @Test(arguments: ["cursor", "gemini-cli"])
  func hostPassThroughPreservesFutureMetadata(_ host: String) async throws {
    let fixture = try HostPluginFixture()
    let manifest = host == "cursor" ? ".cursor-plugin/plugin.json" : "gemini-extension.json"
    let text =
      host == "cursor"
      ? #"{"name":"demo","displayName":"Demo","futureField2027":"x","category":"dev"}"#
      : #"{"name":"demo","version":"1","contextFileName":"context.md","mcpServers":{},"futureField2027":"x"}"#
    let source = fixture.home.appendingPathComponent(".config/kagome/demo/" + manifest)
    try fixture.write(text, at: source)
    try fixture.declare(
      "components: [{kind: plugin, mode: host, name: demo, source: '.', path: demo, agents: [\(host)]}]",
      scope: .user)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.status.drift == .current)
    let base = host == "cursor" ? ".cursor/plugins/local/demo/" : ".gemini/extensions/demo/"
    #expect(
      try Data(contentsOf: fixture.home.appendingPathComponent(base + manifest)) == Data(text.utf8))
    #expect(await runner.calls.isEmpty)
  }

  @Test func unsupportedHostDoesNotPreventRetirementOrValidConvergence() async throws {
    let fixture = try HostPluginFixture()
    for id in ["old", "new"] {
      try fixture.write(
        #"{"name":"\#(id)","version":"1"}"#,
        at: fixture.home.appendingPathComponent(".config/kagome/\(id)/gemini-extension.json"))
    }
    try fixture.declare(
      "components: [{kind: plugin, mode: host, name: old, source: '.', path: old, agents: [gemini-cli]}]",
      scope: .user)
    let runner = RecordingHostRunner { command, _ in
      guard command == ["codex", "plugin", "add", "github@curated", "--json"] else {
        return .failed
      }
      do {
        try fixture.write(
          "[plugins.\"github@curated\"]\nenabled = true\n",
          at: fixture.home.appendingPathComponent(".codex/config.toml"))
        try fixture.codexBundle("curated/github/1")
        return .success
      } catch { return .failed }
    }
    let initial = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(initial.first?.outcome == .installed)
    try fixture.declare(
      """
      components:
        - {kind: plugin, name: bad, pluginId: bad@team, agents: [cursor]}
        - {kind: plugin, mode: host, name: new, source: '.', path: new, agents: [gemini-cli]}
        - {kind: plugin, name: github, pluginId: github@curated, agents: [codex]}
      """, scope: .user)
    let result = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first { $0.status.agent == .cursor }?.outcome == .unsupported)
    #expect(result.first { $0.status.agent == .geminiCLI }?.outcome == .installed)
    #expect(result.first { $0.status.agent == .codex }?.outcome == .installed)
    #expect(result.first { $0.status.agent == .geminiCLI }?.status.diagnostic == nil)
    #expect(result.first { $0.status.agent == .codex }?.status.diagnostic == nil)
    let extensions = fixture.home.appendingPathComponent(".gemini/extensions")
    #expect(!FileManager.default.fileExists(atPath: extensions.appendingPathComponent("old").path))
    #expect(
      try Data(contentsOf: extensions.appendingPathComponent("new/gemini-extension.json"))
        == Data(#"{"name":"new","version":"1"}"#.utf8))
    #expect(await runner.calls == [["codex", "plugin", "add", "github@curated", "--json"]])
  }

  @Test func cursorKnownMetadataImportsCleanly() throws {
    let fixture = try UpdateFixture()
    let root = fixture.root.appendingPathComponent("producer")
    let path = ".cursor-plugin/plugin.json"
    try fixture.write(
      #"{"name":"producer","displayName":"Producer","author":{"name":"Example","url":"https://example.test"}}"#,
      to: root.appendingPathComponent(path))
    try fixture.write(
      "---\nname: helper\ndescription: Help\n---\nBody\n",
      to: root.appendingPathComponent("skills/helper/SKILL.md"))
    let report = try SourceImportOperations.inspect(
      format: "cursorPluginV1", root: root, document: path)
    #expect(report.diagnostics.isEmpty)
    let request = try report.updateRequest(
      in: UpdateOperations.inspect(environment: fixture.environment))
    _ = try UpdateOperations.withPreparedUpdate(request, environment: fixture.environment) {
      try $0.apply()
    }
    #expect(
      try UpdateOperations.inspect(environment: fixture.environment).components.compactMap(\.name)
        == ["helper"])
  }

  @Test(arguments: [
    ("cursor", #"{"name":"."}"#, "", true),
    ("cursor", #"{"name":".."}"#, "", true),
    ("cursor", #"{"name":"de\u0000mo"}"#, "", true),
    ("cursor", #"{"name":"Demo"}"#, "", false),
    ("gemini-cli", #"{"name":"demo"}"#, "", false),
    ("gemini-cli", #"{"name":"demo","version":""}"#, "", false),
    ("gemini-cli", #"{"name":"demo","version":"1"}"#, ".env", false),
    ("gemini-cli", #"{"name":"demo","version":"1"}"#, ".gemini-extension-install.json", false),
  ])
  func hostRejectsInvalidManifestAndLocalMetadata(
    _ host: String, _ manifest: String, _ forbidden: String, _ unsupported: Bool
  ) async throws {
    let fixture = try HostPluginFixture()
    let source = fixture.home.appendingPathComponent(".config/kagome/demo")
    let filename = host == "cursor" ? ".cursor-plugin/plugin.json" : "gemini-extension.json"
    try fixture.write(manifest, at: source.appendingPathComponent(filename))
    if !forbidden.isEmpty {
      try fixture.write("private", at: source.appendingPathComponent(forbidden))
    }
    try fixture.declare(
      "components: [{kind: plugin, mode: host, name: demo, source: '.', path: demo, agents: [\(host)]}]",
      scope: .user)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    let entry = try #require(result.first)
    let expected: HostPluginOutcome = unsupported ? .unsupported : .failed
    #expect(entry.outcome == expected)
    #expect(
      entry.diagnostic?.contains(
        forbidden.isEmpty ? (host == "cursor" ? "name" : "version") : "runtime-local") == true)
    let path = host == "cursor" ? ".cursor/plugins/local/demo" : ".gemini/extensions/demo"
    #expect(!FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent(path).path))
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [false, true])
  func pendingRecoveryAndCancellationAbortVendor(_ cancel: Bool) async throws {
    let fixture = try HostPluginFixture()
    try fixture.write(
      #"{"name":"demo","version":"1"}"#,
      at: fixture.home.appendingPathComponent(".config/kagome/demo/gemini-extension.json"))
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: demo, source: '.', path: demo, agents: [gemini-cli]}
        - {kind: plugin, name: vendor, pluginId: vendor@team, agents: [codex]}
      """, scope: .user)
    let runner = RecordingHostRunner { _, _ in .failed }
    let interrupt: @Sendable () throws -> Void = {
      if cancel { throw CancellationError() }
      throw CoreError.recoveryPending("pending fixture")
    }
    if cancel {
      await #expect(throws: CancellationError.self) {
        try await HostPluginExecutor.$beforeFileRevalidationForTesting.withValue(interrupt) {
          try await HostPluginExecutor.sync(
            scope: .user, apply: true, environment: fixture.environment, runner: runner)
        }
      }
    } else {
      let result = try await HostPluginExecutor.$beforeFileRevalidationForTesting.withValue(
        interrupt
      ) {
        try await HostPluginExecutor.sync(
          scope: .user, apply: true, environment: fixture.environment, runner: runner)
      }
      let vendor = try #require(result.first { $0.status.agent == .codex })
      #expect(vendor.outcome == .failed)
      #expect(vendor.diagnostic?.contains("pending fixture") == true)
      #expect(vendor.commandsRun.isEmpty)
    }
    #expect(await runner.calls.isEmpty)
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.home.appendingPathComponent(".gemini/extensions/demo").path))
  }

  @Test func nonGitUserScopeSyncSucceeds() async throws {
    let fixture = try HostPluginFixture()
    try fixture.write(
      #"{"name":"demo","version":"1"}"#,
      at: fixture.home.appendingPathComponent(".config/kagome/demo/gemini-extension.json"))
    try fixture.declare(
      "components: [{kind: plugin, mode: host, name: demo, source: '.', path: demo, agents: [gemini-cli]}]",
      scope: .user)
    var environment = fixture.environment
    environment.projectDirectory = fixture.home
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: environment, runner: runner)
    #expect(result.first?.outcome == .installed)
    #expect(
      try Data(
        contentsOf: fixture.home.appendingPathComponent(
          ".gemini/extensions/demo/gemini-extension.json"))
        == Data(#"{"name":"demo","version":"1"}"#.utf8))
    #expect(await runner.calls.isEmpty)
  }

  @Test func linkedClaudeLocalAcceptsMissingPrimarySettingsDirectory() throws {
    let fixture = try HostPluginFixture()
    let linked = fixture.root.appendingPathComponent("linked")
    try FixtureGit.initialize(fixture.project)
    try FixtureGit.run(fixture.project, ["commit", "--allow-empty", "-m", "fixture"])
    try FixtureGit.run(fixture.project, ["worktree", "add", "--detach", linked.path])

    var environment = fixture.environment
    environment.projectDirectory = linked
    let primaryPath = try #require(PathSafety.realPath(fixture.project.path))
    let settingsDirectory = primaryPath + "/.claude"
    #if os(macOS)
      #expect(primaryPath.hasPrefix("/private/"))
    #endif
    try #require(!FileManager.default.fileExists(atPath: settingsDirectory))
    let locations = HostPluginLocations(environment: environment)
    #expect(try locations.claudeSettings(.local).path == settingsDirectory + "/settings.local.json")
    try locations.validateClaudeAuthority(.local, scope: .project)

    environment.environment["CLAUDE_CONFIG_DIR"] = settingsDirectory
    #expect(
      throws: CoreError.unsupported("Claude Code settings resolve outside project authority.")
    ) {
      try HostPluginLocations(environment: environment).validateClaudeAuthority(
        .local, scope: .project)
    }
  }

  @Test(arguments: [false, true])
  func linkedClaudeLocalUsesSharedPrimaryAndPreservesToggle(_ primary: Bool) async throws {
    let fixture = try HostPluginFixture()
    let project = fixture.project
    let linked = fixture.root.appendingPathComponent("linked")
    let other = fixture.root.appendingPathComponent("other")
    try FixtureGit.initialize(project)
    try fixture.declare(
      "components: [{kind: plugin, name: review, pluginId: review@work, agents: [claude-code], claudeScope: local}]"
    )
    try FixtureGit.run(project, ["add", "facet.yaml"])
    try FixtureGit.run(project, ["commit", "-m", "fixture"])
    for path in [linked, other] {
      try FixtureGit.run(project, ["worktree", "add", "--detach", path.path])
    }
    let settings = project.appendingPathComponent(".claude/settings.local.json")
    let cache = fixture.home.appendingPathComponent(".claude/plugins/cache/work/review/1")
    try fixture.write(
      #"{"name":"review"}"#, at: cache.appendingPathComponent(".claude-plugin/plugin.json"))
    try fixture.writeClaudeRows([
      [
        "scope": "local", "projectPath": (primary ? project : linked).path,
        "installPath": cache.path,
      ]
    ])
    let enabled = #"{"enabledPlugins":{"review@work":true}}"#
    try fixture.write(enabled, at: settings)
    var environment = fixture.environment
    environment.projectDirectory = primary ? project : linked
    let runner = RecordingHostRunner { _, _ in .failed }
    let status = try #require(
      HostPluginExecutor.preview(agents: [.claudeCode], environment: environment).first?.status)
    #expect(status.installed == true)
    #expect(status.explicitEnabled == true)
    let sync = try await HostPluginExecutor.sync(
      apply: true, environment: environment, runner: runner)
    #expect(sync.first?.status.drift == .current)
    #expect(
      !FileManager.default.fileExists(
        atPath: linked.appendingPathComponent(".claude/settings.local.json").path))
    let removal = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall), environment: environment, runner: runner)
    #expect(removal.ok)
    #expect(removal.hostResults.first?.outcome == .unchanged)
    #expect(try String(contentsOf: settings, encoding: .utf8) == enabled)
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [false, true])
  func claudeLocalRefusesEscapingAndUserSettingsAliases(_ userAlias: Bool) async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      "components: [{kind: plugin, name: review, pluginId: review@work, agents: [claude-code], claudeScope: local}]"
    )
    let outside =
      userAlias
      ? fixture.home.appendingPathComponent(".claude")
      : fixture.root.appendingPathComponent("outside")
    try fixture.write(
      #"{"enabledPlugins":{"review@work":true}}"#,
      at: outside.appendingPathComponent("settings.local.json"))
    try FileManager.default.createSymbolicLink(
      at: fixture.project.appendingPathComponent(".claude"), withDestinationURL: outside)
    let before = try Data(contentsOf: outside.appendingPathComponent("settings.local.json"))
    let runner = RecordingHostRunner { _, _ in .failed }
    let sync = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(sync.first?.outcome == .unsupported)
    let removed = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .disable), environment: fixture.environment, runner: runner)
    #expect(!removed.ok)
    #expect(removed.hostResults.first?.outcome == .unsupported)
    #expect(try Data(contentsOf: outside.appendingPathComponent("settings.local.json")) == before)
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [false, true])
  func claudePersonalRetirementRestoresOnlyExclusiveToggle(_ linked: Bool) throws {
    let fixture = try HostPluginFixture()
    try FixtureGit.initialize(fixture.project)
    try FixtureGit.run(fixture.project, ["commit", "--allow-empty", "-m", "fixture"])
    if linked {
      try FixtureGit.run(
        fixture.project,
        ["worktree", "add", "--detach", fixture.root.appendingPathComponent("linked").path])
    }
    let store = StateStore(scope: .project, environment: fixture.environment)
    let settings = fixture.project.appendingPathComponent(".claude/settings.local.json")
    let cache = fixture.home.appendingPathComponent(".claude/plugins/cache/work/review/1")
    try fixture.write(
      #"{"name":"review"}"#, at: cache.appendingPathComponent(".claude-plugin/plugin.json"))
    try fixture.writeClaudeRows([
      ["scope": "local", "projectPath": fixture.project.path, "installPath": cache.path]
    ])
    try fixture.write(#"{"enabledPlugins":{"review@work":false}}"#, at: settings)
    try fixture.write(
      "version: 1\ncomponents: [{kind: plugin, mode: host, name: review, pluginId: review@work, agents: [claude-code], claudeScope: local, enabled: true}]\n",
      at: store.localDeclarationURL)
    _ = try UpdateOperations.restore(environment: fixture.environment)
    #expect(try String(contentsOf: settings, encoding: .utf8).contains(#""review@work":true"#))
    let receipt = try #require(try store.readCheckoutState()?.vendorPlugins.first)
    #expect(receipt.previous == false)
    try FileManager.default.removeItem(at: store.localDeclarationURL)
    _ = try UpdateOperations.restore(environment: fixture.environment)
    let result = try Data(contentsOf: settings)
    let json = try #require(JSONSerialization.jsonObject(with: result) as? [String: Any])
    let toggles = try #require(json["enabledPlugins"] as? [String: Bool])
    #expect(toggles["review@work"] == linked)
    #expect(try store.readCheckoutState()?.vendorPlugins.isEmpty == true)
  }

}
