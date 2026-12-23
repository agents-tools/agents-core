import AgentsCore
import AgentsUpdates
import Foundation
import Testing

@Suite("Seeded checkout reconciliation")
struct ReconciliationStateMachineTests {
  @Test func seededTwoCheckoutModelPreservesForeignData() throws {
    let fixtures = [try UpdateFixture(source: .empty), try UpdateFixture(source: .empty)]
    struct Model {
      var command = false
      var server = false
      var userValue = "initial"
      var foreign = "initial"
      var installedCommand = false
      var installedServer = false
    }
    var models = [Model(), Model()]
    for fixture in fixtures {
      try fixture.write(
        "{\"userValue\":\"initial\",\"mcpServers\":{}}",
        to: fixture.root.appendingPathComponent(".mcp.json"))
      try fixture.write("initial", to: fixture.root.appendingPathComponent("foreign.txt"))
      try fixture.store.save(declaration: Declaration(), ledger: ResolvedLedger())
    }
    func declaration(_ model: Model) -> Declaration {
      var components: [ComponentDeclaration] = []
      if model.command {
        components.append(
          .command(
            name: "review", description: "Review", prompt: .literal("Managed review"),
            agents: [.claudeCode]))
      }
      if model.server {
        components.append(
          .mcpServer(
            name: "managed", transport: .stdio(.init(executable: "managed-server")),
            agents: [.claudeCode, .codex]))
      }
      return Declaration(components: components)
    }
    func checkUserData(_ index: Int) throws {
      let fixture = fixtures[index]
      let object = try #require(
        JSONSerialization.jsonObject(
          with: Data(contentsOf: fixture.root.appendingPathComponent(".mcp.json")))
          as? [String: Any])
      #expect(object["userValue"] as? String == models[index].userValue)
      #expect(
        try String(contentsOf: fixture.root.appendingPathComponent("foreign.txt"), encoding: .utf8)
          == models[index].foreign)
    }
    func install(_ index: Int) throws {
      let fixture = fixtures[index]
      try fixture.store.save(
        declaration: declaration(models[index]), ledger: try fixture.store.readLedger())
      _ = try fixture.apply()
      models[index].installedCommand = models[index].command
      models[index].installedServer = models[index].server
      let inspection = try UpdateOperations.inspect(environment: fixture.environment)
      let names = Set(inspection.components.map(\.name))
      var expected = Set<String>()
      if models[index].command { expected.insert("review") }
      if models[index].server { expected.insert("managed") }
      #expect(names == expected)
      #expect(inspection.deployments.allSatisfy { $0.status == .current })
      let repeatPreview = try UpdateOperations.preview(
        .restore(), environment: fixture.environment)
      #expect(!repeatPreview.hasChanges)
      #expect(repeatPreview.pruned.isEmpty)
      try checkUserData(index)
    }
    var seed: UInt64 = 0x5EED_CAFE_1234_5678
    for step in 0..<128 {
      seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      let index = Int((seed >> 16) & 1)
      switch step % 8 {
      case 0:
        models[index].command.toggle()
      case 1:
        models[index].server.toggle()
      case 2:
        let value = "user-\(step)"
        let file = fixtures[index].root.appendingPathComponent(".mcp.json")
        var object = try #require(
          JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        object["userValue"] = value
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: file)
        models[index].userValue = value
      case 3:
        let value = "foreign-\(step)"
        try fixtures[index].write(
          value, to: fixtures[index].root.appendingPathComponent("foreign.txt"))
        models[index].foreign = value
      case 4, 6:
        try install(index)
      case 5:
        let fixture = fixtures[index]
        try fixture.store.save(
          declaration: declaration(models[index]), ledger: try fixture.store.readLedger())
        if models[index].command != models[index].installedCommand {
          let before = try fixture.snapshot()
          #expect(
            throws: CoreError.invalidState(
              "requiresCombinedUpdate: selected changes affect protected components: command:.::review"
            )
          ) {
            try UpdateOperations.withPreparedUpdate(
              .update(.init(kinds: [.mcpServer])), environment: fixture.environment
            ) { try $0.apply() }
          }
          #expect(try fixture.snapshot() == before)
        } else {
          _ = try UpdateOperations.withPreparedUpdate(
            .update(.init(kinds: [.mcpServer])), environment: fixture.environment
          ) { try $0.apply() }
          if models[index].installedCommand {
            let names = Set(
              try UpdateOperations.inspect(environment: fixture.environment).components.map(\.name))
            #expect(names.contains("review"))
          }
          models[index].installedServer = models[index].server
        }
      default:
        let source = fixtures[0]
        let destination = fixtures[1]
        let ledger = try source.store.readLedger()
        models[1].command = models[0].installedCommand
        models[1].server = models[0].installedServer
        try destination.store.save(declaration: declaration(models[1]), ledger: ledger)
        _ = try UpdateOperations.restore(environment: destination.environment, offline: true)
        models[1].installedCommand = models[1].command
        models[1].installedServer = models[1].server
      }
      try checkUserData(0)
      try checkUserData(1)
    }
  }
}
