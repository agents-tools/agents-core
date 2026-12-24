import AgentsManifest
import Components
import Foundation
import StateTestSupport
import Testing

@testable import AgentsCore
@testable import AgentsUpdates

@Suite("Unified plugin contracts", .functionalFileSystem)
struct UnifiedPluginContractTests {
  @Test func marketplaceSelectorDefaultsToHost() throws {
    let input =
      "version: 1\ncomponents: [{kind: plugin, name: tools, pluginId: tools@team, agents: [codex]}]\n"
    let document = try DeclarationDocument(bytes: Array(input.utf8), identity: .init("agents.yaml"))
    let declaration = try ManifestProjection.declaration(of: document, environment: .init())
    #expect(
      declaration.components == [
        .plugin(
          .host(
            .init(name: "tools", selector: .marketplace(pluginId: "tools@team"), agents: [.codex])))
      ])
  }

  @Test(arguments: [
    "kind: plugin, name: tools, source: '.', path: tools",
    "kind: hostPlugin, name: tools, pluginId: tools@team, agents: [codex]",
    "kind: plugin, mode: native, name: tools, source: '.', path: tools, agents: [cursor]",
  ])
  func legacyDeclarationsRequireExplicitMigration(_ fields: String) throws {
    let input = "version: 1\ncomponents: [{\(fields)}]\n"
    do {
      _ = try DeclarationDocument(bytes: Array(input.utf8), identity: .init("agents.yaml"))
      Issue.record("Expected migration diagnostic")
    } catch let failure as ManifestFailure {
      let diagnostic = try #require(failure.diagnostics.first)
      #expect(diagnostic.code == "manifest.plugin.migration")
      #expect(diagnostic.message.contains("mode: host"))
      #expect(diagnostic.message.contains("mode: components"))
      #expect(diagnostic.message.contains("agents manifest migrate"))
    }
  }

  @Test func antigravityProjectTracksLiveBundleAndRetiresRegistration() async throws {
    let fixture = try HostPluginFixture()
    let bundle = fixture.project.appendingPathComponent("live/plugin.json")
    let registry = fixture.project.appendingPathComponent(".agents/plugins.json")
    let copy = fixture.project.appendingPathComponent(".agents/local-plugins/live")
    try fixture.write("{}", at: bundle)
    try fixture.write(#"{"entries":[{"path":"other"}]}"#, at: registry)
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: live, source: '.', path: live, agents: [antigravity], enabled: false}
      """)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.status.drift == .current)
    let text = try String(contentsOf: registry, encoding: .utf8)
    #expect(text.contains("live"))
    #expect(text.contains("exclude"))
    #expect(!FileManager.default.fileExists(atPath: copy.path))
    try fixture.write(#"{"changed":true}"#, at: bundle)
    #expect(try String(contentsOf: bundle, encoding: .utf8) == #"{"changed":true}"#)
    try fixture.declare("components: []")
    _ = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(try !String(contentsOf: registry, encoding: .utf8).contains("live"))
    #expect(try String(contentsOf: bundle, encoding: .utf8) == #"{"changed":true}"#)
    #expect(await runner.calls.isEmpty)
  }

  @Test func vendorOnlySyncLeavesFileTargetsUntouched() async throws {
    let fixture = try HostPluginFixture()
    let settings = fixture.project.appendingPathComponent(".cursor/settings.json")
    let original = "{\n  // keep user setting\n  \"other\": true\n}\n"
    try fixture.write(original, at: settings)
    try fixture.declare(
      """
      components:
        - {kind: plugin, name: file, pluginId: file@team, agents: [cursor]}
        - {kind: plugin, name: vendor, pluginId: vendor@team, agents: [codex]}
      """)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      apply: true, vendorOnly: true, environment: fixture.environment, runner: runner)
    #expect(result.map(\.status.agent) == [.codex])
    #expect(await runner.calls == [["codex", "plugin", "add", "vendor@team", "--json"]])
    #expect(try String(contentsOf: settings, encoding: .utf8) == original)
  }

  @Test func unsupportedHostDoesNotBlockAnotherFileRetirementOrVendor() async throws {
    let fixture = try HostPluginFixture()
    let runner = RecordingHostRunner { _, _ in .cliUnavailable }
    func sync() async throws -> [HostPluginSyncResult] {
      try await HostPluginExecutor.sync(
        scope: .user, apply: true, environment: fixture.environment, runner: runner)
    }
    for id in ["old", "new"] {
      try fixture.write(
        #"{"name":"\#(id)","version":"1","contextFileName":"extra.md","mcpServers":{},"future":{"v":3}}"#,
        at: fixture.home.appendingPathComponent(".agents/\(id)/gemini-extension.json"))
    }
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: old, source: '.', path: old, agents: [gemini-cli]}
      """, scope: .user)
    #expect(try await sync().first?.outcome == .installed)
    try fixture.declare(
      """
      components:
        - {kind: plugin, name: bad, pluginId: bad@team, agents: [cursor]}
        - {kind: plugin, mode: host, name: new, source: '.', path: new, agents: [gemini-cli]}
        - {kind: plugin, name: vendor, pluginId: vendor@team, agents: [codex]}
      """, scope: .user)
    let result = try await sync()
    #expect(result.first { $0.status.agent == .cursor }?.outcome == .unsupported)
    #expect(result.first { $0.status.agent == .geminiCLI }?.outcome == .installed)
    #expect(result.first { $0.status.agent == .codex }?.outcome == .cliUnavailable)
    #expect(await runner.calls.count == 1)
    let destination = fixture.home.appendingPathComponent(".gemini/extensions")
    #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("old").path))
    #expect(
      try Data(contentsOf: destination.appendingPathComponent("new/gemini-extension.json"))
        == Data(
          contentsOf: fixture.home.appendingPathComponent(".agents/new/gemini-extension.json")))
  }

  @Test func splitHostRetainsOnlyBlockedRecipientsAcrossFilteredUpdate() async throws {
    let fixture = try HostPluginFixture()
    let runner = RecordingHostRunner { _, _ in .failed }
    let store = StateStore(scope: .user, environment: fixture.environment)
    let source = store.directory.appendingPathComponent("review")
    try fixture.write(
      #"{"name":"review"}"#, at: source.appendingPathComponent(".cursor-plugin/plugin.json"))
    try fixture.write(
      #"{"name":"review","version":"1"}"#,
      at: source.appendingPathComponent("gemini-extension.json"))
    let declaration = """
      components:
        - {kind: plugin, mode: host, name: review, source: '.', path: review, agents: [cursor, gemini-cli]}
      """
    try fixture.declare(declaration, scope: .user)
    func sync() async throws -> [HostPluginSyncResult] {
      try await HostPluginExecutor.sync(
        scope: .user, apply: true, environment: fixture.environment, runner: runner)
    }
    let first = try await sync()
    try #require(first.map(\.outcome) == [.installed, .installed])
    let cursor = fixture.home.appendingPathComponent(".cursor/plugins/local/review")
    try FileManager.default.moveItem(at: cursor, to: fixture.root.appendingPathComponent("saved"))
    let foreign = cursor.appendingPathComponent("other")
    try fixture.write("external", at: foreign)
    let result = try await sync()
    #expect(result.first { $0.status.agent == .cursor }?.outcome == .unsupported)
    #expect(result.first { $0.status.agent == .geminiCLI }?.outcome == .unchanged)
    let ledger = try store.loadLedger()
    let records = ledger.components.values.filter { $0.kind == "plugin" && $0.name == "review" }
    #expect(records.flatMap(\.recipients).map(\.rawValue).sorted() == ["cursor", "gemini-cli"])
    for record in records {
      #expect(
        record.payload.object?["agents"]?.array?.compactMap(\.text)
          == record.recipients.map(\.rawValue))
    }
    let skill = "---\nname: demo\ndescription: Local\n---\nHello\n"
    try fixture.write(skill, at: store.directory.appendingPathComponent("skills/demo/SKILL.md"))
    try fixture.declare(
      declaration
        + "\n  - {kind: skills, source: '.', select: [demo], agents: [claude-code], mode: copy}",
      scope: .user)
    _ = try UpdateOperations.withPreparedUpdate(
      .update(.init(kinds: [.skills])), scope: .user, environment: fixture.environment
    ) { try $0.apply() }
    let installed = fixture.home.appendingPathComponent(".claude/skills/demo/SKILL.md")
    #expect(try String(contentsOf: installed, encoding: .utf8) == skill)
    #expect(try String(contentsOf: foreign, encoding: .utf8) == "external")
    #expect(await runner.calls.isEmpty)
  }

  @Test func newlyUnsupportedFileDoesNotBlockIndependentVendor() async throws {
    let fixture = try HostPluginFixture()
    let runner = RecordingHostRunner { _, _ in .cliUnavailable }
    try fixture.write(
      #"{"name":"review"}"#,
      at: fixture.home.appendingPathComponent(".agents/review/.cursor-plugin/plugin.json"))
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: review, source: '.', path: review, agents: [cursor]}
        - {kind: plugin, name: vendor, pluginId: vendor@team, agents: [codex]}
      """, scope: .user)
    let foreign = fixture.home.appendingPathComponent(".cursor/plugins/local/review/other")
    let introduceConflict: @Sendable () throws -> Void = {
      try fixture.write("external", at: foreign)
    }
    let result = try await HostPluginExecutor.$beforeFileRevalidationForTesting.withValue(
      introduceConflict
    ) {
      try await HostPluginExecutor.sync(
        scope: .user, apply: true, environment: fixture.environment, runner: runner)
    }
    #expect(result.first { $0.status.agent == .cursor }?.outcome == .unsupported)
    #expect(result.first { $0.status.agent == .codex }?.outcome == .cliUnavailable)
    #expect(await runner.calls == [["codex", "plugin", "add", "vendor@team", "--json"]])
    #expect(try String(contentsOf: foreign, encoding: .utf8) == "external")
  }

  @Test(arguments: [false, true])
  func cursorLocalGitSharesOwnershipAcrossUpdateAndSync(_ syncFirst: Bool) async throws {
    let fixture = try HostPluginFixture()
    let repo = fixture.project
    let bundle = repo.appendingPathComponent("catalog/plugins/review")
    let destination = fixture.home.appendingPathComponent(".cursor/plugins/local/review")
    let receipt = fixture.home.appendingPathComponent(".agents/cursor-host-plugins.json")
    try FixtureGit.initialize(repo, branch: "main")
    try fixture.write(
      #"{"name":"review"}"#, at: bundle.appendingPathComponent(".cursor-plugin/plugin.json"))
    try fixture.write("committed", at: bundle.appendingPathComponent("content"))
    try FixtureGit.run(repo, ["add", "catalog"])
    try FixtureGit.run(repo, ["commit", "-m", "Add plugin"])
    func declare(_ root: URL) throws {
      let source = syncFirst ? "path: \(root.path), subpath: catalog" : "path: \(root.path)"
      let path = syncFirst ? "plugins/review" : "catalog/plugins/review"
      try fixture.declare(
        """
        sources: {pack: {\(source)}}
        components:
          - {kind: plugin, mode: host, name: review, source: pack, path: \(path), agents: [cursor]}
        """, scope: .user)
    }
    func update() throws {
      _ = try UpdateOperations.withPreparedUpdate(scope: .user, environment: fixture.environment) {
        try $0.apply()
      }
    }
    func sync() async throws -> HostPluginSyncResult {
      let results = try await HostPluginExecutor.sync(
        scope: .user, apply: true, environment: fixture.environment)
      return try #require(results.first)
    }
    try declare(repo)
    if syncFirst {
      try fixture.write("dirty", at: bundle.appendingPathComponent("content"))
      let first = try await sync()
      #expect(first.outcome == .installed, "\(first)")
    }
    try update()
    let original = try Data(contentsOf: receipt)
    let result = try await sync()
    #expect(result.outcome == .unchanged)
    #expect(result.status.drift == .current)
    try checkAudit(fixture, scope: .user)
    #expect(try Data(contentsOf: receipt) == original)
    #expect(
      try String(contentsOf: destination.appendingPathComponent("content"), encoding: .utf8)
        == "committed")

    var records = try #require(
      JSONSerialization.jsonObject(with: original) as? [String: [String: Any]])
    #expect(records["review"]?["sourcePath"] as? String == PathSafety.realPath(bundle.path))
    records["review"]?["source"] = nil
    records["review"]?["sourcePath"] = ""
    let legacy = try JSONSerialization.data(withJSONObject: records)
    try legacy.write(to: receipt)

    let other = fixture.root.appendingPathComponent("other")
    try FileManager.default.copyItem(at: repo, to: other)
    try declare(other)
    let conflict = try await sync()
    #expect(conflict.outcome == .unsupported)
    #expect(
      conflict.status.diagnostic
        == "A different Cursor plugin already uses directory name 'review'.")
    #expect(throws: (any Error).self) { try update() }
    #expect(try Data(contentsOf: receipt) == legacy)
    try declare(repo)
    try update()
    let repaired = try await sync()
    #expect(repaired.outcome == .unchanged)

    try fixture.declare("components: []", scope: .user)
    try update()
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    #expect(!FileManager.default.fileExists(atPath: receipt.path))
  }

  @Test func userGitPluginSharesBundleWithVendorMarketplaces() async throws {
    let fixture = try HostPluginFixture()
    let repo = fixture.project
    let bundle = repo.appendingPathComponent("review")
    let manifests = [".claude-plugin/marketplace.json", ".agents/plugins/marketplace.json"]
    try FixtureGit.initialize(repo, branch: "main")
    for path in manifests {
      try fixture.write(
        #"{"name":"work","plugins":[{"name":"review","source":"./review"}]}"#,
        at: repo.appendingPathComponent(path))
    }
    for path in [
      "plugin.json", ".claude-plugin/plugin.json", ".codex-plugin/plugin.json",
      ".cursor-plugin/plugin.json",
    ] {
      try fixture.write(
        #"{"name":"review","version":"1"}"#, at: bundle.appendingPathComponent(path))
    }
    try FixtureGit.run(repo, ["add", "."])
    try FixtureGit.run(repo, ["commit", "-m", "Add shared plugin and marketplaces"])
    try fixture.declare(
      """
      sources: {pack: {path: \(repo.path)}}
      components:
        - kind: plugin
          mode: host
          name: review
          source: pack
          path: review
          agents: [antigravity, claude-code, codex, cursor]
      """, scope: .user)
    _ = try UpdateOperations.withPreparedUpdate(scope: .user, environment: fixture.environment) {
      try $0.apply()
    }
    let store = StateStore(scope: .user, environment: fixture.environment)
    var ledger = try store.loadLedger()
    let lowering = try #require(ledger.lowerings.first { $0.format == "agents/cursor-components" })
    #expect(lowering.resources.compactMap { ledger.resources[$0]?.path } == ["review"] + manifests)
    let installed = fixture.home.appendingPathComponent(".cursor/plugins/local/review")
    #expect(try FileHash.folderHash(installed) == FileHash.folderHash(bundle))

    try fixture.write(
      #"{"work":{"source":{"source":"directory","path":"\#(repo.path)"}}}"#,
      at: fixture.home.appendingPathComponent(".claude/plugins/known_marketplaces.json"))
    try fixture.writeClaudeRows([fixture.claudeRow(.user, installed: bundle, version: "1")])
    try fixture.write(
      #"{"enabledPlugins":{"review@work":true}}"#,
      at: fixture.home.appendingPathComponent(".claude/settings.json"))
    try fixture.write(
      """
      [marketplaces.work]
      source_type = "local"
      source = "\(repo.path)"
      [plugins."review@work"]
      enabled = true
      """, at: fixture.home.appendingPathComponent(".codex/config.toml"))
    for path in [".codex/plugins/cache/work/review/1", ".gemini/config/plugins/review"] {
      let target = fixture.home.appendingPathComponent(path)
      try FileManager.default.createDirectory(
        at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      try FileManager.default.copyItem(at: bundle, to: target)
    }
    let runner = RecordingHostRunner { _, _ in .failed }
    let results = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(Set(results.map(\.status.agent)) == [.antigravity, .claudeCode, .codex, .cursor])
    #expect(await runner.calls.isEmpty)
    for result in results {
      #expect(result.status.drift == .current, "\(result)")
    }

    let render = try #require(NativeComponentLayouts.renderers(limits: .standard)[lowering.format])
    let roots = ledger.resources.mapValues { repo.appendingPathComponent($0.path) }
    let artifacts = try render(lowering, ledger, roots)
    let companion = try #require(lowering.resources.last)
    ledger.resources[companion]?.path = "unrelated.json"
    #expect(throws: NativeComponentIssue.self) {
      try render(lowering, ledger, roots)
    }
    #expect(throws: NativeComponentIssue.self) {
      try NativeComponentLayouts.contribution(
        lowering, ledger: ledger, artifacts: artifacts, limits: .standard)
    }
  }

  @Test func cursorPinnedLocalGitUsesCommittedMaterialization() async throws {
    let fixture = try HostPluginFixture()
    let repo = fixture.project
    try FixtureGit.initialize(repo, branch: "main")
    let manifest = repo.appendingPathComponent("review/.cursor-plugin/plugin.json")
    try fixture.write(#"{"name":"review"}"#, at: manifest)
    try FixtureGit.run(repo, ["add", "review"])
    try FixtureGit.run(repo, ["commit", "-m", "Add plugin"])
    try fixture.write(#"{"name":"dirty"}"#, at: manifest)
    try fixture.declare(
      """
      sources: {pack: {path: \(repo.path), requirement: {branch: main}}}
      components:
        - {kind: plugin, mode: host, name: review, source: pack, path: review, agents: [cursor]}
      """, scope: .user)
    _ = try UpdateOperations.withPreparedUpdate(scope: .user, environment: fixture.environment) {
      try $0.apply()
    }
    let results = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment)
    #expect(results.first?.outcome == .unchanged)
    try checkAudit(fixture, scope: .user)
    let store = StateStore(scope: .user, environment: fixture.environment)
    #expect(throws: CoreError.self) {
      try HostPluginConfigurationRoute.cursorBundleStatus(
        id: "review", source: repo.appendingPathComponent("review"), enabled: true, store: store)
    }
  }

  @Test func cursorCopiesHostOwnedManifestFieldsIntact() async throws {
    let fixture = try HostPluginFixture()
    let source = fixture.home.appendingPathComponent(".agents/example/.cursor-plugin/plugin.json")
    try fixture.write(
      #"{"name":"example","displayName":"Example","category":"tools","publisher":"dev","future":{"config":[1,true]},"mcpServers":{"x":{}}}"#,
      at: source)
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: example, source: '.', path: example, agents: [cursor]}
      """, scope: .user)
    let result = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment,
      runner: RecordingHostRunner { _, _ in .failed })
    #expect(result.first?.status.drift == .current)
    let destination = fixture.home.appendingPathComponent(
      ".cursor/plugins/local/example/.cursor-plugin/plugin.json")
    #expect(try Data(contentsOf: destination) == Data(contentsOf: source))
  }

  @Test func geminiUserExtensionRetiresWithItsDeclaration() async throws {
    let fixture = try HostPluginFixture()
    let source = fixture.home.appendingPathComponent(".agents/tools/gemini-extension.json")
    let destination = fixture.home.appendingPathComponent(
      ".gemini/extensions/tools/gemini-extension.json")
    try fixture.write(#"{"name":"tools","version":"1.0.0"}"#, at: source)
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: tools, source: '.', path: tools, agents: [gemini-cli]}
      """, scope: .user)
    let runner = RecordingHostRunner { _, _ in .failed }
    let installed = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(installed.first?.status.drift == .current)
    #expect(try Data(contentsOf: destination) == Data(contentsOf: source))
    try fixture.declare("components: []", scope: .user)
    _ = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    #expect(FileManager.default.fileExists(atPath: source.path))
    #expect(await runner.calls.isEmpty)
  }

  @Test func groupedHostPluginsFollowConditions() throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, name: direct, pluginId: direct@team, agents: [cursor]}
      groups:
        active:
          components:
            - {kind: plugin, name: grouped, pluginId: grouped@team, agents: [cursor]}
        inactive:
          components:
            - {kind: plugin, name: hidden, pluginId: hidden@team, agents: [cursor]}
      uses:
        - {group: active, condition: {scopes: [project]}}
        - {group: inactive, condition: {scopes: [user]}}
      """)
    let entries = try HostPluginExecutor.preview(environment: fixture.environment)
    #expect(Set(entries.map(\.status.name)) == Set(["direct", "grouped"]))
    #expect(entries.allSatisfy { $0.status.agent == .cursor })
  }

  @Test func hostPluginIsSubjectToExecutablePolicy() throws {
    let fixture = try HostPluginFixture()
    let policy = fixture.root.appendingPathComponent("organization.yaml")
    try fixture.write("enforcement: block\nexecutables: {deny_all: true}\n", at: policy)
    try fixture.write("{}", at: fixture.project.appendingPathComponent("live/plugin.json"))
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: live, source: '.', path: live, agents: [antigravity]}
      """)
    var environment = fixture.environment
    environment.userOrganizationPolicy = .init(.local(policy))
    do {
      _ = try UpdateOperations.preview(environment: environment)
      Issue.record("Expected executable policy to block the host plugin")
    } catch let failure as OrganizationPolicyFailure {
      #expect(
        failure.report.findings.contains { $0.rule == "executables-deny" && $0.outcome == .block })
    }
  }

  @Test func antigravityProjectMarketplaceRequiresUserScope() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, name: tools, pluginId: tools@team, agents: [antigravity]}
      """)
    let before = try FileHash.folderHash(fixture.root)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    let status = try #require(result.first?.status)
    #expect(status.drift == .unsupported)
    #expect(status.diagnostic?.contains("--scope user") == true)
    #expect(try FileHash.folderHash(fixture.root) == before)
    #expect(await runner.calls.isEmpty)
  }

  @Test func cursorUserMarketplaceSelectorIsUnsupported() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, name: tools, pluginId: tools@team, agents: [cursor]}
      """, scope: .user)
    let before = try FileHash.folderHash(fixture.root)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.status.drift == .unsupported)
    #expect(try FileHash.folderHash(fixture.root) == before)
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [false, true])
  func antigravityExternalCopyRetirementPreservesDrift(_ drifted: Bool) async throws {
    let fixture = try HostPluginFixture()
    let source = try fixture.declareExternalAntigravityBundle()
    let destination = fixture.project.appendingPathComponent(".agents/local-plugins/review")
    let copied = destination.appendingPathComponent("plugin.json")
    let registry = fixture.project.appendingPathComponent(".agents/plugins.json")
    try fixture.write(#"{"entries":[{"path":"other"}]}"#, at: registry)
    let runner = RecordingHostRunner { _, _ in .failed }
    let installed = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(installed.first?.status.drift == .current)
    #expect(
      try Data(contentsOf: copied) == Data(contentsOf: source.appendingPathComponent("plugin.json"))
    )
    let mode = try #require(
      try FileManager.default.attributesOfItem(atPath: copied.path)[.posixPermissions] as? NSNumber
    ).intValue
    #expect(mode & 0o222 == 0)
    if drifted {
      try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: copied.path)
      try fixture.write(#"{"name":"user-edit"}"#, at: copied)
    }
    try fixture.declare("components: []")
    let request = ExecutionIntent.update(
      .init(kinds: [.plugin]), options: .init(pruneObsolete: true))
    let result = try UpdateOperations.withPreparedUpdate(request, environment: fixture.environment)
    { try $0.apply() }
    #expect(try !String(contentsOf: registry, encoding: .utf8).contains("review"))
    #expect(FileManager.default.fileExists(atPath: destination.path) == drifted)
    if drifted {
      #expect(try String(contentsOf: copied, encoding: .utf8) == #"{"name":"user-edit"}"#)
      #expect(result.report.driftedOrphans.contains { $0.path == destination.path })
    } else {
      #expect(result.report.driftedOrphans.isEmpty)
    }
    #expect(await runner.calls.isEmpty)
  }

  @Test func cursorProjectPinsGitAndRetiresOnlyItsSetting() async throws {
    let git = FakeGitSourceBackend()
    let fixture = try HostPluginFixture(git: git)
    let producer = fixture.root.appendingPathComponent("producer")
    try fixture.write(
      #"{"name":"review"}"#, at: producer.appendingPathComponent("review/plugin.json"))
    let commit = try git.commit(producer, branch: "stable")
    git.publish(producer, as: "https://example.invalid/team/plugins.git")
    let settings = fixture.project.appendingPathComponent(".cursor/settings.json")
    try fixture.write("{\n  // preserve\n  \"other\": true\n}\n", at: settings)
    try fixture.declare(
      """
      sources: {remote: {url: https://example.invalid/team/plugins.git, requirement: {branch: stable}}}
      components:
        - {kind: plugin, mode: host, name: review, source: remote, path: review, agents: [cursor]}
      """)
    let runner = RecordingHostRunner { _, _ in .failed }
    let installed = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(installed.first?.status.drift == .current)
    let text = try String(contentsOf: settings, encoding: .utf8)
    #expect(text.contains("// preserve"))
    #expect(text.contains("\"other\": true"))
    #expect(text.contains("\"gitRef\": \"" + commit + "\""))
    #expect(!text.contains("stable"))
    try fixture.declare("components: []")
    _ = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    let retired = try String(contentsOf: settings, encoding: .utf8)
    #expect(retired.contains("// preserve"))
    #expect(retired.contains("\"other\": true"))
    #expect(!retired.contains("review"))
    #expect(!retired.contains(commit))
    #expect(await runner.calls.isEmpty)
  }

  @Test func cursorProjectLocalBundleRequiresUserScope() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: local, source: '.', path: local, agents: [cursor]}
      """)
    let before = try FileHash.folderHash(fixture.root)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    let status = try #require(result.first?.status)
    #expect(status.drift == .unsupported)
    #expect(status.diagnostic?.contains("--scope user") == true)
    #expect(try FileHash.folderHash(fixture.root) == before)
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [".env", ".gemini-extension-install.json"])
  func geminiExtensionRejectsRuntimeLocalFiles(_ filename: String) async throws {
    let fixture = try HostPluginFixture()
    let bundle = fixture.home.appendingPathComponent(".agents/tools")
    try fixture.write(
      #"{"name":"tools","version":"1.0"}"#,
      at: bundle.appendingPathComponent("gemini-extension.json"))
    try fixture.write("private", at: bundle.appendingPathComponent(filename))
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: tools, source: '.', path: tools, agents: [gemini-cli]}
      """, scope: .user)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    let item = try #require(result.first)
    #expect(item.outcome == .failed)
    #expect(item.diagnostic?.contains("runtime-local") == true)
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.home.appendingPathComponent(".gemini/extensions/tools").path))
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [
    ["bad_name", #"{"name":"bad_name","version":"1"}"#, "name"],
    ["tools", #"{"name":"tools"}"#, "version"],
    ["tools", #"{"name":"tools","version":""}"#, "version"],
    ["tools", #"{"name":"tools","version":42}"#, "string"],
  ])
  func geminiExtensionRejectsInvalidNameAndVersion(_ testCase: [String]) async throws {
    let fixture = try HostPluginFixture()
    let name = testCase[0]
    try fixture.write(
      testCase[1], at: fixture.home.appendingPathComponent(".agents/\(name)/gemini-extension.json"))
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: \(name), source: '.', path: \(name), agents: [gemini-cli]}
      """, scope: .user)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    let item = try #require(result.first)
    #expect(item.outcome == .failed)
    #expect(item.diagnostic?.contains(testCase[2]) == true)
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.home.appendingPathComponent(".gemini/extensions/\(name)").path))
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [false, true])
  func cursorUserReceiptProtectsRetiredBundle(_ drifted: Bool) async throws {
    let fixture = try HostPluginFixture()
    let source = fixture.home.appendingPathComponent(".agents/bundle")
    let destination = fixture.home.appendingPathComponent(".cursor/plugins/local/review")
    let receipt = fixture.home.appendingPathComponent(".agents/cursor-host-plugins.json")
    try fixture.write(
      #"{"name":"review"}"#, at: source.appendingPathComponent(".cursor-plugin/plugin.json"))
    try fixture.write("original", at: source.appendingPathComponent("content"))
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: local, source: '.', path: bundle, agents: [cursor]}
      """, scope: .user)
    let runner = RecordingHostRunner { _, _ in .failed }
    let installed = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(installed.first?.status.drift == .current)
    let originalReceipt = try Data(contentsOf: receipt)
    let inode = try #require(
      try FileManager.default.attributesOfItem(atPath: destination.path)[.systemFileNumber]
        as? NSNumber)
    #expect(try FileHash.folderHash(destination) == FileHash.folderHash(source))
    let again = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(again.first?.outcome == .unchanged)
    #expect(try Data(contentsOf: receipt) == originalReceipt)
    #expect(
      try FileManager.default.attributesOfItem(atPath: destination.path)[.systemFileNumber]
        as? NSNumber == inode)
    if drifted { try fixture.write("user edit", at: destination.appendingPathComponent("content")) }
    try fixture.declare("components: []", scope: .user)
    let request = ExecutionIntent.update(
      .init(kinds: [.plugin]), options: .init(pruneObsolete: true))
    let removed = try UpdateOperations.withPreparedUpdate(
      request, scope: .user, environment: fixture.environment
    ) { try $0.apply() }
    #expect(FileManager.default.fileExists(atPath: destination.path) == drifted)
    if drifted {
      #expect(
        try String(contentsOf: destination.appendingPathComponent("content"), encoding: .utf8)
          == "user edit")
      #expect(removed.report.driftedOrphans.contains { $0.path == destination.path })
    } else {
      #expect(removed.report.driftedOrphans.isEmpty)
      #expect(!FileManager.default.fileExists(atPath: receipt.path))
    }
    #expect(await runner.calls.isEmpty)
  }

  @Test func cursorCatalogRegistrationRetiresWithoutChangingOtherSettings() async throws {
    let fixture = try HostPluginFixture()
    let settings = fixture.project.appendingPathComponent(".cursor/settings.json")
    try fixture.write("{\n  // retain\n  \"other\": true\n}\n", at: settings)
    try fixture.declare(
      """
      components:
        - {kind: plugin, name: tools, pluginId: tools@team, agents: [cursor]}
      """)
    let runner = RecordingHostRunner { _, _ in .failed }
    let installed = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(installed.first?.status.drift == .current)
    let text = try String(contentsOf: settings, encoding: .utf8)
    #expect(text.contains("team/tools"))
    #expect(text.contains("\"enabled\": true"))
    #expect(text.contains("// retain") && text.contains("\"other\": true"))
    try fixture.declare("components: []")
    _ = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    let retired = try String(contentsOf: settings, encoding: .utf8)
    #expect(!retired.contains("team/tools"))
    #expect(retired.contains("// retain") && retired.contains("\"other\": true"))
    #expect(await runner.calls.isEmpty)
  }

  @Test func antigravityProjectCopiesAndRetiresFrozenGitBundle() async throws {
    let git = FakeGitSourceBackend()
    let fixture = try HostPluginFixture(git: git)
    let producer = fixture.root.appendingPathComponent("producer")
    try fixture.write(
      #"{"name":"review"}"#, at: producer.appendingPathComponent("review/plugin.json"))
    _ = try git.commit(producer, branch: "stable")
    git.publish(producer, as: "https://example.invalid/team/plugins.git")
    try fixture.declare(
      """
      sources: {remote: {url: https://example.invalid/team/plugins.git, requirement: {branch: stable}}}
      components:
        - {kind: plugin, mode: host, name: review, source: remote, path: review, agents: [antigravity]}
      """)
    let runner = RecordingHostRunner { _, _ in .failed }
    _ = try UpdateOperations.withPreparedUpdate(environment: fixture.environment) { try $0.apply() }
    let destination = fixture.project.appendingPathComponent(
      ".agents/local-plugins/review/plugin.json")
    let registry = fixture.project.appendingPathComponent(".agents/plugins.json")
    #expect(try String(contentsOf: destination, encoding: .utf8) == #"{"name":"review"}"#)
    let mode = try #require(
      try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions]
        as? NSNumber
    ).intValue
    #expect(mode & 0o222 == 0)
    #expect(
      try String(contentsOf: registry, encoding: .utf8).contains(".agents/local-plugins/review"))
    try fixture.declare("components: []")
    _ = try UpdateOperations.withPreparedUpdate(
      .update(.init(kinds: [.plugin]), options: .init(pruneObsolete: true)),
      environment: fixture.environment
    ) { try $0.apply() }
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    if FileManager.default.fileExists(atPath: registry.path) {
      #expect(try !String(contentsOf: registry, encoding: .utf8).contains("review"))
    }
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [false, true])
  func sharedClaudeUninstallPreservesInstalledRowAndToggle(_ fromLinked: Bool) async throws {
    let fixture = try HostPluginFixture()
    let project = fixture.project
    let linked = fixture.root.appendingPathComponent("linked")
    try FixtureGit.initialize(project, branch: "main")
    try fixture.declare(
      "components: [{kind: plugin, name: review, pluginId: review@work, agents: [claude-code], claudeScope: local}]"
    )
    try FixtureGit.run(project, ["add", ".agent/agents.yaml"])
    try FixtureGit.run(project, ["commit", "-m", "Claude plugin"])
    try FixtureGit.run(project, ["worktree", "add", "--detach", linked.path])
    let settings = project.appendingPathComponent(".claude/settings.local.json")
    let cache = fixture.home.appendingPathComponent(".claude/plugins/cache/work/review/1")
    try fixture.write(
      #"{"name":"review"}"#, at: cache.appendingPathComponent(".claude-plugin/plugin.json"))
    try fixture.writeClaudeRows(
      [project, linked].map {
        ["scope": "local", "projectPath": $0.path, "installPath": cache.path]
      })
    let rows = fixture.home.appendingPathComponent(".claude/plugins/installed_plugins.json")
    let before = try Data(contentsOf: rows)
    let enabled = #"{"enabledPlugins":{"review@work":true}}"#
    try fixture.write(enabled, at: settings)
    var environment = fixture.environment
    environment.projectDirectory = fromLinked ? linked : project
    let runner = RecordingHostRunner { _, _ in .failed }
    let removal = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall), environment: environment, runner: runner)
    #expect(removal.ok)
    #expect(removal.hostResults.first?.outcome == .unchanged)
    #expect(removal.hostResults.first?.status.installed == true)
    #expect(await runner.calls.isEmpty)
    #expect(try String(contentsOf: settings, encoding: .utf8) == enabled)
    #expect(try Data(contentsOf: rows) == before)
  }

  @Test func linkedClaudeLocalUsesPrimaryToggleAndCheckoutInstallation() async throws {
    let fixture = try HostPluginFixture()
    let project = fixture.project
    let linked = fixture.root.appendingPathComponent("linked")
    let other = fixture.root.appendingPathComponent("other")
    try FixtureGit.initialize(project, branch: "main")
    try fixture.declare(
      "components: [{kind: plugin, name: review, pluginId: review@work, agents: [claude-code], claudeScope: local}]"
    )
    try FixtureGit.run(project, ["add", ".agent/agents.yaml"])
    try FixtureGit.run(project, ["commit", "-m", "Claude plugin"])
    for directory in [linked, other] {
      try FixtureGit.run(project, ["worktree", "add", "--detach", directory.path])
    }
    let settings = project.appendingPathComponent(".claude/settings.local.json")
    let cache = fixture.home.appendingPathComponent(".claude/plugins/cache/work/review/1")
    try fixture.write(
      #"{"name":"review"}"#, at: cache.appendingPathComponent(".claude-plugin/plugin.json"))
    try fixture.writeClaudeRows([
      ["scope": "local", "projectPath": linked.path, "installPath": cache.path]
    ])
    try fixture.write(#"{"enabledPlugins":{"review@work":false}}"#, at: settings)
    let enabled = #"{"enabledPlugins":{"review@work":true}}"#
    let runner = RecordingHostRunner { command, _ in
      #expect(command == ["claude", "plugin", "enable", "review@work", "--scope", "local"])
      do { try fixture.write(enabled, at: settings) } catch { return .failed }
      return .success
    }
    var environment = fixture.environment
    environment.projectDirectory = linked
    let result = try await HostPluginExecutor.sync(
      apply: true, environment: environment, runner: runner)
    #expect(result.first?.status.drift == .current)
    #expect(result.first?.status.explicitEnabled == true)
    #expect(
      !FileManager.default.fileExists(
        atPath: linked.appendingPathComponent(".claude/settings.local.json").path))
    environment.projectDirectory = other
    let removal = try await HostPluginExecutor.remove(
      .init(target: "review", cleanup: .uninstall), environment: environment, runner: runner)
    #expect(removal.ok)
    #expect(removal.hostResults.first?.outcome == .unchanged)
    #expect(await runner.calls.count == 1)
    #expect(try String(contentsOf: settings, encoding: .utf8) == enabled)
  }

  @Test func linkedCheckoutRestoreReconcilesChangedProjectPlugins() throws {
    let fixture = try HostPluginFixture()
    let project = fixture.project
    let linked = fixture.root.appendingPathComponent("linked")
    try FixtureGit.initialize(project, branch: "main")
    try fixture.write(
      ".agent/cache/\n.agents/\n.cursor/\n", at: project.appendingPathComponent(".gitignore"))
    try fixture.write("{}", at: project.appendingPathComponent("plugins/old/plugin.json"))
    try fixture.write("{}", at: project.appendingPathComponent("plugins/new/plugin.json"))
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: host, name: old, source: '.', path: plugins/old, agents: [antigravity]}
        - {kind: plugin, name: old-catalog, pluginId: old@team, agents: [cursor]}
      """)
    _ = try UpdateOperations.withPreparedUpdate(environment: fixture.environment) { try $0.apply() }
    let registry = project.appendingPathComponent(".agents/plugins.json")
    let settings = project.appendingPathComponent(".cursor/settings.json")
    #expect(try String(contentsOf: registry, encoding: .utf8).contains("plugins/old"))
    #expect(try String(contentsOf: settings, encoding: .utf8).contains("team/old"))
    try FixtureGit.run(
      project, ["add", ".gitignore", "plugins", ".agent/agents.yaml", ".agent/agents.resolved"])
    try FixtureGit.run(project, ["commit", "-m", "initial plugins"])
    try FixtureGit.run(project, ["worktree", "add", "-b", "change-plugins", linked.path])
    var author = fixture.environment
    author.projectDirectory = linked
    let authorStore = StateStore(scope: .project, environment: author)
    try fixture.write(
      """
      version: 1
      components:
        - {kind: plugin, mode: host, name: new, source: '.', path: plugins/new, agents: [antigravity]}
        - {kind: plugin, name: new-catalog, pluginId: new@team, agents: [cursor]}
      """, at: authorStore.declarationURL)
    _ = try UpdateOperations.withPreparedUpdate(environment: author) { try $0.apply() }
    try FixtureGit.run(linked, ["add", ".agent/agents.yaml", ".agent/agents.resolved"])
    try FixtureGit.run(linked, ["commit", "-m", "replace plugins"])
    try FixtureGit.run(project, ["merge", "--ff-only", "change-plugins"])
    #expect(try String(contentsOf: registry, encoding: .utf8).contains("plugins/old"))
    #expect(try String(contentsOf: settings, encoding: .utf8).contains("team/old"))
    _ = try UpdateOperations.restore(environment: fixture.environment, offline: true)
    let registrations = try String(contentsOf: registry, encoding: .utf8)
    let preferences = try String(contentsOf: settings, encoding: .utf8)
    #expect(registrations.contains("plugins/new") && !registrations.contains("plugins/old"))
    #expect(preferences.contains("team/new") && !preferences.contains("team/old"))
    #expect(
      try !UpdateOperations.preview(.restore(), environment: fixture.environment)
        .hasChanges)
  }

  @Test(arguments: [
    ["claude-code", "user", "user"], ["claude-code", "project", "project"],
    ["claude-code", "project", "local"], ["codex", "user", ""],
    ["codex", "project", ""], ["antigravity", "user", ""],
  ])
  func ordinaryUpdatesNeverInvokeVendorCommands(_ row: [String]) throws {
    let fixture = try HostPluginFixture()
    let scope: InstallScope = row[1] == "user" ? .user : .project
    let bin = fixture.root.appendingPathComponent("bin")
    let marker = fixture.root.appendingPathComponent("vendor-invoked")
    for executable in ["claude", "codex", "agy"] {
      let script = bin.appendingPathComponent(executable)
      try fixture.write("#!/bin/sh\nprintf invoked > '$1'\n", at: script)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }
    let claudeScope = row[2].isEmpty ? "" : ", claudeScope: " + row[2]
    try fixture.declare(
      """
      components:
        - {kind: plugin, name: tools, pluginId: tools@team, agents: [\(row[0])]\(claudeScope)}
      """, scope: scope)
    var environment = fixture.environment
    environment.environment["PATH"] = bin.path + ":/usr/bin:/bin"
    environment.environment["VENDOR_MARKER"] = marker.path
    for executable in ["claude", "codex", "agy"] {
      try fixture.write(
        "#!/bin/sh\nprintf invoked > \"$VENDOR_MARKER\"\n",
        at: bin.appendingPathComponent(executable))
    }
    _ = try UpdateOperations.withPreparedUpdate(scope: scope, environment: environment) {
      try $0.apply()
    }
    _ = try UpdateOperations.restore(scope: scope, environment: environment, offline: true)
    #expect(!FileManager.default.fileExists(atPath: marker.path))
  }

  @Test(arguments: [false, true])
  func codexProjectRemovalPreservesDisabledGlobalPlugin(_ explicit: Bool) async throws {
    let fixture = try HostPluginFixture()
    let id = "github@curated"
    let userConfig = fixture.home.appendingPathComponent(".codex/config.toml")
    let projectConfig = fixture.project.appendingPathComponent(".codex/config.toml")
    let cache = fixture.home.appendingPathComponent(".codex/plugins/cache/curated/github/1")
    try fixture.codexBundle("curated/github/1")
    try fixture.write("[plugins.\"github@curated\"]\nenabled = false\n", at: userConfig)
    let userBefore = try Data(contentsOf: userConfig)
    let cacheBefore = try FileHash.folderHash(cache)
    try fixture.declare(
      """
      components:
        - {kind: plugin, name: github, pluginId: github@curated, enabled: false, agents: [codex]}
      """, scope: .user)
    try fixture.declare(
      """
      components:
        - {kind: plugin, name: github, pluginId: github@curated, enabled: true, agents: [codex]}
      """)
    let runner = RecordingHostRunner { _, _ in .failed }
    let enabled = try await HostPluginExecutor.sync(
      apply: true, vendorOnly: true, environment: fixture.environment, runner: runner)
    #expect(enabled.first?.status.effectiveEnabled == true)
    #expect(enabled.first?.status.explicitEnabled == true)
    #expect(try Data(contentsOf: userConfig) == userBefore)
    let projectBefore = try Data(contentsOf: projectConfig)
    if explicit {
      let removed = try await HostPluginExecutor.remove(
        .init(target: "github", cleanup: .uninstall, apply: true), scope: .project,
        environment: fixture.environment, runner: runner)
      #expect(removed.ok)
      #expect(removed.hostResults.first?.outcome == .uninstalled)
      if FileManager.default.fileExists(atPath: projectConfig.path) {
        #expect(try !String(contentsOf: projectConfig, encoding: .utf8).contains(id))
      }
    } else {
      try fixture.declare("components: []")
      _ = try UpdateOperations.withPreparedUpdate(environment: fixture.environment) {
        try $0.apply()
      }
      let retired = try await HostPluginExecutor.sync(
        apply: true, vendorOnly: true, environment: fixture.environment, runner: runner)
      #expect(retired.isEmpty)
      #expect(try Data(contentsOf: projectConfig) == projectBefore)
    }
    #expect(try Data(contentsOf: userConfig) == userBefore)
    #expect(try FileHash.folderHash(cache) == cacheBefore)
    let unmanaged = try HostPluginExecutor.inspect(
      agents: [.codex], environment: fixture.environment, includeUnmanaged: true)
    #expect(
      unmanaged.contains { $0.pluginId == id && $0.desiredEnabled == nil && $0.installed == true })
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [ClaudePluginScope.project, .local], [false, true])
  func claudeScopedRemovalPreservesDisabledGlobalPlugin(
    _ selection: ClaudePluginScope, _ explicit: Bool
  ) async throws {
    let fixture = try HostPluginFixture()
    let locations = HostPluginLocations(environment: fixture.environment)
    let globalSettings = try locations.claudeSettings(.user)
    let scopedSettings = try locations.claudeSettings(selection)
    let userInstall = fixture.home.appendingPathComponent(".claude/plugins/cache/work/review/user")
    let scopedInstall = fixture.home.appendingPathComponent(
      ".claude/plugins/cache/work/review/scoped")
    for bundle in [userInstall, scopedInstall] {
      try fixture.write(
        #"{"name":"review","version":"1"}"#,
        at: bundle.appendingPathComponent(".claude-plugin/plugin.json"))
    }
    let userRow = fixture.claudeRow(.user, installed: userInstall, version: "1")
    let scopedRow = fixture.claudeRow(selection, installed: scopedInstall, version: "1")
    try fixture.writeClaudeRows([userRow, scopedRow])
    try fixture.write(#"{"enabledPlugins":{"review@work":false}}"#, at: globalSettings)
    try fixture.write(#"{"enabledPlugins":{"review@work":true}}"#, at: scopedSettings)
    try fixture.declare(
      """
      components:
        - {kind: plugin, name: review, pluginId: review@work, enabled: false, agents: [claude-code], claudeScope: user}
      """, scope: .user)
    try fixture.declare(
      """
      components:
        - {kind: plugin, name: review, pluginId: review@work, enabled: true, agents: [claude-code], claudeScope: \(selection.rawValue)}
      """)
    let globalBefore = try Data(contentsOf: globalSettings)
    let cacheBefore = try FileHash.folderHash(userInstall)
    let scopedBefore = try Data(contentsOf: scopedSettings)
    let runner = RecordingHostRunner { argv, _ in
      guard
        argv == [
          "claude", "plugin", "uninstall", "--keep-data", "review@work", "--scope",
          selection.rawValue,
        ]
      else { return .failed }
      do {
        try fixture.writeClaudeRows([userRow])
        try fixture.write(#"{"enabledPlugins":{}}"#, at: scopedSettings)
        return .success
      } catch {
        Issue.record(error)
        return .failed
      }
    }
    let status = try #require(
      HostPluginExecutor.preview(agents: [.claudeCode], environment: fixture.environment).first?
        .status)
    #expect(status.explicitEnabled == true)
    #expect(status.effectiveEnabled == true)
    if explicit {
      let result = try await HostPluginExecutor.remove(
        .init(target: "review", cleanup: .uninstall, apply: true), scope: .project,
        environment: fixture.environment, runner: runner)
      #expect(result.ok)
      #expect(result.hostResults.first?.outcome == .uninstalled)
      #expect(
        await runner.calls == [
          [
            "claude", "plugin", "uninstall", "--keep-data", "review@work", "--scope",
            selection.rawValue,
          ]
        ])
      #expect(try !String(contentsOf: scopedSettings, encoding: .utf8).contains("review@work"))
    } else {
      try fixture.declare("components: []")
      _ = try UpdateOperations.withPreparedUpdate(environment: fixture.environment) {
        try $0.apply()
      }
      let result = try await HostPluginExecutor.sync(
        apply: true, vendorOnly: true, environment: fixture.environment, runner: runner)
      #expect(result.isEmpty)
      #expect(try Data(contentsOf: scopedSettings) == scopedBefore)
      let unmanaged = try HostPluginExecutor.inspect(
        agents: [.claudeCode], environment: fixture.environment, includeUnmanaged: true)
      #expect(
        unmanaged.contains {
          $0.pluginId == "review@work" && $0.desiredEnabled == nil && $0.installed == true
        })
      #expect(await runner.calls.isEmpty)
    }
    #expect(try Data(contentsOf: globalSettings) == globalBefore)
    #expect(try FileHash.folderHash(userInstall) == cacheBefore)
  }

  @Test func antigravityUserVendorSyncPreservesRetiredPluginAsUnmanaged() async throws {
    let fixture = try HostPluginFixture()
    let manifest = fixture.home.appendingPathComponent(".gemini/config/plugins/review/plugin.json")
    let registry = fixture.home.appendingPathComponent(".gemini/config/config.json")
    try fixture.declare(
      """
      components:
        - {kind: plugin, name: review, pluginId: review, agents: [antigravity]}
      """, scope: .user)
    let runner = RecordingHostRunner { argv, _ in
      guard argv == ["agy", "plugin", "install", "review"] else { return .failed }
      do {
        try fixture.write(#"{"name":"review"}"#, at: manifest)
        return .success
      } catch {
        Issue.record(error)
        return .failed
      }
    }
    let installed = try await HostPluginExecutor.sync(
      scope: .user, apply: true, vendorOnly: true, environment: fixture.environment, runner: runner)
    #expect(installed.count == 1)
    #expect(installed.first?.outcome == .installed)
    #expect(installed.first?.status.installed == true)
    #expect(await runner.calls == [["agy", "plugin", "install", "review"]])
    let before = try FileHash.folderHash(fixture.home.appendingPathComponent(".gemini/config"))
    let configBefore =
      FileManager.default.fileExists(atPath: registry.path) ? try Data(contentsOf: registry) : nil
    try fixture.declare("components: []", scope: .user)
    _ = try UpdateOperations.withPreparedUpdate(scope: .user, environment: fixture.environment) {
      try $0.apply()
    }
    let synced = try await HostPluginExecutor.sync(
      scope: .user, apply: true, vendorOnly: true, environment: fixture.environment, runner: runner)
    #expect(synced.isEmpty)
    #expect(
      try FileHash.folderHash(fixture.home.appendingPathComponent(".gemini/config")) == before)
    if let configBefore { #expect(try Data(contentsOf: registry) == configBefore) }
    let unmanaged = try HostPluginExecutor.inspect(
      scope: .user, agents: [.antigravity], environment: fixture.environment, includeUnmanaged: true
    )
    #expect(
      unmanaged.contains {
        $0.pluginId == "review" && $0.desiredEnabled == nil && $0.installed == true
      })
    #expect(await runner.calls == [["agy", "plugin", "install", "review"]])
  }

}

