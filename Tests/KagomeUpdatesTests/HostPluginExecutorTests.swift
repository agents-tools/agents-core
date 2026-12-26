import Foundation
import KagomeManifest
import StateTestSupport
import Synchronization
import Testing

@testable import KagomeCore
@testable import KagomeUpdates

@Suite("Host plugin execution", .functionalFileSystem)
struct HostPluginExecutorTests {
  @Test func syncRetiresProjectRegistrationsTogether() async throws {
    let fixture = try HostPluginFixture()
    let runner = RecordingHostRunner { _, _ in .failed }
    let settings = fixture.project.appendingPathComponent(".cursor/settings.json")
    let registry = fixture.project.appendingPathComponent(".agents/plugins.json")
    let live = fixture.project.appendingPathComponent("live/plugin.json")
    try fixture.write(#"{"other":true}"#, at: settings)
    try fixture.write(#"{"entries":[{"path":"other"}]}"#, at: registry)
    try fixture.write("{}", at: live)
    try fixture.declare(
      """
      components:
        - {kind: plugin, name: review, pluginId: review@work, agents: [cursor]}
        - {kind: plugin, mode: host, name: live, source: ".", path: live, agents: [antigravity]}
      """)
    let installed = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(installed.map(\.status.drift) == [.current, .current])
    let store = StateStore(scope: .project, environment: fixture.environment)
    #expect(try store.loadLedger().resources.isEmpty)
    try fixture.declare("components: []")
    _ = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    for url in [settings, registry] {
      let text = try String(contentsOf: url, encoding: .utf8)
      #expect(text.contains("other") && !text.contains("review") && !text.contains("live"))
    }
    #expect(FileManager.default.fileExists(atPath: live.path))
    #expect(await runner.calls.isEmpty)
  }

  @Test func remoteExportUsesMarketplaceOriginAndFrozenCommit() throws {
    let git = FakeGitSourceBackend()
    let fixture = try HostPluginFixture(git: git)
    let origin = "https://example.invalid/team/tools.git"
    let producer = fixture.root.appendingPathComponent("producer")
    try fixture.write(
      """
      version: 1
      exports: [tools]
      groups:
        tools:
          components:
            - {kind: plugin, mode: host, name: review, source: ".", path: review, agents: [claude-code, cursor]}
      """, at: producer.appendingPathComponent("facet.yaml"))
    try fixture.write(
      #"{"name":"team","plugins":[{"name":"review","source":"./review"}]}"#,
      at: producer.appendingPathComponent(".claude-plugin/marketplace.json"))
    try fixture.write(
      #"{"name":"review"}"#,
      at: producer.appendingPathComponent("review/.claude-plugin/plugin.json"))
    let sha = try git.commit(producer)
    git.publish(producer, as: origin)
    try fixture.declare(
      """
      sources: {pack: {url: \(origin), requirement: {branch: main}}}
      uses: [{group: tools, source: pack}]
      """)
    let entries = try HostPluginExecutor.preview(environment: fixture.environment)
    #expect(entries.map(\.status.agent) == [.claudeCode, .cursor])
    #expect(entries.first?.commands.first?.contains(origin) == true)
    #expect(entries.last?.configurationChanges.contains { $0.after == .string(sha) } == true)
  }

  @Test func dryRunAndOrdinaryUpdateDoNotInvokeOrWriteHostState() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      sources: {pack: {path: ./pack}}
      components:
        - {kind: plugin, mode: host, name: review, source: pack, path: review, agents: [codex, claude-code, antigravity]}
      """)
    try fixture.write(
      #"{"name":"work","plugins":[{"name":"review","source":{"source":"local","path":"./review"}}]}"#,
      at: fixture.project.appendingPathComponent("pack/.agents/plugins/marketplace.json"))
    try fixture.write(
      #"{"name":"work","plugins":[{"name":"review","source":"./review"}]}"#,
      at: fixture.project.appendingPathComponent("pack/.claude-plugin/marketplace.json"))
    let pack = fixture.project.appendingPathComponent("pack/review")
    try fixture.write(#"{"name":"review"}"#, at: pack.appendingPathComponent("plugin.json"))
    let runner = RecordingHostRunner { _, _ in .failed }
    let before = try FileHash.folderHash(fixture.root)
    let preview = try await HostPluginExecutor.sync(
      environment: fixture.environment, runner: runner)
    #expect(preview.allSatisfy { $0.outcome == nil })
    #expect(preview.map(\.status.agent) == [.codex, .claudeCode, .antigravity])
    #expect(
      preview[0].preview.commands == [
        [
          "codex", "plugin", "marketplace", "add",
          fixture.project.appendingPathComponent("pack").path,
        ],
        ["codex", "plugin", "add", "review@work", "--json"],
      ])
    #expect(
      preview[1].preview.commands.last == [
        "claude", "plugin", "enable", "review@work", "--scope", "project",
      ])
    #expect(preview[2].preview.commands.isEmpty)
    #expect(
      preview[2].preview.configurationChanges.first?.after
        == .appendPath(".agents/local-plugins/review"))
    #expect(await runner.calls.isEmpty)
    #expect(
      try HostPluginExecutor.preview(
        agents: [.codex], environment: fixture.environment
      ).count == 1)
    #expect(try FileHash.folderHash(fixture.root) == before)

    _ = try UpdateOperations.preview(environment: fixture.environment)
    #expect(try FileHash.folderHash(fixture.root) == before)
    let ledger = try UpdateOperations.restore(environment: fixture.environment, offline: true)
    #expect(ledger.report.components.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.home.path).isEmpty)
    #expect(
      !FileManager.default.fileExists(atPath: fixture.project.appendingPathComponent(".codex").path)
    )
  }

  @Test func codexInstallReadbackPreservesUnrelatedSettingsAndThenTogglesOffline() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: github, pluginId: github@curated, enabled: false, agents: [codex]}
      """, scope: .user)
    let config = fixture.home.appendingPathComponent(".codex/config.toml")
    let runner = RecordingHostRunner { argv, environment in
      #expect(environment.homeDirectory == fixture.home)
      guard argv == ["codex", "plugin", "add", "github@curated", "--json"] else { return .failed }
      do {
        try fixture.write(
          #"""
          # The host writes unrelated settings at the same time it installs a plugin.
          model = "new-model"
          [plugins."github@curated"]
          enabled = true
          [mcp_servers.unrelated]
          command = "keep"
          """# + "\n", at: config)
        try fixture.codexBundle("curated/github/1")
        return .success
      } catch { return .failed }
    }
    let installed = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(installed.first?.outcome == .installed)
    #expect(installed.first?.status.installed == true)
    #expect(installed.first?.status.explicitEnabled == false)
    #expect(installed.first?.status.effectiveEnabled == false)
    let output = try String(contentsOf: config, encoding: .utf8)
    #expect(output.contains("enabled = false"))
    #expect(output.contains("model = \"new-model\"") && output.contains("command = \"keep\""))
    #expect(output.contains("# The host writes unrelated settings"))

    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: github, pluginId: github@curated, agents: [codex]}
      """, scope: .user)
    let changed = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(changed.first?.preview.status.drift == .enablement)
    #expect(changed.first?.outcome == .enabled)
    #expect(changed.first?.commandsRun == [])
    #expect(await runner.calls.count == 1)
    let repeated = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(repeated.first?.outcome == .unchanged)
  }

  @Test func timeoutIsReconciledAndCliFailuresAreIndependent() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: codex, pluginId: github@curated, agents: [codex]}
        - {kind: plugin, mode: host, name: claude, pluginId: review@work, agents: [claude-code], claudeScope: user}
        - {kind: plugin, mode: host, name: agy, pluginId: notes, agents: [antigravity]}
      """, scope: .user)
    let runner = RecordingHostRunner { argv, _ in
      switch argv.first {
      case "codex":
        do {
          try fixture.codexBundle("curated/github/1")
          try fixture.write(
            """
            [plugins."github@curated"]
            enabled = true
            """, at: fixture.home.appendingPathComponent(".codex/config.toml"))
          return .timeout
        } catch { return .failed }
      case "claude":
        #expect(argv == ["claude", "plugin", "install", "review@work", "--scope", "user"])
        return .authRequired
      case "agy": return .cliUnavailable
      default: return .failed
      }
    }
    let result = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(result.map(\.outcome) == [.timeout, .authRequired, .cliUnavailable])
    #expect(result[0].status.installed == true)
    #expect(result[0].status.effectiveEnabled == true)
    #expect(result[0].status.drift == .current)
    #expect(result[1].status.drift == .missing)
    #expect(result.allSatisfy { $0.commandsRun.count == 1 })
  }

  @Test func antigravityProjectMarketplaceRefusalAllowsIndependentRegistration()
    async throws
  {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: project, source: ".", path: bundles/project, agents: [antigravity]}
        - {kind: plugin, mode: host, name: blocked, pluginId: blocked, agents: [antigravity]}
      """)
    try fixture.write(
      #"{"name":"namespace"}"#,
      at: fixture.project.appendingPathComponent("bundles/project/plugin.json"))
    try fixture.write(
      #"{"name":"different-name"}"#,
      at: fixture.home.appendingPathComponent(".gemini/config/plugins/blocked/plugin.json"))
    try fixture.write(
      #"{"plugins":{"blocked":{"enabled":false},"different-name":{"enabled":true}}}"#,
      at: fixture.home.appendingPathComponent(".gemini/config/config.json"))
    let discovery = fixture.project.appendingPathComponent(".agents/plugins.json")
    try fixture.write(#"{"entries":[{"path":"existing"}],"exclude":["some-other"]}"#, at: discovery)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(result.map(\.outcome) == [.installed, .unsupported])
    #expect(result[1].diagnostic?.contains("--scope user") == true)
    #expect(await runner.calls.isEmpty)
    let json = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: discovery)) as? [String: Any])
    #expect(
      (json["entries"] as? [[String: String]])?.compactMap { $0["path"] }
        == ["existing", "bundles/project"])
    #expect(json["exclude"] as? [String] == ["some-other"])
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.project.appendingPathComponent(".agents/local-plugins").path))
  }

  @Test func antigravityProjectDiscoveryIgnoresEscapingEntriesSymlinksAndInheritance() throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: absolute, pluginId: absolute, agents: [antigravity]}
        - {kind: plugin, mode: host, name: linked, pluginId: linked, agents: [antigravity]}
        - {kind: plugin, mode: host, name: inherited, pluginId: inherited, agents: [antigravity]}
      """)
    let outside = fixture.root.appendingPathComponent("outside")
    let absolute = outside.appendingPathComponent("absolute")
    let inherited = outside.appendingPathComponent("inherited")
    let local = fixture.project.appendingPathComponent("bundles/local")
    for bundle in [absolute, inherited, local] {
      try fixture.write("{}", at: bundle.appendingPathComponent("plugin.json"))
    }
    let plugins = fixture.project.appendingPathComponent(".agents/plugins")
    try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      at: plugins.appendingPathComponent("linked"), withDestinationURL: absolute)
    let inheritedManifest = #"{"entries":[{"path":"inherited"}],"exclude":["local"]}"#
    try fixture.write(inheritedManifest, at: outside.appendingPathComponent("plugins.json"))
    try fixture.write(
      #"{"entries":[{"path":"\#(inherited.path)"},{"path":"bundles/local"}]}"#,
      at: fixture.project.appendingPathComponent("nested.json"))
    try fixture.write(
      """
      {"entries":[{"path":"\(absolute.path)"}],
       "inherits":[{"path":"nested.json"},{"path":"\(outside.path)/plugins.json"}]}
      """,
      at: fixture.project.appendingPathComponent(".agents/plugins.json"))

    let project = try HostPluginExecutor.inspect(
      agents: [.antigravity], environment: fixture.environment)
    for id in ["absolute", "linked", "inherited"] {
      let status = try #require(project.first { $0.pluginId == id })
      #expect(status.installed == nil)
      #expect(status.effectiveEnabled == nil)
      #expect(status.drift == .unsupported)
      #expect(status.locations.isEmpty)
    }
    #expect(project.first { $0.pluginId == "local" }?.effectiveEnabled == true)

    let userConfig = fixture.home.appendingPathComponent(".gemini/config")
    try fixture.write(
      #"{"entries":[{"path":"\#(absolute.path)"}]}"#,
      at: userConfig.appendingPathComponent("plugins.json"))
    let userPlugins = userConfig.appendingPathComponent("plugins")
    try FileManager.default.createDirectory(at: userPlugins, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      at: userPlugins.appendingPathComponent("linked"), withDestinationURL: absolute)
    let user = try HostPluginExecutor.inspect(
      scope: .user, agents: [.antigravity], environment: fixture.environment)
    #expect(user.count == 2)
    #expect(user.allSatisfy { $0.effectiveEnabled == true })
  }

  @Test func antigravityExternalProjectBundleMaterializesAndRefreshesWithoutDryRunWrites()
    async throws
  {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareExternalAntigravityBundle()
    let scripts = source.appendingPathComponent("scripts")
    let script = scripts.appendingPathComponent("check")
    let manifest = source.appendingPathComponent("plugin.json")
    try fixture.write("original", at: script)
    try #require(chmod(script.path, 0o773) == 0)
    try #require(chmod(manifest.path, 0o664) == 0)
    try FileManager.default.createSymbolicLink(
      atPath: source.appendingPathComponent("check").path, withDestinationPath: "scripts/check")
    try FileManager.default.createSymbolicLink(
      atPath: source.appendingPathComponent("script-alias").path, withDestinationPath: "scripts")
    defer {
      _ = chmod(source.path, 0o755)
      _ = chmod(scripts.path, 0o755)
    }
    try #require(chmod(source.path, 0o555) == 0)
    try #require(chmod(scripts.path, 0o555) == 0)
    let registry = fixture.project.appendingPathComponent(".agents/plugins.json")
    try fixture.write(
      #"{"entries":[{"path":"existing"}],"exclude":["unrelated"]}"#, at: registry)
    let destination = fixture.project.appendingPathComponent(".agents/local-plugins/review")
    let installedScript = destination.appendingPathComponent("scripts/check")
    let runner = RecordingHostRunner { _, _ in .failed }

    let before = try FileHash.folderHash(fixture.root)
    let preview = try HostPluginExecutor.preview(
      agents: [.antigravity], environment: fixture.environment)
    let dryRun = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: false, environment: fixture.environment, runner: runner)
    #expect(preview.first?.status.drift == .missing)
    let copy = try #require(preview.first?.fileChanges.first)
    #expect(copy.action == .copy)
    let copySource = try #require(copy.source)
    #expect(PathSafety.realPath(copySource.path) == PathSafety.realPath(source.path))
    #expect(copy.destination.path == destination.path)
    let encoded = try JSONEncoder().encode(try #require(preview.first))
    #expect(try JSONDecoder().decode(HostPluginPreview.self, from: encoded) == preview.first)
    var earlier = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    earlier.removeValue(forKey: "fileChanges")
    let earlierBytes = try JSONSerialization.data(withJSONObject: earlier)
    #expect(
      try JSONDecoder().decode(HostPluginPreview.self, from: earlierBytes).fileChanges.isEmpty)
    #expect(dryRun.first?.preview == preview.first)
    #expect(dryRun.first?.outcome == nil)
    #expect(try FileHash.folderHash(fixture.root) == before)

    func apply() async throws -> HostPluginSyncResult {
      try #require(
        try await HostPluginExecutor.sync(
          agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner
        ).first)
    }
    let first = try await apply()
    #expect(first.outcome == .installed)
    #expect(first.status.effectiveEnabled == true)
    #expect(first.status.drift == .current)
    #expect(
      first.status.locations.map { PathSafety.realPath($0.path) } == [
        PathSafety.realPath(destination.path)
      ])
    #expect(try String(contentsOf: installedScript, encoding: .utf8) == "original")
    #expect(try posixMode(installedScript) == 0o555)
    #expect(try posixMode(destination.appendingPathComponent("plugin.json")) == 0o444)
    #expect(try posixMode(destination) & 0o700 == 0o700)
    #expect(try posixMode(destination.appendingPathComponent("scripts")) & 0o700 == 0o700)
    #expect(try posixMode(manifest) == 0o664)
    #expect(try posixMode(script) == 0o773)
    #expect(try posixMode(source) == 0o555)
    #expect(try posixMode(scripts) == 0o555)
    #expect(
      try FileManager.default.destinationOfSymbolicLink(
        atPath: destination.appendingPathComponent("check").path) == "scripts/check")
    #expect(
      try FileManager.default.destinationOfSymbolicLink(
        atPath: destination.appendingPathComponent("script-alias").path) == "scripts")
    let current = try HostPluginExecutor.preview(
      agents: [.antigravity], environment: fixture.environment)
    #expect(current.first?.status.drift == .current)
    let registered = try Data(contentsOf: registry)
    let json = try #require(JSONSerialization.jsonObject(with: registered) as? [String: Any])
    #expect(
      (json["entries"] as? [[String: String]])?.compactMap { $0["path"] }
        == ["existing", ".agents/local-plugins/review"])
    #expect(json["exclude"] as? [String] == ["unrelated"])
    #expect(try await apply().outcome == .unchanged)

    try fixture.write("revised", at: script)
    let inspected = try HostPluginExecutor.inspect(
      agents: [.antigravity], environment: fixture.environment)
    #expect(inspected.first?.drift == .content)
    let beforeRefresh = try FileHash.folderHash(fixture.root)
    let changedPreview = try HostPluginExecutor.preview(
      agents: [.antigravity], environment: fixture.environment)
    #expect(changedPreview.first?.status.drift == .content)
    #expect(changedPreview.first?.fileChanges == [copy])
    let dryRefresh = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: false, environment: fixture.environment, runner: runner)
    #expect(dryRefresh.first?.preview == changedPreview.first)
    #expect(try FileHash.folderHash(fixture.root) == beforeRefresh)
    let refreshed = try await apply()
    #expect(refreshed.outcome == .updated)
    #expect(refreshed.status.drift == .current)
    #expect(try String(contentsOf: installedScript, encoding: .utf8) == "revised")
    #expect(try posixMode(installedScript) == 0o555)
    #expect(try posixMode(script) == 0o773)
    #expect(try posixMode(destination.appendingPathComponent("scripts")) & 0o700 == 0o700)

    try #require(chmod(script.path, 0o664) == 0)
    #expect(
      try HostPluginExecutor.preview(environment: fixture.environment).first?.status.drift
        == .content)
    #expect(try await apply().status.drift == .current)
    #expect(try posixMode(installedScript) == 0o444)
    #expect(try await apply().outcome == .unchanged)
    #expect(try Data(contentsOf: registry) == registered)
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: ["plugin.json", "scripts/check", ".", "scripts"])
  func antigravityExternalProjectBundleRefreshesPermissionDrift(_ path: String) async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareExternalAntigravityBundle()
    let script = source.appendingPathComponent("scripts/check")
    try fixture.write("check", at: script)
    try #require(chmod(source.appendingPathComponent("plugin.json").path, 0o644) == 0)
    try #require(chmod(script.path, 0o751) == 0)
    let destination = fixture.project.appendingPathComponent(".agents/local-plugins/review")
    let runner = RecordingHostRunner { _, _ in .failed }

    func apply() async throws -> HostPluginSyncResult {
      try #require(
        try await HostPluginExecutor.sync(
          agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner
        ).first)
    }

    #expect(try await apply().outcome == .installed)
    let changed = path == "." ? destination : destination.appendingPathComponent(path)
    let mode = try posixMode(changed)
    let isDirectory = path == "." || path == "scripts"
    defer { if isDirectory { _ = chmod(changed.path, mode) } }
    let driftedMode = isDirectory ? mode & ~0o200 : mode | 0o200
    try #require(chmod(changed.path, driftedMode) == 0)
    #expect(try FileHash.folderHash(source) == FileHash.folderHash(destination))
    #expect(try FileHash.executableFlags(source) == FileHash.executableFlags(destination))

    let preview = try HostPluginExecutor.preview(
      agents: [.antigravity], environment: fixture.environment)
    #expect(preview.first?.status.drift == .content)
    #expect(try posixMode(changed) == driftedMode)
    #expect(try await apply().status.drift == .current)
    #expect(try posixMode(changed) == mode)
    #expect(try posixMode(destination.appendingPathComponent("plugin.json")) == 0o444)
    #expect(try posixMode(destination.appendingPathComponent("scripts/check")) == 0o555)
    let unchanged = try await apply()
    #expect(unchanged.outcome == .unchanged)
    #expect(unchanged.status.drift == .current)
  }

  @Test func antigravityProjectContainmentComparesFilesystemSpelling() async throws {
    let fixture = try HostPluginFixture()
    let composed = fixture.root.path + "/caf\u{E9}"
    let decomposed = fixture.root.path + "/cafe\u{301}"
    #expect(!PathSafety.isContained(decomposed + "/review", in: composed))
    let project = URL(fileURLWithPath: composed)
    let sibling = URL(fileURLWithPath: decomposed)
    let external = sibling.appendingPathComponent("review")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
    // APFS may resolve the two spellings to the same directory; ext4 can keep them distinct.
    guard !FileManager.default.fileExists(atPath: decomposed) else { return }
    try fixture.write("{}", at: external.appendingPathComponent("plugin.json"))
    var environment = fixture.environment
    environment.projectDirectory = project
    let store = StateStore(scope: .project, environment: environment)
    try fixture.write(
      """
      version: 1
      sources: {pack: {path: "\(sibling.path)"}}
      components:
        - {kind: plugin, mode: host, name: review, source: pack, path: review, agents: [antigravity]}
      """, at: store.declarationURL)
    let registry = project.appendingPathComponent(".agents/plugins.json")
    try fixture.write(#"{"entries":[{"path":"\#(external.path)"}]}"#, at: registry)
    let preview = try #require(
      HostPluginExecutor.preview(agents: [.antigravity], environment: environment).first)
    #expect(preview.status.effectiveEnabled == nil)
    #expect(preview.status.drift == .missing)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: environment, runner: runner)
    #expect(result.first?.status.drift == .current)
    #expect(result.first?.status.locations.first?.lastPathComponent == "review")
    #expect(
      FileManager.default.fileExists(
        atPath: project.appendingPathComponent(
          ".agents/local-plugins/review/plugin.json"
        ).path))
  }

  @Test func antigravityExternalBundleCannotEncloseTheProject() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      sources: {pack: {path: ..}}
      components:
        - {kind: plugin, mode: host, name: enclosing, source: pack, path: ".", agents: [antigravity]}
      """)
    try fixture.write("{}", at: fixture.root.appendingPathComponent("plugin.json"))
    let before = try FileHash.folderHash(fixture.root)
    let preview = try HostPluginExecutor.preview(
      agents: [.antigravity], environment: fixture.environment)
    #expect(preview.first?.status.drift == .unsupported)
    #expect(preview.first?.status.diagnostic?.contains("overlaps the project") == true)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.outcome == .unsupported)
    #expect(try FileHash.folderHash(fixture.root) == before)
    #expect(await runner.calls.isEmpty)
  }

  @Test func antigravityCaseAliasesCannotOverwriteAnotherExternalBundle() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      sources: {first: {path: ../first}, second: {path: ../second}}
      components:
        - {kind: plugin, mode: host, name: first, source: first, path: Review, agents: [antigravity]}
        - {kind: plugin, mode: host, name: second, source: second, path: review, agents: [antigravity]}
      """)
    try fixture.write(
      #"{"name":"first"}"#, at: fixture.root.appendingPathComponent("first/Review/plugin.json"))
    try fixture.write(
      #"{"name":"second"}"#, at: fixture.root.appendingPathComponent("second/review/plugin.json"))
    let probe = fixture.project.appendingPathComponent("CaseProbe")
    try fixture.write("", at: probe)
    let aliases = FileManager.default.fileExists(
      atPath: fixture.project.appendingPathComponent("caseprobe").path)
    try FileManager.default.removeItem(at: probe)
    let caseSensitive = try? fixture.project.resourceValues(forKeys: [
      .volumeSupportsCaseSensitiveNamesKey
    ])
    .volumeSupportsCaseSensitiveNames
    let before = try FileHash.folderHash(fixture.project)
    let preview = try HostPluginExecutor.preview(
      agents: [.antigravity], environment: fixture.environment)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    if aliases || caseSensitive == nil {
      #expect(preview.map(\.status.drift) == [.unsupported, .unsupported])
      #expect(result.map(\.outcome) == [.unsupported, .unsupported])
      #expect(try FileHash.folderHash(fixture.project) == before)
    } else {
      #expect(result.map(\.outcome) == [.installed, .installed])
      for (id, name) in [("Review", "first"), ("review", "second")] {
        let url = fixture.project.appendingPathComponent(
          ".agents/local-plugins/" + id + "/plugin.json")
        #expect(try String(contentsOf: url, encoding: .utf8) == #"{"name":"\#(name)"}"#)
      }
    }
    #expect(await runner.calls.isEmpty)
  }

  @Test func antigravityCaseAliasCannotOverwriteAPreviouslyInstalledBundle() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      sources: {pack: {path: ../first}}
      components:
        - {kind: plugin, mode: host, name: first, source: pack, path: Review, agents: [antigravity]}
      """)
    let original = #"{"name":"first"}"#
    try fixture.write(original, at: fixture.root.appendingPathComponent("first/Review/plugin.json"))
    let runner = RecordingHostRunner { _, _ in .failed }
    let installed = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    #expect(installed.first?.outcome == .installed)

    _ = try fixture.declareExternalAntigravityBundle()
    let catalog = fixture.project.appendingPathComponent(".agents/local-plugins")
    let aliases = FileManager.default.fileExists(
      atPath: catalog.appendingPathComponent("review").path)
    let before = try FileHash.folderHash(fixture.project)
    let preview = try HostPluginExecutor.preview(
      agents: [.antigravity], environment: fixture.environment)
    let result = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    if aliases {
      #expect(preview.first?.status.drift == .unsupported)
      #expect(preview.first?.status.diagnostic?.contains("different spelling") == true)
      #expect(result.first?.outcome == .unsupported)
      #expect(try FileHash.folderHash(fixture.project) == before)
      let manifest = catalog.appendingPathComponent("Review/plugin.json")
      #expect(try String(contentsOf: manifest, encoding: .utf8) == original)
    } else {
      #expect(result.first?.outcome == .installed)
      let manifest = catalog.appendingPathComponent("review/plugin.json")
      #expect(try String(contentsOf: manifest, encoding: .utf8) == #"{"name":"review"}"#)
      #expect(
        !FileManager.default.fileExists(atPath: catalog.appendingPathComponent("Review").path))
    }
    #expect(await runner.calls.isEmpty)
  }

  @Test func antigravityCaseAliasBlocksRefreshOfTheAlreadyInstalledSpelling() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      sources: {pack: {path: ../first}}
      components:
        - {kind: plugin, mode: host, name: first, source: pack, path: Review, agents: [antigravity]}
      """)
    let source = fixture.root.appendingPathComponent("first/Review/plugin.json")
    let original = #"{"name":"first"}"#
    try fixture.write(original, at: source)
    let runner = RecordingHostRunner { _, _ in .failed }
    let installed = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    #expect(installed.first?.outcome == .installed)

    let catalog = fixture.project.appendingPathComponent(".agents/local-plugins")
    guard FileManager.default.fileExists(atPath: catalog.appendingPathComponent("review").path)
    else { return }
    try fixture.declare(
      """
      sources: {first: {path: ../first}, second: {path: ../second}}
      components:
        - {kind: plugin, mode: host, name: first, source: first, path: Review, agents: [antigravity]}
        - {kind: plugin, mode: host, name: second, source: second, path: review, agents: [antigravity]}
      """)
    try fixture.write(#"{"name":"updated"}"#, at: source)
    try fixture.write(
      #"{"name":"second"}"#, at: fixture.root.appendingPathComponent("second/review/plugin.json"))
    let before = try FileHash.folderHash(fixture.project)
    let preview = try HostPluginExecutor.preview(
      agents: [.antigravity], environment: fixture.environment)
    #expect(preview.map(\.status.drift) == [.unsupported, .unsupported])
    let result = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    #expect(result.map(\.outcome) == [.unsupported, .unsupported])
    #expect(try FileHash.folderHash(fixture.project) == before)
    #expect(
      try String(contentsOf: catalog.appendingPathComponent("Review/plugin.json"), encoding: .utf8)
        == original)
  }

  @Test(arguments: [
    #"{"entries":[{"path":".agents/local-plugins/other","exclude":["other"]}]}"#,
    #"{"entries":[]}"#,
  ])
  func antigravityExternalRegistrationDoesNotExposeUnadmittedSibling(_ original: String)
    async throws
  {
    let fixture = try HostPluginFixture()
    _ = try fixture.declareExternalAntigravityBundle()
    let native = fixture.project.appendingPathComponent(".agents")
    let registry = native.appendingPathComponent("plugins.json")
    try fixture.write("{}", at: native.appendingPathComponent("local-plugins/other/plugin.json"))
    try fixture.write(original, at: registry)
    let runner = RecordingHostRunner { _, _ in .failed }
    let preview = try HostPluginExecutor.preview(
      agents: [.antigravity], environment: fixture.environment)
    #expect(
      preview.first?.configurationChanges.first?.after
        == .appendPath(".agents/local-plugins/review"))
    let result = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.status.effectiveEnabled == true)
    #expect(result.first?.status.drift == .current)
    let inspection = try HostPluginExecutor.inspect(
      agents: [.antigravity], environment: fixture.environment)
    #expect(inspection.allSatisfy { $0.pluginId != "other" })
    let json = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: registry)) as? [String: Any])
    let entries = try #require(json["entries"] as? [[String: Any]])
    let before = try #require(
      JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any])
    let priorEntries = try #require(before["entries"] as? [[String: Any]])
    #expect(
      entries.map { NSDictionary(dictionary: $0) }
        == (priorEntries + [["path": ".agents/local-plugins/review"]]).map {
          NSDictionary(dictionary: $0)
        })
  }

  @Test func antigravityExternalRegistrationPreservesAnInheritedSiblingBundle() async throws {
    let fixture = try HostPluginFixture()
    _ = try fixture.declareExternalAntigravityBundle()
    let native = fixture.project.appendingPathComponent(".agents")
    let approved = fixture.project.appendingPathComponent("approved/other")
    try fixture.write(#"{"name":"approved"}"#, at: approved.appendingPathComponent("plugin.json"))
    try fixture.write(
      #"{"name":"other","disabled":true}"#,
      at: native.appendingPathComponent("local-plugins/other/plugin.json"))
    try fixture.write(
      #"{"entries":[{"path":"approved/other"}]}"#,
      at: fixture.project.appendingPathComponent("inherited.json"))
    let registry = native.appendingPathComponent("plugins.json")
    try fixture.write(#"{"inherits":[{"path":"inherited.json"}]}"#, at: registry)

    let before = try HostPluginExecutor.inspect(
      agents: [.antigravity], environment: fixture.environment)
    let sibling = try #require(before.first { $0.pluginId == "other" })
    #expect(sibling.effectiveEnabled == true)
    #expect(
      sibling.locations.map { PathSafety.realPath($0.path) } == [PathSafety.realPath(approved.path)]
    )
    let preview = try HostPluginExecutor.preview(
      agents: [.antigravity], environment: fixture.environment)
    #expect(
      preview.first?.configurationChanges.first?.after
        == .appendPath(".agents/local-plugins/review"))
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.status.drift == .current)
    let after = try HostPluginExecutor.inspect(
      agents: [.antigravity], environment: fixture.environment)
    #expect(after.first { $0.pluginId == "other" } == sibling)
    let json = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: registry)) as? [String: Any])
    #expect(
      (json["entries"] as? [[String: String]])?.compactMap { $0["path"] }
        == [".agents/local-plugins/review"])
  }

  @Test func antigravityDirectAliasDoesNotRegisterTheDestinationID() async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareExternalAntigravityBundle()
    let catalog = fixture.project.appendingPathComponent(".agents/local-plugins")
    let bundle = catalog.appendingPathComponent("review")
    try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: source, to: bundle)
    let aliases = fixture.project.appendingPathComponent("aliases")
    try FileManager.default.createDirectory(at: aliases, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      at: aliases.appendingPathComponent("short"), withDestinationURL: bundle)
    let registry = fixture.project.appendingPathComponent(".agents/plugins.json")
    try fixture.write(#"{"entries":[{"path":"aliases/short"}]}"#, at: registry)
    let preview = try HostPluginExecutor.preview(
      agents: [.antigravity], environment: fixture.environment)
    #expect(preview.first?.status.drift == .missing)
    #expect(
      preview.first?.configurationChanges.first?.after
        == .appendPath(".agents/local-plugins/review"))
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.outcome == .failed)
    #expect(result.first?.diagnostic?.contains("unmanaged") == true)
    let json = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: registry)) as? [String: Any])
    #expect(
      (json["entries"] as? [[String: String]])?.compactMap { $0["path"] } == ["aliases/short"])
  }

  @Test(arguments: [
    #""exclude":["other"]"#, #""exclude":["other","review"]"#,
    #""include_only":["kept"]"#,
  ])
  func antigravityExternalRegistrationPreservesCatalogFilters(_ filter: String) async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareExternalAntigravityBundle()
    let native = fixture.project.appendingPathComponent(".agents")
    let registry = native.appendingPathComponent("plugins.json")
    try fixture.write("{}", at: native.appendingPathComponent("local-plugins/other/plugin.json"))
    let original =
      #"{"entries":[{"path":"./.agents/local-plugins",\#(filter)}],"exclude":["unrelated"]}"#
    try fixture.write(original, at: registry)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.status.effectiveEnabled == true)
    #expect(result.first?.status.drift == .current)
    let inspection = try HostPluginExecutor.inspect(
      agents: [.antigravity], environment: fixture.environment)
    #expect(inspection.allSatisfy { $0.pluginId != "other" })
    let bytes = try Data(contentsOf: registry)
    do {
      let json = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
      let entries = try #require(json["entries"] as? [[String: Any]])
      #expect(
        entries.map { $0["path"] as? String } == [
          "./.agents/local-plugins", ".agents/local-plugins/review",
        ])
      let before = try #require(
        JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any])
      let originalEntry = try #require((before["entries"] as? [[String: Any]])?.first)
      #expect(
        entries.first.map { NSDictionary(dictionary: $0) }
          == NSDictionary(dictionary: originalEntry))
      #expect(json["exclude"] as? [String] == ["unrelated"])
    }
    try fixture.write("updated", at: source.appendingPathComponent("description.txt"))
    let refresh = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    #expect(refresh.first?.status.drift == .current)
    #expect(try Data(contentsOf: registry) == bytes)
  }

  @Test(arguments: [false, true])
  func antigravityMatchingCopyWithEscapingLinkCannotBeAccepted(_ registered: Bool) async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareExternalAntigravityBundle()
    let native = fixture.project.appendingPathComponent(".agents")
    let destination = native.appendingPathComponent("local-plugins/review")
    try FileManager.default.createDirectory(
      at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: source, to: destination)
    for root in [source, destination] {
      try FileManager.default.createSymbolicLink(
        atPath: root.appendingPathComponent("escape").path, withDestinationPath: "../outside.txt")
    }
    #expect(try FileHash.folderHash(source) == FileHash.folderHash(destination))
    if registered {
      try fixture.write(
        #"{"entries":[{"path":".agents/local-plugins"}]}"#,
        at: native.appendingPathComponent("plugins.json"))
    }
    let before = try FileHash.folderHash(fixture.root)
    let preview = try HostPluginExecutor.preview(
      agents: [.antigravity], environment: fixture.environment)
    #expect(preview.first?.status.drift == .unsupported)
    #expect(preview.first?.status.diagnostic?.contains("symlink escapes installed subtree") == true)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.outcome == .unsupported)
    #expect(try FileHash.folderHash(fixture.root) == before)
  }

  @Test(arguments: [".antigravity-plugin", "plugin.json"])
  func antigravityInProjectBundleCannotRegisterAnEscapingManifest(_ leaf: String) async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: review, source: ".", path: bundles/review, agents: [antigravity]}
      """)
    let bundle = fixture.project.appendingPathComponent("bundles/review")
    try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
    let outside = fixture.root.appendingPathComponent("outside/plugin.json")
    try fixture.write("{}", at: outside)
    try FileManager.default.createSymbolicLink(
      at: bundle.appendingPathComponent(leaf),
      withDestinationURL: leaf == "plugin.json" ? outside : outside.deletingLastPathComponent())
    let before = try FileHash.folderHash(fixture.project)
    let preview = try HostPluginExecutor.preview(
      agents: [.antigravity], environment: fixture.environment)
    #expect(preview.first?.status.drift == .unsupported)
    #expect(preview.first?.status.effectiveEnabled == nil)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.outcome == .unsupported)
    #expect(try FileHash.folderHash(fixture.project) == before)

    try fixture.write(
      #"{"entries":[{"path":"bundles/review"}]}"#,
      at: fixture.project.appendingPathComponent(".agents/plugins.json"))
    let inventory = try HostPluginLocations(environment: fixture.environment).inventory(
      agent: .antigravity, scope: .project)
    #expect(inventory.plugins["review"] == nil)
  }

  @Test func antigravityExternalProjectBundleUsesExclusionWhenDisabled() async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareExternalAntigravityBundle(enabled: false)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.status.installed == true)
    #expect(result.first?.status.explicitEnabled == false)
    #expect(result.first?.status.effectiveEnabled == false)
    #expect(result.first?.status.drift == .current)
    let registry = fixture.project.appendingPathComponent(".agents/plugins.json")
    let json = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: registry)) as? [String: Any])
    #expect(json["exclude"] as? [String] == ["review"])
    let repeated = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    #expect(repeated.first?.outcome == .unchanged)
    try fixture.write("new", at: source.appendingPathComponent("content.txt"))
    let refreshed = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    #expect(refreshed.first?.outcome == .updated)
    #expect(refreshed.first?.status.effectiveEnabled == false)
    #expect(await runner.calls.isEmpty)
  }

  @Test func antigravityExternalProjectBundlesCannotShareTheSameDestination() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      sources: {first: {path: ../first}, second: {path: ../second}}
      components:
        - {kind: plugin, mode: host, name: first, source: first, path: review, agents: [antigravity]}
        - {kind: plugin, mode: host, name: second, source: second, path: review, agents: [antigravity]}
      """)
    for path in ["first/review", "second/review"] {
      try fixture.write("{}", at: fixture.root.appendingPathComponent(path + "/plugin.json"))
    }
    let before = try FileHash.folderHash(fixture.project)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    #expect(result.map(\.outcome) == [.unsupported, .unsupported])
    #expect(try FileHash.folderHash(fixture.project) == before)
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [false, true])
  func antigravityExternalProjectBundleRejectsEscapingSourceLink(_ refresh: Bool) async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareExternalAntigravityBundle()
    let runner = RecordingHostRunner { _, _ in .failed }
    if refresh {
      let first = try await HostPluginExecutor.sync(
        agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
      #expect(first.first?.outcome == .installed)
    }
    let outside = source.deletingLastPathComponent().appendingPathComponent("outside.txt")
    try fixture.write("not part of the bundle", at: outside)
    try FileManager.default.createSymbolicLink(
      atPath: source.appendingPathComponent("escape").path, withDestinationPath: "../outside.txt")
    let native = fixture.project.appendingPathComponent(".agents")
    let before =
      FileManager.default.fileExists(atPath: native.path)
      ? try FileHash.folderHash(native) : nil
    let result = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.outcome == .failed)
    #expect(result.first?.diagnostic?.contains("symlink escapes installed subtree") == true)
    if let before {
      #expect(try FileHash.folderHash(native) == before)
    } else {
      #expect(try FileManager.default.contentsOfDirectory(atPath: native.path) == [".facet"])
    }
    let store = StateStore(scope: .project, environment: fixture.environment)
    #expect(
      !FileManager.default.fileExists(
        atPath: store.stateDirectory.appendingPathComponent("transaction.json").path))
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [".agents/local-plugins", ".agents/local-plugins/review"])
  func antigravityExternalProjectBundleRejectsDestinationSymlink(_ path: String) async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareExternalAntigravityBundle()
    let link = fixture.project.appendingPathComponent(path)
    try FileManager.default.createDirectory(
      at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
    let before = try FileHash.folderHash(fixture.root)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      agents: [.antigravity], apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.outcome == .unsupported)
    #expect(try FileHash.folderHash(fixture.root) == before)
    #expect(await runner.calls.isEmpty)
  }

  @Test func antigravityExternalProjectBundleRollsBackWhenRegistryPublicationFails() throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareExternalAntigravityBundle().resolvingSymlinksInPath()
    let native = fixture.project.appendingPathComponent(".agents")
    let registry = native.appendingPathComponent("plugins.json")
    let original = #"{"exclude":["unrelated"]}"#
    try fixture.write(original, at: registry)
    let store = StateStore(scope: .project, environment: fixture.environment)
    let copy = try HostPluginConfigurationRoute.AntigravityBundleCopy(
      id: "review", source: source, hash: "sha256:" + FileHash.folderHash(source),
      executableFlags: FileHash.executableFlags(source))
    enum Failure: Error { case beforeRegistryPublication }
    #expect(throws: Failure.beforeRegistryPublication) {
      try HostPluginConfigurationRoute.antigravityProject.edit(
        store: store, maximumFileBytes: 1024, antigravityCopy: copy,
        checkpoint: { point in
          if point == TransactionCheckpoint.publication(0, .created).name {
            #expect(
              try posixMode(native.appendingPathComponent("local-plugins/review/plugin.json"))
                & 0o222 == 0)
            throw Failure.beforeRegistryPublication
          }
        },
        transform: { _ in
          Data(#"{"entries":[{"path":".agents/local-plugins"}],"exclude":["unrelated"]}"#.utf8)
        })
    }
    #expect(try String(contentsOf: registry, encoding: .utf8) == original)
    let entries = try FileManager.default.contentsOfDirectory(atPath: native.path)
    #expect(Set(entries).subtracting(["local-plugins", ".facet"]) == ["plugins.json"])
    if entries.contains("local-plugins") {
      #expect(
        try FileManager.default.contentsOfDirectory(
          atPath: native.appendingPathComponent("local-plugins").path
        ).isEmpty)
    }
    #expect(
      !FileManager.default.fileExists(
        atPath: store.stateDirectory.appendingPathComponent("transaction.json").path))
  }

  @Test func antigravityUserUsesDirectoryIdentityAndValidatesBeforeInstall() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      sources: {pack: {path: ./pack}}
      components:
        - {kind: plugin, mode: host, name: local, source: pack, path: bundle, agents: [antigravity], enabled: false}
      """, scope: .user)
    let local = fixture.project.appendingPathComponent("pack/bundle")
    let manifest = #"{"name":"display-name"}"#
    try fixture.write(manifest, at: local.appendingPathComponent("plugin.json"))
    let preview = try fixture.previewVendor(.antigravity)
    #expect(
      preview.commands == [
        ["agy", "plugin", "validate", local.path],
        ["agy", "plugin", "install", local.path],
        ["agy", "plugin", "disable", "bundle"],
      ])
    let runner = RecordingHostRunner { argv, _ in
      do {
        let bundle = URL(fileURLWithPath: argv[3], isDirectory: true)
        switch argv[2] {
        case "validate", "install":
          #expect(
            try String(contentsOf: bundle.appendingPathComponent("plugin.json"), encoding: .utf8)
              == manifest)
          #expect(try posixMode(bundle.deletingLastPathComponent()) == 0o700)
          if argv[2] == "install" {
            let installed = fixture.home.appendingPathComponent(
              ".gemini/config/plugins/bundle/plugin.json")
            try fixture.write(
              String(contentsOf: bundle.appendingPathComponent("plugin.json"), encoding: .utf8),
              at: installed)
          }
        case "disable" where argv[3] == "bundle":
          try fixture.write(
            #"{"plugins":{"bundle":{"enabled":false}}}"#,
            at: fixture.home.appendingPathComponent(".gemini/config/config.json"))
        default: return .failed
        }
        return .success
      } catch { return .failed }
    }
    let result = try await fixture.syncVendor(.antigravity, runner: runner)
    #expect(result.outcome == .installed)
    #expect(result.status.explicitEnabled == false)
    #expect(await runner.calls == result.commandsRun)
    try expectStagedAntigravityCommands(result.commandsRun, source: local)
  }

  @Test func processRunnerClosesInputClassifiesAuthenticationAndBoundsTimeout() async throws {
    let fixture = try HostPluginFixture()
    let command = fixture.root.appendingPathComponent("mock-host")
    try fixture.write(
      """
      #!/bin/sh
      test "$HOME" = "$1" || exit 2
      if read -r line; then exit 3; fi
      if test "$2" = auth; then
        echo 'Authentication required' >&2
        exit 1
      fi
      if test "$2" = sleep; then /bin/sleep 30; fi
      """, at: command)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
    var environment = fixture.environment
    environment.environment["PATH"] = fixture.root.path
    let runner = ProcessHostPluginCommandRunner(timeout: .seconds(15))
    let shortTimeout = ProcessHostPluginCommandRunner(timeout: .seconds(1))
    #expect(
      await runner.run(argv: ["mock-host", fixture.home.path, "ok"], environment: environment)
        == .success)
    #expect(
      await runner.run(argv: ["mock-host", fixture.home.path, "auth"], environment: environment)
        == .authRequired)
    #expect(
      await shortTimeout.run(
        argv: ["mock-host", fixture.home.path, "sleep"], environment: environment) == .timeout)
    #expect(await runner.run(argv: ["absent-host"], environment: environment) == .cliUnavailable)
  }
}

