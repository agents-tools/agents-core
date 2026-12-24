import Foundation
import StateTestSupport
import Testing

@testable import Components

@Suite(.functionalFileSystem)
struct OpenWorldAndCleanBaselineSDTTests {
  @Test(arguments: [
    (#""future":"text""#, ""),
    (#""future":["one","two"]"#, ""),
    (#""alphaCustom":{"run":"command"}"#, "unconverted"),
    (#""apiKey":"sk-CANARY""#, "credentialBinding"),
    (#""metadata":{"apiToken":"sk-CANARY"}"#, "credentialBinding"),
    (#""alpha":"ok","hooks":false"#, "unconverted"),
    (#""alpha":"ok","mcpServers":false"#, "unconverted"),
  ])
  func componentsTranslationTruthTable(_ field: String, _ blockingCode: String) throws {
    let fixture = try LinkFixture()
    try fixture.write(
      #"{"name":"review",\#(field)}"#, to: "one/.claude-plugin/plugin.json", base: fixture.project)
    try fixture.write(
      "---\ndescription: Review\n---\nReview\n", to: "one/commands/review.md", base: fixture.project
    )
    let declaration =
      "version: 1\ncomponents: [{kind: plugin, mode: components, name: review, path: one, source: '.'}]"
    if blockingCode.isEmpty {
      let graph = try fixture.link(declaration)
      #expect(graph.components.contains { $0.key.name == "review" })
    } else {
      let error = try #require(throws: LinkError.self) { try fixture.link(declaration) }
      let message = String(describing: error)
      #expect(message.contains(blockingCode))
      #expect(!message.contains("CANARY"))
    }
  }

  @Test func cursorKnownMetadataExpandsCleanly() throws {
    let fixture = try LinkFixture()
    try fixture.write(
      #"{"name":"review","displayName":"Review","author":{"name":"Example","url":"https://example.test"}}"#,
      to: "one/.cursor-plugin/plugin.json", base: fixture.project)
    try fixture.write(
      "Review\n", to: "one/commands/review.md", base: fixture.project
    )
    let declaration =
      "version: 1\ncomponents: [{kind: plugin, mode: components, name: review, path: one, source: '.'}]"
    let graph = try fixture.link(declaration)
    #expect(graph.components.contains { $0.key.name == "review" })
  }

}
