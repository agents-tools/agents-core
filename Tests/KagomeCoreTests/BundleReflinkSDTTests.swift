import Foundation
import StateTestSupport
import Testing

@testable import KagomeCore

@Suite(.functionalFileSystem)
struct BundleReflinkSDTTests {
  @Test func directTransactionVerifiesOnlyFilteredBundle() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let project = root.appendingPathComponent("project")
    let source = root.appendingPathComponent("source")
    let home = root.appendingPathComponent("home")
    for directory in [project, source, home] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    for name in ["plugin.json", ".DS_Store", "._meta"] {
      try Data("{}".utf8).write(to: source.appendingPathComponent(name))
    }
    let store = StateStore(
      scope: .project,
      environment: .init(
        projectDirectory: project, homeDirectory: home, environment: [:],
        acquisitionCacheRoot: root.appendingPathComponent("cache")))
    let filter = try BundleTreeFilter(at: source)
    let copy = try HostPluginConfigurationRoute.AntigravityBundleCopy(
      id: "demo", source: source,
      hash: "sha256:" + FileHash.folderHash(source, filter: filter),
      executableFlags: FileHash.executableFlags(source, filter: filter))
    try HostPluginConfigurationRoute.antigravityProject.edit(
      store: store, maximumFileBytes: 1024, antigravityCopy: copy
    ) { _ in nil }
    let installed = try HostPluginConfigurationRoute.plannedAntigravityBundleURL(
      id: "demo", store: store)
    #expect(try FileManager.default.contentsOfDirectory(atPath: installed.path) == ["plugin.json"])
  }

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

  @Test func rawAndFilteredCachesShareOnlyTheSourceProjection() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let repo = root.appendingPathComponent("repo")
    try FixtureGit.initialize(repo)
    let source = repo.appendingPathComponent("plugin")
    let installed = root.appendingPathComponent("cache")
    let files = FileManager.default
    try files.createDirectory(at: source, withIntermediateDirectories: true)
    try Data("cache/\n".utf8).write(to: repo.appendingPathComponent(".gitignore"))
    try Data("good".utf8).write(to: source.appendingPathComponent("cache.txt"))
    try FixtureGit.run(repo, ["add", "."])
    try FixtureGit.run(repo, ["commit", "-m", "fixture"])
    let ignored = source.appendingPathComponent("cache")
    try files.createDirectory(at: ignored, withIntermediateDirectories: true)
    try Data("temp".utf8).write(to: ignored.appendingPathComponent("data"))
    try files.copyItem(at: source, to: installed)
    #expect(try HostPluginBundleTree.matchesCopy(source, installed: installed))
    let snapshot = try HostPluginBundleTree.stage(at: source, physicalPath: source.path)
    defer { try? snapshot.remove() }
    #expect(try HostPluginBundleTree.matchesCopy(source, installed: snapshot.url))
    let sibling = installed.appendingPathComponent("cache.txt")
    try Data("edit".utf8).write(to: sibling)
    #expect(try !HostPluginBundleTree.matchesCopy(source, installed: installed))
    try Data("good".utf8).write(to: sibling)
    try files.removeItem(at: ignored)
    #expect(try !HostPluginBundleTree.matchesCopy(source, installed: installed))
    try files.removeItem(at: installed.appendingPathComponent("cache"))
    #expect(try HostPluginBundleTree.matchesCopy(source, installed: installed))
  }

  @Test func installedCacheIgnoresAncestorGitRules() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let home = root.appendingPathComponent("home")
    try FixtureGit.initialize(home)
    try Data("cache/**/extra\n".utf8).write(to: home.appendingPathComponent(".gitignore"))
    let source = root.appendingPathComponent("source")
    let installed = home.appendingPathComponent("cache/bundle")
    for directory in [source, installed] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try Data("{}".utf8).write(to: directory.appendingPathComponent("plugin.json"))
    }
    try Data("drift".utf8).write(to: installed.appendingPathComponent("extra"))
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
