import Foundation
import KagomeManifest
import StateTestSupport
import Synchronization
import Testing

@testable import KagomeCore

@Suite("State inspection concurrency", .functionalFileSystem)
struct StateInspectionTests {
  @Test(arguments: [false, true])
  func firstWriterInvalidatesAnUnlockedRecoveryDiagnostic(_ callbackThrows: Bool) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = StateStore(
      scope: .project,
      environment: RuntimeEnvironment(
        projectDirectory: root, homeDirectory: root, environment: [:]))
    try FileManager.default.createDirectory(
      at: store.stateDirectory, withIntermediateDirectories: true)
    try Data().write(to: store.stateDirectory.appendingPathComponent("git-refs.pending"))
    var diagnostics = 0
    var reads = 0

    let result = try store.withReadLock(
      onPendingRecovery: {
        diagnostics += 1
        let finished = DispatchSemaphore(value: 0)
        let writer = Mutex<(recovery: Result<Void, any Error>, save: Result<Void, any Error>)?>(nil)
        Thread.detachNewThread {
          let recovery = Result {
            try FunctionalFileSystem.run {
              try store.save(declaration: Declaration(agents: [.cursor]), resolved: ResolvedState())
            }
          }
          let save = Result {
            try FunctionalFileSystem.run {
              try store.save(declaration: Declaration(agents: [.cursor]), resolved: ResolvedState())
            }
          }
          writer.withLock { $0 = (recovery, save) }
          finished.signal()
        }
        try #require(finished.wait(timeout: .now() + .seconds(10)) == .success)
        let outcome = try #require(writer.withLock { $0 })
        #expect(throws: CoreError.transactionRecovered(store.stateDirectory.path)) {
          try outcome.recovery.get()
        }
        try outcome.save.get()
        if callbackThrows { throw CoreError.invalidState("pending inspection") }
        return "pending"
      },
      {
        reads += 1
        let declaration = try store.readDeclaration()
        #expect(declaration.agents == [.cursor])
        return "committed"
      })
    #expect(result == "committed")
    #expect(diagnostics == 1)
    #expect(reads == 1)
  }

  @Test(arguments: ["transaction.json", "transaction.new", "git-refs.pending"], [false, true])
  func recoveryAppearingDuringAnUnlockedReadDiscardsItsResult(_ marker: String, _ bodyThrows: Bool)
    throws
  {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = StateStore(
      scope: .project,
      environment: RuntimeEnvironment(projectDirectory: root, homeDirectory: root, environment: [:])
    )
    var reads = 0
    var pendingState: String?

    let result = try store.withReadLock(
      onPendingRecovery: { "pending" },
      {
        reads += 1
        try FileManager.default.createDirectory(
          at: store.stateDirectory, withIntermediateDirectories: true)
        try Data().write(to: store.stateDirectory.appendingPathComponent(marker))
        pendingState = try FileHash.folderHash(store.stateDirectory)
        if bodyThrows { throw CoreError.invalidState("inconsistent inspection") }
        return "unlocked"
      })
    #expect(result == "pending")
    #expect(reads == 1)
    #expect(try FileHash.folderHash(store.stateDirectory) == pendingState)
  }

}
