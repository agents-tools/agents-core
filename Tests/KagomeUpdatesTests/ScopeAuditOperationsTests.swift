import Foundation
import KagomeCore
import KagomeInstructions
import KagomeManifest
import KagomeSkills
import StateTestSupport
import Testing

@testable import KagomeUpdates

struct ScopeAuditOperationsTests {
  @Test func emptyAndPendingScopesRemainUntouched() throws {
    let f = try UpdateFixture(source: .empty)
    let before = try FileHash.folderHash(f.root)
    let empty = try ScopeAuditOperations.audit(environment: f.environment, includeHostPlugins: true)
    #expect(!empty.pendingRecovery)
    #expect(empty.inspection.components.isEmpty)
    #expect(try FileHash.folderHash(f.root) == before)
    #expect(!FileManager.default.fileExists(atPath: f.store.stateDirectory.path))

    try f.write("pending", to: f.store.stateDirectory.appendingPathComponent("git-refs.pending"))
    try f.write("invalid", to: f.store.declarationURL)
    let pending = try FileHash.folderHash(f.root)
    let audit = try ScopeAuditOperations.audit(environment: f.environment, includeHostPlugins: true)
    #expect(audit.pendingRecovery && audit.inspection.recovery.pending)
    #expect(audit.hostPlugins.isEmpty)
    #expect(audit.inspection.generation == nil)
    #expect(audit.skills.checks.first?.message == audit.inspection.recovery.diagnostic)
    #expect(audit.instructions.diagnostics.first?.message == audit.inspection.recovery.diagnostic)
    #expect(throws: CoreError.self) {
      try ScopeAuditOperations.inspectHostPlugins(environment: f.environment)
    }
    #expect(try FileHash.folderHash(f.root) == pending)
  }

  @Test func recoveryInOtherScopeSuppressesFurtherChecks() throws {
    let f = try UpdateFixture(source: .empty)
    try f.write("pending", to: f.store.stateDirectory.appendingPathComponent("git-refs.pending"))
    let audit = try ScopeAuditOperations.audit(scope: .user, environment: f.environment)
    #expect(audit.scope == .user)
    #expect(audit.pendingRecovery)
    #expect(!audit.inspection.recovery.pending)
    #expect(audit.instructions.diagnostics.contains { $0.path == f.store.stateDirectory })
  }

  @Test func checkoutReplacementInvalidatesTheAdmittedGeneration() throws {
    let f = try UpdateFixture(source: .local)
    try f.install(agents: [.codex])
    var projections = 0
    #expect(throws: CoreError.self) {
      try ScopeAuditOperations.observe(
        f.store, pending: { _ in _ = Issue.record("Unexpected recovery") },
        { observation in
          try observation.store.validateHeldScope()
          _ = try UpdateOperations.inspection(observation)
          projections += 1
          try Data("changed".utf8).write(to: f.store.installedStateURL, options: .atomic)
        })
    }
    #expect(projections == 1)
  }

  @Test func reportsShareWantedAndAppliedDeployments() throws {
    let f = try UpdateFixture(source: .local)
    let own = f.root.appendingPathComponent("skills/own")
    try f.write(
      "---\nname: own\ndescription: Own\n---\nOwn\n", to: own.appendingPathComponent("SKILL.md"))
    let source = f.root.appendingPathComponent("linked-source")
    try f.write(
      "---\nname: linked\ndescription: Linked\n---\nLinked\n",
      to: source.appendingPathComponent("skills/linked/SKILL.md"))
    try f.write("Notes\n", to: f.root.appendingPathComponent("CLAUDE.md"))
    let declaration = Declaration(
      sources: [
        "copy": .init(kind: .local, location: f.repo.path),
        "link": .init(kind: .local, location: source.path),
      ],
      instructions: .init(agents: [.codex, .claudeCode], sections: ["copy:rules"]),
      components: [
        .skills(source: ".", .init(select: .names(["own"]), agents: [.codex], mode: .edit)),
        .skills(
          source: "copy",
          .init(select: .names(["demo"]), agents: [.codex, .claudeCode], mode: .copy)),
        .skills(source: "link", .init(select: .names(["linked"]), agents: [.codex], mode: .link)),
        .mcpServer(
          name: "managed", transport: .stdio(.init(executable: "server")), agents: [.claudeCode]),
      ])
    try f.store.save(declaration: declaration, ledger: ResolvedLedger())
    _ = try f.apply()
    let current = try ScopeAuditOperations.audit(environment: f.environment)
    let inspection = try UpdateOperations.inspect(environment: f.environment)
    #expect(current.inspection.generation == inspection.generation)
    #expect(current.inspection.components.map(\.record) == inspection.components.map(\.record))
    #expect(current.inspection.components.contains { $0.name == "managed" })
    #expect(current.inspection.deployments.map(\.status) == inspection.deployments.map(\.status))
    #expect(current.inspection.readLocations == inspection.readLocations)

    try f.store.save(declaration: Declaration(), ledger: ResolvedLedger())
    try FileManager.default.removeItem(at: own)
    try f.write("edited", to: f.target(.claudeCode).appendingPathComponent("SKILL.md"))
    let dangling = f.target().deletingLastPathComponent().appendingPathComponent("dangling")
    try FileManager.default.createSymbolicLink(
      at: dangling, withDestinationURL: f.root.appendingPathComponent("absent"))
    let audit = try ScopeAuditOperations.audit(environment: f.environment)
    #expect(audit.inspection.generation != inspection.generation)
    #expect(audit.skills == (try SkillOperations.doctor(environment: f.environment)))
    #expect(audit.instructions == (try InstructionOperations.doctor(environment: f.environment)))
    let orphans = audit.inspection.orphanedDeployments
    #expect(
      orphans == (try UpdateOperations.inspect(environment: f.environment)).orphanedDeployments)
    for id in ["stale-link", "stale-broken-link", "stale-managed-entry", "drifted-orphan"] {
      let check = try #require(audit.skills.checks.first { $0.id == id })
      #expect(orphans.contains { $0.status == id && $0.location.path == check.path })
    }
    #expect(
      audit.skills.checks.contains { $0.id == "unmanaged-broken-link" && $0.path == dangling.path })
    #expect(!orphans.contains { $0.location == dangling })
    #expect(orphans.contains { $0.name == "managed" && $0.status == "stale-managed-region" })
    #expect(audit.instructions.diagnostics.contains { $0.message == "stale-managed-region" })
  }

  @Test func declaredUserBundleIsObservedBeforeInstallation() throws {
    let f = try HostPluginFixture()
    try f.declare(
      """
      components:
        - {kind: plugin, mode: host, name: local, source: ".", path: bundle, agents: [cursor]}
      """, scope: .user)
    try f.write(
      #"{"name":"review"}"#,
      at: f.home.appendingPathComponent(".config/kagome/bundle/.cursor-plugin/plugin.json"))
    let before = try FileHash.folderHash(f.root)
    let audit = try ScopeAuditOperations.audit(
      scope: .user, agents: [.cursor], environment: f.environment, includeHostPlugins: true)
    #expect(audit.hostPlugins.first?.drift == .missing)
    #expect(try FileHash.folderHash(f.root) == before)
  }

  @Test func declaredAndUnmanagedHostScopes() throws {
    let f = try HostPluginFixture()
    try f.declare(
      """
      components:
        - {kind: plugin, name: review, pluginId: review@work, agents: [claude-code], claudeScope: local}
        - {kind: plugin, name: github, pluginId: github@curated, agents: [codex]}
      """)
    for name in ["settings.json", "settings.local.json"] {
      try f.write(
        #"{"enabledPlugins":{"review@work":true}}"#,
        at: f.project.appendingPathComponent(".claude/" + name))
    }
    let before = try FileHash.folderHash(f.root)
    #expect(try ScopeAuditOperations.audit(environment: f.environment).hostPlugins.isEmpty)
    let audit = try ScopeAuditOperations.audit(environment: f.environment, includeHostPlugins: true)
    #expect(audit.hostPlugins.contains { $0.agent == .codex && $0.drift == .missing })
    let plugins = try ScopeAuditOperations.inspectHostPlugins(
      agents: [.claudeCode], environment: f.environment)
    #expect(plugins == audit.hostPlugins.filter { $0.agent == .claudeCode })
    #expect(plugins.count == 2)
    #expect(plugins.contains { $0.claudeScope == .project && $0.desiredEnabled == nil })
    let declared = try ScopeAuditOperations.audit(
      agents: [.claudeCode], environment: f.environment,
      includeHostPlugins: true, includeUnmanagedHostPlugins: false)
    #expect(declared.hostPlugins == plugins.filter { $0.claudeScope == .local })
    #expect(declared.hostPlugins.first?.desiredEnabled == true)
    #expect(try FileHash.folderHash(f.root) == before)
  }
}
