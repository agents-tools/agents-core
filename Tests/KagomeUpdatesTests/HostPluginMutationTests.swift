import Foundation
import KagomeManifest
import StateTestSupport
import Testing

@testable import KagomeCore
@testable import KagomeUpdates

@Suite("Host plugin mutations", .functionalFileSystem)
struct HostPluginMutationTests {
  @Test func geminiExtensionFollowsCheckoutOnAddAndRemove() async throws {
    let fixture = try HostPluginFixture()
    let runner = RecordingHostRunner { _, _ in .failed }
    let source = fixture.home.appendingPathComponent(".config/kagome/tools/gemini-extension.json")
    try fixture.write(#"{"name":"tools","version":"1.0.0"}"#, at: source)
    let added = try await HostPluginExecutor.add(
      .init(selector: .bundle(source: ".", path: "tools"), agents: [.geminiCLI]),
      scope: .user, environment: fixture.environment, runner: runner)
    #expect(added.ok)
    let destination = fixture.home.appendingPathComponent(
      ".gemini/extensions/tools/gemini-extension.json")
    #expect(try Data(contentsOf: destination) == Data(contentsOf: source))
    let removed = try await HostPluginExecutor.remove(
      .init(target: "tools", cleanup: .uninstall), scope: .user, environment: fixture.environment,
      runner: runner)
    #expect(removed.ok)
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    #expect(await runner.calls.isEmpty)
  }

  @Test func marketplaceLifecycleAndDryRun() async throws {
    let fixture = try HostPluginFixture()
    let environment = fixture.environment
    let store = StateStore(scope: .project, environment: environment)
    let runner = RecordingHostRunner { _, _ in .failed }
    var request = HostPluginAddRequest(
      selector: .marketplace(pluginId: "review@curated"), agents: [.codex], apply: false)
    let preview = try await HostPluginExecutor.add(
      request, environment: environment, runner: runner)
    #expect(preview.ok)
    #expect(preview.declaration.name == "review")
    #expect(preview.declarationAction == .added)
    #expect(preview.syncResults.count == 1)
    #expect(!FileManager.default.fileExists(atPath: store.stateDirectory.path))
    #expect(
      !FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent(".agents").path))

    request.apply = true
    request.sync = false
    let added = try await HostPluginExecutor.add(request, environment: environment, runner: runner)
    #expect(added.ok)
    #expect(added.declarationAction == .added)
    #expect(added.syncResults.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: store.resolvedURL.path))
    let repeated = try await HostPluginExecutor.add(
      request, environment: environment, runner: runner)
    #expect(repeated.declarationAction == .unchanged)

    let removed = try await HostPluginExecutor.remove(
      .init(target: "review@curated", agents: [.codex]), environment: environment, runner: runner)
    #expect(removed.ok)
    #expect(removed.declarationAction == .removed)
    #expect(try store.loadDeclaration().components.isEmpty)
    #expect(await runner.calls.isEmpty)
  }
}

