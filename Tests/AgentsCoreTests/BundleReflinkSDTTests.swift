import Foundation
import StateTestSupport
import Testing

@testable import AgentsCore

@Suite(.functionalFileSystem)
struct BundleReflinkSDTTests {
  @Test func metadataOnBothSidesDoesNotCauseDrift() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let source = root.appendingPathComponent("source")
    let installed = root.appendingPathComponent("installed")
    for directory in [source, installed] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try Data("{}".utf8).write(to: directory.appendingPathComponent("plugin.json"))
      try Data("finder".utf8).write(to: directory.appendingPathComponent(".DS_Store"))
      try Data("fork".utf8).write(to: directory.appendingPathComponent("._meta"))
    }
    #expect(try HostPluginBundleTree.matchesCopy(source, installed: installed))
    try Data("changed".utf8).write(to: installed.appendingPathComponent("plugin.json"))
    #expect(try !HostPluginBundleTree.matchesCopy(source, installed: installed))
  }

  @Test func gitSubpathCacheOmitsLargeBuildAndGitDirectories() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let repo = root.appendingPathComponent("repo")
    try FixtureGit.initialize(repo)
    let bundle = repo.appendingPathComponent("plugins/demo")
    try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
    for name in ["plugin.json", "one", "two"] {
      try Data(name.utf8).write(to: bundle.appendingPathComponent(name))
    }
    try Data(".build/\n".utf8).write(to: repo.appendingPathComponent(".gitignore"))
    try FixtureGit.run(repo, ["add", "."])
    try FixtureGit.run(repo, ["commit", "-m", "fixture"])
    let build = repo.appendingPathComponent(".build")
    try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
    try Data(repeating: 65, count: 4 * 1024 * 1024).write(to: build.appendingPathComponent("blob"))
    let initial = try HostPluginBundleTree.canonicalDigest(at: bundle)
    let cache = AcquisitionCache(
      environment: RuntimeEnvironment(
        projectDirectory: root, homeDirectory: root.appendingPathComponent("home"),
        environment: [:], acquisitionCacheRoot: root.appendingPathComponent("cache")))
    try cache.withPublicBundle(at: bundle) { cached throws -> Void in
      #expect(
        Set(try FileManager.default.contentsOfDirectory(atPath: cached.path)) == [
          "plugin.json", "one", "two",
        ])
      #expect(!FileManager.default.fileExists(atPath: cached.appendingPathComponent(".build").path))
      #expect(!FileManager.default.fileExists(atPath: cached.appendingPathComponent(".git").path))
      #expect(try HostPluginBundleTree.canonicalDigest(at: cached) == initial)
    }
  }
}