actor RecordingHostRunner: HostPluginCommandRunner {
  private(set) var calls: [[String]] = []
  let action: @Sendable ([String], RuntimeEnvironment) -> HostPluginCommandResult

  init(_ action: @escaping @Sendable ([String], RuntimeEnvironment) -> HostPluginCommandResult) {
    self.action = action
  }

  func run(argv: [String], environment: RuntimeEnvironment) async -> HostPluginCommandResult {
    calls.append(argv)
    return action(argv, environment)
  }
}

private func posixMode(_ url: URL) throws -> mode_t {
  var info = stat()
  try #require(lstat(url.path, &info) == 0)
  return info.st_mode & 0o7777
}

private func expectStagedAntigravityCommands(_ calls: [[String]], source: URL) throws {
  try #require(calls.count >= 2 && calls[0].count == 4 && calls[1].count == 4)
  let staged = URL(fileURLWithPath: calls[0][3], isDirectory: true)
  #expect(calls[0] == ["agy", "plugin", "validate", staged.path])
  #expect(calls[1] == ["agy", "plugin", "install", staged.path])
  #expect(staged.lastPathComponent == source.lastPathComponent)
  #expect(staged.path != source.path)
  #expect(!FileManager.default.fileExists(atPath: staged.deletingLastPathComponent().path))
}

