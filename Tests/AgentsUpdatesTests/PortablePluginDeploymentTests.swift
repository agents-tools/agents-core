import AgentsCore
import AgentsUpdates
import Foundation
import Testing

@Suite(.functionalFileSystem)
struct PortablePluginDeploymentTests {
  @Test func portablePluginSkillsDeployAndRestoreForCodexOnly() throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: plugin, mode: components, name: portable, source: ".", path: bundle, agents: [codex]}
      """)
    let bundle = fixture.project.appendingPathComponent("bundle")
    try fixture.write(
      #"{"$schema":"\#(AgentPluginManifest.schema)","name":"portable"}"#,
      at: bundle.appendingPathComponent("plugin.json"))
    try fixture.skill(
      path: bundle.appendingPathComponent("skills/review"),
      name: "review", description: "Portable review")

    _ = try UpdateOperations.withPreparedUpdate(environment: fixture.environment) { try $0.apply() }
    let ledger = try StateStore(scope: .project, environment: fixture.environment).loadLedger()
    let deploy = try #require(ledger.deployments.first)
    #expect(ledger.deployments.count == 1)
    #expect(deploy.recipients == [.codex])
    let skill = fixture.project.appendingPathComponent(".agents/skills/review/SKILL.md")
    let installed = try Data(contentsOf: skill)
    #expect(String(decoding: installed, as: UTF8.self).contains("Portable review"))
    try FileManager.default.removeItem(at: skill.deletingLastPathComponent())
    _ = try UpdateOperations.restore(environment: fixture.environment, offline: true)
    #expect(try Data(contentsOf: skill) == installed)
  }
}
