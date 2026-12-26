import Foundation
import KagomeManifest
import StateTestSupport
import Testing

@testable import KagomeCore

@Suite(.functionalFileSystem)
struct OpenWorldAndCleanBaselineSDTTests {
  @Test func baselineVersionsAndFullCheckoutReceiptsRoundTrip() throws {
    let ledger = ResolvedLedger()
    #expect(ledger.version == 1)
    #expect(
      try JSONDecoder().decode(ResolvedLedger.self, from: JSONEncoder().encode(ledger)) == ledger)
    #expect(TransactionJournal.currentVersion == 2)
    let dump = try ManifestDump(bytes: Array("version: 1\n".utf8))
    #expect(dump.schemaVersion == 1)
    #expect(dump.manifestVersion == 1)
    var state = CheckoutState(appliedLedger: ledger)
    state.bundles = [
      .init(
        destinationPath: "/bundle", bundleDigest: String(repeating: "a", count: 64),
        registrationPath: "/registry", owners: [.repository, .personal], excluded: true)
    ]
    state.vendorPlugins = [
      .init(
        agent: .codex, id: "review@team", enabled: false, previous: true,
        owners: [.personal, .repository])
    ]
    state.driftedOrphans = [
      .init(
        path: "/orphan", kind: .wholeFile, component: "plugin", name: "review", reason: "edited")
    ]
    let bytes = try state.encoded()
    #expect(try CheckoutState.decode(bytes) == state)
    let json = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    #expect(json["version"] as? Int == 1)
    #expect(json["deploymentOwners"] != nil)
    #expect((json["bundles"] as? [Any])?.count == 1)
    #expect((json["vendorPlugins"] as? [Any])?.count == 1)
    #expect((json["driftedOrphans"] as? [Any])?.count == 1)
  }

  @Test func symmetricIgnoredDirectoriesAndTrackedEdits() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let repo = root.appendingPathComponent("repo")
    try FixtureGit.initialize(repo)
    let source = repo.appendingPathComponent("plugin")
    let fm = FileManager.default
    try fm.createDirectory(
      at: source.appendingPathComponent("generated-keep"), withIntermediateDirectories: true)
    try Data("__pycache__/\ngenerated/\n".utf8).write(to: repo.appendingPathComponent(".gitignore"))
    try Data("a".utf8).write(to: source.appendingPathComponent("tracked"))
    try Data("keep".utf8).write(to: source.appendingPathComponent("generated-keep/file.txt"))
    try FixtureGit.run(repo, ["add", "."])
    try FixtureGit.run(repo, ["commit", "-m", "fixture"])
    for path in ["__pycache__", "nested/generated"] {
      let directory = source.appendingPathComponent(path)
      try fm.createDirectory(at: directory, withIntermediateDirectories: true)
      try Data("ignored".utf8).write(to: directory.appendingPathComponent("cache"))
    }
    let raw = root.appendingPathComponent("raw")
    try fm.copyItem(at: source, to: raw)
    let staged = try HostPluginBundleTree.stage(at: source, physicalPath: source.path)
    defer { try? staged.remove() }
    #expect(try HostPluginBundleTree.matchesCopy(source, installed: raw))
    #expect(try HostPluginBundleTree.matchesCopy(source, installed: staged.url))
    #expect(!fm.fileExists(atPath: staged.url.appendingPathComponent("__pycache__").path))
    #expect(!fm.fileExists(atPath: staged.url.appendingPathComponent("nested/generated").path))
    #expect(
      try Data(contentsOf: staged.url.appendingPathComponent("generated-keep/file.txt"))
        == Data("keep".utf8))
    try Data("b".utf8).write(to: raw.appendingPathComponent("tracked"))
    #expect(try !HostPluginBundleTree.matchesCopy(source, installed: raw))
    try Data("a".utf8).write(to: raw.appendingPathComponent("tracked"))
    try fm.removeItem(at: source.appendingPathComponent("__pycache__"))
    #expect(try !HostPluginBundleTree.matchesCopy(source, installed: raw))
    try fm.removeItem(at: raw.appendingPathComponent("__pycache__"))
    #expect(try HostPluginBundleTree.matchesCopy(source, installed: raw))
  }

  @Test func stagedSnapshotSurvivesMutableSourceEdit() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let source = root.appendingPathComponent("source")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    let file = source.appendingPathComponent("plugin.json")
    try Data("before".utf8).write(to: file)
    let staged = try HostPluginBundleTree.stage(at: source, physicalPath: source.path)
    defer { try? staged.remove() }
    try Data("after!".utf8).write(to: file)
    #expect(
      try Data(contentsOf: staged.url.appendingPathComponent("plugin.json")) == Data("before".utf8))
    #expect(
      try HostPluginBundleTree.digest(at: staged.url, physicalPath: staged.url.path)
        == staged.digest)
  }
}