final class HostPluginFixture: Sendable {
  let root: URL
  let environment: RuntimeEnvironment
  var home: URL { environment.homeDirectory }
  var project: URL { environment.projectDirectory }

  init(variables: [String: String] = [:], git: FakeGitSourceBackend? = nil) throws {
    root = try FixtureDirectory.path(prefix: "host-plugin-tests-")
    var environment = RuntimeEnvironment(
      projectDirectory: root.appendingPathComponent("project"),
      homeDirectory: root.appendingPathComponent("home"), environment: variables)
    environment.gitSourceOverride = git
    self.environment = environment
    for directory in [environment.homeDirectory, environment.projectDirectory] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
  }

  deinit { try? FileManager.default.removeItem(at: root) }

  func write(_ text: String, at url: URL) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
  }

  func declare(_ text: String, scope: InstallScope = .project) throws {
    let store = StateStore(scope: scope, environment: environment)
    try write("version: 1\n" + text, at: store.declarationURL)
  }

  func declareExternalAntigravityBundle(enabled: Bool = true) throws -> URL {
    try declare(
      """
      sources: {pack: {path: ../pack}}
      components:
        - {kind: plugin, mode: host, name: review, source: pack, path: review, agents: [antigravity], enabled: \(enabled)}
      """)
    let source = root.appendingPathComponent("pack/review")
    try write(#"{"name":"review"}"#, at: source.appendingPathComponent("plugin.json"))
    return source
  }

  func codexBundle(_ path: String) throws {
    try write(
      #"{"name":"github"}"#,
      at: home.appendingPathComponent(".codex/plugins/cache/" + path + "/.codex-plugin/plugin.json")
    )
  }

  func skill(
    path: URL, name: String, description: String, extra: String = ""
  ) throws {
    try write(
      "---\nname: '\(name)'\ndescription: '\(description)'\n\(extra)---\n\nBody\n",
      at: path.appendingPathComponent("SKILL.md"))
  }
}

