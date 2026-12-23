import AgentsCore
import Foundation
import Testing

@testable import AgentsManifest

@Suite("Plugin manifest migration")
struct ManifestMigrationTests {
  @Test(arguments: ["\n", "\r\n"])
  func preservesFormattingInTopLevelAndGroupedMappings(_ newline: String) throws {
    let input = """
      # header
      version: 1

      components:
        # marketplace
        - name: 'catalog'
          kind: "hostPlugin" # inline
          pluginId: catalog@team
          agents: [codex]
        - {kind: hostPlugin, name: bundle, source: '.', path: bundle, agents: [antigravity]}
      groups:
        team:
          components:
            - {name: 'members', kind: plugin, source: ".", path: members} # group
            - kind: plugin
              name: other
              source: '.'
              path: other
      """.replacingOccurrences(of: "\n", with: newline)
    let expected =
      input
      .replacingOccurrences(
        of: "kind: \"hostPlugin\"", with: "mode: host\(newline)    kind: \"plugin\""
      )
      .replacingOccurrences(of: "{kind: hostPlugin", with: "{mode: host, kind: plugin")
      .replacingOccurrences(
        of: "kind: plugin, source:", with: "mode: components, kind: plugin, source:"
      )
      .replacingOccurrences(
        of: "- kind: plugin\(newline)",
        with: "- mode: components\(newline)        kind: plugin\(newline)")
    let migration = try ManifestMigration.preview(
      bytes: Array(input.utf8), identity: .init("agents.yaml"))
    #expect(migration.changes == 4)
    #expect(migration.bytes == Array(expected.utf8))
    let again = try ManifestMigration.preview(
      bytes: migration.bytes, identity: .init("agents.yaml"))
    #expect(again.changes == 0)
    #expect(again.bytes == migration.bytes)
  }

  @Test(arguments: ["cursor", "gemini-cli"])
  func supportedNativeUserBundleBecomesHost(_ agent: String) throws {
    let input =
      "version: 1\ncomponents: [{kind: plugin, mode: 'native', name: tools, source: '.', path: tools, agents: [\(agent)]}]\n"
    let result = try ManifestMigration.preview(
      bytes: Array(input.utf8), identity: .init("agents.yaml"), scope: .user)
    #expect(result.changes == 1)
    #expect(result.bytes == Array(input.replacingOccurrences(of: "'native'", with: "'host'").utf8))
  }

