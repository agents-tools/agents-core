import Foundation
import KagomeCore
import KagomeUpdates
import StateTestSupport
import Testing

@Suite(.functionalFileSystem)
struct IsolatedHomeContractTests {
  @Test func userScopeWritesStayInRedirectedXDGRoots() throws {
    let root = try FixtureDirectory.path(prefix: "isolated-home-")
    let home = root.appendingPathComponent("home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer {
      _ = chmod(home.path, 0o700)
      try? FileManager.default.removeItem(at: root)
    }
    let environment = RuntimeEnvironment(
      projectDirectory: root, homeDirectory: home,
      environment: [
        "XDG_CONFIG_HOME": root.appendingPathComponent("config").path,
        "XDG_DATA_HOME": root.appendingPathComponent("data").path,
        "XDG_STATE_HOME": root.appendingPathComponent("state").path,
        "XDG_CACHE_HOME": root.appendingPathComponent("cache").path,
      ])
    let store = StateStore(scope: .user, environment: environment)
    try FileManager.default.createDirectory(
      at: store.configDirectory, withIntermediateDirectories: true)
    try Data("version: 1\n".utf8).write(to: store.declarationURL)
    try #require(chmod(home.path, 0o555) == 0)
    #expect(try store.loadLedger() == ResolvedLedger())
    let preview = try UpdateOperations.preview(scope: .user, environment: environment)
    _ = try UpdateOperations.withPreparedUpdate(scope: .user, environment: environment) {
      try $0.apply(ifUnchangedFrom: preview.displayedFingerprint)
    }
    #expect(
      FileManager.default.fileExists(
        atPath: store.stateDirectory.appendingPathComponent("scope.lock").path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: home.path).isEmpty)
  }
}
