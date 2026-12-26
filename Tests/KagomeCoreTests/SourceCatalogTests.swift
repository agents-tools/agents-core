import Testing

@testable import KagomeCore

@Suite("Git selection from observed references")
struct SourceCatalogTests {
  @Test func explicitRequirementsChooseFromTheObservedTagsAndRefs() throws {
    let v1 = String(repeating: "1", count: 40)
    let minor = String(repeating: "2", count: 40)
    let v2 = String(repeating: "3", count: 40)
    let head = String(repeating: "4", count: 40)
    var catalog = SourceCatalog(
      tags: ["v1.0.0": v1, "v1.2.0": minor, "v2.0.0": v2],
      references: ["HEAD": head, "refs/heads/selected": minor, v1: v1])

    #expect(try catalog.candidates(requirements: [.revision(v1)]) == [.init(revision: v1)])
    #expect(try catalog.candidates(requirements: [.branch("selected")]) == [.init(revision: minor)])
    #expect(
      try catalog.candidates(requirements: [.exact("1.0.0")])
        == [.init(revision: v1, version: "1.0.0")])
    #expect(
      try catalog.candidates(requirements: [.upToNextMajor(from: "1.0.0")])
        == [.init(revision: minor, version: "1.2.0"), .init(revision: v1, version: "1.0.0")])
    #expect(
      try catalog.candidates(requirements: [.branch("selected"), .exact("1.0.0")]).isEmpty)
    #expect(
      try catalog.candidates(requirements: [nil]).first == .init(revision: v2, version: "2.0.0"))

    catalog.tags = [:]
    #expect(try catalog.candidates(requirements: [nil]) == [.init(revision: head)])
    catalog.references["HEAD"] = minor
    #expect(try catalog.candidates(requirements: [nil]) == [.init(revision: minor)])
    #expect(try catalog.candidates(requirements: [.revision(v1)]) == [.init(revision: v1)])
  }
}