  @Test(arguments: [true, false])
  func standaloneClaudeRefusalLeavesEveryFileUntouched(_ dryRun: Bool) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { do { try FileManager.default.removeItem(at: root) } catch { Issue.record(error) } }
    let environment = RuntimeEnvironment(
      projectDirectory: root, homeDirectory: root, environment: [:])
    let store = StateStore(scope: .project, environment: environment)
    let plugin = root.appendingPathComponent("tools/.claude-plugin/plugin.json")
    try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
      at: plugin.deletingLastPathComponent(), withIntermediateDirectories: true)
    let manifest =
      "version: 1\ncomponents: [{kind: plugin, mode: native, name: tools, source: '.', path: tools, agents: [claude-code]}]\n"
    try Data(manifest.utf8).write(to: store.declarationURL)
    try Data(#"{"name":"tools"}"#.utf8).write(to: plugin)
    let before = try FileHash.folderHash(root)
    do {
      _ = try ManifestMigration.migrate(environment: environment, dryRun: dryRun)
      Issue.record("Expected migration refusal")
    } catch let failure as ManifestFailure {
      let diagnostic = try #require(failure.diagnostics.first)
      #expect(diagnostic.code == "manifest.migration")
      #expect(diagnostic.message.contains("marketplace"))
      #expect(diagnostic.message.contains("mode: components"))
    }
    #expect(try FileHash.folderHash(root) == before)
    #expect(try Data(contentsOf: store.declarationURL) == Data(manifest.utf8))
  }

  @Test(arguments: ["agents: [cursor]", ""])
  func unsupportedNativeProjectMigrationIsRefused(_ agents: String) throws {
    let suffix = agents.isEmpty ? "" : ", " + agents
    let input =
      "version: 1\ncomponents: [{kind: plugin, mode: native, name: tools, source: '.', path: tools\(suffix)}]\n"
    do {
      _ = try ManifestMigration.preview(bytes: Array(input.utf8), identity: .init("agents.yaml"))
      Issue.record("Expected migration refusal")
    } catch let failure as ManifestFailure {
      let diagnostic = try #require(failure.diagnostics.first)
      #expect(diagnostic.code == "manifest.migration")
      #expect(diagnostic.message.contains("mode: components"))
    }
  }

  @Test func successfulMigrationIsReadOnlyUntilApplyAndThenIdempotent() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { do { try FileManager.default.removeItem(at: root) } catch { Issue.record(error) } }
    let environment = RuntimeEnvironment(
      projectDirectory: root, homeDirectory: root, environment: [:])
    let store = StateStore(scope: .project, environment: environment)
    try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
    let original =
      "version: 1\ncomponents: [{kind: plugin, name: tools, source: '.', path: tools}]\n"
    try Data(original.utf8).write(to: store.declarationURL)
    let before = try FileHash.folderHash(root)
    let preview = try ManifestMigration.migrate(environment: environment, dryRun: true)
    #expect(preview.changes == 1)
    #expect(try FileHash.folderHash(root) == before)
    let applied = try ManifestMigration.migrate(environment: environment, dryRun: false)
    #expect(applied.bytes == preview.bytes)
    #expect(try Data(contentsOf: store.declarationURL) == Data(preview.bytes))
    let repeated = try ManifestMigration.migrate(environment: environment, dryRun: false)
    #expect(repeated.changes == 0)
    #expect(repeated.bytes == applied.bytes)
    #expect(try Data(contentsOf: store.declarationURL) == Data(applied.bytes))
  }

  @Test(arguments: [false, true])
  func claudeMappingMustBeUnique(_ ambiguous: Bool) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { do { try FileManager.default.removeItem(at: root) } catch { Issue.record(error) } }
    let environment = RuntimeEnvironment(
      projectDirectory: root, homeDirectory: root, environment: [:])
    let store = StateStore(scope: .project, environment: environment)
    let plugin = root.appendingPathComponent("tools/.claude-plugin/plugin.json")
    let catalog = root.appendingPathComponent(".claude-plugin/marketplace.json")
    for directory in [
      store.directory, plugin.deletingLastPathComponent(), catalog.deletingLastPathComponent(),
    ] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let original =
      "version: 1\ncomponents: [{kind: plugin, mode: native, name: tools, source: '.', path: tools, agents: [claude-code]}]\n"
    try Data(original.utf8).write(to: store.declarationURL)
    try Data(#"{"name":"tools"}"#.utf8).write(to: plugin)
    let entry = #"{"name":"tools","source":"./tools"}"#
    let entries = ambiguous ? entry + "," + entry : entry
    try Data((#"{"name":"team","plugins":["# + entries + "]}").utf8).write(to: catalog)
    let before = try FileHash.folderHash(root)
    if ambiguous {
      do {
        _ = try ManifestMigration.migrate(environment: environment, dryRun: false)
        Issue.record("Expected ambiguous mapping refusal")
      } catch let failure as ManifestFailure {
        #expect(failure.diagnostics.first?.code == "manifest.migration")
      }
      #expect(try FileHash.folderHash(root) == before)
    } else {
      let result = try ManifestMigration.migrate(environment: environment, dryRun: false)
      #expect(result.changes == 1)
      #expect(
        result.bytes
          == Array(original.replacingOccurrences(of: "mode: native", with: "mode: host").utf8))
      #expect(try Data(contentsOf: store.declarationURL) == Data(result.bytes))
    }
  }

  @Test func mixedGroupsMigrateAndProjectAllDeclarations() throws {
    let groups = (0..<5).map { index in
      """
        group\(index):
          # Keep this group comment.
          components:
            - {kind: hostPlugin, name: market\(index), pluginId: market\(index)@team, agents: [codex]}
            - {kind: plugin, name: members\(index), source: '.', path: members\(index)}
            - {kind: plugin, mode: native, name: cursor\(index), source: '.', path: cursor\(index), agents: [cursor]}
            - {kind: skills, source: '.', select: [skill\(index)]}
            - {kind: permissions, name: access\(index), rules: [{effect: deny, operation: read, pattern: private/**}]}
            - {kind: mcpServer, name: server\(index), transport: {kind: stdio, executable: unused}}
            - {kind: instructions, sections: [{name: guide\(index)}]}
      """
    }.joined(separator: "\n")
    let input = "version: 1\ngroups:\n" + groups + "\n"
    let result = try ManifestMigration.preview(
      bytes: Array(input.utf8), identity: .init("agents.yaml"), scope: .user)
    #expect(result.changes == 15)
    let output = String(decoding: result.bytes, as: UTF8.self)
    #expect(output.components(separatedBy: "# Keep this group comment.").count == 6)
    let document = try DeclarationDocument(bytes: result.bytes, identity: .init("agents.yaml"))
    let projected = try ManifestProjection.declaration(of: document, environment: .init())
    #expect(projected.groups.count == 5)
    #expect(projected.groups.map(\.components.count) == [7, 7, 7, 7, 7])
    for (index, group) in projected.groups.enumerated() {
      #expect(
        group.components[4]
          == .permissions(name: "access\(index)", rules: [.deny(.read, "private/**")]))
    }
    #expect(
      try ManifestMigration.preview(
        bytes: result.bytes, identity: .init("agents.yaml"), scope: .user
      ).changes == 0)
  }

}
