import Foundation
import KagomeCore
import Testing

@testable import Components

struct AntigravityRuleTests {
  private let path = "instructions/rule.md"
  private let leaf = "agents-rule-fixture.md"

  @Test func exactByteLimitIncludesDescriptionAndMultibyteExpansion() throws {
    let unit = Data("---\ndescription: Boundary.\n---\n\n# Limit\n\n@[size](content.txt)\n".utf8)
    func render(_ contents: String) throws -> Data {
      try AntigravityRule.render(unit, path: path, leaf: leaf, scope: .user) { requested in
        #expect(requested == "instructions/content.txt")
        return Data(contents.utf8)
      }
    }
    let budget = 24_000 - (try render("").count)
    let contents =
      String(repeating: "界", count: budget / 3)
      + String(repeating: "x", count: budget % 3)
    let output = try render(contents)
    #expect(output.count == 24_000)
    #expect(String(decoding: output, as: UTF8.self).contains(contents))
    #expect {
      try render(contents + "x")
    } throws: { error in
      let message = String(describing: error)
      return message.contains(leaf) && message.contains("24001 UTF-8 bytes")
        && message.contains("limit 24000 bytes")
    }
  }

  @Test func escapesMetadataAndExpandsNestedIncludesRelativeToTheirOwner() throws {
    let unit = Data(
      """
      ---
      description: 'Quoted "description"'
      paths: ["Sources/**/*.swift", "Tests/*.swift"]
      ---
      # Rule

      @[outer](parts/outer.txt)
      """.utf8)
    let parts = [
      "instructions/parts/outer.txt": "first\n@[inner](inner.txt)",
      "instructions/parts/inner.txt": "last",
    ]
    var requested: [String] = []
    let output = try AntigravityRule.render(unit, path: path, leaf: leaf, scope: .project) {
      requested.append($0)
      return Data(try #require(parts[$0]).utf8)
    }
    let text = String(decoding: output, as: UTF8.self)
    #expect(text.contains(#"description: "Quoted \"description\"""#))
    #expect(text.contains(#"globs: "Sources/**/*.swift, Tests/*.swift""#))
    #expect(text.contains("trigger: glob"))
    #expect(text.contains("first\nlast"))
    #expect(requested == ["instructions/parts/outer.txt", "instructions/parts/inner.txt"])
  }

  @Test(arguments: ["@[missing](absent.md)", "@[escape](../../outside.md)", "@[incomplete]("])
  func refusesUnresolvedReferences(_ body: String) throws {
    let unit = Data(("---\ndescription: Rules.\n---\n# Rule\n\n" + body).utf8)
    #expect(throws: CoreError.self) {
      try AntigravityRule.render(unit, path: path, leaf: leaf, scope: .user) { requested in
        throw CoreError.notFound(requested)
      }
    }
  }

  @Test func refusesInvalidUTF8InAnInclude() {
    let unit = Data("---\ndescription: Rules.\n---\n# Rule\n\n@[binary](binary.txt)\n".utf8)
    #expect(throws: CoreError.self) {
      try AntigravityRule.render(unit, path: path, leaf: leaf, scope: .user) { _ in
        Data([0xff])
      }
    }
  }
}