extension HostPluginExecutorTests {
  @Test func projectCodexSymlinkCannotToggleUserSettings() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: github, pluginId: github@curated, enabled: false, agents: [codex]}
      """)
    let userConfig = fixture.home.appendingPathComponent(".codex/config.toml")
    try fixture.write(#"[plugins."github@curated"]"# + "\nenabled = true\n", at: userConfig)
    try fixture.codexBundle("curated/github/1")
    try FileManager.default.createSymbolicLink(
      at: fixture.project.appendingPathComponent(".codex"),
      withDestinationURL: userConfig.deletingLastPathComponent())
    let before = try Data(contentsOf: userConfig)
    let preview = try HostPluginExecutor.preview(environment: fixture.environment)
    #expect(preview.first?.status.drift == .unsupported)
    #expect(preview.first?.configurationChanges.isEmpty == true)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.outcome == .unsupported)
    #expect(result.first?.diagnostic?.contains("project authority") == true)
    #expect(await runner.calls.isEmpty)
    #expect(try Data(contentsOf: userConfig) == before)
  }

  @Test(arguments: [AgentID.codex, .claudeCode])
  func rejectsForeignMarketplaceAndUsesVerifiedBundleOrigin(_ agent: AgentID) async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      sources: {pack: {path: ./pack}}
      components:
        - {kind: plugin, mode: host, name: review, source: pack, path: review, agents: [\(agent.rawValue)]}
      """)
    let pack = fixture.project.appendingPathComponent("pack")
    let foreign = fixture.project.appendingPathComponent("unrelated")
    try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
    try fixture.write(
      #"{"name":"work","plugins":[{"name":"review","source":"./review"}]}"#,
      at: pack.appendingPathComponent(
        agent == .codex ? ".agents/plugins/marketplace.json" : ".claude-plugin/marketplace.json"))
    try fixture.write(
      #"{"name":"review"}"#, at: pack.appendingPathComponent("review/plugin.json"))
    let registration = fixture.home.appendingPathComponent(
      agent == .codex ? ".codex/config.toml" : ".claude/plugins/known_marketplaces.json")
    func registrationText(_ path: URL) -> String {
      agent == .codex
        ? "[marketplaces.work]\nsource_type = 'local'\nsource = '\(path.path)'\n"
        : #"{"work":{"source":{"source":"directory","path":"\#(path.path)"}}}"#
    }
    let foreignRegistration = registrationText(foreign)
    try fixture.write(foreignRegistration, at: registration)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.outcome == .unsupported)
    #expect(result.first?.diagnostic?.contains("provenance") == true)
    #expect(await runner.calls.isEmpty)

    let alias = fixture.project.appendingPathComponent("same-producer")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: pack)
    try fixture.write(registrationText(alias), at: registration)
    let preview = try HostPluginExecutor.preview(environment: fixture.environment)
    let host = agent == .codex ? "codex" : "claude"
    #expect(preview.first?.status.drift == .missing)
    #expect(
      preview.first?.commands.first?.prefix(3) == [
        host, "plugin", agent == .codex ? "add" : "install",
      ])

    try FileManager.default.removeItem(at: registration)
    let add = [host, "plugin", "marketplace", "add", pack.path]
    let registrationRunner = RecordingHostRunner { argv, _ in
      guard argv == add else { return .failed }
      do {
        try fixture.write(foreignRegistration, at: registration)
        return .success
      } catch { return .failed }
    }
    let readback = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: registrationRunner)
    #expect(readback.first?.outcome == .unsupported)
    #expect(await registrationRunner.calls == [add])
  }

  @Test(arguments: ["github", "git"])
  func claudeRejectsCustomCatalogPathForADefaultRepositorySelector(_ type: String) async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: review, pluginId: review@work, marketplace: https://github.com/team/work.git, agents: [claude-code]}
      """, scope: .user)
    let registry = fixture.home.appendingPathComponent(".claude/plugins/known_marketplaces.json")
    let repository =
      type == "github" ? #""repo":"team/work""# : #""url":"https://github.com/team/work.git""#
    func record(_ path: String) -> String {
      """
      {"work":{"source":{"source":"\(type)",\(repository),"path":"\(path)"}}}
      """
    }
    try fixture.write(record("catalogs/foreign.json"), at: registry)
    let runner = RecordingHostRunner { _, _ in .failed }
    let rejected = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(rejected.first?.outcome == .unsupported)
    #expect(rejected.first?.diagnostic?.contains("provenance") == true)
    #expect(await runner.calls.isEmpty)

    try fixture.write(record("./.claude-plugin/marketplace.json"), at: registry)
    let preview = try HostPluginExecutor.preview(scope: .user, environment: fixture.environment)
    #expect(
      preview.first?.commands.first == [
        "claude", "plugin", "install", "review@work", "--scope", "user",
      ])
  }

  @Test(arguments: [ClaudePluginScope.project, .local])
  func claudeInspectionMatchesDeclarationsByScope(_ declared: ClaudePluginScope) throws {
    let fixture = try HostPluginFixture()
    let locations = HostPluginLocations(environment: fixture.environment)
    try fixture.declare(
      """
      components:
        - {kind: plugin, name: review, pluginId: review@work, agents: [claude-code], claudeScope: \(declared.rawValue)}
      """)
    try fixture.writeClaudeRows([
      fixture.claudeRow(.project, installed: fixture.claudeCache("project")),
      fixture.claudeRow(.local, installed: fixture.claudeCache("local")),
    ])
    try fixture.write(
      #"{"enabledPlugins":{"inherited@work":true}}"#, at: locations.claudeSettings(.user))
    try fixture.write(
      #"{"enabledPlugins":{"private@work":false}}"#, at: locations.claudeSettings(.local))

    let entries = try HostPluginExecutor.inspect(
      agents: [.claudeCode], environment: fixture.environment)
    let review = entries.filter { $0.pluginId == "review@work" }
    #expect(review.count == 2)
    #expect(review.allSatisfy { $0.installed == true })
    #expect(review.first { $0.desiredEnabled != nil }?.claudeScope == declared)
    let unmanaged: ClaudePluginScope = declared == .project ? .local : .project
    #expect(review.first { $0.desiredEnabled == nil }?.claudeScope == unmanaged)
    #expect(entries.filter { $0.pluginId == "inherited@work" }.count == 1)
    let local = entries.filter { $0.pluginId == "private@work" }
    #expect(local.count == 1)
    #expect(local.first?.claudeScope == .local)
    #expect(local.first?.explicitEnabled == false)
  }

  @Test func claudeDetectsForeignMarketplaceDeclaredInProjectSettings() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: review, pluginId: review@work, marketplace: https://github.com/team/work.git, agents: [claude-code]}
      """, scope: .user)
    try fixture.write(
      #"{"work":{"source":{"source":"github","repo":"team/work"}}}"#,
      at: fixture.home.appendingPathComponent(".claude/plugins/known_marketplaces.json"))
    try fixture.write(
      #"{"extraKnownMarketplaces":{"work":{"source":{"source":"github","repo":"other/work"}}}}"#,
      at: fixture.project.appendingPathComponent(".claude/settings.json"))
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.outcome == .unsupported)
    #expect(result.first?.diagnostic?.contains("provenance") == true)
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [false, true])
  func codexDetectsForeignDiscoveredMarketplaceDuringUserSync(_ personal: Bool) async throws {
    let fixture = try HostPluginFixture()
    let bundle = fixture.project.appendingPathComponent("pack/review")
    let catalog = #"{"name":"work","plugins":[{"name":"review","source":"./review"}]}"#
    try fixture.write(
      catalog, at: fixture.project.appendingPathComponent("pack/.agents/plugins/marketplace.json"))
    try fixture.write(#"{"name":"review"}"#, at: bundle.appendingPathComponent("plugin.json"))
    let root = personal ? fixture.home : fixture.project
    try fixture.write(catalog, at: root.appendingPathComponent(".agents/plugins/marketplace.json"))
    try fixture.declare(
      """
      sources: {pack: {path: "\(bundle.deletingLastPathComponent().path)"}}
      components:
        - {kind: plugin, mode: host, name: review, source: pack, path: review, agents: [codex]}
      """, scope: .user)

    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.outcome == .unsupported)
    #expect(result.first?.diagnostic?.contains("provenance") == true)
    #expect(await runner.calls.isEmpty)
  }

  @Test func antigravityProjectBundleRequiresTheDeclaredPhysicalPath() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: review, source: ".", path: wanted/review, agents: [antigravity]}
      """)
    let wanted = fixture.project.appendingPathComponent("wanted/review")
    let wrong = fixture.project.appendingPathComponent("wrong/review")
    for bundle in [wanted, wrong] {
      try fixture.write(#"{"name":"review"}"#, at: bundle.appendingPathComponent("plugin.json"))
    }
    let registry = fixture.project.appendingPathComponent(".agents/plugins.json")
    let foreign = #"{"entries":[{"path":"wrong/review"}]}"#
    try fixture.write(foreign, at: registry)
    let runner = RecordingHostRunner { _, _ in .failed }
    let blocked = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(blocked.first?.outcome == .unsupported)
    #expect(try String(contentsOf: registry, encoding: .utf8) == foreign)

    let alias = fixture.project.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: alias, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      at: alias.appendingPathComponent("review"), withDestinationURL: wanted)
    try fixture.write(#"{"entries":[{"path":"alias/review"}]}"#, at: registry)
    let verified = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(verified.first?.outcome == .unchanged)
    #expect(await runner.calls.isEmpty)
  }

  @Test func codexReadsLargeUserConfigBeyondFiftyKilobytes() throws {
    let fixture = try HostPluginFixture()
    var config = ""
    for index in 0..<900 {
      config +=
        "[projects.\"/tmp/project-\(String(format: "%04d", index))/with/a/long/workspace/path\"]\n"
        + "trust_level = \"trusted\"\n\n"
    }
    config += "[plugins.\"github@curated\"]\nenabled = true\n"
    #expect(config.utf8.count > 60_000)
    try fixture.write(config, at: fixture.home.appendingPathComponent(".codex/config.toml"))
    try fixture.write(
      #"{"name":"github"}"#,
      at: fixture.home.appendingPathComponent(
        ".codex/plugins/cache/curated/github/1.0.0/.codex-plugin/plugin.json"))
    let plugins = try HostPluginExecutor.inspect(
      scope: .user, agents: [.codex], environment: fixture.environment)
    #expect(plugins.count == 1)
    #expect(plugins.first?.pluginId == "github@curated")
    #expect(plugins.first?.installed == true)
    #expect(plugins.first?.effectiveEnabled == true)
    #expect(plugins.first?.drift == .current)
  }

  @Test func resolvesActiveLocalExportedHostPlugins() throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      sources: {pack: {path: ./pack}}
      uses:
        - {group: active, source: pack}
        - {group: inactive, source: pack, condition: {scopes: [user]}}
      """)
    try fixture.write(
      """
      version: 1
      exports: [active, inactive]
      groups:
        active:
          components:
            - {kind: plugin, mode: host, name: local-review, source: ".", path: review, agents: [antigravity]}
        inactive:
          components:
            - {kind: plugin, mode: host, name: inactive-review, pluginId: inactive, agents: [antigravity]}
      """,
      at: fixture.project.appendingPathComponent("pack/facet.yaml"))
    try fixture.write(
      #"{"name":"review"}"#, at: fixture.project.appendingPathComponent("pack/review/plugin.json"))
    let preview = try HostPluginExecutor.preview(
      agents: [.antigravity], environment: fixture.environment)
    #expect(preview.map(\.status.name) == ["local-review"])
    #expect(
      preview.first?.configurationChanges.first?.after
        == .appendPath(".agents/local-plugins/review"))
    #expect(
      try HostPluginExecutor.preview(
        agents: [.codex], environment: fixture.environment
      ).isEmpty)
  }

  @Test func unavailableActiveExportIsReportedWithoutRunningCommands() async throws {
    let fixture = try HostPluginFixture(git: FakeGitSourceBackend())
    try fixture.declare(
      """
      sources: {remote: {url: https://example.invalid/pack.git}}
      uses: [{source: remote, group: exported, condition: {agents: [codex]}}]
      """)
    let runner = RecordingHostRunner { _, _ in .failed }
    await #expect(throws: (any Error).self) {
      try await HostPluginExecutor.sync(
        apply: true, environment: fixture.environment, runner: runner)
    }
    #expect(await runner.calls.isEmpty)
  }

  @Test func conflictingDeclarationsAreRejectedBeforeHostMutation() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: first, pluginId: review@work, agents: [claude-code]}
        - {kind: plugin, mode: host, name: second, pluginId: review@work, agents: [claude-code], enabled: false, claudeScope: project}
      """)
    let before = try FileHash.folderHash(fixture.root)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(result.map(\.outcome) == [.unsupported, .unsupported])
    #expect(result.allSatisfy { $0.diagnostic?.contains("conflicting enabled states") == true })
    #expect(await runner.calls.isEmpty)
    #expect(try FileHash.folderHash(fixture.root) == before)
  }

  @Test func antigravityDisabledSourceDoesNotWriteProjectRegistry() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: review, source: ".", path: bundles/review, agents: [antigravity]}
      """)
    try fixture.write(
      #"{"name":"review","disabled":true}"#,
      at: fixture.project.appendingPathComponent("bundles/review/plugin.json"))
    let runner = RecordingHostRunner { _, _ in .failed }
    let preview = try HostPluginExecutor.preview(environment: fixture.environment)
    #expect(preview.first?.status.drift == .unsupported)
    #expect(preview.first?.configurationChanges.isEmpty == true)
    let result = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.outcome == .unsupported)
    #expect(await runner.calls.isEmpty)
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.project.appendingPathComponent(".agents/plugins.json").path))
  }

  @Test func antigravityProjectShadowOfDisabledGlobalPluginAgreesWithDoctor() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: review, source: ".", path: .agents/plugins/review, agents: [antigravity]}
      """)
    let local = fixture.project.appendingPathComponent(".agents/plugins/review")
    try fixture.write(#"{"name":"local"}"#, at: local.appendingPathComponent("plugin.json"))
    try fixture.skill(
      path: local.appendingPathComponent("skills/check"), name: "check", description: "Local")
    try fixture.write(
      #"{"name":"global","disabled":true}"#,
      at: fixture.home.appendingPathComponent(".gemini/config/plugins/review/plugin.json"))
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    let report = try SkillGovernance.inspect(
      agents: [.antigravity], environment: fixture.environment)
    #expect(result.first?.outcome == .unsupported)
    #expect(result.first?.status == report.hostPlugins.first)
    #expect(result.first?.status.effectiveEnabled == false)
    #expect(report.skillBudgets == nil)
    #expect(await runner.calls.isEmpty)
  }

  @Test func cancellationRetainsCompletedResultsAndReconcilesTheInFlightCommand() async throws {
    try await runHighPriorityHostTest {
      try await Self.checkCancellationRetainsCompletedResults()
    }
  }

  private static func checkCancellationRetainsCompletedResults() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: first, pluginId: existing@work, agents: [claude-code]}
        - {kind: plugin, mode: host, name: running, pluginId: second@work, agents: [codex]}
        - {kind: plugin, mode: host, name: unstarted, pluginId: third@work, agents: [codex]}
      """, scope: .user)
    let first = fixture.home.appendingPathComponent(".claude/plugins/cache/existing")
    try fixture.write(
      #"{"name":"existing"}"#, at: first.appendingPathComponent(".claude-plugin/plugin.json"))
    try fixture.write(
      #"{"plugins":{"existing@work":[{"scope":"user","installPath":"\#(first.path)"}]}}"#,
      at: fixture.home.appendingPathComponent(".claude/plugins/installed_plugins.json"))
    let runner = CancellationHostRunner(fixture: fixture)
    let task = Task(priority: .high) {
      try await HostPluginExecutor.sync(
        scope: .user, apply: true, environment: fixture.environment, runner: runner)
    }
    await runner.waitForCommand()
    task.cancel()
    await runner.finishCommand()
    let result = try await task.value
    #expect(result.map(\.status.name) == ["first", "running"])
    #expect(result.map(\.outcome) == [.unchanged, .failed])
    #expect(result.last?.status.installed == true)
    #expect(result.last?.diagnostic?.contains("cancelled") == true)
    #expect(await runner.calls == [["codex", "plugin", "add", "second@work", "--json"]])
  }

  @Test(arguments: [false, true])
  func codexSyncHoldsCommandLocksThroughReadbackAndCancelsWaiters(_ cancelHolder: Bool) async throws
  {
    try await runHighPriorityHostTest {
      try await Self.checkCodexSyncHoldsCommandLocks(cancelHolder)
    }
  }

  private static func checkCodexSyncHoldsCommandLocks(_ cancelHolder: Bool) async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: github, pluginId: github@curated, agents: [codex]}
      """, scope: .user)
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: second, pluginId: second@work, agents: [codex]}
      """)
    let runner = RecordingHostRunner { argv, _ in
      guard argv.count == 5 else { return .failed }
      do {
        if argv[3] == "github@curated" {
          try fixture.codexBundle("curated/github/1")
          try fixture.write(
            #"[plugins."github@curated"]"# + "\nenabled = true\n",
            at: fixture.home.appendingPathComponent(".codex/config.toml"))
        } else {
          try fixture.codexBundle("work/second/1")
          try fixture.write(
            #"[plugins."second@work"]"# + "\nenabled = true\n",
            at: fixture.project.appendingPathComponent(".codex/config.toml"))
        }
        return .success
      } catch {
        Issue.record(error)
        return .failed
      }
    }
    let gate = HostReadbackGate()
    let holder = Task(priority: .high) {
      try await HostPluginExecutor.$beforeCommandReadbackForTesting.withValue({ await gate.pause() }
      ) {
        try await HostPluginExecutor.sync(
          scope: .user, apply: true, environment: fixture.environment, runner: runner)
      }
    }
    defer {
      holder.cancel()
      Task(priority: .high) { await gate.resume() }
    }
    try await waitForHostSync { await gate.isPaused }
    if cancelHolder { holder.cancel() }

    let contended = Mutex(false)
    let cancelled = Mutex(false)
    let interrupted = Task(priority: .high) {
      defer { cancelled.withLock { $0 = true } }
      return try await CodexHostCommandLock.$contentionObserverForTesting.withValue({
        contended.withLock { $0 = true }
      }) {
        try await HostPluginExecutor.sync(
          apply: true, environment: fixture.environment, runner: runner)
      }
    }
    defer { interrupted.cancel() }
    try await waitForHostSync { contended.withLock { $0 } }
    interrupted.cancel()
    try await waitForHostSync(timeout: .seconds(2)) { cancelled.withLock { $0 } }
    let cancelledResult = try await interrupted.value
    #expect(cancelledResult.first?.outcome == .failed)
    #expect(cancelledResult.first?.diagnostic?.contains("cancelled") == true)
    #expect(cancelledResult.first?.commandsRun.isEmpty == true)

    let nextContended = Mutex(false)
    let next = Task(priority: .high) {
      try await CodexHostCommandLock.$contentionObserverForTesting.withValue({
        nextContended.withLock { $0 = true }
      }) {
        try await HostPluginExecutor.sync(
          apply: true, environment: fixture.environment, runner: runner)
      }
    }
    defer { next.cancel() }
    try await waitForHostSync { nextContended.withLock { $0 } }
    #expect(await runner.calls == [["codex", "plugin", "add", "github@curated", "--json"]])
    await gate.resume()

    let first = try await holder.value
    #expect(first.first?.outcome == (cancelHolder ? .failed : .installed))
    #expect(first.first?.status.effectiveEnabled == true)
    let second = try await next.value
    #expect(second.first?.outcome == .installed)
    #expect(await runner.calls.last == ["codex", "plugin", "add", "second@work", "--json"])
  }
}

private func runHighPriorityHostTest(
  _ body: @escaping @Sendable () async throws -> Void
) async throws {
  let task = Task(priority: .high) { try await body() }
  try await withTaskCancellationHandler {
    try await task.value
  } onCancel: {
    task.cancel()
  }
}

private func waitForHostSync(
  timeout: Duration = .seconds(10), until ready: @escaping @Sendable () async -> Bool
) async throws {
  let waiter = Task(priority: .high) {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      if await ready() { return true }
      try await Task.sleep(for: .milliseconds(10))
    }
    return await ready()
  }
  let satisfied = try await withTaskCancellationHandler {
    try await waiter.value
  } onCancel: {
    waiter.cancel()
  }
  try #require(satisfied)
}

private actor HostReadbackGate {
  private var release: CheckedContinuation<Void, Never>?
  private var resumed = false
  var isPaused: Bool { release != nil }

  func pause() async {
    guard !resumed else { return }
    await withCheckedContinuation { release = $0 }
  }

  func resume() {
    resumed = true
    release?.resume()
    release = nil
  }
}

