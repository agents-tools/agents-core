import Foundation
import KagomeCore
import KagomeInstructions
import KagomeSkills
import Testing

@testable import KagomeUpdates

@Suite("Drifted checkout retirements")
struct DriftedOrphanAndPartialReconciliationTests {
  private func expectRetiredSkillDrift(_ f: UpdateFixture) throws {
    let doctor = try SkillOperations.doctor(environment: f.environment)
    #expect(doctor.checks.filter { $0.path == f.target().path }.map(\.id) == ["drifted-orphan"])
    let inspection = try UpdateOperations.inspect(environment: f.environment)
    #expect(
      inspection.orphanedDeployments.filter { $0.location.path == f.target().path }.map(\.status)
        == ["drifted-orphan"])
  }

  @Test func doctorAndInspectionDetectRetiredEditsBeforeRestore() throws {
    let f = try UpdateFixture(source: .local)
    let claude = f.root.appendingPathComponent("CLAUDE.md")
    let ignore = f.root.appendingPathComponent(".cursorignore")
    let mcp = f.root.appendingPathComponent(".mcp.json")
    let settings = f.root.appendingPathComponent(".claude/settings.json")
    try f.write("Existing notes\n", to: claude)
    let declaration = Declaration(
      sources: ["fixture": .init(kind: .local, location: f.repo.path)],
      instructions: .init(
        agents: [.codex, .claudeCode, .antigravity], sections: ["fixture:rules"]),
      components: [
        .skills(source: "fixture", .init(select: .all, agents: [.codex], mode: .copy)),
        .ignore(name: "generated", patterns: ["managed-pattern"], agents: [.cursor]),
        .mcpServer(
          name: "managed", transport: .stdio(.init(executable: "managed-server")),
          agents: [.claudeCode]),
        .mcpServer(
          name: "sibling", transport: .stdio(.init(executable: "other-server")),
          agents: [.claudeCode]),
        hook("managed"),
        .command(name: "retire", description: "", prompt: .literal("Command"), agents: [.cursor]),
      ])
    try f.store.save(declaration: declaration, ledger: ResolvedLedger())
    _ = try f.apply()
    let installed = try UpdateOperations.inspect(environment: f.environment)
    let rule = try #require(
      installed.deployments.first { $0.location.path.contains("/.agents/rules/") }?.location)
    let command = try #require(
      installed.deployments.first { $0.location.path.contains("/.cursor/commands/") }?.location)
    try f.store.save(declaration: Declaration(), ledger: ResolvedLedger())
    let state = try f.bytes(f.store.installedStateURL)
    try f.write("User notes\n" + String(contentsOf: claude, encoding: .utf8), to: claude)
    try f.write("user-pattern\n" + String(contentsOf: ignore, encoding: .utf8), to: ignore)
    let clean = try UpdateOperations.inspect(environment: f.environment)
    for file in [f.target(), f.instruction(), rule, command, claude, ignore, mcp, settings] {
      #expect(
        clean.orphanedDeployments.contains {
          $0.location.path == file.path && $0.status.hasPrefix("stale-")
        })
    }

    try f.write("user edit", to: f.target().appendingPathComponent("SKILL.md"))
    for file in [f.instruction(), rule, command] {
      try f.write("user edit", to: file)
    }
    for (file, value) in [
      (claude, "@AGENTS.md"), (ignore, "managed-pattern"), (mcp, "managed-server"),
      (settings, "run-managed"),
    ] {
      let text = try String(contentsOf: file, encoding: .utf8)
      try #require(text.contains(value))
      try f.write(text.replacingOccurrences(of: value, with: "edited"), to: file)
    }
    try expectRetiredSkillDrift(f)
    let instructions = try InstructionOperations.doctor(environment: f.environment)
    for file in [f.instruction(), rule, claude] {
      #expect(
        instructions.diagnostics.contains { $0.path == file && $0.message == "drifted-orphan" })
    }
    let edited = try UpdateOperations.inspect(environment: f.environment)
    for file in [f.instruction(), rule, command, claude, ignore, settings] {
      #expect(
        edited.orphanedDeployments.contains { $0.location == file && $0.status == "drifted-orphan" }
      )
    }
    let servers = edited.orphanedDeployments.filter { $0.location == mcp }
    #expect(servers.contains { $0.name == "managed" && $0.status == "drifted-orphan" })
    #expect(servers.contains { $0.name == "sibling" && $0.status == "stale-managed-region" })
    #expect(try f.bytes(f.store.installedStateURL) == state)
  }

  @Test(arguments: [InstallMode.link, .edit])
  func retiredLinkWithChangedDestinationOrKindIsDrifted(_ mode: InstallMode) throws {
    let f = try UpdateFixture(source: .local)
    try f.install(mode: mode, agents: [.codex])
    try f.store.save(declaration: Declaration(), ledger: ResolvedLedger())
    try FileManager.default.removeItem(at: f.target())
    try FileManager.default.createSymbolicLink(at: f.target(), withDestinationURL: f.repo)
    try expectRetiredSkillDrift(f)
    try FileManager.default.removeItem(at: f.target())
    try FileManager.default.createDirectory(at: f.target(), withIntermediateDirectories: false)
    try expectRetiredSkillDrift(f)
  }

  @Test func copiedSkillReplacedByIdenticalSymlinkIsPreserved() throws {
    let f = try UpdateFixture(source: .local)
    try f.install(mode: .copy, agents: [.codex])
    let target = f.target()
    let moved = f.root.appendingPathComponent("user-copy")
    let content = try Data(contentsOf: target.appendingPathComponent("SKILL.md"))
    try FileManager.default.moveItem(at: target, to: moved)
    try FileManager.default.createSymbolicLink(at: target, withDestinationURL: moved)
    try f.store.save(declaration: Declaration(), ledger: ResolvedLedger())
    try expectRetiredSkillDrift(f)

    let preview = try UpdateOperations.preview(
      .restore(), environment: f.environment)
    #expect(preview.driftedOrphans.contains { $0.path == target.path })
    #expect(!preview.pruned.contains { $0.path == target.path })
    _ = try UpdateOperations.restore(environment: f.environment, offline: true)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: target.path) == moved.path)
    #expect(try Data(contentsOf: target.appendingPathComponent("SKILL.md")) == content)
  }

  @Test func executableBitDriftPreservesRetiredCopy() throws {
    let f = try UpdateFixture(source: .local)
    try f.install(mode: .copy, agents: [.codex])
    let target = f.target()
    let script = target.appendingPathComponent("run.sh")
    let original = try Data(contentsOf: script)
    let permissions = try #require(
      FileManager.default.attributesOfItem(atPath: script.path)[.posixPermissions] as? NSNumber
    ).intValue
    try FileManager.default.setAttributes(
      [.posixPermissions: permissions ^ 0o100], ofItemAtPath: script.path)
    try f.store.save(declaration: Declaration(), ledger: ResolvedLedger())
    try expectRetiredSkillDrift(f)

    let preview = try UpdateOperations.preview(
      .restore(), environment: f.environment)
    #expect(preview.driftedOrphans.contains { $0.path == target.path })
    #expect(!preview.pruned.contains { $0.path == target.path })
    _ = try UpdateOperations.restore(environment: f.environment, offline: true)
    #expect(try Data(contentsOf: script) == original)
    let after = try #require(
      FileManager.default.attributesOfItem(atPath: script.path)[.posixPermissions] as? NSNumber
    ).intValue
    #expect(after == permissions ^ 0o100)
  }

  @Test func legacyBootstrapRecordsSharedDocumentForLaterRetirement() throws {
    let f = try UpdateFixture(source: .empty)
    let file = f.root.appendingPathComponent(".mcp.json")
    try f.write("{\"mcpServers\":{\"user\":{\"command\":\"user-server\"}}}", to: file)
    try f.store.save(
      declaration: Declaration(components: [
        .mcpServer(
          name: "managed", transport: .stdio(.init(executable: "managed-server")),
          agents: [.claudeCode])
      ]), ledger: ResolvedLedger())
    _ = try f.apply()
    try FileManager.default.removeItem(at: f.store.installedStateURL)
    _ = try f.apply()
    #expect(FileManager.default.fileExists(atPath: f.store.installedStateURL.path))
    try f.store.save(declaration: Declaration(), ledger: ResolvedLedger())
    _ = try UpdateOperations.restore(environment: f.environment, offline: true)
    let object = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    let servers = try #require(object["mcpServers"] as? [String: Any])
    #expect(servers["managed"] == nil)
    #expect((servers["user"] as? [String: Any])?["command"] as? String == "user-server")
  }

  @Test func privateHookUsesCheckoutAuthorityForInspectionAndRetirement() throws {
    struct Bindings: RuntimeBindingProvider {
      func value(for binding: String, environment: RuntimeEnvironment) throws -> Data {
        Data("private-value".utf8)
      }
    }
    let f = try UpdateFixture(source: .empty)
    try f.store.save(
      declaration: Declaration(components: [
        .hook(
          name: "check", event: .native("SessionStart"),
          run: .init(executable: "never-run", environment: ["TOKEN": .secret("token")]),
          agents: [.claudeCode])
      ]), ledger: ResolvedLedger())
    _ = try UpdateOperations.withPreparedUpdate(
      environment: f.environment, bindingProvider: Bindings()
    ) {
      try $0.apply()
    }
    let snapshot = try UpdateOperations.inspect(environment: f.environment)
    #expect(snapshot.deployments.count == 1)
    #expect(snapshot.deployments.first?.status == .current)
    #expect(try f.store.readLedger().nativeAuthorities == nil)
    #expect(try f.store.readCheckoutState()?.appliedLedger.nativeAuthorities != nil)
    try f.store.save(declaration: Declaration(), ledger: ResolvedLedger())
    _ = try UpdateOperations.restore(environment: f.environment, offline: true)
    let file = f.root.appendingPathComponent(".claude/settings.json")
    if FileManager.default.fileExists(atPath: file.path) {
      #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("never-run"))
    }
    #expect(try UpdateOperations.inspect(environment: f.environment).orphanedDeployments.isEmpty)
  }

  @Test func legacyLinkAuditRequiresNarrowManagedProvenance() throws {
    let f = try UpdateFixture(source: .empty)
    try f.store.save(
      declaration: Declaration(sources: ["local": .init(kind: .local, location: f.root.path)]),
      ledger: ResolvedLedger())
    let root = f.target().deletingLastPathComponent()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let cache = f.store.deploymentDirectory.appendingPathComponent("materialized/key/tree")
    let local = f.store.projectAgentsDirectory.appendingPathComponent("skills/own")
    let user = f.root.appendingPathComponent("user-content")
    let recovery = f.environment.homeDirectory.appendingPathComponent(
      ".local/state/kagome/recovery/" + String(repeating: "a", count: 64) + "/other")
    let recoveryTree = f.environment.homeDirectory.appendingPathComponent(
      ".local/state/kagome/recovery/" + String(repeating: "a", count: 64) + "/tree/skill")
    for directory in [cache, local, user, recovery, recoveryTree] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let digest = String(repeating: "a", count: 64)
    let liveArtifact = f.store.deploymentDirectory.appendingPathComponent(
      "artifact-content/" + digest)
    let invalidArtifact = f.store.deploymentDirectory.appendingPathComponent(
      "artifact-content/other")
    let brokenCache = f.store.deploymentDirectory.appendingPathComponent(
      "artifact-content/" + String(repeating: "b", count: 64))
    for directory in [liveArtifact, invalidArtifact] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let brokenUser = f.root.appendingPathComponent("missing-user")
    for (name, destination) in [
      ("cache", cache), ("local", local), ("user", user), ("recovery", recovery),
      ("recovery-tree", recoveryTree),
      ("live-artifact", liveArtifact), ("invalid-artifact", invalidArtifact),
      ("broken-cache", brokenCache), ("broken-user", brokenUser),
    ] {
      try FileManager.default.createSymbolicLink(
        at: root.appendingPathComponent(name), withDestinationURL: destination)
    }
    let findings = try SkillLinkAudit.scan(
      store: f.store, ledgers: [], declaration: try f.store.readDeclaration(), agents: [.codex])
    let byName = Dictionary(uniqueKeysWithValues: findings.map { ($0.url.lastPathComponent, $0) })
    #expect(byName["cache"]?.id == "stale-link")
    #expect(byName["cache"]?.isPrunable == true)
    #expect(byName["local"]?.id == "stale-link")
    #expect(byName["local"]?.isPrunable == true)
    #expect(byName["live-artifact"]?.id == "stale-link")
    #expect(byName["live-artifact"]?.isPrunable == true)
    #expect(byName["invalid-artifact"]?.isPrunable == false)
    #expect(byName["broken-cache"]?.id == "stale-broken-link")
    #expect(byName["broken-cache"]?.isPrunable == true)
    #expect(byName["user"]?.id == "ambiguous-link")
    #expect(byName["user"]?.isPrunable == false)
    #expect(byName["recovery"]?.isPrunable == false)
    #expect(byName["recovery-tree"]?.id == "stale-link")
    #expect(byName["recovery-tree"]?.isPrunable == true)
    #expect(byName["broken-user"]?.id == "unmanaged-broken-link")
    #expect(byName["broken-user"]?.isPrunable == false)
    #expect(
      try SkillLinkAudit.scan(
        store: f.store, ledgers: [], declaration: f.store.readDeclaration(), agents: [.claudeCode]
      ).isEmpty)
  }

  @Test func driftInSeveralFamiliesDoesNotBlockNewInstallAndOtherRetirement() throws {
    let f = try UpdateFixture(source: .local)
    let claude = f.root.appendingPathComponent("CLAUDE.md")
    let ignore = f.root.appendingPathComponent(".cursorignore")
    let mcp = f.root.appendingPathComponent(".mcp.json")
    try f.write("User notes\r\n", to: claude)
    try f.write("user-ignore\n", to: ignore)
    try f.write("{\"mcpServers\":{\"user\":{\"command\":\"user-server\"}}}", to: mcp)
    try f.install(mode: .copy, agents: [.codex, .claudeCode])
    var initial = try f.store.readDeclaration()
    initial.components += [
      .ignore(name: "generated", patterns: ["managed-pattern"], agents: [.cursor]),
      .mcpServer(
        name: "managed", transport: .stdio(.init(executable: "managed-server")),
        agents: [.claudeCode]),
      .command(
        name: "retire", description: "", prompt: .literal("Rule content"), agents: [.cursor]),
    ]
    try f.store.save(declaration: initial, ledger: try f.store.readLedger())
    _ = try f.apply()
    let current = try UpdateOperations.inspect(environment: f.environment)
    let component = try #require(current.components.first { $0.name == "retire" })
    let retiredRule = try #require(
      current.deployments.first { $0.ownerRecords.contains(component.record) }?.location)
    let copied = f.target().appendingPathComponent("SKILL.md")
    try f.write("locally edited skill\n", to: copied)
    let ignoreBefore = try String(contentsOf: ignore, encoding: .utf8)
    try #require(ignoreBefore.contains("managed-pattern"))
    try f.write(
      ignoreBefore.replacingOccurrences(of: "managed-pattern", with: "edited-pattern"), to: ignore)
    let mcpBefore = try String(contentsOf: mcp, encoding: .utf8)
    try #require(mcpBefore.contains("managed-server"))
    try f.write(
      mcpBefore.replacingOccurrences(of: "managed-server", with: "edited-server"), to: mcp)
    let claudeBefore = try String(contentsOf: claude, encoding: .utf8)
    try #require(claudeBefore.contains("@AGENTS.md"))
    try #require(claudeBefore.contains("<!-- BEGIN managed by Facet:"))
    try #require(claudeBefore.contains("<!-- END managed by Facet"))
    let editedClaude = claudeBefore.replacingOccurrences(of: "@AGENTS.md", with: "@AGENTS.md  ")
      .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
    try f.write(editedClaude, to: claude)
    let preserved = try [copied, ignore, mcp, claude].map { try Data(contentsOf: $0) }
    try f.write(
      "---\nname: new\ndescription: New\n---\nNew skill\n",
      to: f.repo.appendingPathComponent("skills/new/SKILL.md"))
    let next = Declaration(
      sources: ["fixture": .init(kind: .local, location: f.repo.path)],
      skills: ["fixture": .init(select: .names(["new"]), agents: [.codex], mode: .copy)])
    try f.store.save(declaration: next, ledger: try f.store.readLedger())
    let result = try f.apply()
    #expect(
      Set(result.report.driftedOrphans.map(\.path)).isSuperset(
        of: Set([f.target().path, ignore.path, mcp.path, claude.path])))
    #expect(try [copied, ignore, mcp, claude].map { try Data(contentsOf: $0) } == preserved)
    #expect(
      FileManager.default.fileExists(
        atPath: f.target().deletingLastPathComponent().appendingPathComponent("new/SKILL.md").path))
    #expect(!FileManager.default.fileExists(atPath: retiredRule.path))
    try #require(try f.store.readCheckoutState()).appliedLedger.validate()
    _ = try UpdateOperations.inspect(environment: f.environment)
    _ = try f.apply()
    try #require(try f.store.readCheckoutState()).appliedLedger.validate()
  }

  private func hook(_ name: String) -> ComponentDeclaration {
    .hook(
      name: name, event: .native("SessionStart"),
      run: .init(executable: "run-" + name), agents: [.claudeCode])
  }

  private func shiftedHookFixture() throws -> UpdateFixture {
    let f = try UpdateFixture(source: .empty)
    let file = f.root.appendingPathComponent(".claude/settings.json")
    try f.write("{\"userSetting\":\"keep\"}", to: file)
    try f.store.save(
      declaration: Declaration(components: [hook("first"), hook("second")]),
      ledger: ResolvedLedger())
    _ = try f.apply()
    var object = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    var hooks = try #require(object["hooks"] as? [String: Any])
    var entries = try #require(hooks["SessionStart"] as? [[String: Any]])
    entries.insert(["hooks": [["type": "command", "command": "user-hook"]]], at: 0)
    hooks["SessionStart"] = entries
    object["hooks"] = hooks
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: file)
    return f
  }

  @Test func partialHookUpdateRejectsInseparableProtectedStreamRemoval() throws {
    let f = try shiftedHookFixture()
    let file = f.root.appendingPathComponent(".claude/settings.json")
    try f.store.save(
      declaration: Declaration(components: [hook("second")]), ledger: try f.store.readLedger())
    let before = try Data(contentsOf: file)
    let text = String(decoding: before, as: UTF8.self)
    for value in ["user-hook", "run-first", "run-second", "userSetting"] {
      #expect(text.contains(value))
    }
    let request = ExecutionIntent.update(.init(kinds: [.hook], names: ["second"]))
    let rejection = CoreError.invalidState(
      "requiresCombinedUpdate: selected changes affect protected components: hook:claude-code")
    #expect(throws: rejection) {
      try UpdateOperations.preview(request, environment: f.environment)
    }
    #expect(try Data(contentsOf: file) == before)
    #expect(throws: rejection) {
      try UpdateOperations.withPreparedUpdate(request, environment: f.environment) {
        try $0.apply()
      }
    }
    #expect(try Data(contentsOf: file) == before)
  }

  @Test func restoreRetiresAppliedOnlyHookAfterOrdinalShiftWithoutReportingCrash() throws {
    let f = try UpdateFixture(source: .empty)
    let file = f.root.appendingPathComponent(".claude/settings.json")
    try f.write(
      #"{"userSetting":"keep","hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"user-hook"}]}]}}"#,
      to: file)
    try f.store.save(
      declaration: Declaration(components: [hook("first")]), ledger: ResolvedLedger())
    _ = try f.apply()
    try f.store.save(
      declaration: Declaration(components: [hook("first"), hook("second")]),
      ledger: try f.store.readLedger())
    _ = try f.apply()
    func commands() throws -> [String] {
      let object = try #require(
        JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
      #expect(object["userSetting"] as? String == "keep")
      let hooks = try #require(object["hooks"] as? [String: Any])
      let entries = try #require(hooks["SessionStart"] as? [[String: Any]])
      return try entries.map { entry in
        let commands = try #require(entry["hooks"] as? [[String: Any]])
        return try #require(commands.first?["command"] as? String)
      }
    }
    let initialCommands = try commands()
    #expect(initialCommands == ["user-hook", "'run-first'", "'run-second'"])
    let wanted = try UpdateFixture(source: .empty)
    let declaration = Declaration(components: [hook("second")])
    try wanted.store.save(
      declaration: Declaration(components: [hook("first"), hook("second")]),
      ledger: ResolvedLedger())
    _ = try wanted.apply()
    try wanted.store.save(declaration: declaration, ledger: try wanted.store.readLedger())
    _ = try wanted.apply()
    let wantedLedger = try wanted.store.readLedger()
    #expect(Set(wantedLedger.components.values.map(\.name)) == ["second"])
    let applied = try #require(try f.store.readCheckoutState()).appliedLedger
    #expect(Set(applied.components.values.map(\.name)) == ["first", "second"])
    try f.store.save(declaration: declaration, ledger: wantedLedger)
    let before = try Data(contentsOf: file)
    let preview = try UpdateOperations.preview(
      .restore(), environment: f.environment)
    #expect(preview.pruned.contains { $0.name == "first" })
    #expect(try Data(contentsOf: file) == before)
    _ = try UpdateOperations.restore(environment: f.environment, offline: true)
    let restoredCommands = try commands()
    #expect(restoredCommands == ["user-hook", "'run-second'"])
    let inspection = try UpdateOperations.inspect(environment: f.environment)
    let second = try #require(inspection.components.first { $0.name == "second" })
    let deployments = inspection.deployments.filter { $0.ownerRecords.contains(second.record) }
    #expect(!deployments.isEmpty)
    #expect(deployments.allSatisfy { $0.status == .current })
    #expect(inspection.orphanedDeployments.isEmpty)
  }

  @Test func partialUpdateAfterReorderingPreservesSharedMCPAndUntouchedOwner() throws {
    let f = try UpdateFixture(source: .empty)
    let file = f.root.appendingPathComponent(".mcp.json")
    try f.write("{\"mcpServers\":{\"user\":{\"command\":\"user-server\"}}}", to: file)
    func server(_ name: String, _ executable: String) -> ComponentDeclaration {
      .mcpServer(
        name: name, transport: .stdio(.init(executable: executable)), agents: [.claudeCode])
    }
    let first = server("first", "first-v1")
    let second = server("second", "second-v1")
    try f.store.save(
      declaration: Declaration(components: [first, second]), ledger: ResolvedLedger())
    _ = try f.apply()
    let before = try UpdateOperations.inspect(environment: f.environment)
    let oldSecond = try #require(before.components.first { $0.name == "second" })
    try f.store.save(
      declaration: Declaration(components: [second, server("first", "first-v2")]),
      ledger: try f.store.readLedger())
    let request = ExecutionIntent.update(.init(kinds: [.mcpServer], names: ["first"]))
    _ = try UpdateOperations.withPreparedUpdate(request, environment: f.environment) {
      try $0.apply()
    }
    let object = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    let servers = try #require(object["mcpServers"] as? [String: Any])
    #expect((servers["first"] as? [String: Any])?["command"] as? String == "first-v2")
    #expect((servers["second"] as? [String: Any])?["command"] as? String == "second-v1")
    #expect((servers["user"] as? [String: Any])?["command"] as? String == "user-server")
    let after = try UpdateOperations.inspect(environment: f.environment)
    let newSecond = try #require(after.components.first { $0.name == "second" })
    #expect(newSecond.configuration == oldSecond.configuration)
    #expect(after.deployments.allSatisfy { $0.status == .current })
  }

  @Test(arguments: [false, true])
  func editedRetiredHookSurvivesNewSibling(_ newSensitive: Bool) throws {
    struct Bindings: RuntimeBindingProvider {
      func value(for binding: String, environment: RuntimeEnvironment) throws -> Data {
        Data("secret-value".utf8)
      }
    }
    let f = try UpdateFixture(source: .empty)
    func declaration(_ name: String, sensitive: Bool) -> Declaration {
      Declaration(components: [
        .hook(
          name: name, event: .native("SessionStart"),
          run: .init(
            executable: name + "-command",
            environment: sensitive ? ["TOKEN": .secret("token")] : [:]),
          agents: [.claudeCode])
      ])
    }
    try f.store.save(declaration: declaration("old", sensitive: false), ledger: ResolvedLedger())
    _ = try UpdateOperations.withPreparedUpdate(
      environment: f.environment, bindingProvider: Bindings()
    ) {
      try $0.apply()
    }
    let file = f.root.appendingPathComponent(".claude/settings.json")
    let prior = try String(contentsOf: file, encoding: .utf8)
    try #require(prior.contains("old-command"))
    let edited = prior.replacingOccurrences(of: "old-command", with: "user-edited-command")
    try f.write(edited, to: file)
    try f.store.save(
      declaration: declaration("new", sensitive: newSensitive), ledger: try f.store.readLedger())
    let result = try UpdateOperations.withPreparedUpdate(
      environment: f.environment, bindingProvider: Bindings()
    ) {
      try $0.apply()
    }
    let after = try String(contentsOf: file, encoding: .utf8)
    #expect(after.contains("user-edited-command"))
    #expect(after.contains("new-command"))
    #expect(result.report.driftedOrphans.contains { $0.path == file.path && $0.name == "old" })
    try #require(try f.store.readCheckoutState()).appliedLedger.validate()
  }

  @Test func modifiedSecretBearingHookIsRejectedWithoutChangingSettings() throws {
    struct Bindings: RuntimeBindingProvider {
      func value(for binding: String, environment: RuntimeEnvironment) throws -> Data {
        Data("secret-value".utf8)
      }
    }
    let f = try UpdateFixture(source: .empty)
    func declaration(_ name: String, sensitive: Bool) -> Declaration {
      Declaration(components: [
        .hook(
          name: name, event: .native("SessionStart"),
          run: .init(
            executable: name + "-command",
            environment: sensitive ? ["TOKEN": .secret("token")] : [:]),
          agents: [.claudeCode])
      ])
    }
    try f.store.save(declaration: declaration("old", sensitive: true), ledger: ResolvedLedger())
    _ = try UpdateOperations.withPreparedUpdate(
      environment: f.environment, bindingProvider: Bindings()
    ) { try $0.apply() }
    let file = f.root.appendingPathComponent(".claude/settings.json")
    let initial = try String(contentsOf: file, encoding: .utf8)
    try #require(initial.contains("old-command"))
    try f.write(
      initial.replacingOccurrences(of: "old-command", with: "user-edited-command"), to: file)
    let edited = try Data(contentsOf: file)
    try f.store.save(
      declaration: declaration("new", sensitive: false), ledger: try f.store.readLedger())
    #expect(throws: CoreError.invalidState("materialized preimage differs from its receipt")) {
      try UpdateOperations.withPreparedUpdate(
        environment: f.environment, bindingProvider: Bindings()
      ) { try $0.apply() }
    }
    #expect(try Data(contentsOf: file) == edited)
  }

  @Test func editedRetiredOrderedPermissionSurvivesNewSibling() throws {
    let f = try UpdateFixture(source: .empty)
    func declaration(_ name: String, _ pattern: String) -> Declaration {
      Declaration(components: [
        .permissions(name: name, rules: [.deny(.tool("read"), pattern)], agents: [.opencode])
      ])
    }
    try f.store.save(declaration: declaration("old", "private/**"), ledger: ResolvedLedger())
    _ = try f.apply()
    let file = f.root.appendingPathComponent("opencode.json")
    let prior = try String(contentsOf: file, encoding: .utf8)
    try #require(prior.contains("private/**"))
    try f.write(prior.replacingOccurrences(of: "private/**", with: "user-edit/**"), to: file)
    try f.store.save(declaration: declaration("new", "new/**"), ledger: try f.store.readLedger())
    let result = try f.apply()
    let after = try String(contentsOf: file, encoding: .utf8)
    #expect(after.contains("user-edit/**"))
    #expect(after.contains("new/**"))
    #expect(result.report.driftedOrphans.contains { $0.path == file.path && $0.name == "old" })
    try #require(try f.store.readCheckoutState()).appliedLedger.validate()
  }

  @Test func editedRetiredMarketplaceSkillSurvivesMajorUpgrade() throws {
    let market = try GraphCatalog()
    try market.publish("tools", "1.0.0")
    let consumer = try UpdateFixture(source: .empty)
    let selected = try MarketplaceMemberSelection(
      package: "tools", member: .init(kind: .skills, name: "demo"), targets: [.codex])
    let root = try MarketplaceRoot(
      name: "tools", catalog: market.origin, package: "tools", requirement: .exact("1.0.0"),
      selections: [selected])
    let initial = try MarketplaceOperations.previewResolution(
      .install(root), environment: consumer.environment)
    _ = try MarketplaceOperations.withPreparedResolution(initial) { try $0.apply() }
    let target = consumer.target()
    let original = try Data(contentsOf: target.appendingPathComponent("SKILL.md"))
    let snapshot = consumer.root.appendingPathComponent("saved-skill")
    try FileManager.default.copyItem(at: target.resolvingSymlinksInPath(), to: snapshot)
    try FileManager.default.removeItem(at: target)
    try FileManager.default.moveItem(at: snapshot, to: target)
    let edited = original + Data("\nUser changes\n".utf8)
    try edited.write(to: target.appendingPathComponent("SKILL.md"))
    let bytes = Data("---\nname: replacement\ndescription: Replacement\n---\nNew skill\n".utf8)
    let digest = BundleArchive.digest(bytes)
    let item = BundleItem(
      kind: .skills, name: "replacement",
      sources: [.init(kind: .local, identity: nil, revision: "live", version: nil)],
      entries: [
        .init(path: ".", kind: .directory, executable: false),
        .init(path: "payload", kind: .directory, executable: false),
        .init(
          path: "payload/SKILL.md", kind: .file, object: digest, executable: false,
          byteCount: bytes.count),
      ], discovery: "payload", configuration: nil, mcpRegistry: nil)
    let archive = try ResolvedLedgerCodec.bytes(
      BundleArchive(
        package: .init(name: "tools", version: "2.0.0"), components: [item],
        objects: [digest: bytes]))
    try MarketplaceOperations.publishBundle(archive, to: market.catalog)
    let replacement = try MarketplaceMemberSelection(
      package: "tools", member: .init(kind: .skills, name: "replacement"), targets: [.codex])
    let upgrade = try MarketplaceOperations.previewResolution(
      .upgrade("tools", requirement: .exact("2.0.0"), selections: [replacement]),
      environment: consumer.environment)
    let result = try MarketplaceOperations.withPreparedResolution(upgrade) { try $0.apply() }
    #expect(try Data(contentsOf: target.appendingPathComponent("SKILL.md")) == edited)
    #expect(result.report.driftedOrphans.contains { $0.path == target.path })
    #expect(
      try Data(
        contentsOf: target.deletingLastPathComponent().appendingPathComponent(
          "replacement/SKILL.md")) == bytes)
    #expect(
      try consumer.store.readLedger().marketplaceGraph?.nodes.first?.coordinate.version == "2.0.0")
    try #require(try consumer.store.readCheckoutState()).appliedLedger.validate()
  }

}