extension HostPluginMutationTests {
  @Test func rejectsInvalidRecipientsScopeAndMarketplaceBeforeCreatingState() async throws {
    let fixture = try HostPluginFixture()
    let runner = RecordingHostRunner { _, _ in .failed }
    let selector = HostPluginSelector.marketplace(pluginId: "review@work")
    let cases: [(InstallScope, HostPluginAddRequest)] = [
      (.project, .init(selector: selector, agents: [])),
      (.project, .init(selector: selector, agents: [.codex, .codex])),
      (.project, .init(selector: selector, agents: [.codex, .claudeCode])),
      (.project, .init(selector: .bundle(source: ".", path: "review"), agents: [.geminiCLI])),
      (.project, .init(selector: selector, agents: [.codex], claudeScope: .project)),
      (.project, .init(selector: selector, agents: [.claudeCode], claudeScope: .user)),
      (.user, .init(selector: selector, agents: [.claudeCode], claudeScope: .local)),
      (.user, .init(selector: selector, agents: [.claudeCode], claudeScope: .project)),
      (
        .project,
        .init(selector: .marketplace(pluginId: "review", marketplace: "one/two"), agents: [.cursor])
      ),
      (
        .user,
        .init(
          selector: .marketplace(pluginId: "review", marketplace: "one/two"), agents: [.antigravity]
        )
      ),
      (.project, .init(selector: .marketplace(pluginId: "@work"), agents: [.claudeCode])),
      (.project, .init(selector: .bundle(source: ".", path: "."), agents: [.antigravity])),
    ]
    for (scope, request) in cases {
      await #expect(throws: (any Error).self) {
        try await HostPluginExecutor.add(
          request, scope: scope, environment: fixture.environment, runner: runner)
      }
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.home.path).isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.project.path).isEmpty)
    #expect(await runner.calls.isEmpty)
  }

  @Test func bundleNamesExactMatchAndPartialRemoval() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare("sources: {pack: {path: ./pack}}\n")
    try fixture.multiHostBundle()
    let request = HostPluginAddRequest(
      selector: .bundle(source: "pack", path: "./review/."),
      agents: [.claudeCode, .antigravity, .codex],
      claudeScope: .local, sync: false)
    let added = try await HostPluginExecutor.add(request, environment: fixture.environment)
    #expect(added.declaration.name == "review")
    #expect(added.declaration.selector == .bundle(source: "pack", path: "review"))
    var reordered = request
    reordered.agents.reverse()
    let unchanged = try await HostPluginExecutor.add(reordered, environment: fixture.environment)
    #expect(unchanged.declarationAction == .unchanged)
    #expect(unchanged.declaration.agents == request.agents)

    reordered.enabled = false
    await #expect(
      throws: CoreError.invalidState(
        "Host plugin 'review' is already declared with different settings.")
    ) {
      try await HostPluginExecutor.add(reordered, environment: fixture.environment)
    }
    let removed = try await HostPluginExecutor.remove(
      .init(target: "review", agents: [.codex, .claudeCode]), environment: fixture.environment)
    #expect(removed.ok && removed.declarationAction == .updated)
    #expect(removed.removedAgents == [.claudeCode, .codex])
    #expect(removed.remainingDeclaration?.agents == [.antigravity])
    #expect(removed.remainingDeclaration?.claudeScope == nil)
    #expect(try fixture.declaredPlugins() == removed.remainingDeclaration.map { [$0] })

    let rootBundle = fixture.project.appendingPathComponent("pack/plugin.json")
    try fixture.write("{}", at: rootBundle)
    let preview = try await HostPluginExecutor.add(
      .init(
        selector: .bundle(source: "pack", path: "."), agents: [.antigravity], sync: false,
        apply: false),
      environment: fixture.environment)
    #expect(preview.declaration.name == "pack")
    #expect(preview.ok && !preview.synced && preview.expectedTargetCount == 0)
  }

  @Test(arguments: [false, true])
  func resolvedCrossSelectorAndExportedGroupConflicts(_ exported: Bool) async throws {
    let fixture = try HostPluginFixture()
    try fixture.multiHostBundle()
    let component =
      "{kind: plugin, mode: host, name: existing, source: pack, path: review, agents: [codex]}"
    if exported {
      try fixture.declare(
        """
        sources: {pack: {path: ./pack}}
        uses: [{group: shared, source: pack}]
        """)
      try fixture.write(
        """
        version: 1
        exports: [shared]
        groups:
          shared:
            components:
              - {kind: plugin, mode: host, name: existing, source: ".", path: review, agents: [codex]}
        """, at: fixture.project.appendingPathComponent("pack/facet.yaml"))
    } else {
      try fixture.declare("sources: {pack: {path: ./pack}}\ncomponents:\n  - \(component)\n")
    }
    let before = try FileHash.folderHash(fixture.root)
    await #expect(
      throws: CoreError.invalidState(
        "Host plugin conflicts with existing declaration 'existing' for codex (review@work).")
    ) {
      try await HostPluginExecutor.add(
        .init(
          selector: .marketplace(pluginId: "review@work"), agents: [.codex], sync: false,
          apply: false),
        environment: fixture.environment)
    }
    #expect(try FileHash.folderHash(fixture.root) == before)
  }

  @Test(arguments: [true, false])
  func unsupportedTargetsFailBeforePublicationEvenWithoutSync(_ apply: Bool) async throws {
    let fixture = try HostPluginFixture()
    let cases: [(InstallScope, HostPluginAddRequest)] = [
      (
        .project,
        .init(
          selector: .marketplace(pluginId: "absent"), agents: [.antigravity], sync: false,
          apply: apply)
      ),
      (
        .user,
        .init(
          selector: .marketplace(pluginId: "review"), agents: [.cursor], sync: false, apply: apply)
      ),
      (
        .project,
        .init(
          selector: .bundle(source: ".", path: "no-bundle"), agents: [.claudeCode], sync: false,
          apply: apply)
      ),
    ]
    for (scope, request) in cases {
      do {
        _ = try await HostPluginExecutor.add(
          request, scope: scope, environment: fixture.environment)
        Issue.record("Accepted an un-syncable host plugin")
      } catch CoreError.unsupported {}
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.home.path).isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.project.path).isEmpty)
  }

  @Test func addRetainsDeclarationWhenSynchronizationFails() async throws {
    let fixture = try HostPluginFixture()
    let runner = RecordingHostRunner { _, _ in .cliUnavailable }
    let added = try await HostPluginExecutor.add(
      .init(selector: .marketplace(pluginId: "review@work"), agents: [.claudeCode]),
      environment: fixture.environment, runner: runner)
    #expect(!added.ok && added.applied && added.synced)
    #expect(added.declarationAction == .added && added.expectedTargetCount == 1)
    #expect(added.syncResults.map(\.outcome) == [.cliUnavailable])
    #expect(try fixture.declaredPlugins() == [added.declaration])
  }

  @Test func removesByNameBeforeIDAndPreservesAdjacentComments() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: first, pluginId: demo, agents: [cursor]}
        # Keep this with the second plugin.
        - kind: plugin
          mode: host
          name: second
          pluginId: demo
          agents: [antigravity] # Keep this too.
      """)
    let file = StateStore(scope: .project, environment: fixture.environment).declarationURL
    let before = try Data(contentsOf: file)
    await #expect(
      throws: CoreError.invalidState(
        "Host plugin 'demo' matches multiple declarations; specify the exact declaration name or --agent."
      )
    ) {
      try await HostPluginExecutor.remove(.init(target: "demo"), environment: fixture.environment)
    }
    await #expect(
      throws: CoreError.notFound(
        "Host plugin 'second' is not declared for the requested agent(s) in project scope.")
    ) {
      try await HostPluginExecutor.remove(
        .init(target: "second", agents: [.cursor]), environment: fixture.environment)
    }
    await #expect(throws: CoreError.invalidState("Specify distinct host plugin agents.")) {
      try await HostPluginExecutor.remove(
        .init(target: "first", agents: []), environment: fixture.environment)
    }
    let preview = try await HostPluginExecutor.remove(
      .init(target: "first", apply: false), environment: fixture.environment)
    #expect(preview.ok && preview.declarationAction == .removed)
    #expect(try Data(contentsOf: file) == before)
    let applied = try await HostPluginExecutor.remove(
      .init(target: "demo", agents: [.cursor]), environment: fixture.environment)
    #expect(applied.ok && applied.declaration.name == "first")
    let text = try String(contentsOf: file, encoding: .utf8)
    #expect(
      text.contains(
        """
          # Keep this with the second plugin.
          - kind: plugin
            mode: host
            name: second
            pluginId: demo
            agents: [antigravity] # Keep this too.
        """))
  }

  @Test func refusesUnmanagedAndSiblingDeclarations() async throws {
    let fixture = try HostPluginFixture()
    let runner = RecordingHostRunner { _, _ in .failed }
    let userSettings = fixture.home.appendingPathComponent(".claude/settings.json")
    try fixture.write(#"{"enabledPlugins":{"review@work":true}}"#, at: userSettings)
    await #expect(
      throws: CoreError.notFound(
        "Host plugin 'review@work' is not declared in user scope; Facet does not modify unmanaged host plugins."
      )
    ) {
      try await HostPluginExecutor.remove(
        .init(target: "review@work", cleanup: .uninstall), scope: .user,
        environment: fixture.environment, runner: runner)
    }
    #expect(
      !FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent(".agents").path))
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: first, pluginId: review@work, agents: [claude-code]}
      uses: [{group: shared}]
      groups:
        shared:
          components:
            - {kind: plugin, mode: host, name: sibling, pluginId: review@work, agents: [claude-code]}
      """, scope: .user)
    for cleanup in [HostPluginRemoveCleanup.disable, .uninstall] {
      let preview = try await HostPluginExecutor.remove(
        .init(target: "first", cleanup: cleanup, apply: false), scope: .user,
        environment: fixture.environment, runner: runner)
      #expect(!preview.ok && preview.hostResults.first?.status.drift == .unsupported)
      let result = try await HostPluginExecutor.remove(
        .init(target: "first", cleanup: cleanup), scope: .user,
        environment: fixture.environment, runner: runner)
      #expect(!result.ok && result.declarationAction == .unchanged)
    }
    #expect(await runner.calls.isEmpty)
    #expect(try fixture.declaredPlugins(.user).map(\.name) == ["first"])
  }
}

extension HostPluginFixture {
  fileprivate func declaredPlugins(_ scope: InstallScope = .project) throws
    -> [HostPluginSpec]
  {
    try StateStore(scope: scope, environment: environment).loadDeclaration().components.compactMap {
      if case .plugin(.host(let plugin)) = $0 { return plugin }
      return nil
    }
  }