extension UnifiedPluginContractTests {
  private func checkAudit(_ fixture: HostPluginFixture, scope: InstallScope = .project) throws {
    let report = try ScopeAuditOperations.audit(
      scope: scope, environment: fixture.environment, includeHostPlugins: true,
      includeUnmanagedHostPlugins: false)
    #expect(!report.pendingRecovery)
    #expect(report.skills.ok)
    #expect(report.instructions.diagnostics.isEmpty)
    #expect(report.inspection.orphanedDeployments.isEmpty)
    #expect(report.inspection.deployments.allSatisfy { $0.status == .current })
    #expect(report.hostPlugins.allSatisfy { $0.drift == .current })
  }

  @Test func auditLocksProjectPluginRoutesBeforeFirstInstall() throws {
    let fixture = try HostPluginFixture()
    let store = StateStore(scope: .project, environment: fixture.environment)
    try fixture.write("{}", at: fixture.project.appendingPathComponent("pack/tools/plugin.json"))
    try fixture.declare(
      """
      sources: {pack: {path: ./pack}}
      components:
        - {kind: plugin, mode: host, name: catalog, pluginId: catalog@team, agents: [cursor]}
        - {kind: plugin, mode: host, name: tools, source: pack, path: tools, agents: [antigravity]}
      """)
    let routes: Set<NativeTargetRoute> = [
      .cursorSettingsProject, .antigravityPluginsProject,
      try .named(.antigravityLocalPlugin, scope: .project, name: "tools"),
    ]
    try ScopeAuditOperations.observe(
      store, plugins: .init(store: store, agents: nil, includeUnmanaged: false),
      pending: { throw CoreError.recoveryPending($0.message) },
      { observation in
        #expect(observation.ledger.components.isEmpty)
        let context = try #require(TransactionLockContext.current(store))
        #expect(routes.isSubset(of: context.requestedRoutes))
      })
  }

