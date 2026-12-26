import Foundation
import Testing

@testable import KagomeCore

@Suite("Ledger retention")
struct LedgerRetentionTests {
  @Test func completeClosureRetainsNonSkillPins() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = StateStore(scope: .project, environment: RuntimeEnvironment(projectDirectory: root))
    try FileSystem.createDirectory(at: store.stateDirectory)
    let source = "github.com/example/components"
    let pin = String(repeating: "a", count: 40)
    var ledger = ResolvedLedger()
    ledger.sources["group-source"] = LedgerSource(
      kind: .git,
      transport: "https://github.com/example/components.git", revision: pin)
    ledger.groups = [
      LedgerGroup(
        id: 0, source: "group-source", root: ".", name: "empty-export",
        manifestHash: "sha256:" + String(repeating: "c", count: 64), children: [])
    ]
    let references = try RetentionReferences(ledger: ledger, roots: [:])
    #expect(references.requiredGitObjects == [.init(source: source, revision: pin)])
    #expect(references.protectedGitRefs == references.requiredGitObjects)
  }

  @Test func danglingAncestryAndReferencesReject() throws {
    var ledger = ResolvedLedger()
    ledger.sources["child"] = LedgerSource(kind: .local, revision: "x", container: "missing")
    #expect(throws: (any Error).self) { _ = try RetentionReferences(ledger: ledger, roots: [:]) }
    ledger.sources["missing"] = LedgerSource(kind: .local, revision: "x", container: "child")
    #expect(throws: (any Error).self) { try ledger.validate() }
  }
}