  fileprivate func multiHostBundle() throws {
    try write(
      #"{"name":"work","plugins":[{"name":"review","source":{"source":"local","path":"./review"}}]}"#,
      at: project.appendingPathComponent("pack/.agents/plugins/marketplace.json"))
    try write(
      #"{"name":"work","plugins":[{"name":"review","source":"./review"}]}"#,
      at: project.appendingPathComponent("pack/.claude-plugin/marketplace.json"))
    try write(#"{"name":"review"}"#, at: project.appendingPathComponent("pack/review/plugin.json"))
  }
}

extension HostPluginMutationTests {
  @Test(arguments: ["single", "multiple", "empty", "dotted", "inline", "empty-plugin"])
  func codexProjectUninstallTOMLShapes(_ shape: String) async throws {
    let fixture = try HostPluginFixture()
    try fixture.marketplace(.codex)
    try fixture.codexBundle("work/review/1")
    let user = fixture.home.appendingPathComponent(".codex")
    let userHash = try FileHash.folderHash(user)
    let config = fixture.project.appendingPathComponent(".codex/config.toml")
    let scoped: String
    switch shape {
    case "single": scoped = "[plugins.\"review@work\"]\nenabled = true\n"
    case "multiple":
      scoped = """
        [plugins]
        [plugins."review@work"]
        enabled = true
        [plugins."other@work"]
        enabled = false

        """
    case "empty": scoped = "[plugins]\n"
    case "dotted": scoped = #"plugins."review@work".enabled = true"# + "\n"
    case "inline":
      scoped =
        #"plugins = { "review@work" = { enabled = true }, keep = { enabled = false } }"# + "\n"
    default: scoped = "[plugins.\"review@work\"]\n"
    }
    let base = "# User-authored comment\nmodel = \"kept\"\n"
    try fixture.write(base + scoped, at: config)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall), environment: fixture.environment, runner: runner
    )
    let text = try String(contentsOf: config, encoding: .utf8)
    if shape == "empty-plugin" {
      #expect(!result.ok && result.hostResults.first?.outcome == .unsupported)
      #expect(text == base + scoped)
    } else {
      #expect(
        result.ok
          && result.hostResults.first?.outcome == (shape == "empty" ? .unchanged : .uninstalled))
      #expect(text.hasPrefix(base) && !text.contains("review@work"))
      if shape == "multiple" { #expect(text.contains("[plugins.\"other@work\"]\nenabled = false")) }
      if shape == "inline" { #expect(text.contains("keep = { enabled = false }")) }
      if shape == "empty" { #expect(text == base + scoped) }
    }
    #expect(await runner.calls.isEmpty)
    #expect(try FileHash.folderHash(user) == userHash)
  }

  @Test func codexUserUninstallVerifiesCacheAndRemovesRemainingConfig() async throws {
    let fixture = try HostPluginFixture()
    try fixture.marketplace(.codex, scope: .user)
    try fixture.codexBundle("work/review/1")
    let cache = fixture.home.appendingPathComponent(".codex/plugins/cache/work/review")
    let config = fixture.home.appendingPathComponent(".codex/config.toml")
    try fixture.write(
      "model = \"retained\"\n[plugins.\"review@work\"]\nenabled = true\n", at: config)
    let runner = RecordingHostRunner { _, _ in
      #expect(HostPluginConfigurationRoute.withCodexCommandDescriptors { !$0.isEmpty })
      do {
        try FileManager.default.removeItem(at: cache)
        return .success
      } catch { return .failed }
    }
    let result = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall), scope: .user,
      environment: fixture.environment, runner: runner)
    #expect(result.ok && result.hostResults.first?.outcome == .uninstalled)
    #expect(await runner.calls == [["codex", "plugin", "remove", "review@work", "--json"]])
    let remaining = try String(contentsOf: config, encoding: .utf8)
    #expect(remaining.hasPrefix("model = \"retained\"\n"))
    #expect(!remaining.contains("review@work"))
    #expect(!FileManager.default.fileExists(atPath: cache.path))
  }

  @Test func codexDisableConvergesForConfigOnlyAndRejectsForeignMarketplace() async throws {
    let fixture = try HostPluginFixture()
    try fixture.marketplace(.codex, scope: .user)
    let config = fixture.home.appendingPathComponent(".codex/config.toml")
    try fixture.write("[plugins.\"review@work\"]\nenabled = true\n", at: config)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .disable), scope: .user,
      environment: fixture.environment, runner: runner)
    #expect(result.ok && result.hostResults.first?.outcome == .disabled)
    #expect(result.hostResults.first?.status.explicitEnabled == false)
    #expect(result.hostResults.first?.status.installed == nil)

    try fixture.marketplace(.codex, scope: .user, extra: ", marketplace: owner/expected")
    let foreign = """
      [plugins."review@work"]
      enabled = true
      [marketplaces.work]
      source_type = "git"
      source = "owner/foreign"

      """
    try fixture.write(foreign, at: config)
    let refused = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .disable), scope: .user,
      environment: fixture.environment, runner: runner)
    #expect(!refused.ok && refused.hostResults.first?.outcome == .unsupported)
    #expect(try String(contentsOf: config, encoding: .utf8) == foreign)
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [InstallScope.user, .project])
  func claudeUninstallReadsOnlySelectedInstallationAndDisclosesDataBehavior(_ scope: InstallScope)
    async throws
  {
    let fixture = try HostPluginFixture()
    let selection: ClaudePluginScope = scope == .user ? .user : .local
    let other: ClaudePluginScope = scope == .user ? .project : .user
    try fixture.marketplace(
      .claudeCode, scope: scope, extra: ", claudeScope: \(selection.rawValue)")
    let locations = HostPluginLocations(environment: fixture.environment)
    let settings = try locations.claudeSettings(selection)
    let siblingSettings = try locations.claudeSettings(other)
    let installation = fixture.root.appendingPathComponent("missing-install-location")
    try fixture.writeClaudeRows([
      fixture.claudeRow(selection, installed: installation),
      fixture.claudeRow(other, installed: installation),
    ])
    try fixture.write(#"{"enabledPlugins":{"review@work":true,"other@work":true}}"#, at: settings)
    try fixture.write(#"{"enabledPlugins":{"review@work":true}}"#, at: siblingSettings)
    let runner = RecordingHostRunner { _, _ in
      do {
        try fixture.writeClaudeRows([fixture.claudeRow(other, installed: installation)])
        try fixture.write(#"{"enabledPlugins":{"other@work":true}}"#, at: settings)
        return .success
      } catch { return .failed }
    }
    let expected = [
      "claude", "plugin", "uninstall", "--keep-data", "review@work", "--scope", selection.rawValue,
    ]
    let preview = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall, apply: false), scope: scope,
      environment: fixture.environment, runner: runner)
    #expect(preview.ok && preview.hostResults.first?.preview.commands == [expected])
    let note = try #require(preview.hostResults.first?.preview.status.diagnostic)
    #expect(note.contains("--keep-data preserves the plugin data directory"))
    #expect(note.contains("stored options and secrets"))
    #expect(await runner.calls.isEmpty)
    let result = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall), scope: scope,
      environment: fixture.environment, runner: runner)
    #expect(result.ok && result.hostResults.first?.outcome == .uninstalled)
    #expect(await runner.calls == [expected])
    #expect(try String(contentsOf: siblingSettings, encoding: .utf8).contains("review@work"))
  }

  @Test func claudeCleanupRefusesCrossScopeAndPathsOutsideProject() async throws {
    let fixture = try HostPluginFixture()
    let runner = RecordingHostRunner { _, _ in .failed }
    try fixture.marketplace(.claudeCode, extra: ", claudeScope: user")
    let refused = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall), environment: fixture.environment, runner: runner
    )
    #expect(!refused.ok && refused.hostResults.first?.outcome == .unsupported)
    try fixture.marketplace(.claudeCode, extra: ", claudeScope: local")
    let physical = fixture.home.appendingPathComponent(".claude/settings.local.json")
    try fixture.write(#"{"enabledPlugins":{"review@work":true}}"#, at: physical)
    try FileManager.default.createSymbolicLink(
      at: fixture.project.appendingPathComponent(".claude"),
      withDestinationURL: physical.deletingLastPathComponent())
    let outside = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .disable), environment: fixture.environment, runner: runner)
    #expect(!outside.ok && outside.hostResults.first?.outcome == .unsupported)
    #expect(await runner.calls.isEmpty)
  }

  @Test func dedicatedDisableDoesNotInstallOrRegisterMissingPlugins() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      "sources: {pack: {path: ./pack}}\ncomponents:\n  - {kind: plugin, mode: host, name: review, source: pack, path: review, agents: [claude-code, antigravity]}\n"
    )
    try fixture.multiHostBundle()
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .disable), environment: fixture.environment, runner: runner)
    #expect(result.ok && result.hostResults.map(\.outcome) == [.unchanged, .unchanged])
    #expect(await runner.calls.isEmpty)
    let metadata = fixture.project.appendingPathComponent(".agents")
    #expect(try FileManager.default.contentsOfDirectory(atPath: metadata.path) == [".facet"])
    #expect(
      FileManager.default.fileExists(
        atPath: metadata.appendingPathComponent(".facet/scope.lock").path))

    try fixture.marketplace(.antigravity)
    let settings = fixture.project.appendingPathComponent(".agents/plugins.json")
    let exclusions = #"{"exclude":["review","unrelated"]}"#
    try fixture.write(exclusions, at: settings)
    let repeated = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .disable), environment: fixture.environment, runner: runner)
    #expect(!repeated.ok && repeated.hostResults.first?.outcome == .unsupported)
    #expect(try String(contentsOf: settings, encoding: .utf8) == exclusions)
  }
}

extension HostPluginFixture {
  fileprivate func marketplace(_ agent: AgentID, scope: InstallScope = .project, extra: String = "")
    throws
  {
    let id = agent == .antigravity ? "review" : "review@work"
    try declare(
      """
      components:
        - {kind: plugin, mode: host, name: review, pluginId: \(id), agents: [\(agent.rawValue)]\(extra)}
      """, scope: scope)
  }
}