  @Test func filteredSyncAndRemovalRetainSharedHostRevision() async throws {
    let git = FakeGitSourceBackend()
    let fixture = try HostPluginFixture(git: git)
    let store = StateStore(scope: .project, environment: fixture.environment)
    let producer = fixture.root.appendingPathComponent("producer")
    let remote = "https://example.invalid/team/tools.git"
    let source = producer.appendingPathComponent("tools/plugin.json")
    try fixture.write("{}", at: source)
    let original = try git.commit(producer)
    git.publish(producer, as: remote)
    try fixture.declare(
      """
      sources: {remote: {url: \(remote), requirement: {branch: main}}}
      components:
        - {kind: plugin, mode: host, name: tools, source: remote, path: tools, agents: [cursor, antigravity]}
      """)
    _ = try UpdateOperations.withPreparedUpdate(environment: fixture.environment) { try $0.apply() }
    let copy = try TargetPrecondition(
      fixture.project.appendingPathComponent(".agents/local-plugins/tools"))
    try fixture.write(#"{"version":"2"}"#, at: source)
    _ = try git.commit(producer)
    git.publish(producer, as: remote)
    let sync = try await HostPluginExecutor.sync(
      agents: [.cursor], apply: true, environment: fixture.environment)
    #expect(sync.map(\.outcome) == [.unchanged])
    let removed = try await HostPluginExecutor.remove(
      .init(target: "tools", agents: [.cursor], cleanup: .uninstall),
      environment: fixture.environment)
    #expect(removed.ok)
    try copy.validate()
    let state = try #require(try store.readCheckoutState())
    for ledger in [try store.loadLedger(), state.appliedLedger] {
      #expect(ledger.components.values.map(\.revision) == [original])
      #expect(ledger.deployments.allSatisfy { $0.recipients == [.antigravity] })
    }
    try checkAudit(fixture)
  }

  @Test(arguments: [AgentID.cursor, .antigravity])
  func gitProjectSyncReadsCommittedRevision(_ agent: AgentID) async throws {
    let git = FakeGitSourceBackend()
    let fixture = try HostPluginFixture(git: git)
    let producer = fixture.root.appendingPathComponent("producer")
    let remote = "https://example.invalid/team/tools.git"
    try fixture.declare(
      """
      sources: {remote: {url: \(remote), requirement: {branch: main}}}
      components:
        - {kind: plugin, mode: host, name: tools, source: remote, path: tools, agents: [\(agent.rawValue)]}
      """)
    for version in ["first", "second"] {
      try fixture.write(
        #"{"version":"\#(version)"}"#, at: producer.appendingPathComponent("tools/plugin.json"))
      let revision = try git.commit(producer)
      git.publish(producer, as: remote)
      let results = try await HostPluginExecutor.sync(apply: true, environment: fixture.environment)
      let result = try #require(results.first)
      #expect(result.outcome == (version == "first" ? .installed : .updated))
      #expect(result.status.drift == .current)
      let live = fixture.project.appendingPathComponent(
        agent == .cursor ? ".cursor/settings.json" : ".agents/local-plugins/tools/plugin.json")
      #expect(
        try String(contentsOf: live, encoding: .utf8).contains(
          agent == .cursor ? revision : version))
      try checkAudit(fixture)
    }
  }

  @Test func geminiExtensionRepairsExecutableDrift() async throws {
    let fixture = try HostPluginFixture()
    let source = fixture.home.appendingPathComponent(".agents/tools")
    try fixture.write(
      #"{"name":"tools","version":"1"}"#,
      at: source.appendingPathComponent("gemini-extension.json"))
    try fixture.write("tool", at: source.appendingPathComponent("run"))
    let installed = try await HostPluginExecutor.add(
      .init(selector: .bundle(source: ".", path: "tools"), agents: [.geminiCLI]),
      scope: .user, environment: fixture.environment)
    try #require(installed.ok)
    let file = fixture.home.appendingPathComponent(".gemini/extensions/tools/run")
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: file.path)
    let preview = try HostPluginExecutor.preview(scope: .user, environment: fixture.environment)
    #expect(preview.first?.status.drift == .content)
    let sync = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment)
    #expect(sync.first?.outcome == .updated)
    #expect(sync.first?.status.drift == .current)
    #expect(!FileManager.default.isExecutableFile(atPath: file.path))
  }

  @Test(arguments: [false, true])
  func hostSyncProtectsPluginMembersAndOtherAgents(_ filtered: Bool) async throws {
    let git = FakeGitSourceBackend()
    let fixture = try HostPluginFixture(git: git)
    let store = StateStore(scope: .project, environment: fixture.environment)
    let producer = fixture.root.appendingPathComponent("producer")
    let remote = "https://example.invalid/team/kit.git"
    let bundle = producer.appendingPathComponent("portable")
    try fixture.write(
      #"{"$schema":"\#(AgentPluginManifest.schema)","name":"portable"}"#,
      at: bundle.appendingPathComponent("plugin.json"))
    let skill = bundle.appendingPathComponent("skills/review")
    try fixture.skill(path: skill, name: "review", description: "Original")
    let host = producer.appendingPathComponent("other/plugin.json")
    try fixture.write("{}", at: host)
    let original = try git.commit(producer)
    git.publish(producer, as: remote)
    let manifest = """
      sources: {remote: {url: \(remote), requirement: {branch: main}}}
      components:
        - {kind: plugin, mode: components, name: portable, source: remote, path: portable, agents: [codex, claude-code]}
        - {kind: plugin, mode: host, name: other, source: remote, path: other, agents: [antigravity]}
      """
    try fixture.declare(manifest)
    _ = try UpdateOperations.withPreparedUpdate(environment: fixture.environment) { try $0.apply() }
    let before = try store.loadLedger()
    try #require(before.lowerings.contains { $0.format.hasSuffix("-generated-plugin") })
    try #require(before.deployments.contains { $0.route == "agents/skill" })
    let watched = try UpdateOperations.inspect(environment: fixture.environment).deployments
      .filter { !$0.recipients.contains(.antigravity) || filtered }
      .map { try TargetPrecondition($0.location) }
    try fixture.skill(path: skill, name: "review", description: "Updated")
    try fixture.write(#"{"version":"2"}"#, at: host)
    let current = try git.commit(producer)
    git.publish(producer, as: remote)
    let added = try await HostPluginExecutor.add(
      .init(selector: .marketplace(pluginId: "portable@team"), agents: [.cursor]),
      environment: fixture.environment)
    try #require(added.ok)
    let agents: [AgentID]? = filtered ? [.cursor] : nil
    let synced = try await HostPluginExecutor.sync(
      agents: agents, apply: true, environment: fixture.environment)
    #expect(synced.count == (filtered ? 1 : 2))
    #expect(synced.allSatisfy { $0.status.drift == .current && $0.outcome?.isSuccess == true })
    func checkPins() throws {
      for capture in watched { try capture.validate() }
      let state = try #require(try store.readCheckoutState())
      for ledger in [try store.loadLedger(), state.appliedLedger] {
        let members = ledger.components.values.filter {
          $0.name == "review" || $0.payload.object?["mode"]?.text == "components"
        }
        #expect(members.count == 2)
        #expect(members.allSatisfy { $0.revision == original })
        let other = try #require(ledger.components.values.first { $0.name == "other" })
        #expect(other.revision == (filtered ? original : current))
      }
      try checkAudit(fixture)
    }
    try checkPins()
    if filtered {
      let removed = try await HostPluginExecutor.remove(
        .init(target: "portable", cleanup: .uninstall), environment: fixture.environment)
      #expect(removed.ok)
    } else {
      try fixture.declare(manifest)
      _ = try await HostPluginExecutor.sync(
        agents: [.cursor], apply: true, environment: fixture.environment)
    }
    try checkPins()
  }
}

