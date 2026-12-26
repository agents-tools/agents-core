import Foundation
import Testing

@testable import KagomeCore

@Suite("Scope admission aliases", .functionalFileSystem)
struct ScopeAdmissionAliasTests {
  @Test func createsProjectScopeThroughSystemTemporaryAlias() throws {
    #if os(macOS)
      let root = URL(fileURLWithPath: "/private/tmp/" + UUID().uuidString, isDirectory: true)
      let store = StateStore(
        scope: .project,
        environment: RuntimeEnvironment(
          projectDirectory: root, homeDirectory: root, environment: [:]))
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: root) }
      try store.withLock {}
      #expect(FileManager.default.fileExists(atPath: store.stateDirectory.path))
    #endif
  }
}
