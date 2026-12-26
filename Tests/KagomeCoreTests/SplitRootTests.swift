import Foundation
import KagomeManifest
import StateTestSupport
import Testing

@testable import KagomeCore

@Suite(.functionalFileSystem)
struct SplitRootTests {
  @Test func freshCheckoutReadsTheLedgerBeforeCreatingState() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = StateStore(
      scope: .project,
      environment: RuntimeEnvironment(projectDirectory: root, homeDirectory: root, environment: [:])
    )
    try Data("version: 1\n".utf8).write(to: store.declarationURL)
    try ResolvedLedgerCodec.encode(ResolvedLedger(), limits: .standard).write(to: store.resolvedURL)
    #expect(try store.loadLedger() == ResolvedLedger())
    try Data("malformed".utf8).write(to: store.resolvedURL)
    #expect(throws: (any Error).self) { try store.loadLedger() }
    try store.withContentAuditLedger(root: DirectoryHandle(at: root)) { ledger in
      #expect(ledger == nil)
    }
    #expect(!FileManager.default.fileExists(atPath: store.stateDirectory.path))
  }

  @Test func splitPublicationRetainsLocalUndoAcrossCacheEviction() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let env = RuntimeEnvironment(
      projectDirectory: root, homeDirectory: root,
      environment: [
        "KAGOME_CONFIG_HOME": root.appendingPathComponent("config").path,
        "KAGOME_STATE_HOME": root.appendingPathComponent("private/state").path,
        "KAGOME_DATA_HOME": root.appendingPathComponent("data").path,
      ])
    let store = StateStore(scope: .user, environment: env)
    let artifact = try SourceCache(store: store).artifactURL(
      digest: "sha256:" + String(repeating: "a", count: 64))
    let state = CheckoutState(appliedLedger: ResolvedLedger())
    try store.withLock {
      let transaction = FileTransaction(store: store)
      try transaction.replace(store.declarationURL, with: .data(Data("version: 1\n".utf8)))
      try transaction.replace(artifact, with: .data(Data("retained".utf8)))
      try transaction.replace(store.installedStateURL, with: .data(state.encoded()))
      try transaction.commit()
    }
    let link = root.appendingPathComponent("linked")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: artifact)
    try FileManager.default.createDirectory(
      at: store.cacheDirectory, withIntermediateDirectories: true)
    let fault = CoreError.invalidState("interrupted publication")
    try store.withLock {
      let transaction = FileTransaction(store: store) { point in
        if point == TransactionCheckpoint.commitValidated.name {
          let journal = try StateStore.decode(
            Data(contentsOf: store.stateDirectory.appendingPathComponent("transaction.json")),
            as: TransactionJournal.self)
          #expect(journal.version == 2)
          #expect(Set(journal.roots.keys) == ["state", "config", "deployment"])
          #expect(journal.containers.count == 3)
          try FileManager.default.removeItem(at: store.cacheDirectory)
          throw fault
        }
      }
      try transaction.replace(
        store.declarationURL, with: .data(Data("version: 1\n# changed\n".utf8)))
      try transaction.delete(artifact)
      try transaction.delete(store.installedStateURL)
      #expect(throws: fault) { try transaction.commit() }
    }
    #expect(try Data(contentsOf: link) == Data("retained".utf8))
    #expect(try store.readCheckoutState() == state)
    #expect(try Data(contentsOf: store.declarationURL) == Data("version: 1\n".utf8))
    #expect(!FileManager.default.fileExists(atPath: store.cacheDirectory.path))
  }
}