private actor CancellationHostRunner: HostPluginCommandRunner {
  let fixture: HostPluginFixture
  private(set) var calls: [[String]] = []
  private var started: CheckedContinuation<Void, Never>?
  private var release: CheckedContinuation<Void, Never>?

  init(fixture: HostPluginFixture) { self.fixture = fixture }

  func waitForCommand() async {
    guard calls.isEmpty else { return }
    await withCheckedContinuation { started = $0 }
  }

  func finishCommand() {
    release?.resume()
    release = nil
  }

  func run(argv: [String], environment: RuntimeEnvironment) async -> HostPluginCommandResult {
    calls.append(argv)
    if calls.count == 1 {
      await withCheckedContinuation {
        release = $0
        started?.resume()
        started = nil
      }
    }
    do {
      try fixture.codexBundle("work/second/1")
      try fixture.write(
        #"[plugins."second@work"]"# + "\nenabled = true\n",
        at: fixture.home.appendingPathComponent(".codex/config.toml"))
      return .success
    } catch { return .failed }
  }
}

extension HostPluginExecutorTests {
  @Test(arguments: [AgentID.antigravity, .codex])
  func vendorUserCopiesRefreshForLogicalContentChanges(_ agent: AgentID) async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareVendorBundle(for: agent)
    let manifest = agent == .codex ? ".codex-plugin/plugin.json" : "plugin.json"
    let cached = fixture.home.appendingPathComponent(
      agent == .codex ? ".codex/plugins/cache/work/review/1" : ".gemini/config/plugins/review")
    let next =
      agent == .codex ? cached.deletingLastPathComponent().appendingPathComponent("2") : cached
    let install =
      agent == .codex
      ? ["codex", "plugin", "add", "review@work", "--json"]
      : ["agy", "plugin", "install", source.path]
    let validate = ["agy", "plugin", "validate", source.path]
    let commands = agent == .codex ? [install] : [validate, install]
    let runner = RecordingHostRunner { argv, _ in
      do {
        let bundle: URL
        if agent == .antigravity {
          guard argv.count == 4, Array(argv.prefix(2)) == ["agy", "plugin"] else {
            return .failed
          }
          bundle = URL(fileURLWithPath: argv[3], isDirectory: true)
          #expect(try FileHash.folderHash(bundle) == FileHash.folderHash(source))
          if argv[2] == "validate" { return .success }
          guard argv[2] == "install" else { return .failed }
        } else {
          guard argv == install else { return .failed }
          bundle = source
        }
        let version = try String(
          contentsOf: bundle.appendingPathComponent(manifest), encoding: .utf8)
        let destination = version.contains(#""version":"2""#) ? next : cached
        for path in Set([cached, next]) where FileManager.default.fileExists(atPath: path.path) {
          try FileManager.default.removeItem(at: path)
        }
        try FileManager.default.createDirectory(
          at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: bundle, to: destination)
        if agent == .codex {
          #expect(HostPluginConfigurationRoute.withCodexCommandDescriptors { !$0.isEmpty })
        }
        return .success
      } catch {
        Issue.record(error)
        return .failed
      }
    }

    try FileManager.default.createDirectory(
      at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: source, to: cached)
    let cachedManifest = cached.appendingPathComponent(manifest)
    try #require(chmod(cachedManifest.path, 0o640) == 0)
    #expect(try await fixture.syncVendor(agent, runner: runner).outcome == .unchanged)
    #expect(try posixMode(cachedManifest) == 0o640)

    func expectRefresh() async throws {
      let preview = try fixture.previewVendor(agent)
      #expect(preview.status.drift == .content)
      #expect(
        preview.status.diagnostic == "The installed plugin does not match its declared bundle.")
      #expect(preview.commands == commands)
      #expect(preview.fileChanges.isEmpty)
      let result = try await fixture.syncVendor(agent, runner: runner)
      #expect(result.outcome == .updated)
      #expect(result.status.drift == .current)
      #expect(result.commandsRun.count == commands.count)
      if agent == .antigravity {
        try expectStagedAntigravityCommands(result.commandsRun, source: source)
      } else {
        #expect(result.commandsRun == commands)
      }
      #expect(try await fixture.syncVendor(agent, runner: runner).outcome == .unchanged)
    }

    let skill = source.appendingPathComponent("skills/review")
    try fixture.skill(path: skill, name: "review", description: "Added")
    try await expectRefresh()
    try fixture.skill(path: skill, name: "review", description: "Revised")
    try await expectRefresh()
    try #require(chmod(skill.appendingPathComponent("SKILL.md").path, 0o751) == 0)
    try await expectRefresh()
    try FileManager.default.removeItem(at: skill)
    try await expectRefresh()
    let empty = source.appendingPathComponent("empty")
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
    try await expectRefresh()
    try FileManager.default.removeItem(at: empty)
    try fixture.write("", at: empty)
    try await expectRefresh()
    try fixture.write(
      #"{"name":"review","version":"2"}"#, at: source.appendingPathComponent(manifest))
    try await expectRefresh()
    #expect(await runner.calls.count == 7 * commands.count)
    #expect(FileManager.default.fileExists(atPath: next.appendingPathComponent(manifest).path))
  }

