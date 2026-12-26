import CPlatform
import Foundation
import KagomeManifest
import StateTestSupport
import Testing

@testable import KagomeCore

@Suite("Durable cache publication", .functionalFileSystem)
struct CachePublicationTests {
  @Test(
    arguments: [
      TransactionCheckpoint.copy(
        0, .init(path: TransactionSlot.staged.name(0), step: .directoryCreated)
      ).name,
      TransactionCheckpoint.copy(
        0, .init(path: TransactionSlot.staged.name(0) + "/SKILL.md", step: .entryCopied)
      ).name, TransactionCheckpoint.progress(0, .ready).name,
      TransactionCheckpoint.publication(0, .created).name,
      TransactionCheckpoint.persisted(.committed, .terminal, .renamed).name,
    ])
  func interruptedTreePublicationRecoversAndRetries(_ point: String) throws {
    let fixture = try CacheFixture()
    try interrupt(fixture, kind: "cache-content", point: point)
    let committed = point == TransactionCheckpoint.persisted(.committed, .terminal, .renamed).name
    if committed || point == TransactionCheckpoint.publication(0, .created).name {
      #expect(try FileHash.folderHash(fixture.destination) == fixture.hash)
    } else {
      #expect(try FileSnapshot.read(at: fixture.destination) == nil)
    }
    #expect(throws: CoreError.transactionRecovered(fixture.store.stateDirectory.path)) {
      try fixture.store.withLock {}
    }
    #expect(FileManager.default.fileExists(atPath: fixture.destination.path) == committed)
    #expect(try Data(contentsOf: fixture.store.resolvedURL) == fixture.lockBytes)
    try fixture.publish()
    #expect(try FileHash.folderHash(fixture.destination) == fixture.hash)
    #expect(
      try FileManager.default.contentsOfDirectory(
        atPath: fixture.destination.deletingLastPathComponent().path) == [
          fixture.destination.lastPathComponent
        ])
    #expect(try Data(contentsOf: fixture.store.resolvedURL) == fixture.lockBytes)
  }

  @Test(arguments: [
    TransactionCheckpoint.stage(0, .constructed).name,
    TransactionCheckpoint.progress(0, .ready).name,
    TransactionCheckpoint.publication(0, .created).name,
    TransactionCheckpoint.persisted(.committed, .terminal, .renamed).name,
  ])
  func interruptedArtifactBytesAreNeverPublishedPartially(_ point: String) throws {
    let fixture = try CacheFixture()
    try interrupt(fixture, kind: "cache-bytes", point: point)
    #expect(throws: CoreError.transactionRecovered(fixture.store.stateDirectory.path)) {
      try fixture.store.withLock {}
    }
    let cache = SourceCache(store: fixture.store)
    let payload = try Data(contentsOf: fixture.root.appendingPathComponent("payload"))
    let url = try fixture.store.withLock {
      try cache.storeArtifact(payload, digest: fixture.digest)
    }
    #expect(try Data(contentsOf: url) == payload)
    #expect(try Data(contentsOf: fixture.store.resolvedURL) == fixture.lockBytes)
  }

  @Test func verifiesPrivateCopyBeforePublication() throws {
    let fixture = try CacheFixture()
    let beforeState = try FileSnapshot.read(at: fixture.store.resolvedURL)
    var tampered = false
    let cache = SourceCache(store: fixture.store) { step in
      if step == TransactionCheckpoint.stage(0, .constructed).name {
        let parent = fixture.destination.deletingLastPathComponent()
        for name in try FileManager.default.contentsOfDirectory(atPath: parent.path)
        where name.hasPrefix(".agents-") {
          try Data("tampered".utf8).write(
            to: parent.appendingPathComponent(name).appendingPathComponent(
              TransactionSlot.staged.name(0) + "/injected"))
          tampered = true
        }
      }
    }
    #expect {
      try fixture.store.withLock {
        try cache.materializeArtifact(
          fixture.root.appendingPathComponent("new"), digest: fixture.digest,
          hash: "sha256:" + fixture.hash)
      }
    } throws: { error in
      guard case CoreError.invalidState = error else { return false }
      return true
    }
    #expect(tampered)
    #expect(try FileSnapshot.read(at: fixture.destination) == nil)
    #expect(try FileSnapshot.read(at: fixture.store.resolvedURL) == beforeState)
    #expect(
      try FileManager.default.contentsOfDirectory(
        atPath: fixture.destination.deletingLastPathComponent().path
      ).isEmpty)
    #expect(try Data(contentsOf: fixture.store.resolvedURL) == fixture.lockBytes)
  }

  @Test func verifiesPrivateBytesBeforePublication() throws {
    let fixture = try CacheFixture()
    let beforeState = try FileSnapshot.read(at: fixture.store.resolvedURL)
    let cache = SourceCache(store: fixture.store) { step in
      if step == TransactionCheckpoint.stage(0, .constructed).name {
        let parent = fixture.store.deploymentDirectory.appendingPathComponent("artifacts")
        for name in try FileManager.default.contentsOfDirectory(atPath: parent.path)
        where name.hasPrefix(".agents-") {
          try Data("tampered".utf8).write(
            to: parent.appendingPathComponent(name).appendingPathComponent(
              TransactionSlot.staged.name(0)))
        }
      }
    }
    #expect(throws: CoreError.invalidState("staged content bytes mismatch")) {
      try fixture.store.withLock {
        try cache.storeArtifact(
          Data(contentsOf: fixture.root.appendingPathComponent("payload")), digest: fixture.digest)
      }
    }
    let final = try cache.artifactURL(digest: fixture.digest)
    #expect(try FileSnapshot.read(at: final) == nil)
    #expect(try FileSnapshot.read(at: fixture.store.resolvedURL) == beforeState)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: final.deletingLastPathComponent().path)
        .isEmpty)
  }

  @Test(arguments: [false, true])
  func concurrentCacheCreatorKeepsItsBytesAndInode(_ equalBytes: Bool) throws {
    let fixture = try CacheFixture()
    let beforeState = try FileSnapshot.read(at: fixture.store.resolvedURL)
    let payload = try Data(contentsOf: fixture.root.appendingPathComponent("payload"))
    let final = try SourceCache(store: fixture.store).artifactURL(digest: fixture.digest)
    var external: FileSnapshot?
    let cache = SourceCache(store: fixture.store) { step in
      if step == TransactionCheckpoint.publication(0, .validated).name {
        try (equalBytes ? payload : Data("external cache bytes".utf8)).write(to: final)
        external = try FileSnapshot.read(at: final)
      }
    }
    #expect {
      try fixture.store.withLock { try cache.storeArtifact(payload, digest: fixture.digest) }
    } throws: { error in
      guard case CoreError.invalidState = error else { return false }
      return true
    }
    #expect(external != nil)
    #expect(try FileSnapshot.read(at: final) == external)
    #expect(try FileSnapshot.read(at: fixture.store.resolvedURL) == beforeState)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: final.deletingLastPathComponent().path)
        == [final.lastPathComponent])
  }

  private func interrupt(_ fixture: CacheFixture, kind: String, point: String) throws {
    let child = try stateTestProcess(
      root: fixture.root, arguments: [kind, point], functionalSync: true)
    defer { terminateProcess(child) }
    let marker = fixture.root.appendingPathComponent("ready")
    try ProcessWait.marker(marker, child: child, root: fixture.root)
    terminateProcess(child)
  }
}

