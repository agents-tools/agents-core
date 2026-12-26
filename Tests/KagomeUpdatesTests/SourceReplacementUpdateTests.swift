import Foundation
import KagomeCore
import KagomeManifest
import KagomeUpdates
import StateTestSupport
import Testing

@Suite(.functionalFileSystem)
struct SourceReplacementUpdateTests {
  @Test func sourceReplacementPreviewApplyAndStaleReadUseCapturedDocument() throws {
    let f = try UpdateFixture()
    try f.store.save(
      declaration: Declaration(
        sources: ["original": .init(kind: .local, location: f.repo.path)],
        components: [
          .skills(
            source: "original", .init(select: .names(["demo"]), agents: [.claudeCode], mode: .copy))
        ]), ledger: .init())
    _ = try f.apply()
    let snapshot = try UpdateOperations.inspect(environment: f.environment)
    let doc = try #require(snapshot.document)
    let source = try #require(doc.node(at: "/sources/0"))
    let request = ExecutionIntent.edit(
      .edits(
        [
          .replaceSource(
            source, with: .init(name: "renamed", source: .init(kind: .local, location: f.repo.path))
          )
        ], expectedDeclarationDigest: doc.digest))
    let before = try Data(contentsOf: f.store.declarationURL)
    let preview = try UpdateOperations.preview(request, environment: f.environment)
    #expect(try Data(contentsOf: f.store.declarationURL) == before)
    _ = try UpdateOperations.withPreparedUpdate(request, environment: f.environment) {
      #expect($0.report.displayedFingerprint == preview.displayedFingerprint)
      return try $0.apply(ifUnchangedFrom: preview.displayedFingerprint)
    }
    let cold = try UpdateOperations.inspect(environment: f.environment)
    #expect(cold.deployments.allSatisfy { $0.status == .current })
    let declaration = try f.store.loadDeclaration()
    #expect(declaration.sources["original"] == nil && declaration.sources["renamed"] != nil)
    #expect(throws: (any Error).self) {
      try UpdateOperations.preview(request, environment: f.environment)
    }
    let refreshed = try #require(cold.document)
    let replacement = try #require(refreshed.node(at: "/sources/0"))
    let nextRequest = ExecutionIntent.edit(
      .edits(
        [
          .replaceSource(
            replacement,
            with: .init(name: "final", source: .init(kind: .local, location: f.repo.path)))
        ], expectedDeclarationDigest: refreshed.digest))
    _ = try UpdateOperations.preview(nextRequest, environment: f.environment)
    let external = Data("# external edit\n".utf8) + Data(refreshed.bytes)
    try external.write(to: f.store.declarationURL)
    #expect(throws: (any Error).self) {
      try UpdateOperations.withPreparedUpdate(nextRequest, environment: f.environment) { _ in
        Issue.record("Changed source document must reject replacement before publication")
      }
    }
    #expect(try Data(contentsOf: f.store.declarationURL) == external)
  }
}