  @Test func antigravityVendorRefreshConvergesWhenHostExpandsInternalAliases() async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareVendorBundle(for: .antigravity)
    let installed = fixture.home.appendingPathComponent(".gemini/config/plugins/review")
    try fixture.write(
      #"{"name":"review","version":"0"}"#, at: installed.appendingPathComponent("plugin.json"))
    try fixture.write("read", at: source.appendingPathComponent("data/file"))
    try #require(chmod(source.appendingPathComponent("data/file").path, 0o755) == 0)
    try FileManager.default.createSymbolicLink(
      atPath: source.appendingPathComponent("first").path, withDestinationPath: "data")
    try FileManager.default.createSymbolicLink(
      atPath: source.appendingPathComponent("second").path,
      withDestinationPath: source.appendingPathComponent("data").path)
    try FileManager.default.createSymbolicLink(
      atPath: source.appendingPathComponent("file").path, withDestinationPath: "first/file")
    let runner = RecordingHostRunner { argv, _ in
      do {
        let staged = URL(fileURLWithPath: argv[3], isDirectory: true)
        for path in ["first/file", "second/file", "file"] {
          #expect(
            try String(contentsOf: staged.appendingPathComponent(path), encoding: .utf8) == "read")
        }
        for path in ["first", "second", "file"] {
          #expect(
            try staged.appendingPathComponent(path).resourceValues(forKeys: [.isSymbolicLinkKey])
              .isSymbolicLink == false)
        }
        #expect(try posixMode(staged.appendingPathComponent("file")) & 0o111 == 0o111)
        if argv[2] == "validate" { return .success }
        guard argv[2] == "install" else { return .failed }
        try FileManager.default.removeItem(at: installed)
        try FileManager.default.copyItem(at: staged, to: installed)
        return .success
      } catch {
        Issue.record(error)
        return .failed
      }
    }
    #expect(try fixture.previewVendor(.antigravity).status.drift == .content)
    let refreshed = try await fixture.syncVendor(.antigravity, runner: runner)
    #expect(refreshed.outcome == .updated)
    #expect(refreshed.status.drift == .current)
    try expectStagedAntigravityCommands(refreshed.commandsRun, source: source)
    #expect(try await fixture.syncVendor(.antigravity, runner: runner).outcome == .unchanged)
  }

  @Test(arguments: ["../elsewhere", "missing", ".", "alias", "../review/plugin.json"])
  func vendorRefreshRejectsUnsafeSourceLinks(_ referent: String) async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareVendorBundle(for: .antigravity)
    let installed = fixture.home.appendingPathComponent(".gemini/config/plugins/review")
    try fixture.write(
      #"{"name":"review","version":"0"}"#, at: installed.appendingPathComponent("plugin.json"))
    try fixture.write(
      "outside", at: source.deletingLastPathComponent().appendingPathComponent("elsewhere"))
    try FileManager.default.createSymbolicLink(
      atPath: source.appendingPathComponent("alias").path, withDestinationPath: referent)
    let runner = RecordingHostRunner { _, _ in .success }
    let result = try await fixture.syncVendor(.antigravity, runner: runner)
    #expect(result.outcome == .unsupported)
    #expect(result.diagnostic?.contains("could not be read safely") == true)
    #expect(await runner.calls.isEmpty)
  }

  @Test func antigravityInstallUsesTheValidatedSnapshotAfterTheSourceChanges() async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareVendorBundle(for: .antigravity)
    let installed = fixture.home.appendingPathComponent(".gemini/config/plugins/review")
    let payload = source.appendingPathComponent("payload")
    let outside = fixture.root.appendingPathComponent("outside")
    try fixture.write("admitted", at: payload)
    try fixture.write("outside", at: outside)
    let runner = RecordingHostRunner { argv, _ in
      do {
        let staged = URL(fileURLWithPath: argv[3], isDirectory: true)
        let file = staged.appendingPathComponent("payload")
        #expect(try String(contentsOf: file, encoding: .utf8) == "admitted")
        #expect(try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false)
        if argv[2] == "validate" { return .success }
        guard argv[2] == "install" else { return .failed }
        try FileManager.default.createDirectory(
          at: installed.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: staged, to: installed)
        return .success
      } catch {
        Issue.record(error)
        return .failed
      }
    }

    let edited = Mutex(false)
    let result = try await HostPluginExecutor.$beforeCommandReadbackForTesting.withValue(
      {
        edited.withLock { changed in
          guard !changed else { return }
          do {
            try FileManager.default.removeItem(at: payload)
            try FileManager.default.createSymbolicLink(at: payload, withDestinationURL: outside)
            changed = true
          } catch { Issue.record(error) }
        }
      }, operation: { try await fixture.syncVendor(.antigravity, runner: runner) })

    #expect(edited.withLock { $0 })
    #expect(result.outcome == .installed)
    #expect(result.commandsRun.map { $0[2] } == ["validate", "install"])
    try expectStagedAntigravityCommands(result.commandsRun, source: source)
    #expect(
      try String(contentsOf: installed.appendingPathComponent("payload"), encoding: .utf8)
        == "admitted")
    #expect(try fixture.previewVendor(.antigravity).status.drift == .unsupported)
  }

  @Test func antigravityReplacesStaleManifestDisablementBeforeEnabling() async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareVendorBundle(for: .antigravity)
    let configRoot = fixture.home.appendingPathComponent(".gemini/config")
    let installed = configRoot.appendingPathComponent("plugins/review")
    try fixture.write(
      #"{"name":"review","disabled":true}"#, at: installed.appendingPathComponent("plugin.json"))
    try fixture.write(
      #"{"plugins":{"review":{"enabled":false}}}"#,
      at: configRoot.appendingPathComponent("config.json"))
    let runner = RecordingHostRunner { argv, _ in
      do {
        switch argv[2] {
        case "validate": break
        case "install":
          try FileManager.default.removeItem(at: installed)
          try FileManager.default.copyItem(at: URL(fileURLWithPath: argv[3]), to: installed)
        case "enable":
          try fixture.write(
            #"{"plugins":{"review":{"enabled":true}}}"#,
            at: configRoot.appendingPathComponent("config.json"))
        default: return .failed
        }
        return .success
      } catch {
        Issue.record(error)
        return .failed
      }
    }
    let result = try await fixture.syncVendor(.antigravity, runner: runner)
    #expect(result.outcome == .updated)
    #expect(result.status.effectiveEnabled == true)
    #expect(result.commandsRun.map { $0[2] } == ["validate", "install", "enable"])
    try expectStagedAntigravityCommands(result.commandsRun, source: source)
  }

  @Test(arguments: ["live", "foreign", "conventional"])
  func antigravityUserDistinguishesDiscoveryFromTheConventionalCopy(_ registration: String) throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareVendorBundle(for: .antigravity)
    let configRoot = fixture.home.appendingPathComponent(".gemini/config")
    let conventional = configRoot.appendingPathComponent("plugins/review")
    let foreign = fixture.root.appendingPathComponent("foreign/review")
    for path in [conventional, foreign] {
      try fixture.write(
        #"{"name":"review","version":"0"}"#, at: path.appendingPathComponent("plugin.json"))
    }
    let discovery = ["live": source, "foreign": foreign, "conventional": conventional][
      registration]!
    try fixture.write(
      #"{"entries":[{"path":"\#(discovery.path)"}]}"#,
      at: configRoot.appendingPathComponent("plugins.json"))
    let preview = try fixture.previewVendor(.antigravity)
    switch registration {
    case "live":
      #expect(preview.status.drift == .current)
      #expect(preview.commands.isEmpty)
      #expect(preview.status.locations.map(\.path) == [source.path])
    case "foreign":
      #expect(preview.status.drift == .unsupported)
      #expect(
        preview.status.diagnostic
          == "A different Antigravity plugin already uses directory name 'review'.")
      #expect(preview.commands.isEmpty)
    default:
      #expect(preview.status.drift == .content)
      #expect(preview.commands.last == ["agy", "plugin", "install", source.path])
    }
  }

  @Test func antigravityUserRejectsTwoPhysicalSourcesForTheSameID() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      sources: {first: {path: ./first}, second: {path: ./second}}
      components:
        - {kind: plugin, mode: host, name: first, source: first, path: review, agents: [antigravity]}
        - {kind: plugin, mode: host, name: second, source: second, path: review, agents: [antigravity]}
      """, scope: .user)
    for name in ["first", "second"] {
      try fixture.write(
        #"{"name":"review"}"#,
        at: fixture.project.appendingPathComponent("\(name)/review/plugin.json"))
    }
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(result.map(\.outcome) == [.unsupported, .unsupported])
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [false, true])
  func successfulAntigravityCommandWithoutConvergenceFails(_ installed: Bool) async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareVendorBundle(for: .antigravity)
    if installed {
      try fixture.write(
        #"{"name":"review","version":"0"}"#,
        at: fixture.home.appendingPathComponent(".gemini/config/plugins/review/plugin.json"))
    }
    let runner = RecordingHostRunner { _, _ in .success }
    let result = try await fixture.syncVendor(.antigravity, runner: runner)
    #expect(result.outcome == .failed)
    #expect(result.status.drift == (installed ? .content : .missing))
    #expect(result.commandsRun.map { $0[2] } == ["validate", "install"])
    try expectStagedAntigravityCommands(result.commandsRun, source: source)
    #expect(
      result.diagnostic == "Antigravity did not report the expected plugin state after the change.")
  }
}

extension HostPluginFixture {
  func declareVendorBundle(
    for agent: AgentID, scope: InstallScope = .user, enabled: Bool = true
  ) throws -> URL {
    try declare(
      """
      sources: {pack: {path: ./pack}}
      components:
        - {kind: plugin, mode: host, name: review, source: pack, path: review, agents: [\(agent.rawValue)], enabled: \(enabled)}
      """, scope: scope)
    let pack = project.appendingPathComponent("pack")
    let bundle = pack.appendingPathComponent("review")
    if agent == .codex {
      try write(
        #"{"name":"work","plugins":[{"name":"review","source":"./review"}]}"#,
        at: pack.appendingPathComponent(".agents/plugins/marketplace.json"))
      let config = home.appendingPathComponent(".codex/config.toml")
      try write(
        """
        [marketplaces.work]
        source_type = "local"
        source = "\(pack.path)"
        [plugins."review@work"]
        enabled = \(enabled)
        """, at: config)
      try write(
        #"{"name":"review","version":"1"}"#,
        at: bundle.appendingPathComponent(".codex-plugin/plugin.json"))
    } else {
      try write(
        #"{"name":"review","version":"1"}"#, at: bundle.appendingPathComponent("plugin.json"))
    }
    return bundle
  }

  fileprivate func previewVendor(_ agent: AgentID) throws -> HostPluginPreview {
    try #require(
      HostPluginExecutor.preview(
        scope: .user, agents: [agent], environment: environment
      ).first)
  }

  fileprivate func syncVendor(_ agent: AgentID, runner: RecordingHostRunner) async throws
    -> HostPluginSyncResult
  {
    try #require(
      try await HostPluginExecutor.sync(
        scope: .user, agents: [agent], apply: true, environment: environment, runner: runner
      ).first)
  }
}

extension HostPluginExecutorTests {
  @Test func codexRefreshRejectsAmbiguousCacheRegardlessOfEnablement() async throws {
    let fixture = try HostPluginFixture()
    _ = try fixture.declareVendorBundle(for: .codex)
    for version in [1, 2] {
      try fixture.codexBundle("work/review/\(version)")
    }
    let runner = RecordingHostRunner { _, _ in .failed }
    let ambiguous = try fixture.previewVendor(.codex)
    #expect(ambiguous.status.drift == .unverified)
    #expect(
      ambiguous.status.diagnostic
        == "Multiple cached versions exist for this Codex plugin; freshness could not be verified.")
    #expect(ambiguous.commands.isEmpty)
    #expect(
      try await fixture.syncVendor(.codex, runner: runner).diagnostic == ambiguous.status.diagnostic
    )
    _ = try fixture.declareVendorBundle(for: .codex, enabled: false)
    #expect(
      try await fixture.syncVendor(.codex, runner: runner).diagnostic == ambiguous.status.diagnostic
    )
    #expect(await runner.calls.isEmpty)
  }

  @Test func codexDoesNotInstallFromAmbiguousCacheWithoutPluginSettings() async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareVendorBundle(for: .codex)
    let config = fixture.home.appendingPathComponent(".codex/config.toml")
    let settings = """
      [marketplaces.work]
      source_type = "local"
      source = "\(source.deletingLastPathComponent().path)"
      """
    try fixture.write(settings, at: config)
    for version in [1, 2] {
      try fixture.codexBundle("work/review/\(version)")
    }

    let preview = try fixture.previewVendor(.codex)
    #expect(preview.status.installed == nil)
    #expect(preview.status.drift == .unverified)
    #expect(
      preview.status.diagnostic
        == "Multiple cached versions exist for this Codex plugin; freshness could not be verified.")
    #expect(preview.commands.isEmpty && preview.configurationChanges.isEmpty)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await fixture.syncVendor(.codex, runner: runner)
    #expect(result.status.drift == .unverified)
    #expect(result.commandsRun.isEmpty)
    #expect(await runner.calls.isEmpty)
    #expect(try String(contentsOf: config, encoding: .utf8) == settings)
  }

  @Test func codexUserTreatsACacheAliasOfTheDeclaredBundleAsLive() async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareVendorBundle(for: .codex)
    let cached = fixture.home.appendingPathComponent(".codex/plugins/cache/work/review/1")
    try FileManager.default.createDirectory(
      at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: cached, withDestinationURL: source)
    try fixture.skill(
      path: source.appendingPathComponent("skills/review"), name: "review", description: "Live edit"
    )
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await fixture.syncVendor(.codex, runner: runner)
    #expect(result.outcome == .unchanged)
    #expect(await runner.calls.isEmpty)
  }

  @Test func codexRefreshPrecedesEnablingAndKeepsTheSettingsLockThroughReadback() async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareVendorBundle(for: .codex)
    let cached = fixture.home.appendingPathComponent(".codex/plugins/cache/work/review/1")
    try fixture.codexBundle("work/review/1")
    let config = fixture.home.appendingPathComponent(".codex/config.toml")
    let original = try String(contentsOf: config, encoding: .utf8)
      .replacingOccurrences(of: "enabled = true", with: "enabled = false")
    try fixture.write(original, at: config)
    let preview = try fixture.previewVendor(.codex)
    #expect(preview.status.effectiveEnabled == false)
    #expect(preview.status.drift == .content)
    #expect(preview.configurationChanges.first?.after == .boolean(true))
    let checkReadbackLock = Mutex(false)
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
    let result = try await HostPluginExecutor.$beforeCommandReadbackForTesting.withValue(
      {
        checkReadbackLock.withLock {
          $0 = HostPluginConfigurationRoute.withCodexCommandDescriptors { !$0.isEmpty }
        }
      },
      operation: { try await fixture.syncVendor(.codex, runner: runner) })
    #expect(checkReadbackLock.withLock { $0 })
    #expect(result.outcome == .updated)
    #expect(result.status.effectiveEnabled == true)
    #expect(result.commandsRun == [["codex", "plugin", "add", "review@work", "--json"]])
    #expect(try String(contentsOf: config, encoding: .utf8).contains("enabled = true"))
  }

  @Test func codexRefreshChecksPrivateReceiptBeforeAnyCommand() async throws {
    let fixture = try HostPluginFixture()
    _ = try fixture.declareVendorBundle(for: .codex)
    try fixture.codexBundle("work/review/1")
    let config = fixture.home.appendingPathComponent(".codex/config.toml")
    try #require(chmod(config.path, 0o600) == 0)
    let store = StateStore(scope: .user, environment: fixture.environment)
    let declaration = try String(contentsOf: store.declarationURL, encoding: .utf8)
    try fixture.write(
      declaration + """

          - kind: mcpServer
            name: service
            agents: [codex]
            transport:
              kind: stdio
              executable: fixture-mcp
              environment: {TOKEN: {secret: token}}
        """, at: store.declarationURL)
    _ = try UpdateOperations.withPreparedUpdate(
      scope: .user, environment: fixture.environment, bindingProvider: HostPluginReceiptBinding()
    ) { try $0.apply() }
    let before = try Data(contentsOf: config)
    let preview = try fixture.previewVendor(.codex)
    #expect(preview.status.drift == .unsupported)
    #expect(preview.status.diagnostic?.contains("private MCP materialization") == true)
    #expect(preview.commands.isEmpty)
    let runner = RecordingHostRunner { _, _ in .failed }
    #expect(try await fixture.syncVendor(.codex, runner: runner).outcome == .unsupported)
    #expect(await runner.calls.isEmpty)
    #expect(try Data(contentsOf: config) == before)
  }

  @Test func codexProjectToggleDoesNotRefreshUserCacheOrEnableUserSettings() async throws {
    let fixture = try HostPluginFixture()
    _ = try fixture.declareVendorBundle(for: .codex, scope: .project)
    try fixture.codexBundle("work/review/1")
    let config = fixture.home.appendingPathComponent(".codex/config.toml")
    let disabled = try String(contentsOf: config, encoding: .utf8)
      .replacingOccurrences(of: "enabled = true", with: "enabled = false")
    try fixture.write(disabled, at: config)
    let cache = fixture.home.appendingPathComponent(".codex/plugins/cache")
    let prior = try FileHash.folderHash(cache)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      agents: [.codex], apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.preview.status.drift == .enablement)
    #expect(result.first?.outcome == .enabled)
    #expect(await runner.calls.isEmpty)
    #expect(try String(contentsOf: config, encoding: .utf8) == disabled)
    #expect(try FileHash.folderHash(cache) == prior)
  }

  @Test(arguments: [ClaudePluginScope.user, .project, .local])
  func claudeDirectoryRefreshTracksExactSelectedVersion(_ selection: ClaudePluginScope) async throws
  {
    let fixture = try HostPluginFixture()
    let scope: InstallScope = selection == .user ? .user : .project
    let bundle = try fixture.declareClaudePlugin(selection: selection)
    let manifest = bundle.appendingPathComponent(".claude-plugin/plugin.json")
    let installed = fixture.home.appendingPathComponent(".claude/plugins/cache/work/review/1")
    let installedManifest = installed.appendingPathComponent(".claude-plugin/plugin.json")
    try fixture.write(#"{"name":"cached","version":"1"}"#, at: installedManifest)
    let selected = fixture.claudeRow(selection, installed: installed)
    try fixture.writeClaudeRows([selected])
    try fixture.skill(
      path: bundle.appendingPathComponent("skills/review"), name: "review", description: "Live edit"
    )
    func preview() throws -> HostPluginPreview {
      try #require(
        HostPluginExecutor.preview(
          scope: scope, agents: [.claudeCode], environment: fixture.environment
        ).first)
    }
    #expect(try preview().status.drift == .content)
    let update = ["claude", "plugin", "update", "review@work", "--scope", selection.rawValue]
    let runner = RecordingHostRunner { argv, _ in
      guard argv == update else { return .failed }
      do {
        try FileManager.default.removeItem(at: installed)
        try FileManager.default.copyItem(at: bundle, to: installed)
        return .success
      } catch {
        Issue.record(error)
        return .failed
      }
    }
    for (from, to) in [("1", "2"), ("2", "1")] {
      try fixture.write(#"{"name":"review","version":" \#(to) "}"#, at: manifest)
      let stale = try preview()
      #expect(stale.commands == [update])
      #expect(stale.status.drift == .content)
      #expect(
        stale.status.diagnostic
          == "Installed version \(from) does not match declared version \(to).")
      let updated = try await HostPluginExecutor.sync(
        scope: scope, agents: [.claudeCode], apply: true, environment: fixture.environment,
        runner: runner)
      #expect(updated.first?.outcome == .updated)
      #expect(updated.first?.status.drift == .current)
    }
    #expect(await runner.calls == [update, update])
  }

  @Test(arguments: [
    "ambiguous", "missingVersion", "missingProjectPath", "anotherProject", "rowVersion",
  ])
  func claudeDirectoryFreshnessVerifiesOnlyAdmittedProjectRows(_ scenario: String) throws {
    let fixture = try HostPluginFixture()
    _ = try fixture.declareClaudePlugin(selection: .project)
    let user = fixture.home.appendingPathComponent(".claude/plugins/cache/work/review/user")
    let install = fixture.home.appendingPathComponent(".claude/plugins/cache/work/review/project")
    try fixture.write(
      #"{"name":"review","version":"10"}"#,
      at: user.appendingPathComponent(".claude-plugin/plugin.json"))
    try fixture.write(
      #"{"name":"review"}"#, at: install.appendingPathComponent(".claude-plugin/plugin.json"))
    let userRow = fixture.claudeRow(.user, installed: user, version: "10")
    var projectRow = fixture.claudeRow(.project, installed: install)
    if scenario == "missingProjectPath" { projectRow.removeValue(forKey: "projectPath") }
    if scenario == "anotherProject" { projectRow["projectPath"] = fixture.root.path }
    if scenario == "rowVersion" { projectRow["version"] = " 1 " }
    let rows = [userRow, projectRow] + (scenario == "ambiguous" ? [projectRow] : [])
    try fixture.writeClaudeRows(rows)
    let preview = try #require(
      HostPluginExecutor.preview(
        agents: [.claudeCode], environment: fixture.environment
      ).first)
    switch scenario {
    case "ambiguous":
      #expect(preview.status.drift == .unverified)
      #expect(
        preview.status.diagnostic?.contains("Multiple Claude Code installations") == true)
      #expect(preview.commands.isEmpty)
    case "rowVersion", "missingVersion":
      #expect(preview.status.drift == .content)
    default:
      #expect(preview.status.drift == .missing)
      #expect(preview.status.locations.map(\.path) == [user.path])
      #expect(
        preview.commands.first == [
          "claude", "plugin", "install", "review@work", "--scope", "project",
        ])
    }
  }

  @Test(arguments: [ClaudePluginScope.user, .project, .local], [false, true])
  func claudeVersionlessDirectoryRefreshTracksSelectedTree(
    _ selection: ClaudePluginScope, detached: Bool
  ) async throws {
    let fixture = try HostPluginFixture()
    let scope: InstallScope = selection == .user ? .user : .project
    let pack = try fixture.declareVersionlessClaudePlugin(selection: selection)
    try initGitRepo(pack)
    let old = try gitHead(pack)
    try fixture.write("new content", at: pack.appendingPathComponent("review/helper"))
    try FixtureGit.run(pack, ["add", "."])
    try FixtureGit.run(pack, ["commit", "-m", "advance marketplace"])
    let head = try gitHead(pack)
    if detached { try FixtureGit.run(pack, ["checkout", "--detach", head]) }
    let oldShort = String(old.prefix(12))
    let headShort = String(head.prefix(12))
    let installed = try fixture.claudeCache(oldShort)
    let updated = installed.deletingLastPathComponent().appendingPathComponent(headShort)
    try fixture.writeClaudeRows([
      fixture.claudeRow(selection, installed: installed, version: headShort, gitCommitSha: old)
    ])

    let update = ["claude", "plugin", "update", "review@work", "--scope", selection.rawValue]
    let stale = try fixture.claudePreview(scope)
    #expect(stale.status.drift == .content)
    #expect(stale.commands == [update])
    #expect(stale.status.diagnostic?.contains("declared bundle") == true)
    let runner = RecordingHostRunner { argv, _ in
      guard argv == update else { return .failed }
      do {
        try FileManager.default.copyItem(at: pack.appendingPathComponent("review"), to: updated)
        try fixture.writeClaudeRows([
          fixture.claudeRow(selection, installed: updated, version: headShort, gitCommitSha: head)
        ])
        return .success
      } catch {
        Issue.record(error)
        return .failed
      }
    }
    let result = try #require(
      try await HostPluginExecutor.sync(
        scope: scope, agents: [.claudeCode], apply: true, environment: fixture.environment,
        runner: runner
      ).first)
    #expect(result.outcome == .updated)
    #expect(result.commandsRun == [update])
    #expect(result.status.drift == .current)
    #expect(result.status.locations.map(\.path) == [updated.path])
    #expect(try fixture.claudePreview(scope).commands.isEmpty)
    #expect(await runner.calls == [update])
  }

  @Test func claudeVersionlessDirectoryDetectsUncommittedEditsAtInstalledCommit() throws {
    let fixture = try HostPluginFixture()
    let pack = try fixture.declareVersionlessClaudePlugin(selection: .user)
    try fixture.write("committed", at: pack.appendingPathComponent("review/helper"))
    try initGitRepo(pack)
    let head = try gitHead(pack)
    let installed = try fixture.claudeCache(String(head.prefix(12)))
    try fixture.writeClaudeRows([
      fixture.claudeRow(
        .user, installed: installed, version: "bbbbbbbbbbbb", gitCommitSha: head.uppercased())
    ])
    try FileManager.default.removeItem(at: installed)
    try FileManager.default.copyItem(at: pack.appendingPathComponent("review"), to: installed)
    #expect(try fixture.claudePreview(.user).status.drift == .current)
    try fixture.write("uncommitted", at: pack.appendingPathComponent("review/helper"))

    let preview = try fixture.claudePreview(.user)
    #expect(preview.status.drift == .content)
    #expect(preview.commands.first?[2] == "update")
  }

  @Test(arguments: [("absent", true), ("absent", false), ("malformed", true)])
  func claudeVersionlessDirectoryFallsBackToShortRowVersion(_ sha: String, matching: Bool) throws {
    let fixture = try HostPluginFixture()
    let pack = try fixture.declareVersionlessClaudePlugin(selection: .user)
    try initGitRepo(pack)
    let head = String(try gitHead(pack).prefix(12))
    let version = matching ? head : "bbbbbbbbbbbb"
    let installed = fixture.home.appendingPathComponent("missing")
    try fixture.writeClaudeRows([
      fixture.claudeRow(
        .user, installed: installed, version: version.uppercased(),
        gitCommitSha: sha == "absent" ? nil : String(repeating: "g", count: 40))
    ])

    let preview = try fixture.claudePreview(.user)
    if matching {
      #expect(preview.status.drift == .current)
      #expect(preview.commands.isEmpty)
    } else {
      #expect(preview.status.drift == .content)
      #expect(
        preview.status.diagnostic
          == "Installed commit \(version) does not match marketplace commit \(head).")
      #expect(
        preview.commands == [["claude", "plugin", "update", "review@work", "--scope", "user"]])
    }
  }

  @Test(arguments: ["ambiguous", "missingCommit", "invalidVersion", "anotherProject", "otherScope"])
  func claudeVersionlessDirectoryVerifiesOnlySelectedInstallation(_ scenario: String) throws {
    let fixture = try HostPluginFixture()
    let pack = try fixture.declareVersionlessClaudePlugin(selection: .project)
    try initGitRepo(pack)
    let head = try gitHead(pack)
    let short = String(head.prefix(12))
    let user = try fixture.claudeCache("user")
    let project = try fixture.claudeCache("project")
    let local = try fixture.claudeCache("local")
    let userRow = fixture.claudeRow(.user, installed: user, version: short, gitCommitSha: head)
    let localRow = fixture.claudeRow(.local, installed: local, version: short, gitCommitSha: head)
    var foreignRow = fixture.claudeRow(.project, installed: project, gitCommitSha: head)
    foreignRow["projectPath"] = fixture.root.path
    let selected = fixture.claudeRow(.project, installed: project)
    var rows = [userRow, localRow]
    switch scenario {
    case "ambiguous":
      rows += [selected, fixture.claudeRow(.project, installed: project, gitCommitSha: head)]
    case "missingCommit":
      try fixture.write(
        #"{"name":"cached","version":"\#(short)"}"#,
        at: project.appendingPathComponent(".claude-plugin/plugin.json"))
      rows += [selected, foreignRow]
    case "invalidVersion":
      rows.append(
        fixture.claudeRow(
          .project, installed: project, version: "gggggggggggg", gitCommitSha: short))
    case "anotherProject":
      rows.append(foreignRow)
    default:
      break
    }
    try fixture.writeClaudeRows(rows)

    let preview = try fixture.claudePreview(.project)
    if scenario == "anotherProject" || scenario == "otherScope" {
      #expect(preview.status.drift == .missing)
      #expect(preview.status.installed == false)
      #expect(preview.status.locations.map(\.path) == [local.path, user.path])
      #expect(
        preview.commands == [["claude", "plugin", "install", "review@work", "--scope", "project"]])
    } else if scenario == "ambiguous" {
      #expect(preview.status.drift == .unverified)
      #expect(preview.commands.isEmpty)
    } else {
      #expect(preview.status.drift == .content)
      #expect(preview.commands.first?[2] == "update")
    }
  }

  @Test(arguments: ["nonGit", "parentGit", "unborn", "invalidHead"])
  func claudeVersionlessDirectoryWithoutOwnCommitStaysCurrent(_ origin: String) throws {
    let fixture = try HostPluginFixture()
    let pack = try fixture.declareVersionlessClaudePlugin(selection: .user)
    if origin == "parentGit" { try initGitRepo(fixture.project) }
    if origin == "unborn" { try FixtureGit.initialize(pack, branch: "master") }
    if origin == "invalidHead" {
      try initGitRepo(pack)
      let missingCommit = String(repeating: "a", count: 40)
      try fixture.write(missingCommit + "\n", at: pack.appendingPathComponent(".git/HEAD"))
      #expect(try gitHead(pack) == missingCommit)
    }
    let installed = fixture.home.appendingPathComponent("copy")
    try FileManager.default.copyItem(at: pack.appendingPathComponent("review"), to: installed)
    try fixture.writeClaudeRows([fixture.claudeRow(.user, installed: installed)])

    let preview = try fixture.claudePreview(.user)
    #expect(preview.status.drift == .current)
    #expect(preview.commands.isEmpty)
  }

  @Test(arguments: ["manifest", "marketplace"])
  func claudeDirectoryExplicitVersionTakesPrecedenceOverGit(_ versionSource: String) throws {
    let fixture = try HostPluginFixture()
    let bundle = try fixture.declareClaudePlugin(
      selection: .user, entryVersion: versionSource == "marketplace" ? "1" : "2")
    if versionSource == "marketplace" {
      try fixture.write(
        #"{"name":"review"}"#, at: bundle.appendingPathComponent(".claude-plugin/plugin.json"))
    }
    try initGitRepo(bundle.deletingLastPathComponent())
    let installed = fixture.home.appendingPathComponent("copy")
    try FileManager.default.copyItem(at: bundle, to: installed)
    try fixture.writeClaudeRows([
      fixture.claudeRow(
        .user, installed: installed, version: "1", gitCommitSha: String(repeating: "a", count: 40))
    ])

    let preview = try fixture.claudePreview(.user)
    #expect(preview.status.drift == .current)
    #expect(preview.commands.isEmpty)
  }

  @Test(arguments: ["file", "directory-entry", "directory-no-entry"])
  func claudeUsesOnlyDirectoryMarketplaceEntryVersionAsFallback(_ registration: String) throws {
    let fixture = try HostPluginFixture()
    let bundle = try fixture.declareClaudePlugin(
      selection: .user, kind: registration == "file" ? "file" : "directory",
      entryVersion: registration == "directory-no-entry" ? nil : " 2 ")
    try fixture.write(
      #"{"name":"review","version":" "}"#,
      at: bundle.appendingPathComponent(".claude-plugin/plugin.json"))
    let installed = fixture.home.appendingPathComponent(".claude/plugins/cache/work/review/1")
    try FileManager.default.createDirectory(
      at: installed.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: bundle, to: installed)
    try fixture.writeClaudeRows([fixture.claudeRow(.user, installed: installed, version: "1")])
    let preview = try fixture.previewVendor(.claudeCode)
    if registration == "directory-entry" {
      #expect(preview.status.drift == .content)
      #expect(preview.status.diagnostic == "Installed version 1 does not match declared version 2.")
    } else {
      #expect(preview.status.drift == .current)
      #expect(preview.commands.isEmpty)
    }
  }
}

private struct HostPluginReceiptBinding: RuntimeBindingProvider {
  func value(for binding: String, environment: RuntimeEnvironment) throws -> Data {
    Data("fixture-token".utf8)
  }
}

extension HostPluginFixture {
  func declareClaudePlugin(
    selection: ClaudePluginScope, kind: String = "directory", entryVersion: String? = nil
  ) throws -> URL {
    try declare(
      """
      sources: {pack: {path: ./pack}}
      components:
        - {kind: plugin, mode: host, name: review, source: pack, path: review, agents: [claude-code], claudeScope: \(selection.rawValue)}
      """, scope: selection == .user ? .user : .project)
    let pack = project.appendingPathComponent("pack")
    let catalog = pack.appendingPathComponent(".claude-plugin/marketplace.json")
    let versionField = entryVersion.map { #","version":"\#($0)""# } ?? ""
    try write(
      #"{"name":"work","version":"ignored","plugins":[{"name":"review","source":"./review"\#(versionField)}]}"#,
      at: catalog)
    try write(
      #"{"work":{"source":{"source":"\#(kind)","path":"\#(kind == "file" ? catalog.path : pack.path)"}}}"#,
      at: home.appendingPathComponent(".claude/plugins/known_marketplaces.json"))
    let bundle = pack.appendingPathComponent("review")
    try write(
      #"{"name":"live","version":"1"}"#,
      at: bundle.appendingPathComponent(".claude-plugin/plugin.json"))
    return bundle
  }

  fileprivate func declareVersionlessClaudePlugin(selection: ClaudePluginScope) throws -> URL {
    let bundle = try declareClaudePlugin(selection: selection)
    try write(
      #"{"name":"review"}"#, at: bundle.appendingPathComponent(".claude-plugin/plugin.json"))
    return bundle.deletingLastPathComponent()
  }

  fileprivate func claudeCache(_ version: String) throws -> URL {
    let installed = home.appendingPathComponent(".claude/plugins/cache/work/review/" + version)
    try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
    return installed
  }

  fileprivate func claudePreview(_ scope: InstallScope) throws -> HostPluginPreview {
    try #require(
      HostPluginExecutor.preview(scope: scope, agents: [.claudeCode], environment: environment)
        .first
    )
  }

  func claudeRow(
    _ scope: ClaudePluginScope, installed: URL, version: String? = nil, gitCommitSha: String? = nil
  ) -> [String: String] {
    var row = ["scope": scope.rawValue, "installPath": installed.path]
    if scope != .user { row["projectPath"] = project.path }
    row["version"] = version
    row["gitCommitSha"] = gitCommitSha
    return row
  }

  func writeClaudeRows(_ rows: [[String: String]]) throws {
    let data = try JSONSerialization.data(withJSONObject: ["plugins": ["review@work": rows]])
    try write(
      String(decoding: data, as: UTF8.self),
      at: home.appendingPathComponent(".claude/plugins/installed_plugins.json"))
  }
}

extension HostPluginExecutorTests {
  @Test func cursorLocalBundleLifecycleAndOutOfBandEdits() async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareCursorBundle()
    try fixture.write("original", at: source.appendingPathComponent("helper"))
    let runner = RecordingHostRunner { _, _ in .failed }
    let destination = fixture.cursorLocal("review")
    let file = destination.appendingPathComponent("helper")
    let before = try FileHash.folderHash(fixture.root)
    let preview = try fixture.cursorPreview()
    #expect(preview.status.drift == .missing)
    #expect(preview.commands.isEmpty && preview.configurationChanges.isEmpty)
    #expect(preview.fileChanges == [.init(action: .copy, source: source, destination: destination)])
    #expect(try FileHash.folderHash(fixture.root) == before)

    let installation = try await fixture.cursorSync(runner)
    #expect(installation.outcome == .installed, "\(installation.diagnostic ?? "")")
    #expect(installation.status.drift == .current)
    #expect(installation.status.installed == true && installation.status.effectiveEnabled == true)
    #expect(
      try destination.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isDirectory
        == true)
    #expect(try destination.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false)
    #expect(try FileHash.folderHash(destination) == FileHash.folderHash(source))
    #expect(try await fixture.cursorSync(runner).outcome == .unchanged)

    try fixture.write("new source", at: source.appendingPathComponent("helper"))
    let stale = try fixture.cursorPreview()
    #expect(stale.status.drift == .content)
    #expect(stale.status.diagnostic == "The installed plugin does not match its declared bundle.")
    #expect(stale.fileChanges == preview.fileChanges)
    #expect(try await fixture.cursorSync(runner).outcome == .updated)
    #expect(try String(contentsOf: file, encoding: .utf8) == "new source")

    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    #expect(try fixture.cursorPreview().status.drift == .content)
    #expect(try await fixture.cursorSync(runner).outcome == .updated)
    #expect(try posixMode(file) & 0o111 == 0)

    _ = try fixture.declareCursorBundle(enabled: false)
    try fixture.write("local edit", at: file)
    #expect(try fixture.cursorPreview().status.drift == .unsupported)
    #expect(try await fixture.cursorSync(runner).outcome == .unsupported)
    #expect(try String(contentsOf: file, encoding: .utf8) == "local edit")
    try fixture.write("new source", at: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    #expect(try await fixture.cursorSync(runner).outcome == .unsupported)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
    let removal = try fixture.cursorPreview()
    #expect(removal.status.drift == .enablement)
    #expect(removal.fileChanges == [.init(action: .remove, destination: destination)])
    let disabled = try await fixture.cursorSync(runner)
    #expect(disabled.outcome == .disabled)
    #expect(disabled.status.drift == .current && disabled.status.installed == false)
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    #expect(!FileManager.default.fileExists(atPath: fixture.cursorReceipt.path))
    #expect(try await fixture.cursorSync(runner).outcome == .unchanged)
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [false, true])
  func cursorLocalBundleNeverAdoptsAnExistingDirectoryOrLink(_ symlink: Bool) async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareCursorBundle()
    let destination = fixture.cursorLocal("review")
    try FileManager.default.createDirectory(
      at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    if symlink {
      try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: source)
    } else {
      try FileManager.default.copyItem(at: source, to: destination)
    }
    let runner = RecordingHostRunner { _, _ in .failed }
    for enabled in [true, false] {
      _ = try fixture.declareCursorBundle(enabled: enabled)
      let preview = try fixture.cursorPreview()
      #expect(preview.status.drift == .unsupported)
      #expect(
        preview.status.diagnostic
          == "A different Cursor plugin already uses directory name 'review'.")
      #expect(preview.fileChanges.isEmpty)
      #expect(try await fixture.cursorSync(runner).outcome == .unsupported)
    }
    #expect(try FileHash.folderHash(destination) == FileHash.folderHash(source))
    #expect(!FileManager.default.fileExists(atPath: fixture.cursorReceipt.path))
    #expect(await runner.calls.isEmpty)
  }

  @Test func cursorLocalBundleRefusesAReplacedOwnedDirectoryEvenWithIdenticalBytes() async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareCursorBundle()
    let runner = RecordingHostRunner { _, _ in .failed }
    #expect(try await fixture.cursorSync(runner).outcome == .installed)
    let destination = fixture.cursorLocal("review")
    let original = fixture.root.appendingPathComponent("original")
    try FileManager.default.moveItem(at: destination, to: original)
    try FileManager.default.copyItem(at: source, to: destination)
    for enabled in [true, false] {
      _ = try fixture.declareCursorBundle(enabled: enabled)
      #expect(try await fixture.cursorSync(runner).outcome == .unsupported)
      #expect(try FileHash.folderHash(destination) == FileHash.folderHash(original))
    }
  }

  @Test func cursorLocalBundleDisallowsEscapingCopyLinks() async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareCursorBundle()
    let external = fixture.root.appendingPathComponent("external")
    try fixture.write("outside", at: external)
    let link = source.appendingPathComponent("outside")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
    let runner = RecordingHostRunner { _, _ in .failed }
    let preview = try fixture.cursorPreview()
    #expect(preview.status.drift == .unsupported && preview.fileChanges.isEmpty)
    #expect(preview.status.diagnostic?.contains("symlink escapes") == true)
    #expect(try await fixture.cursorSync(runner).outcome == .unsupported)
    #expect(!FileManager.default.fileExists(atPath: fixture.cursorLocal("review").path))
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(
      atPath: link.path, withDestinationPath: ".cursor-plugin/plugin.json")
    #expect(try await fixture.cursorSync(runner).outcome == .installed)
    #expect(
      try FileManager.default.destinationOfSymbolicLink(
        atPath: fixture.cursorLocal("review").appendingPathComponent("outside").path)
        == ".cursor-plugin/plugin.json")
  }

  @Test(arguments: [false, true])
  func cursorSyncAndInstallSharePhysicalOwnership(_ syncFirst: Bool) async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareCursorBundle()
    let runner = RecordingHostRunner { _, _ in .failed }
    let destination = fixture.cursorLocal("review")
    func install() throws {
      _ = try UpdateOperations.withPreparedUpdate(scope: .user, environment: fixture.environment) {
        try $0.apply()
      }
    }
    if syncFirst {
      #expect(try await fixture.cursorSync(runner).outcome == .installed)
      try install()
    } else {
      try install()
      #expect(try await fixture.cursorSync(runner).outcome == .unchanged)
    }
    #expect(try FileHash.folderHash(destination) == FileHash.folderHash(source))
    let original = try Data(contentsOf: fixture.cursorReceipt)
    try FileManager.default.moveItem(
      at: destination, to: fixture.root.appendingPathComponent("previous"))
    try install()
    #expect(try Data(contentsOf: fixture.cursorReceipt) != original)
    try fixture.write("updated", at: source.appendingPathComponent("payload"))
    #expect(try await fixture.cursorSync(runner).outcome == .updated)
    #expect(
      try String(contentsOf: destination.appendingPathComponent("payload"), encoding: .utf8)
        == "updated")
    try fixture.declare("components: []", scope: .user)
    try install()
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    #expect(!FileManager.default.fileExists(atPath: fixture.cursorReceipt.path))
    #expect(await runner.calls.isEmpty)
  }

  @Test func targetedGeneratedPluginUpdatePreservesUnselectedCursorHostReceipt() async throws {
    let fixture = try HostPluginFixture()
    let userRoot = fixture.home.appendingPathComponent(".config/kagome")
    let alphaSource = userRoot.appendingPathComponent("alpha")
    let betaSource = userRoot.appendingPathComponent("beta")
    try fixture.write(
      #"{"name":"alpha"}"#, at: alphaSource.appendingPathComponent(".cursor-plugin/plugin.json"))
    try fixture.write("alpha v1\n", at: alphaSource.appendingPathComponent("commands/a.md"))
    try fixture.write(
      #"{"name":"beta"}"#, at: betaSource.appendingPathComponent(".cursor-plugin/plugin.json"))
    try fixture.write("beta v1\n", at: betaSource.appendingPathComponent("commands/b.md"))

    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: components, name: alpha, source: ".", path: alpha, agents: [cursor]}
        - {kind: plugin, mode: components, name: beta, source: ".", path: beta, agents: [cursor]}
      """, scope: .user)
    _ = try UpdateOperations.withPreparedUpdate(scope: .user, environment: fixture.environment) {
      try $0.apply()
    }
    let alphaDestination = fixture.cursorLocal("alpha")
    try FileManager.default.removeItem(at: alphaDestination)
    let other = try HostPluginFixture()
    let runner = RecordingHostRunner { _, _ in .failed }
    _ = try other.declareCursorBundle()
    #expect(try await other.cursorSync(runner).outcome == .installed)
    let rawReceipt = try String(contentsOf: other.cursorReceipt, encoding: .utf8)
      .replacingOccurrences(of: "review", with: "alpha")
    try fixture.write(rawReceipt, at: fixture.cursorReceipt)
    let receiptBefore = try Data(contentsOf: fixture.cursorReceipt)
    try fixture.write("beta v2\n", at: betaSource.appendingPathComponent("commands/b.md"))
    _ = try UpdateOperations.withPreparedUpdate(
      ExecutionIntent.update(.init(kinds: [.plugin], names: ["beta"])), scope: .user,
      environment: fixture.environment
    ) {
      try $0.apply()
    }
    #expect(
      try String(
        contentsOf: fixture.cursorLocal("beta").appendingPathComponent("commands/b.md"),
        encoding: .utf8) == "beta v2\n")
    #expect(!FileManager.default.fileExists(atPath: alphaDestination.path))
    #expect(try Data(contentsOf: fixture.cursorReceipt) == receiptBefore)
    #expect(await runner.calls.isEmpty)
  }

  @Test func disablingAnAbsentCursorBundleClearsItsStaleReceiptOnApply() async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareCursorBundle()
    let runner = RecordingHostRunner { _, _ in .failed }
    #expect(try await fixture.cursorSync(runner).outcome == .installed)
    let destination = fixture.cursorLocal("review")
    try FileManager.default.removeItem(at: destination)
    _ = try fixture.declareCursorBundle(enabled: false)
    let receipt = try Data(contentsOf: fixture.cursorReceipt)
    let preview = try fixture.cursorPreview()
    #expect(preview.status.drift == .current && preview.fileChanges.isEmpty)
    #expect(try Data(contentsOf: fixture.cursorReceipt) == receipt)

    struct InjectedFailure: Error {}
    let store = StateStore(scope: .user, environment: fixture.environment)
    #expect(throws: InjectedFailure.self) {
      try HostPluginConfigurationRoute.syncCursorBundle(
        id: "review", source: source, enabled: false, store: store
      ) { checkpoint in
        if checkpoint == "publication.commitValidated" { throw InjectedFailure() }
      }
    }
    #expect(try Data(contentsOf: fixture.cursorReceipt) == receipt)
    #expect(try await fixture.cursorSync(runner).outcome == .unchanged)
    #expect(!FileManager.default.fileExists(atPath: fixture.cursorReceipt.path))
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    #expect(await runner.calls.isEmpty)
  }

  @Test func cursorConcurrentSyncPublishesTheLocalBundleOnlyOnce() async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareCursorBundle()
    let runner = RecordingHostRunner { _, _ in .failed }
    async let first = fixture.cursorSync(runner)
    async let second = fixture.cursorSync(runner)
    let results = try await [first, second]
    #expect(
      results.filter { $0.outcome == .installed }.count == 1,
      "outcomes=\(results.map(\.outcome)) diagnostics=\(results.map(\.diagnostic))")
    #expect(
      results.filter { $0.outcome == .unchanged }.count == 1,
      "outcomes=\(results.map(\.outcome)) diagnostics=\(results.map(\.diagnostic))")
    #expect(results.allSatisfy { $0.status.drift == .current })
    #expect(try FileHash.folderHash(fixture.cursorLocal("review")) == FileHash.folderHash(source))
  }

  @Test func cursorLocalCopyAndReceiptRollBackTogether() throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareCursorBundle()
    let destination = fixture.cursorLocal("review")
    let store = StateStore(scope: .user, environment: fixture.environment)
    struct InjectedFailure: Error {}
    for enabled in [true, false] {
      #expect(throws: InjectedFailure.self) {
        try HostPluginConfigurationRoute.syncCursorBundle(
          id: "review", source: source, enabled: enabled, store: store
        ) { checkpoint in
          if checkpoint == "publication.commitValidated" { throw InjectedFailure() }
        }
      }
      #expect(FileManager.default.fileExists(atPath: destination.path) == !enabled)
      #expect(FileManager.default.fileExists(atPath: fixture.cursorReceipt.path) == !enabled)
      _ = try HostPluginConfigurationRoute.syncCursorBundle(
        id: "review", source: source, enabled: enabled, store: store)
    }
  }

  @Test(arguments: [false, true])
  func cursorLocalConflictsAreReportedBeforeAnyCopy(_ caseAlias: Bool) async throws {
    let fixture = try HostPluginFixture()
    if caseAlias {
      // Default macOS APFS aliases these names; a case-sensitive volume has distinct destinations.
      let probe = fixture.home.appendingPathComponent("case-probe")
      try fixture.write("probe", at: probe)
      let aliases = FileManager.default.fileExists(
        atPath: fixture.home.appendingPathComponent("CASE-PROBE").path)
      try FileManager.default.removeItem(at: probe)
      guard aliases else { return }
    }
    for (path, id) in [("one", "review"), ("two", caseAlias ? "Review" : "review")] {
      try fixture.write(
        #"{"name":"\#(id)"}"#,
        at: fixture.home.appendingPathComponent(".config/kagome/\(path)/.cursor-plugin/plugin.json")
      )
    }
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: first, source: ".", path: one, agents: [cursor]}
        - {kind: plugin, mode: host, name: second, source: ".", path: two, agents: [cursor]}
      """, scope: .user)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      scope: .user, agents: [.cursor], apply: true, environment: fixture.environment, runner: runner
    )
    #expect(result.map(\.outcome) == [.unsupported, .unsupported])
    #expect(result.allSatisfy { $0.preview.fileChanges.isEmpty })
    #expect(
      result.allSatisfy {
        $0.diagnostic?.contains(caseAlias ? "alias the same" : "different sources") == true
      })
    #expect(!FileManager.default.fileExists(atPath: fixture.cursorLocal("review").path))
    #expect(!FileManager.default.fileExists(atPath: fixture.cursorLocal("Review").path))
    #expect(!FileManager.default.fileExists(atPath: fixture.cursorReceipt.path))
    #expect(await runner.calls.isEmpty)
  }

  @Test func cursorManifestAndMarketplacePrecedence() throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareCursorBundle()
    let claude = source.appendingPathComponent(".claude-plugin/plugin.json")
    try fixture.write(#"{"name":"claude"}"#, at: claude)
    try fixture.write(#"{"name":"fallback"}"#, at: source.appendingPathComponent("plugin.json"))
    #expect(try fixture.cursorPreview().status.pluginId == "review")
    let cursor = source.appendingPathComponent(".cursor-plugin/plugin.json")
    try FileManager.default.removeItem(at: cursor)
    #expect(try fixture.cursorPreview().status.pluginId == "claude")
    try FileManager.default.removeItem(at: claude)
    #expect(try fixture.cursorPreview().status.pluginId == "fallback")
    try fixture.write("{}", at: cursor)
    let state = source.deletingLastPathComponent()
    let cursorCatalog = state.appendingPathComponent(".cursor-plugin/marketplace.json")
    try fixture.write(
      #"{"name":"main","plugins":[{"name":"cursor-entry","source":"./bundle"}]}"#, at: cursorCatalog
    )
    try fixture.write(
      #"{"name":"main","plugins":[{"name":"claude-entry","source":"./bundle"}]}"#,
      at: state.appendingPathComponent(".claude-plugin/marketplace.json"))
    #expect(try fixture.cursorPreview().status.pluginId == "cursor-entry")
    try FileManager.default.removeItem(at: cursorCatalog)
    #expect(try fixture.cursorPreview().status.pluginId == "claude-entry")
  }

  @Test func cursorUserMarketplaceCacheIsReadOnlyAndDoesNotProveEnablement() async throws {
    let fixture = try HostPluginFixture()
    let cache = fixture.home.appendingPathComponent(".cursor/plugins/cache/curated/review/1")
    try fixture.write(#"{"name":"review"}"#, at: cache.appendingPathComponent("plugin.json"))
    let before = try FileHash.folderHash(fixture.root)
    let inventory = try HostPluginExecutor.inspect(
      scope: .user, agents: [.cursor], environment: fixture.environment)
    let status = try #require(inventory.first)
    #expect(status.pluginId == "review@curated" && status.installed == true)
    #expect(status.explicitEnabled == nil && status.effectiveEnabled == nil)
    #expect(
      status.locations.map { $0.resolvingSymlinksInPath().path }
        == [cache.resolvingSymlinksInPath().path])
    #expect(try FileHash.folderHash(fixture.root) == before)
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: cache, pluginId: review@curated, agents: [cursor]}
      """, scope: .user)
    let declared = try FileHash.folderHash(fixture.root)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await fixture.cursorSync(runner)
    #expect(result.outcome == .unsupported)
    #expect(
      result.diagnostic
        == "Cursor installs marketplace plugins itself; declare a local bundle, or use project scope."
    )
    #expect(try FileHash.folderHash(fixture.root) == declared)
    #expect(await runner.calls.isEmpty)
  }

  @Test func cursorProjectCatalogSettingsPreserveJSONCAndExistingGitFields() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: catalog, pluginId: review@curated, enabled: false, agents: [cursor]}
        - {kind: plugin, mode: host, name: bare, pluginId: helper, agents: [cursor]}
      """)
    let file = fixture.project.appendingPathComponent(".cursor/settings.json")
    try fixture.write(
      #"""
      {
        // Keep the project heading.
        "plugins": {
          "curated/review": {
            "enabled": true, // Keep the toggle note.
            "gitUrl": "https://github.com/team/review",
            "gitRef": "release",
            "gitPath": "nested/plugin",
          },
        },
        "unrelated": ["keep",],
      }
      """# + "\n", at: file)
    let runner = RecordingHostRunner { _, _ in .failed }
    let catalog = try fixture.cursorPreview(.project)
    #expect(catalog.status.installed == nil && catalog.status.explicitEnabled == true)
    #expect(catalog.configurationChanges.map(\.key) == [["plugins", "curated/review", "enabled"]])
    #expect(catalog.commands.isEmpty && catalog.fileChanges.isEmpty)

    let applied = try await HostPluginExecutor.sync(
      agents: [.cursor], apply: true, environment: fixture.environment, runner: runner)
    #expect(applied.map(\.outcome) == [.disabled, .enabled])
    #expect(applied.map(\.status.drift) == [.current, .current])
    #expect(applied.map(\.status.effectiveEnabled) == [false, true])
    #expect(applied.allSatisfy { $0.status.installed == nil && $0.status.locations.isEmpty })
    let output = try String(contentsOf: file, encoding: .utf8)
    for line in [
      "// Keep the project heading.", #""enabled": false, // Keep the toggle note."#,
      #""gitUrl": "https://github.com/team/review","#, #""gitRef": "release","#,
      #""gitPath": "nested/plugin","#, #""unrelated": ["keep",],"#, #""helper""#,
    ] {
      #expect(output.contains(line))
    }
    #expect(!output.contains(#""curated":"#))
    #expect(
      try await HostPluginExecutor.sync(
        agents: [.cursor], apply: true, environment: fixture.environment, runner: runner
      ).map(\.outcome) == [.unchanged, .unchanged])
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [
    ["branch: stable", "stable"], ["revision: release-v2", "release-v2"],
    ["exact: 1.2.3", "1.2.3"],
  ])
  func cursorProjectGitBundleWritesOnlyDeclaredRemoteCoordinates(_ reference: [String]) async throws
  {
    let git = FakeGitSourceBackend()
    let fixture = try HostPluginFixture(git: git)
    let producer = fixture.root.appendingPathComponent("producer")
    try fixture.write(
      #"{"name":"review"}"#,
      at: producer.appendingPathComponent("package/plugins/review/plugin.json"))
    let sha = try git.commit(producer, branch: "stable", tag: "1.2.3")
    try git.tag("release-v2", at: producer)
    git.publish(producer, as: "https://github.com/team/plugins.git")
    try fixture.declare(
      """
      sources: {remote: {url: https://github.com/team/plugins.git, requirement: {\(reference[0])}, subpath: package}}
      components:
        - {kind: plugin, mode: host, name: review, source: remote, path: plugins/review, agents: [cursor]}
      """)
    let runner = RecordingHostRunner { _, _ in .failed }
    let first = try await fixture.cursorSync(runner, scope: .project)
    #expect(first.outcome == .installed)
    #expect(first.status.installed == nil && first.status.drift == .current)
    #expect(
      first.preview.configurationChanges.map(\.after) == [
        .boolean(true), .string("https://github.com/team/plugins.git"), .string(sha),
        .string("package/plugins/review"),
      ])
    let settings = fixture.project.appendingPathComponent(".cursor/settings.json")
    func fields() throws -> [String: String] {
      let document = try #require(
        try HostPluginDocuments.read(
          settings, format: HostPluginLocations.cursorSettingsFormat))
      return try HostPluginDocuments.fields(document.hostValue(["plugins", "review"]))
        .compactMapValues(\.hostString)
    }
    #expect(
      try fields() == [
        "gitUrl": "https://github.com/team/plugins.git", "gitRef": sha,
        "gitPath": "package/plugins/review",
      ])

    try fixture.declare(
      """
      sources: {remote: {url: https://github.com/team/plugins.git, requirement: {from: 1.2.3}}}
      components:
        - {kind: plugin, mode: host, name: review, source: remote, path: ".", agents: [cursor]}
      """)
    let removal = try fixture.cursorPreview(.project).configurationChanges
    #expect(removal.map(\.key) == [["plugins", "review", "gitPath"]])
    #expect(removal.map(\.after) == [.remove])
    #expect(try fields()["gitPath"] == "package/plugins/review")
    let changed = try await fixture.cursorSync(runner, scope: .project)
    #expect(changed.preview.configurationChanges == removal)
    #expect(changed.outcome == .enabled && changed.status.drift == .current)
    #expect(try fields() == ["gitUrl": "https://github.com/team/plugins.git", "gitRef": sha])
    #expect(try await fixture.cursorSync(runner, scope: .project).outcome == .unchanged)
    let unmanaged = try String(contentsOf: settings, encoding: .utf8)
      .replacingOccurrences(of: #""gitRef""#, with: #""gitPath": "local", "gitRef""#)
    try fixture.write(unmanaged, at: settings)
    #expect(try fields()["gitPath"] == "local")
    #expect(try fixture.cursorPreview(.project).configurationChanges.isEmpty)
    let preserved = try await fixture.cursorSync(runner, scope: .project)
    #expect(preserved.outcome == .unchanged && preserved.preview.configurationChanges.isEmpty)
    #expect(try String(contentsOf: settings, encoding: .utf8) == unmanaged)
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: ["file://localhost/tmp/local-plugin", "file://server/repo"])
  func cursorGitSourceRejectsFileTransports(_ location: String) async throws {
    let fixture = try HostPluginFixture(git: FakeGitSourceBackend())
    try fixture.declare(
      """
      sources: {remote: {url: "\(location)"}}
      components:
        - {kind: plugin, mode: host, name: review, source: remote, path: ".", agents: [cursor]}
      """)
    let runner = RecordingHostRunner { _, _ in .failed }
    await #expect(throws: (any Error).self) {
      try await fixture.cursorSync(runner, scope: .project)
    }
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.project.appendingPathComponent(".cursor/settings.json").path))
  }

  @Test(arguments: [".", "local"])
  func cursorProjectRejectsLocalBundleSources(_ source: String) async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      sources: {local: {path: ./local}}
      components:
        - {kind: plugin, mode: host, name: review, source: "\(source)", path: bundle, agents: [cursor]}
      """)
    let before = try FileHash.folderHash(fixture.root)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await fixture.cursorSync(runner, scope: .project)
    #expect(result.outcome == .unsupported)
    #expect(
      result.diagnostic
        == "Cursor project plugins require a Git source or pluginId. Use --scope user for local bundles."
    )
    #expect(try FileHash.folderHash(fixture.root) == before)
  }
}