private final class CacheFixture {
  let root: URL
  let store: StateStore
  let hash: String
  let digest: String
  let destination: URL
  let lockBytes: Data
  init() throws {
    root = try temporaryDirectory()
    do {
      let tree = root.appendingPathComponent("new")
      try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
      for name in ["SKILL.md", "z-reference.md"] {
        try Data(name.utf8).write(to: tree.appendingPathComponent(name))
      }
      hash = try FileHash.folderHash(tree)
      let payload = Data(repeating: 42, count: 256 * 1024)
      try payload.write(to: root.appendingPathComponent("payload"))
      digest = "sha256:" + FileHash.sha256Hex(data: payload)
      store = StateStore(
        scope: .project,
        environment: RuntimeEnvironment(
          projectDirectory: root, homeDirectory: root.appendingPathComponent("home"),
          environment: [:]))
      let source = "https://example.test"
      let artifact = LockedArtifact(type: .archive, url: source + "/archive.tar.gz", digest: digest)
      destination = store.deploymentDirectory.appendingPathComponent(
        "artifact-content/" + digest.dropFirst(7))
      var ledger = ResolvedLedger()
      ledger.sources["source"] = LedgerSource(kind: .wellKnown, transport: source, revision: digest)
      ledger.resources["resource"] = LedgerResource(
        kind: .artifact, source: "source", path: ".", hash: "sha256:" + hash,
        entries: [.init(path: ".", kind: .directory, executable: false)], artifact: artifact)
      try store.save(declaration: Declaration(), ledger: ledger)
      lockBytes = try Data(contentsOf: store.resolvedURL)
    } catch {
      removeTemporaryDirectory(root)
      throw error
    }
  }
  deinit { removeTemporaryDirectory(root) }

  func publish() throws {
    let cache = SourceCache(store: store)
    try store.withLock {
      _ = try cache.materializeArtifact(
        root.appendingPathComponent("new"), digest: digest, hash: "sha256:" + hash)
    }
  }
}