extension UnifiedPluginContractTests {
  enum FilePlugin: CaseIterable {
    case cursorCatalog, cursorGit, cursorUser, antigravityLive, antigravityGit, antigravityLocal
    case geminiUser

    var agent: AgentID {
      switch self {
      case .cursorCatalog, .cursorGit, .cursorUser: .cursor
      case .antigravityLive, .antigravityGit, .antigravityLocal: .antigravity
      case .geminiUser: .geminiCLI
      }
    }

    var scope: InstallScope {
      self == .cursorUser || self == .geminiUser ? .user : .project
    }
  }

  @Test(arguments: FilePlugin.allCases, [HostPluginRemoveCleanup.disable, .uninstall])
  func filePluginRemovalSurvivesRestore(_ plugin: FilePlugin, _ cleanup: HostPluginRemoveCleanup)
    async throws
  {
    let git = FakeGitSourceBackend()
    let fixture = try HostPluginFixture(git: git)
    let scope = plugin.scope
    let store = StateStore(scope: scope, environment: fixture.environment)
    let selector: HostPluginSelector
    switch plugin {
    case .cursorCatalog:
      selector = .marketplace(pluginId: "tools@team")
    case .cursorGit, .antigravityGit:
      let producer = fixture.root.appendingPathComponent("producer")
      try fixture.write("{}", at: producer.appendingPathComponent("tools/plugin.json"))
      _ = try git.commit(producer)
      let remote = "https://example.invalid/team/tools.git"
      git.publish(producer, as: remote)
      try fixture.declare("sources: {pack: {url: \(remote), requirement: {branch: main}}}\n")
      selector = .bundle(source: "pack", path: "tools")
    case .antigravityLocal:
      try fixture.declare("sources: {pack: {path: ./pack}}\n")
      try fixture.write("{}", at: fixture.project.appendingPathComponent("pack/tools/plugin.json"))
      selector = .bundle(source: "pack", path: "tools")
    case .antigravityLive:
      try fixture.write("{}", at: fixture.project.appendingPathComponent("tools/plugin.json"))
      selector = .bundle(source: ".", path: "tools")
    case .cursorUser, .geminiUser:
      let manifest = plugin == .cursorUser ? ".cursor-plugin/plugin.json" : "gemini-extension.json"
      try fixture.write(
        #"{"name":"tools","version":"1.0.0"}"#,
        at: store.directory.appendingPathComponent("tools/" + manifest))
      selector = .bundle(source: ".", path: "tools")
    }
    let added = try await HostPluginExecutor.add(
      .init(selector: selector, agents: [plugin.agent], sync: false), scope: scope,
      environment: fixture.environment)
    try #require(added.ok)
    _ = try UpdateOperations.withPreparedUpdate(scope: scope, environment: fixture.environment) {
      try $0.apply()
    }
    let before = try store.loadLedger()
    try #require(!before.deployments.isEmpty)
    let removed = try await HostPluginExecutor.remove(
      .init(target: "tools", cleanup: cleanup), scope: scope, environment: fixture.environment)
    try #require(removed.ok)
    #expect(removed.hostResults.first?.outcome == (cleanup == .disable ? .disabled : .uninstalled))
    func verifyRemoval() throws {
      #expect(try store.loadDeclaration().components.isEmpty)
      let state = try #require(try store.readCheckoutState())
      #expect(state.driftedOrphans.isEmpty)
      for ledger in [try store.loadLedger(), state.appliedLedger] {
        #expect(ledger.components.isEmpty)
        #expect(ledger.deployments.isEmpty)
      }
      try checkAudit(fixture, scope: scope)
      if scope == .user {
        let path =
          plugin == .cursorUser ? ".cursor/plugins/local/tools" : ".gemini/extensions/tools"
        #expect(
          !FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent(path).path))
      } else if plugin.agent == .cursor {
        let url = fixture.project.appendingPathComponent(".cursor/settings.json")
        let settings = try HostPluginDocuments.read(
          url, format: HostPluginLocations.cursorSettingsFormat)
        let key = plugin == .cursorCatalog ? "team/tools" : "tools"
        if cleanup == .disable {
          #expect(
            try HostPluginDocuments.boolean(settings?.hostValue(["plugins", key, "enabled"]))
              == false)
        } else {
          #expect(try settings?.hostValue(["plugins", key]) == nil)
        }
      } else {
        let url = fixture.project.appendingPathComponent(".agents/plugins.json")
        let settings = try HostPluginDocuments.read(url)
        let excluded = try HostPluginDocuments.strings(settings?.hostValue(["exclude"]))
        #expect(excluded.contains("tools") == (cleanup == .disable))
        let entries = try HostPluginDocuments.list(settings?.hostValue(["entries"]))
        #expect(entries.isEmpty == (cleanup == .uninstall))
        let copy = fixture.project.appendingPathComponent(".agents/local-plugins/tools")
        #expect(
          FileManager.default.fileExists(atPath: copy.path)
            == (plugin != .antigravityLive && cleanup == .disable))
        if plugin != .antigravityGit {
          let path = plugin == .antigravityLive ? "tools/plugin.json" : "pack/tools/plugin.json"
          #expect(
            try String(contentsOf: fixture.project.appendingPathComponent(path), encoding: .utf8)
              == "{}")
        }
      }
    }
    try verifyRemoval()
    _ = try UpdateOperations.restore(scope: scope, environment: fixture.environment, offline: true)
    try verifyRemoval()
  }
}