extension HostPluginFixture {
  fileprivate func cursorLocal(_ id: String) -> URL {
    home.appendingPathComponent(".cursor/plugins/local").appendingPathComponent(
      id, isDirectory: true)
  }

  fileprivate var cursorReceipt: URL {
    home.appendingPathComponent(".local/state/kagome/cursor-host-plugins.json")
  }

  fileprivate func declareCursorBundle(enabled: Bool = true) throws -> URL {
    try declare(
      """
      components:
        - {kind: plugin, mode: host, name: local, source: ".", path: bundle, enabled: \(enabled), agents: [cursor]}
      """, scope: .user)
    let source = home.appendingPathComponent(".config/kagome/bundle", isDirectory: true)
    let manifest = source.appendingPathComponent(".cursor-plugin/plugin.json")
    if !FileManager.default.fileExists(atPath: manifest.path) {
      try write(#"{"name":"review"}"#, at: manifest)
    }
    return source
  }

  fileprivate func cursorPreview(_ scope: InstallScope = .user) throws -> HostPluginPreview {
    try #require(
      HostPluginExecutor.preview(
        scope: scope, agents: [.cursor], environment: environment
      ).first)
  }

  fileprivate func cursorSync(_ runner: RecordingHostRunner, scope: InstallScope = .user)
    async throws
    -> HostPluginSyncResult
  {
    try #require(
      await HostPluginExecutor.sync(
        scope: scope, agents: [.cursor], apply: true, environment: environment, runner: runner
      ).first)
  }
}

