import Foundation
import StateTestSupport
import Testing

struct FixtureGitTests {
  @Test func initializesOnceAndPreservesNativeGitConfiguration() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    let file = root.appendingPathComponent(".git/config")
    try FixtureGit.initialize(root, branch: "master")
    let config = try Data(contentsOf: file)
    #expect(try FixtureGit.run(root, ["config", "--local", "core.bare"]) == "false")
    #expect(try FixtureGit.run(root, ["config", "--local", "gc.auto"]) == "0")
    #expect(try FixtureGit.run(root, ["config", "--local", "maintenance.auto"]) == "false")
    #expect(try FixtureGit.run(root, ["symbolic-ref", "--short", "HEAD"]) == "master")
    try FixtureGit.initialize(root)
    #expect(try Data(contentsOf: file) == config)
    try Data("fixture".utf8).write(to: root.appendingPathComponent("file"))
    try initGitRepo(root)
    #expect(
      try FixtureGit.run(root, ["log", "-1", "--format=%an %ae %s"])
        == "Fixture fixture@example.invalid initial")
  }
}