extension HostPluginMutationTests {
  @Test(arguments: ["ordinary", "discovery", "symlink", "overlap"])
  func antigravityUserUninstallVerifiesConventionalDestination(_ scenario: String) async throws {
    let fixture = try HostPluginFixture()
    let config = fixture.home.appendingPathComponent(".gemini/config")
    let bundle = config.appendingPathComponent("plugins/review")
    let settings = config.appendingPathComponent("config.json")
    try fixture.marketplace(.antigravity, scope: .user)
    try fixture.write(#"{"plugins":{"review":{"enabled":true}}}"#, at: settings)
    let other = fixture.root.appendingPathComponent("other/review")
    try fixture.write("{}", at: other.appendingPathComponent("plugin.json"))
    if scenario == "symlink" {
      try FileManager.default.createDirectory(
        at: bundle.deletingLastPathComponent(), withIntermediateDirectories: true)
      try FileManager.default.createSymbolicLink(at: bundle, withDestinationURL: other)
    } else {
      try fixture.write("{}", at: bundle.appendingPathComponent("plugin.json"))
    }
    if scenario == "discovery" {
      try fixture.write(
        #"{"entries":[{"path":"\#(other.path)"}]}"#,
        at: config.appendingPathComponent("plugins.json"))
    }
    if scenario == "overlap" {
      try fixture.declare(
        """
        sources: {pack: {path: "\(bundle.deletingLastPathComponent().path)"}}
        components:
          - {kind: plugin, mode: host, name: review, source: pack, path: review, agents: [antigravity]}
        """, scope: .user)
    }
    let runner = RecordingHostRunner { _, _ in
      do {
        try FileManager.default.removeItem(at: bundle)
        try fixture.write("{}", at: settings)
        return .success
      } catch { return .failed }
    }
    let result = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall), scope: .user,
      environment: fixture.environment, runner: runner)
    if scenario == "ordinary" {
      #expect(result.ok && result.hostResults.first?.outcome == .uninstalled)
      #expect(await runner.calls == [["agy", "plugin", "uninstall", "review"]])
    } else {
      #expect(!result.ok && result.hostResults.first?.outcome == .unsupported)
      #expect(await runner.calls.isEmpty)
      #expect(FileManager.default.fileExists(atPath: bundle.path))
    }
    #expect(FileManager.default.fileExists(atPath: other.path))
  }

  @Test(arguments: ["sole", "sibling", "modified", "executable"])
  func antigravityProjectCopyUninstallRequiresExactEquivalence(_ scenario: String) async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareExternalAntigravityBundle()
    try fixture.write("original", at: source.appendingPathComponent("tool"))
    let runner = RecordingHostRunner { _, _ in .failed }
    let applied = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    try #require(applied.first?.outcome == .installed)
    let catalog = fixture.project.appendingPathComponent(".agents/local-plugins")
    let copy = catalog.appendingPathComponent("review")
    let file = copy.appendingPathComponent("tool")
    let sibling = catalog.appendingPathComponent("other/plugin.json")
    let registry = fixture.project.appendingPathComponent(".agents/plugins.json")
    let registrations =
      #"{"entries":[{"path":".agents/local-plugins"},{"path":".agents/local-plugins/review"},{"path":"elsewhere","include_only":["other"]}],"exclude":["review","keep"]}"#
    try fixture.write(registrations, at: registry)
    switch scenario {
    case "sibling": try fixture.write("{}", at: sibling)
    case "modified":
      try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
      try fixture.write("modified", at: file)
      try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
    case "executable":
      try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: file.path)
    default: break
    }
    let before = try FileHash.folderHash(fixture.root)
    let preview = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall, apply: false),
      environment: fixture.environment, runner: runner)
    #expect(try FileHash.folderHash(fixture.root) == before)
    let result = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall), environment: fixture.environment, runner: runner
    )
    #expect(await runner.calls.isEmpty)
    if scenario == "modified" || scenario == "executable" {
      #expect(!preview.ok && !result.ok && result.hostResults.first?.outcome == .unsupported)
      #expect(FileManager.default.fileExists(atPath: copy.path))
      #expect(try String(contentsOf: registry, encoding: .utf8) == registrations)
    } else {
      #expect(preview.ok && result.ok && result.hostResults.first?.outcome == .uninstalled)
      #expect(
        preview.hostResults.first?.preview.fileChanges.map(\.destination.path) == [
          copy.resolvingSymlinksInPath().path
        ])
      #expect(!FileManager.default.fileExists(atPath: copy.path))
      let text = try String(contentsOf: registry, encoding: .utf8)
      #expect(!text.contains("review") && text.contains("elsewhere") && text.contains("keep"))
      #expect(text.contains(#""path":".agents/local-plugins""#) == (scenario == "sibling"))
      #expect(FileManager.default.fileExists(atPath: sibling.path) == (scenario == "sibling"))
    }
    #expect(
      try String(contentsOf: source.appendingPathComponent("tool"), encoding: .utf8) == "original")
  }

  @Test func antigravityInProjectUninstallPreservesBundleAndCustomRegistration() async throws {
    let fixture = try HostPluginFixture()
    let source = fixture.project.appendingPathComponent("pack/review/plugin.json")
    try fixture.write("{}", at: source)
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: review, source: ".", path: pack/review, agents: [antigravity]}
      """)
    let settings = fixture.project.appendingPathComponent(".agents/plugins.json")
    try fixture.write(
      #"{"entries":[{"path":"pack/review"},{"path":"pack/review","include_only":["review"]}],"exclude":["review"]}"#,
      at: settings)
    let result = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall), environment: fixture.environment)
    #expect(result.ok && result.hostResults.first?.outcome == .uninstalled)
    #expect(result.hostResults.first?.preview.fileChanges.isEmpty == true)
    #expect(FileManager.default.fileExists(atPath: source.path))
    let text = try String(contentsOf: settings, encoding: .utf8)
    #expect(!text.contains(#"{"path":"pack/review"}"#))
    #expect(text.contains(#"{"path":"pack/review","include_only":["review"]}"#))
  }

  @Test func antigravityProjectDisableRefusesForeignDiscovery() async throws {
    let fixture = try HostPluginFixture()
    try fixture.write("{}", at: fixture.project.appendingPathComponent("wanted/review/plugin.json"))
    try fixture.write("{}", at: fixture.project.appendingPathComponent("wrong/review/plugin.json"))
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: review, source: ".", path: wanted/review, agents: [antigravity]}
      """)
    let file = fixture.project.appendingPathComponent(".agents/plugins.json")
    let settings = #"{"entries":[{"path":"wrong/review"}]}"#
    try fixture.write(settings, at: file)
    let removal = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .disable), environment: fixture.environment)
    #expect(!removal.ok && removal.hostResults.first?.outcome == .unsupported)
    #expect(try String(contentsOf: file, encoding: .utf8) == settings)
  }

  @Test(arguments: [HostPluginRemoveCleanup.disable, .uninstall])
  func cursorUserRemovalRequiresReceiptAndVerifiedSource(_ mode: HostPluginRemoveCleanup)
    async throws
  {
    let fixture = try HostPluginFixture()
    let store = StateStore(scope: .user, environment: fixture.environment)
    let source = store.configDirectory.appendingPathComponent("bundle")
    let bundle = fixture.home.appendingPathComponent(".cursor/plugins/local/review")
    let receipt = store.stateDirectory.appendingPathComponent("cursor-host-plugins.json")
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: review, source: ".", path: bundle, agents: [cursor]}
      """, scope: .user)
    try fixture.write(
      #"{"name":"review"}"#, at: source.appendingPathComponent(".cursor-plugin/plugin.json"))
    try fixture.write(
      #"{"name":"review"}"#, at: bundle.appendingPathComponent(".cursor-plugin/plugin.json"))
    let runner = RecordingHostRunner { _, _ in .failed }
    let request = HostPluginRemoveRequest(target: "review", cleanup: mode)
    let refused = try await HostPluginExecutor.remove(
      request, scope: .user, environment: fixture.environment, runner: runner)
    #expect(!refused.ok && refused.hostResults.first?.outcome == .unsupported)
    #expect(FileManager.default.fileExists(atPath: bundle.path))

    try FileManager.default.removeItem(at: bundle)
    let synced = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    try #require(synced.first?.outcome == .installed)
    let moved = fixture.root.appendingPathComponent("saved-source")
    try FileManager.default.moveItem(at: source, to: moved)
    let missing = try await HostPluginExecutor.remove(
      request, scope: .user, environment: fixture.environment, runner: runner)
    #expect(!missing.ok)
    if mode == .uninstall {
      #expect(
        missing.hostResults.first?.diagnostic?.contains("Restore the declared source") == true)
    }
    #expect(FileManager.default.fileExists(atPath: receipt.path))
    try FileManager.default.moveItem(at: moved, to: source)
    let removed = try await HostPluginExecutor.remove(
      request, scope: .user, environment: fixture.environment, runner: runner)
    #expect(
      removed.ok
        && removed.hostResults.first?.outcome == (mode == .disable ? .disabled : .uninstalled))
    #expect(!FileManager.default.fileExists(atPath: bundle.path))
    #expect(!FileManager.default.fileExists(atPath: receipt.path))
    #expect(FileManager.default.fileExists(atPath: source.path))
    #expect(await runner.calls.isEmpty)
  }

  @Test func cursorProjectCleanupVerifiesGitAndPreservesUnrelatedJSONC() async throws {
    let git = FakeGitSourceBackend()
    let fixture = try HostPluginFixture(git: git)
    let producer = fixture.root.appendingPathComponent("producer")
    try fixture.write("{}", at: producer.appendingPathComponent("tools/review/plugin.json"))
    let sha = try git.commit(producer, branch: "release")
    git.publish(producer, as: "https://example.invalid/team/pack.git")
    try fixture.declare(
      """
      sources: {pack: {url: https://example.invalid/team/pack.git, requirement: {branch: release}}}
      components:
        - {kind: plugin, mode: host, name: review, source: pack, path: tools/review, agents: [cursor]}
      """)
    let file = fixture.project.appendingPathComponent(".cursor/settings.json")
    let foreign = """
      {
        // Keep this workspace setting.
        "unrelated": true,
        "plugins": {
          "review": {"enabled": true, "gitUrl": "https://example.invalid/team/pack.git", "gitRef": "foreign", "gitPath": "tools/review"}
        }
      }
      """
    try fixture.write(foreign, at: file)
    for cleanup in [HostPluginRemoveCleanup.disable, .uninstall] {
      let refused = try await HostPluginExecutor.remove(
        .init(target: "review", cleanup: cleanup), environment: fixture.environment)
      #expect(!refused.ok && refused.hostResults.first?.outcome == .unsupported)
      #expect(try String(contentsOf: file, encoding: .utf8) == foreign)
    }
    let declared = try Data(
      contentsOf: StateStore(scope: .project, environment: fixture.environment).declarationURL)
    let corrected = foreign.replacingOccurrences(of: "foreign", with: sha)
    try fixture.write(corrected, at: file)
    let disabled = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .disable), environment: fixture.environment)
    #expect(disabled.ok && disabled.hostResults.first?.outcome == .disabled)
    #expect(
      try String(contentsOf: file, encoding: .utf8)
        == corrected.replacingOccurrences(
          of: #""enabled": true"#, with: #""enabled": false"#))
    try declared.write(
      to: StateStore(scope: .project, environment: fixture.environment).declarationURL)
    let removed = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall), environment: fixture.environment)
    #expect(removed.ok && removed.hostResults.first?.outcome == .uninstalled)
    let text = try String(contentsOf: file, encoding: .utf8)
    #expect(text.contains("// Keep this workspace setting.") && !text.contains("gitRef"))

    try fixture.marketplace(.cursor)
    try fixture.write(
      #"{"plugins":{"work/review":{"enabled":true,"gitPath":"unknown"}}}"#, at: file)
    let unmanaged = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall), environment: fixture.environment)
    #expect(!unmanaged.ok && unmanaged.hostResults.first?.outcome == .unsupported)
  }
}

extension HostPluginMutationTests {
  @Test func dryRunPropagatesPendingRecoveryAndApplyUsesRecoveredDeclaration() async throws {
    let fixture = try HostPluginFixture()
    try fixture.marketplace(.claudeCode)
    let store = StateStore(scope: .project, environment: fixture.environment)
    struct Interrupted: Error {}
    let transaction = FileTransaction(store: store) { point in
      if point == TransactionCheckpoint.progress(0, .applied).name || point.hasPrefix("recovery.") {
        throw Interrupted()
      }
    }
    try transaction.delete(store.declarationURL)
    #expect(throws: Interrupted.self) { try transaction.commit() }
    let pending = try pendingRecovery(in: store)
    let before = try FileHash.folderHash(fixture.root)
    let runner = RecordingHostRunner { _, _ in .failed }
    await #expect(throws: pending) {
      try await HostPluginExecutor.remove(
        .init(target: "review", apply: false), environment: fixture.environment, runner: runner)
    }
    await #expect(throws: pending) {
      try await HostPluginExecutor.add(
        .init(selector: .marketplace(pluginId: "review@work"), agents: [.claudeCode], apply: false),
        environment: fixture.environment, runner: runner)
    }
    #expect(try FileHash.folderHash(fixture.root) == before)
    let result = try await HostPluginExecutor.remove(
      .init(target: "review"), environment: fixture.environment, runner: runner)
    #expect(result.ok && result.declarationAction == .removed)
    #expect(try fixture.declaredPlugins().isEmpty)
    #expect(await runner.calls.isEmpty)
  }

  @Test func addPreviewPropagatesPendingCodexUserStoreRecovery() async throws {
    let fixture = try HostPluginFixture()
    let user = StateStore(scope: .user, environment: fixture.environment)
    try fixture.write(
      "pending", at: user.stateDirectory.appendingPathComponent(TransactionJournal.fileName))
    let pending = try pendingRecovery(in: user)
    let before = try FileHash.folderHash(fixture.root)
    await #expect(throws: pending) {
      try await HostPluginExecutor.add(
        .init(selector: .marketplace(pluginId: "review@work"), agents: [.codex], apply: false),
        environment: fixture.environment)
    }
    #expect(try FileHash.folderHash(fixture.root) == before)
  }

  @Test func removalDoesNotWritePrivateCodexMaterialization() async throws {
    let fixture = try HostPluginFixture()
    try fixture.codexBundle("work/review/1")
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: review, pluginId: review@work, agents: [codex]}
        - kind: mcpServer
          name: service
          agents: [codex]
          transport:
            kind: stdio
            executable: fixture-mcp
            environment: {TOKEN: {secret: token}}
      """, scope: .user)
    let config = fixture.home.appendingPathComponent(".codex/config.toml")
    try fixture.write("[plugins.\"review@work\"]\nenabled = true\n", at: config)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
    _ = try UpdateOperations.withPreparedUpdate(
      scope: .user, environment: fixture.environment, bindingProvider: MutationReceiptBinding()
    ) { try $0.apply() }
    let bytes = try Data(contentsOf: config)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall), scope: .user,
      environment: fixture.environment, runner: runner)
    #expect(!result.ok && result.hostResults.first?.outcome == .unsupported)
    #expect(result.hostResults.first?.diagnostic?.contains("private MCP materialization") == true)
    #expect(await runner.calls.isEmpty)
    #expect(try Data(contentsOf: config) == bytes)
  }

  @Test(arguments: ["nonconverging", "concurrent", "partial", "stale", "cancelled"])
  func cleanupFailureKeepsDeclarationAndReportsAttemptedHosts(_ scenario: String) async throws {
    let fixture = try HostPluginFixture()
    try fixture.multiHostBundle()
    let multi = ["partial", "stale", "cancelled"].contains(scenario)
    let agents = multi ? "claude-code, antigravity" : "claude-code"
    try fixture.declare(
      """
      sources: {pack: {path: ./pack}}
      components:
        - {kind: plugin, mode: host, name: review, source: pack, path: review, agents: [\(agents)]}
      """)
    let store = StateStore(scope: .project, environment: fixture.environment)
    let original = try String(contentsOf: store.declarationURL, encoding: .utf8)
    let changed = "# Concurrent declaration edit\n" + original
    let bundle = fixture.project.appendingPathComponent("pack/review")
    try fixture.writeClaudeRows([fixture.claudeRow(.project, installed: bundle)])
    let claude = fixture.project.appendingPathComponent(".claude/settings.json")
    try fixture.write(#"{"enabledPlugins":{"review@work":true}}"#, at: claude)
    let known = fixture.home.appendingPathComponent(".claude/plugins/known_marketplaces.json")
    try fixture.write(
      #"{"work":{"source":{"source":"directory","path":"\#(fixture.project.appendingPathComponent("pack").path)"}}}"#,
      at: known)
    let registration = fixture.project.appendingPathComponent(".agents/plugins.json")
    if multi {
      let registered = scenario == "partial" ? "wrong/review" : "pack/review"
      if scenario == "partial" {
        try fixture.write(
          "{}", at: fixture.project.appendingPathComponent("wrong/review/plugin.json"))
      }
      try fixture.write(
        #"{"entries":[{"path":"\#(registered)"}]}"#, at: registration)
    }
    let runner = RecordingHostRunner { _, _ in
      do {
        if scenario != "nonconverging" {
          try fixture.writeClaudeRows([])
          try fixture.write("{}", at: claude)
        }
        if scenario == "stale" || scenario == "concurrent" {
          try fixture.write(changed, at: store.declarationURL)
        }
        if scenario == "cancelled" { withUnsafeCurrentTask { $0?.cancel() } }
        return .success
      } catch { return .failed }
    }
    let task = Task {
      try await HostPluginExecutor.remove(
        .init(target: "review", cleanup: .uninstall), environment: fixture.environment,
        runner: runner)
    }
    let result = try await task.value
    #expect(!result.ok && result.declarationAction == .unchanged)
    #expect(await runner.calls.count == 1)
    #expect(result.hostResults.first?.commandsRun.count == 1)
    switch scenario {
    case "nonconverging":
      #expect(result.hostResults.map(\.outcome) == [.failed])
    case "concurrent":
      #expect(result.diagnostic?.contains("changed concurrently") == true)
      #expect(result.hostResults.map(\.outcome) == [.uninstalled])
    case "partial":
      #expect(result.hostResults.map(\.outcome) == [.uninstalled, .unsupported])
    case "stale":
      #expect(result.diagnostic?.contains("changed during removal") == true)
      #expect(result.hostResults.map(\.outcome) == [.uninstalled, .failed])
      #expect(try String(contentsOf: registration, encoding: .utf8).contains("pack/review"))
    default:
      #expect(result.diagnostic?.contains("cancelled") == true)
      #expect(result.hostResults.count == 1)
      #expect(try String(contentsOf: registration, encoding: .utf8).contains("pack/review"))
    }
    #expect(
      try String(contentsOf: store.declarationURL, encoding: .utf8)
        == (["concurrent", "stale"].contains(scenario) ? changed : original))
  }

  @Test func nativeRemovalChecksCancellationAfterAcquiringWriterLock() async throws {
    let fixture = try HostPluginFixture()
    try fixture.marketplace(.cursor)
    let store = StateStore(scope: .project, environment: fixture.environment)
    let evidence = try TargetPrecondition(store.declarationURL)
    let file = fixture.project.appendingPathComponent(".cursor/settings.json")
    let before = #"{"plugins":{"work/review":{"enabled":true}}}"#
    try fixture.write(before, at: file)
    let task = Task {
      try HostPluginConfigurationRoute.cursorProject.edit(
        store: store, maximumFileBytes: 1024, declarationEvidence: evidence
      ) { _ in
        withUnsafeCurrentTask { $0?.cancel() }
        return Data("{}".utf8)
      }
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(try String(contentsOf: file, encoding: .utf8) == before)
  }
}

private struct MutationReceiptBinding: RuntimeBindingProvider {
  func value(for binding: String, environment: RuntimeEnvironment) throws -> Data {
    Data("fixture-token".utf8)
  }
}

private func pendingRecovery(in store: StateStore) throws -> CoreError {
  do {
    _ = try store.loadDeclaration()
  } catch CoreError.recoveryPending(let message) {
    return .recoveryPending(message)
  }
  throw CoreError.invalidState("Expected pending scope recovery in the fixture.")
}

extension HostPluginMutationTests {
  @Test(arguments: [false, true])
  func storedExportIsAdmittedReadOnlyOrBlocksCleanupWhenTampered(_ tampered: Bool) async throws {
    let fixture = try HostPluginFixture()
    let user = StateStore(scope: .user, environment: fixture.environment)
    let stage = fixture.root.appendingPathComponent("stored-export")
    let tree = stage.appendingPathComponent(BundleSourceLocation.tree)
    let manifest = tree.appendingPathComponent("facet.yaml")
    try fixture.write(
      """
      version: 1
      exports: [shared]
      groups:
        shared:
          components:
            - {kind: plugin, mode: host, name: producer, pluginId: review@work, agents: [codex]}
      """, at: manifest)
    let marker = try BundleStoredSource(
      package: .init(name: "stored", version: "1.0.0"), componentID: "fixture",
      sources: [.init(kind: .local, identity: nil, revision: "fixture", version: nil)],
      treeDigest: BundleStoredSource.digest(tree))
    let bytes = try ResolvedLedgerCodec.bytes(marker)
    try bytes.write(to: stage.appendingPathComponent(BundleStoredSource.filename))
    if tampered {
      try fixture.write(
        try String(contentsOf: manifest, encoding: .utf8) + "\n# Different tree\n", at: manifest)
    }
    let container = user.packagesDirectory
      .appendingPathComponent(FileHash.sha256Hex(data: bytes))
    try FileManager.default.createDirectory(
      at: container.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.moveItem(at: stage, to: container)
    let source = container.appendingPathComponent(BundleSourceLocation.tree)
    try fixture.declare(
      """
      sources: {pack: {path: "\(source.path)"}}
      uses: [{group: shared, source: pack}]
      components:
        - {kind: plugin, mode: host, name: review, pluginId: review@work, agents: [codex]}
      """)
    let before = try FileHash.folderHash(fixture.root)
    let runner = RecordingHostRunner { _, _ in .failed }
    let remove = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall, apply: false),
      environment: fixture.environment, runner: runner)
    #expect(!remove.ok && remove.hostResults.first?.status.drift == .unsupported)
    let loaded = try HostPluginTarget.load(
      declaration: StateStore(scope: .project, environment: fixture.environment).loadDeclaration(),
      scope: .project, agents: nil, environment: fixture.environment)
    let exported = try #require(loaded.first(where: { $0.originComponentIndex == nil }))
    if tampered {
      #expect(exported.issue?.0 == .unsupported)
    } else {
      #expect(exported.id == "review@work" && exported.name == "producer" && exported.issue == nil)
    }
    #expect(try FileHash.folderHash(fixture.root) == before)
    #expect(await runner.calls.isEmpty)
  }

  @Test func antigravityProjectMarketplaceUninstallRequiresUserScope() async throws {
    let fixture = try HostPluginFixture()
    try fixture.marketplace(.antigravity)
    let userBundle = fixture.home.appendingPathComponent(
      ".gemini/config/plugins/review/plugin.json")
    try fixture.write("{}", at: userBundle)
    let local = fixture.project.appendingPathComponent(".agents/plugins.json")
    try fixture.write(#"{"exclude":["review","keep"],"entries":[{"path":"other"}]}"#, at: local)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall), environment: fixture.environment, runner: runner
    )
    #expect(!result.ok && result.hostResults.first?.diagnostic?.contains("--scope user") == true)
    #expect(FileManager.default.fileExists(atPath: userBundle.path))
    let remaining = try String(contentsOf: local, encoding: .utf8)
    #expect(
      remaining.contains(#""path":"other""#) && remaining.contains("keep")
        && remaining.contains("review"))
    #expect(await runner.calls.isEmpty)
  }
}