extension HostPluginExecutorTests {
  @Test(arguments: [false, true])
  func disabledClaudeRefreshIsLocalAndNonDestructive(_ converges: Bool) async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareClaudePlugin(selection: .user)
    try fixture.declare(
      """
      sources: {pack: {path: ./pack}}
      components:
        - {kind: plugin, mode: host, name: review, source: pack, path: review, agents: [claude-code], enabled: false}
      """, scope: .user)
    let installed = try fixture.claudeCache("1")
    try fixture.writeClaudeRows([fixture.claudeRow(.user, installed: installed, version: "1")])
    let settings = fixture.home.appendingPathComponent(".claude/settings.json")
    let disabled = #"{"enabledPlugins":{"review@work":false}}"#
    try fixture.write(disabled, at: settings)
    let runner = RecordingHostRunner { argv, _ in
      do {
        switch argv[2] {
        case "update":
          try fixture.write(#"{"enabledPlugins":{"review@work":true}}"#, at: settings)
          if converges {
            try FileManager.default.removeItem(at: installed)
            try FileManager.default.copyItem(at: source, to: installed)
          }
        case "disable": try fixture.write(disabled, at: settings)
        default: return .failed
        }
        return .success
      } catch {
        Issue.record(error)
        return .failed
      }
    }
    let results = try await HostPluginExecutor.sync(
      scope: .user, apply: true, offline: true,
      environment: fixture.environment, runner: runner)
    let result = try #require(results.first)
    #expect(result.commandsRun.map { $0[2] } == ["update", "disable"])
    #expect(result.outcome == (converges ? .updated : .failed))
    #expect(result.status.effectiveEnabled == false)
    if !converges {
      #expect(result.diagnostic?.contains("Bump the plugin version") == true)
      #expect(result.diagnostic?.contains("stored options and secrets") == true)
    }
    try fixture.writeClaudeRows([fixture.claudeRow(.user, installed: source, version: "old")])
    #expect(try fixture.claudePreview(.user).status.drift == .current)
  }

  @Test(arguments: [AgentID.codex, .antigravity])
  func disabledVendorCopyStillRefreshes(_ agent: AgentID) throws {
    let fixture = try HostPluginFixture()
    _ = try fixture.declareVendorBundle(for: agent, enabled: false)
    if agent == .codex {
      try fixture.codexBundle("work/review/1")
    } else {
      try fixture.write(
        "{}", at: fixture.home.appendingPathComponent(".gemini/config/plugins/review/plugin.json"))
      try fixture.write(
        #"{"plugins":{"review":{"enabled":false}}}"#,
        at: fixture.home.appendingPathComponent(".gemini/config/config.json"))
    }
    let preview = try fixture.previewVendor(agent)
    #expect(preview.status.drift == .content)
    #expect(preview.commands.contains { $0[2] == (agent == .codex ? "add" : "install") })
  }

  @Test func offlinePreviewDoesNotResolveRemoteBundle() throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      sources: {remote: {url: https://example.invalid/team/tools.git}}
      components:
        - {kind: plugin, mode: host, name: remote, agents: [claude-code], source: remote, path: review}
      """)
    let previews = try HostPluginExecutor.preview(offline: true, environment: fixture.environment)
    #expect(previews.first?.status.diagnostic?.contains("Offline") == true)
    #expect(previews.first?.commands.isEmpty == true)
  }

  @Test func offlineBlocksRemoteCommandsButAllowsFileRegistration() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, name: remote, agents: [claude-code], pluginId: remote@work, marketplace: org/repo}
        - {kind: plugin, name: review, agents: [codex], pluginId: review@work}
        - {kind: plugin, mode: host, name: local, agents: [antigravity], source: ".", path: live}
      """)
    try fixture.write("{}", at: fixture.project.appendingPathComponent("live/plugin.json"))
    let runner = RecordingHostRunner { _, _ in .failed }
    let previews = try HostPluginExecutor.preview(offline: true, environment: fixture.environment)
    #expect(previews.filter { $0.status.diagnostic?.contains("Offline") == true }.count == 2)
    let sync = try await HostPluginExecutor.sync(
      apply: true, offline: true, environment: fixture.environment, runner: runner)
    #expect(sync.filter { $0.outcome == .unsupported }.count == 2)
    #expect(sync.first { $0.status.agent == .antigravity }?.status.drift == .current)
    #expect(await runner.calls.isEmpty)
  }
}
