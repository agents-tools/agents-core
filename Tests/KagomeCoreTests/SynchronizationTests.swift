import Foundation
import StateTestSupport
import Synchronization
import Testing

@testable import KagomeCore

@Suite("Filesystem descriptor barriers")
struct SynchronizationTests {
  enum Event: Equatable, Sendable {
    case descriptor(mode_t, mode_t)
    case success
  }

  @Test(arguments: [true, false])
  func metadataCompletesOnPinnedObjectsBeforeBarrier(_ durable: Bool) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let directory = try DirectoryHandle(at: root)
    let source = try directory.createPrivateDirectory("source")
    let bytes = Data("source".utf8)
    try source.write("file", data: bytes, mode: 0o751)
    try source.link("dangling", destination: "../missing")
    try source.link("link", destination: "../decoy")
    let decoy = Data("referent".utf8)
    try directory.write("decoy", data: decoy, mode: 0o644)
    let decoyURL = root.appendingPathComponent("decoy")
    let decoyBefore = try FileSnapshot.read(at: decoyURL)
    let events = Mutex<[Event]>([])
    try DirectoryHandle.$synchronizationObserver.withValue(
      .init(
        barrier: { fd in
          var info = stat()
          guard fstat(fd, &info) == 0 else { return errno }
          events.withLock { $0.append(.descriptor(info.st_mode & S_IFMT, info.st_mode & 0o7777)) }
          return 0
        },
        didSynchronize: { events.withLock { $0.append(.success) } })
    ) {
      #expect(!DirectoryHandle.usesStrictSynchronization)
      try directory.copy("copy", from: directory, named: "source", durable: durable)
    }
    let copy = try directory.child("copy")
    #expect(try copy.read("file") == bytes)
    #expect(try copy.info("file").map { $0.st_mode & 0o7777 } == 0o751)
    #expect(try copy.readLink("link") == "../decoy")
    #expect(try copy.readLink("dangling") == "../missing")
    #expect(try FileSnapshot.read(at: decoyURL) == decoyBefore)

    let parentMode = try #require(try directory.info(".")).st_mode & 0o7777
    let links: [Event]
    #if os(macOS)
      let linkInfo = try #require(try source.info("link"))
      let danglingInfo = try #require(try source.info("dangling"))
      links = [
        .descriptor(S_IFLNK, danglingInfo.st_mode & 0o7777),
        .descriptor(S_IFLNK, linkInfo.st_mode & 0o7777),
      ]
    #else
      links = []
    #endif
    let expected: [Event] =
      links + [
        .descriptor(S_IFREG, 0o751), .success,
        .descriptor(S_IFDIR, 0o700), .success, .descriptor(S_IFDIR, parentMode), .success,
      ]
    let observed = events.withLock { $0 }
    if durable {
      // The directory enumeration order is unspecified, but both child types precede the parents.
      #expect(observed.suffix(4).elementsEqual(expected.suffix(4)))
      #expect(observed.filter { $0 == .success }.count == 3)
      #expect(
        observed.filter {
          if case .descriptor = $0 { return true }
          return false
        }.count == expected.count - 3)
      for event in links + [.descriptor(S_IFREG, 0o751)] { #expect(observed.contains(event)) }
    } else {
      #expect(observed.isEmpty)
    }
  }

  @Test(arguments: [false, true])
  func privateFileBarrierPrecedesTheObservedParent(_ failFile: Bool) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let directory = try DirectoryHandle(at: root)
    let file = try directory.createPrivateFile("private")
    let events = Mutex<[String]>([])
    let parentFD = directory.descriptor
    let bytes = Data("private bytes".utf8)
    try DirectoryHandle.$synchronizationObserver.withValue(
      .init(
        barrier: { fd in
          let parent = fd == parentFD
          events.withLock { $0.append(parent ? "parent" : "private") }
          return failFile && !parent ? EIO : 0
        }, didSynchronize: { events.withLock { $0.append("observed") } })
    ) { () throws -> Void in
      if failFile {
        #expect(throws: CoreError.invalidState("cannot synchronize private file")) {
          try file.write(bytes)
        }
      } else {
        try file.write(bytes)
      }
    }
    #expect(events.withLock { $0 } == (failFile ? ["private"] : ["private", "parent", "observed"]))
    #expect(try directory.read("private") == bytes)
  }

  @Test(arguments: [false, true])
  func journalBarrierFailureRecoversTheVisibleGeneration(_ failParent: Bool) throws {
    let fixture = try PublicationFixture(.fileReplace)
    let outcome = TransactionOutcome()
    let armed = Mutex(false)
    let committed = TransactionCheckpoint.persisted(.committed, .terminal, .renamed).name
    let journalScope = fixture.store
    try journalScope.withLock { () throws -> Void in
      let transaction = FileTransaction(store: journalScope, outcome: outcome) { point in
        if point == (failParent ? committed : TransactionCheckpoint.commitValidated.name) {
          armed.withLock { $0 = true }
        }
      }
      try transaction.replace(fixture.target, with: .data(Data("new target".utf8)))
      DirectoryHandle.$synchronizationObserver.withValue(
        .init(barrier: { descriptor in
          var info = stat()
          guard fstat(descriptor, &info) == 0 else { return errno }
          return armed.withLock { armed in
            guard armed, (info.st_mode & S_IFMT == S_IFDIR) == failParent else { return 0 }
            armed = false
            return EIO
          }
        })
      ) {
        #expect(throws: CoreError.invalidState("cannot sync filesystem entry: \(EIO)")) {
          try transaction.commit()
        }
      }
    }
    #expect(outcome.disposition == (failParent ? .committed : .unchanged))
    #expect(!outcome.recoveryPending)
    let restarted = try fixture.launch("publication-recover", at: "never")
    defer { terminateProcess(restarted) }
    try ProcessWait.exit(restarted, root: fixture.root)
    #expect(restarted.terminationStatus == 0)
    #expect(try fixture.result("recovery-result") == "clean")
    #expect(
      try String(contentsOf: fixture.target, encoding: .utf8)
        == (failParent ? "new target" : "preimage"))
    try fixture.expectClean()
  }
}