extension HostPluginMutationTests {
  @Test(arguments: ["manifest", "version-file", "cache-file"])
  func codexUninstallRefusesUnverifiableCache(_ damage: String) async throws {
    let fixture = try HostPluginFixture()
    try fixture.marketplace(.codex, scope: .user)
    let cache = fixture.home.appendingPathComponent(".codex/plugins/cache")
    switch damage {
    case "manifest":
      try fixture.write("{invalid", at: cache.appendingPathComponent("work/review/1/plugin.json"))
    case "version-file":
      try fixture.write("unexpected", at: cache.appendingPathComponent("work/review/1"))
    default:
      try fixture.write("unexpected", at: cache)
    }
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall), scope: .user,
      environment: fixture.environment, runner: runner)
    #expect(!result.ok && result.declarationAction == .unchanged)
    #expect(result.hostResults.first?.status.drift == .unverified)
    #expect(result.hostResults.first?.diagnostic?.contains("cache could not be verified") == true)
    #expect(try fixture.declaredPlugins(.user).map(\.name) == ["review"])
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: ["work/Review", "Work/review"])
  func codexUninstallRefusesDifferentlySpelledCacheDirectories(_ sibling: String) async throws {
    let fixture = try HostPluginFixture()
    let pluginAlias = sibling == "work/Review"
    let declaration =
      "{kind: plugin, mode: host, name: review, pluginId: review@work, agents: [codex]}"
    let upperPlugin =
      "{kind: plugin, mode: host, name: Review, pluginId: Review@work, agents: [codex]}"
    try fixture.declare(
      "components:\n  - \(declaration)\n" + (pluginAlias ? "  - \(upperPlugin)\n" : ""),
      scope: .user)
    try fixture.codexBundle(sibling + "/1")
    let store = StateStore(scope: .user, environment: fixture.environment)
    let original = try Data(contentsOf: store.declarationURL)
    let cache = fixture.home.appendingPathComponent(".codex/plugins/cache")
    let siblingManifest = cache.appendingPathComponent(sibling + "/1/.codex-plugin/plugin.json")
    let contents = try Data(contentsOf: siblingManifest)
    let aliases = FileManager.default.fileExists(
      atPath: cache.appendingPathComponent("work/review").path)
    let runner = RecordingHostRunner { _, _ in .failed }

    let result = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall), scope: .user,
      environment: fixture.environment, runner: runner)

    if aliases {
      #expect(!result.ok && result.declarationAction == .unchanged)
      #expect(result.hostResults.first?.status.drift == .unverified)
      #expect(try Data(contentsOf: store.declarationURL) == original)
    } else {
      #expect(result.ok && result.hostResults.first?.outcome == .unchanged)
      #expect(try fixture.declaredPlugins(.user).map(\.name) == (pluginAlias ? ["Review"] : []))
    }
    #expect(await runner.calls.isEmpty)
    #expect(try Data(contentsOf: siblingManifest) == contents)
  }

  @Test func codexUninstallReadbackRejectsMalformedCacheLeftByVendor() async throws {
    let fixture = try HostPluginFixture()
    try fixture.marketplace(.codex, scope: .user)
    try fixture.codexBundle("work/review/1")
    let config = fixture.home.appendingPathComponent(".codex/config.toml")
    let original = "[plugins.\"review@work\"]\nenabled = true\n"
    try fixture.write(original, at: config)
    let cache = fixture.home.appendingPathComponent(".codex/plugins/cache/work/review")
    let runner = RecordingHostRunner { _, _ in
      do {
        try FileManager.default.removeItem(at: cache.appendingPathComponent("1"))
        try fixture.write("{truncated", at: cache.appendingPathComponent("2/plugin.json"))
        return .success
      } catch {
        Issue.record(error)
        return .failed
      }
    }
    let result = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall), scope: .user,
      environment: fixture.environment, runner: runner)
    #expect(!result.ok && result.declarationAction == .unchanged)
    #expect(result.hostResults.first?.outcome == .failed)
    #expect(result.hostResults.first?.status.drift == .unverified)
    #expect(try fixture.declaredPlugins(.user).map(\.name) == ["review"])
    #expect(try String(contentsOf: config, encoding: .utf8) == original)
    #expect(await runner.calls == [["codex", "plugin", "remove", "review@work", "--json"]])
  }

  @Test(arguments: [false, true])
  func codexUninstallRechecksCacheAndProvenanceAfterLockContention(_ converged: Bool) async throws {
    let fixture = try HostPluginFixture()
    try fixture.marketplace(.codex, scope: .user, extra: ", marketplace: owner/expected")
    try fixture.codexBundle("work/review/1")
    let config = fixture.home.appendingPathComponent(".codex/config.toml").resolvingSymlinksInPath()
    let original = """
      [plugins."review@work"]
      enabled = true
      [marketplaces.work]
      source_type = "git"
      source = "owner/expected"

      """
    try fixture.write(original, at: config)
    let cache = fixture.home.appendingPathComponent(".codex/plugins/cache/work/review")
    let declaration = StateStore(scope: .user, environment: fixture.environment).declarationURL
    let baseline = try Data(contentsOf: declaration)
    let blocker = try CodexHostCommandLock.acquire(for: config)
    defer { blocker.release() }
    let runner = RecordingHostRunner { _, _ in .failed }
    let changeWhileWaiting: @Sendable () -> Void = {
      defer { blocker.release() }
      do {
        if converged {
          try FileManager.default.removeItem(at: cache)
          try fixture.write("", at: config)
        } else {
          try fixture.write(
            original.replacingOccurrences(of: "owner/expected", with: "owner/foreign"),
            at: config)
        }
      } catch { Issue.record(error) }
    }
    let result = try await CodexHostCommandLock.$contentionObserverForTesting.withValue(
      changeWhileWaiting
    ) {
      try await HostPluginExecutor.remove(
        .init(target: "review", cleanup: .uninstall), scope: .user,
        environment: fixture.environment, runner: runner)
    }
    #expect(await runner.calls.isEmpty)
    if converged {
      #expect(result.ok && result.hostResults.first?.outcome == .unchanged)
      #expect(try fixture.declaredPlugins(.user).isEmpty)
    } else {
      #expect(!result.ok && result.hostResults.first?.outcome == .unsupported)
      #expect(result.hostResults.first?.diagnostic?.contains("provenance") == true)
      #expect(try Data(contentsOf: declaration) == baseline)
    }
  }

  @Test(arguments: ["review", "independent"])
  func antigravityRoundTripRemovesOnlyDeclaredAlias(_ physicalID: String) async throws {
    let fixture = try HostPluginFixture()
    let source = fixture.project.appendingPathComponent("wanted/\(physicalID)")
    let manifest = source.appendingPathComponent("plugin.json")
    try fixture.write(#"{"name":"shared"}"#, at: manifest)
    let alias = fixture.project.appendingPathComponent("alias/review")
    try FileManager.default.createDirectory(
      at: alias.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: source)
    let registry = fixture.project.appendingPathComponent(".agents/plugins.json")
    if physicalID != "review" {
      try fixture.write(
        #"{"entries":[{"path":"wanted/\#(physicalID)"}]}"#, at: registry)
    }
    let runner = RecordingHostRunner { _, _ in .failed }
    let added = try await HostPluginExecutor.add(
      .init(selector: .bundle(source: ".", path: "alias/review"), agents: [.antigravity]),
      environment: fixture.environment, runner: runner)
    #expect(added.ok)
    #expect(try String(contentsOf: registry, encoding: .utf8).contains("alias/review"))
    try fixture.write(
      #"{"entries":[{"path":"alias/review"},{"path":"wanted/\#(physicalID)"},{"path":"alias/review","include_only":["review"]}]}"#,
      at: registry)
    let removed = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall), environment: fixture.environment,
      runner: runner)
    #expect(removed.ok && removed.hostResults.first?.outcome == .uninstalled)
    let remaining = try String(contentsOf: registry, encoding: .utf8)
    #expect(!remaining.contains(#"{"path":"alias/review"}"#))
    #expect(remaining.contains(#"{"path":"wanted/\#(physicalID)"}"#))
    #expect(remaining.contains(#"{"path":"alias/review","include_only":["review"]}"#))
    #expect(try String(contentsOf: manifest, encoding: .utf8) == #"{"name":"shared"}"#)
    #expect(PathSafety.realPath(alias.path) == PathSafety.realPath(source.path))
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [false, true])
  func targetedAddRejectsClaudeSettingsRedirectBeforeEveryCommand(_ redirectDuringClaude: Bool)
    async throws
  {
    let fixture = try HostPluginFixture()
    try fixture.multiHostBundle()
    try fixture.declare("sources: {pack: {path: ./pack}}\n")
    let pack = fixture.project.appendingPathComponent("pack")
    let claude = fixture.project.appendingPathComponent(".claude")
    let outside = fixture.root.appendingPathComponent("outside-claude")
    // There is no settings file at the redirected destination yet.
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    let codex = fixture.home.appendingPathComponent(".codex/config.toml")
    let runner = RecordingHostRunner { argv, _ in
      do {
        if argv.starts(with: ["codex", "plugin", "marketplace", "add"]) {
          try fixture.write(
            """
            [marketplaces.work]
            source_type = "local"
            source = "\(pack.path)"

            """, at: codex)
        } else if argv == ["codex", "plugin", "add", "review@work", "--json"] {
          try fixture.codexBundle("work/review/1")
          try fixture.write(
            "[plugins.\"review@work\"]\nenabled = true\n",
            at: fixture.project.appendingPathComponent(".codex/config.toml"))
          if !redirectDuringClaude {
            try FileManager.default.createSymbolicLink(at: claude, withDestinationURL: outside)
          }
        } else if redirectDuringClaude
          && argv.starts(with: ["claude", "plugin", "marketplace", "add"])
        {
          try fixture.write(
            #"{"work":{"source":{"source":"directory","path":"\#(pack.path)"}}}"#,
            at: fixture.home.appendingPathComponent(".claude/plugins/known_marketplaces.json"))
          try FileManager.default.createSymbolicLink(at: claude, withDestinationURL: outside)
        } else {
          Issue.record("Unexpected vendor command \(argv)")
          return .failed
        }
        return .success
      } catch {
        Issue.record(error)
        return .failed
      }
    }
    let added = try await HostPluginExecutor.add(
      .init(selector: .bundle(source: "pack", path: "review"), agents: [.codex, .claudeCode]),
      environment: fixture.environment, runner: runner)
    #expect(!added.ok && added.declarationAction == .added)
    #expect(added.syncResults.first?.outcome?.isSuccess == true)
    #expect(added.syncResults.last?.outcome == .unsupported)
    #expect(added.syncResults.last?.diagnostic?.contains("outside project authority") == true)
    let commands = await runner.calls.filter { $0.first == "claude" }
    #expect(
      commands
        == (redirectDuringClaude ? [["claude", "plugin", "marketplace", "add", pack.path]] : []))
    #expect(try fixture.declaredPlugins().map(\.name) == ["review"])
    #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
  }

  @Test(arguments: [false, true])
  func addRejectsEverySameNameConflictInEitherOrder(_ equivalentFirst: Bool) async throws {
    let fixture = try HostPluginFixture()
    let equivalent =
      "{kind: plugin, mode: host, name: review, pluginId: review@work, agents: [codex]}"
    let conflict =
      "{kind: plugin, mode: host, name: review, pluginId: second@work, agents: [codex]}"
    let entries = equivalentFirst ? [equivalent, conflict] : [conflict, equivalent]
    try fixture.declare("components:\n" + entries.map { "  - \($0)\n" }.joined())
    let declaration = StateStore(scope: .project, environment: fixture.environment).declarationURL
    let baseline = try Data(contentsOf: declaration)
    let runner = RecordingHostRunner { _, _ in .failed }
    for (apply, sync) in [(false, true), (true, false), (true, true)] {
      await #expect(
        throws: CoreError.invalidState(
          "Host plugin 'review' is already declared with different settings.")
      ) {
        try await HostPluginExecutor.add(
          .init(
            selector: .marketplace(pluginId: "review@work"), agents: [.codex], sync: sync,
            apply: apply),
          environment: fixture.environment, runner: runner)
      }
    }
    #expect(try Data(contentsOf: declaration) == baseline)
    #expect(await runner.calls.isEmpty)
  }

  @Test func cursorRemovalQuotesUnmanageCommandAndLimitsManualRemedyToOwnedCopy() async throws {
    let fixture = try HostPluginFixture()
    let name = "review's $(pick)"
    let store = StateStore(scope: .user, environment: fixture.environment)
    let source = store.configDirectory.appendingPathComponent("bundle")
    let manifest = source.appendingPathComponent(".cursor-plugin/plugin.json")
    let destination = fixture.home.appendingPathComponent(".cursor/plugins/local/review")
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: "\(name)", source: ".", path: bundle, agents: [cursor]}
      """, scope: .user)
    try fixture.write(#"{"name":"review"}"#, at: manifest)
    try fixture.write("untouched", at: destination.appendingPathComponent("unowned"))
    let request = HostPluginRemoveRequest(target: name, cleanup: .uninstall)
    let command = #"facet plugin remove --scope user 'review'\''s $(pick)'"#
    let runner = RecordingHostRunner { _, _ in .failed }
    let unowned = try await HostPluginExecutor.remove(
      request, scope: .user, environment: fixture.environment, runner: runner)
    let refusal = try #require(unowned.hostResults.first?.diagnostic)
    #expect(!unowned.ok && refusal.contains("A different Cursor plugin"))
    #expect(refusal.hasSuffix(command))
    #expect(!refusal.contains(".cursor/plugins/local") && !refusal.contains("manually"))
    #expect(
      try String(contentsOf: destination.appendingPathComponent("unowned"), encoding: .utf8)
        == "untouched")

    try FileManager.default.removeItem(at: destination)
    let synced = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    try #require(synced.first?.outcome == .installed)
    try fixture.write("edited", at: destination.appendingPathComponent("copy-drift"))
    let drifted = try await HostPluginExecutor.remove(
      request, scope: .user, environment: fixture.environment, runner: runner)
    let driftGuidance = try #require(drifted.hostResults.first?.diagnostic)
    #expect(!drifted.ok && driftGuidance.contains("differs from its last synchronized copy"))
    #expect(driftGuidance.contains("clean up ~/.cursor/plugins/local/review manually"))

    try FileManager.default.removeItem(at: source)
    let missing = try await HostPluginExecutor.remove(
      request, scope: .user, environment: fixture.environment, runner: runner)
    let guidance = try #require(missing.hostResults.first?.diagnostic)
    #expect(!missing.ok && guidance.hasSuffix(command))
    #expect(guidance.contains("Restore the declared source"))
    #expect(guidance.contains("clean up ~/.cursor/plugins/local/review manually"))
    #expect(FileManager.default.fileExists(atPath: destination.path))
    let movedCopy = fixture.root.appendingPathComponent("previous-copy")
    try FileManager.default.moveItem(at: destination, to: movedCopy)
    try fixture.write("replacement", at: destination.appendingPathComponent("unowned"))
    let replaced = try await HostPluginExecutor.remove(
      request, scope: .user, environment: fixture.environment, runner: runner)
    let replacementRefusal = try #require(replaced.hostResults.first?.diagnostic)
    #expect(!replaced.ok && replacementRefusal.contains("A different Cursor plugin"))
    #expect(replacementRefusal.hasSuffix(command) && !replacementRefusal.contains("manually"))
    #expect(try fixture.declaredPlugins(.user).map(\.name) == [name])
    #expect(await runner.calls.isEmpty)
  }
}
