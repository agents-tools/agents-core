import Foundation
import StateTestSupport
import Testing

@testable import KagomeCore

@Suite(.functionalFileSystem) struct AcquisitionCacheTests {
  @Test func inspectionIsReadOnlyAndRootSelectionUsesTheSuppliedHome() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let cache = fixtureCache(root)
    #expect(try cache.inspect().entries.isEmpty)
    #expect(try cache.preview(.clean).candidates.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: cache.root.path))
    #expect(throws: AcquisitionCacheError.invalidAge) { try cache.preview(.prune(days: -1)) }
    let env = RuntimeEnvironment(
      projectDirectory: root, homeDirectory: root.appendingPathComponent("home"),
      environment: ["KAGOME_CACHE_HOME": root.appendingPathComponent("custom").path])
    #expect(
      AcquisitionCache(environment: env).root.path == root.appendingPathComponent("custom").path)
    var fallback = env
    fallback.environment = [:]
    let suffix = "home/.cache/kagome"
    #expect(
      AcquisitionCache(environment: fallback).root.path == root.appendingPathComponent(suffix).path)
  }

  @Test func projectCacheCanBeRecreatedIndependentlyOfState() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    var env = fixtureCache(root).environment
    let store = StateStore(scope: .project, environment: env)
    env.acquisitionCacheRoot = store.cacheDirectory
    let cache = AcquisitionCache(environment: env)
    try store.withLock {}
    let lock = store.stateDirectory.appendingPathComponent("scope.lock")
    let original = try FileSnapshot.read(at: lock)
    for _ in 0..<2 {
      _ = try cache.write(Data("value".utf8), store: .http, key: key("a"), object: "response")
      #expect(try cache.inspect().entries.count == 1)
      #if os(macOS)
        #expect(
          try cache.root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
            == true)
      #endif
      try FileManager.default.removeItem(at: cache.root)
      #expect(try FileSnapshot.read(at: lock) == original)
    }
  }

  @Test func unsafeRootAndSymlinkHazardsNeverTouchExternalData() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let sentinel = root.appendingPathComponent("sentinel")
    try Data("survive".utf8).write(to: sentinel)
    var env = fixtureCache(root).environment
    let protected = root.appendingPathComponent("protected/nested")
    env.protectedAcquisitionPaths = [protected]
    for invalid in [
      URL(fileURLWithPath: "/"), env.homeDirectory, root,
      env.projectDirectory.appendingPathComponent(".agents/.facet/deployed"),
      root.appendingPathComponent("protected"), protected.appendingPathComponent("cache"),
    ] {
      env.acquisitionCacheRoot = invalid
      #expect(throws: AcquisitionCacheError.self) {
        try AcquisitionCache(environment: env).write(
          Data("value".utf8), store: .http, key: key("a"), object: "response")
      }
    }
    let unmarked = root.appendingPathComponent("foreign")
    try FileManager.default.createDirectory(at: unmarked, withIntermediateDirectories: false)
    try Data().write(to: unmarked.appendingPathComponent("foreign-file"))
    env.acquisitionCacheRoot = unmarked
    #expect(throws: AcquisitionCacheError.self) { try AcquisitionCache(environment: env).inspect() }
    #expect(try FileManager.default.contentsOfDirectory(atPath: unmarked.path) == ["foreign-file"])

    let cache = fixtureCache(root)
    try cache.write(Data("value".utf8), store: .http, key: key("b"), object: "response")
    let unauthorized = cache.root.appendingPathComponent("http/" + key("c"))
    try FileManager.default.createSymbolicLink(at: unauthorized, withDestinationURL: sentinel)
    let result = try cache.apply(cache.preview(.clean))
    #expect(result.removed.count == 1)
    #expect(result.failures.map(\.path) == ["http/" + key("c")])
    #expect(try Data(contentsOf: sentinel) == Data("survive".utf8))
    #expect(
      try FileManager.default.destinationOfSymbolicLink(atPath: unauthorized.path) == sentinel.path)
  }

  @Test func pruneSkipsAReusedGroupAndCleanCountsOnlyActualRemovals() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let cache = fixtureCache(root)
    let old = Date(timeIntervalSince1970: 1_000)
    let now = old.addingTimeInterval(40 * 86_400)
    for value in ["a", "b"] {
      try cache.write(Data(value.utf8), store: .git, key: key(value), object: value, now: old)
    }
    try cache.write(
      Data("response".utf8), store: .http, key: key("c"), object: "response", now: old)
    try cache.rememberDeployedBytes(Data("deployed".utf8))
    let preview = try cache.preview(.prune(), now: now)
    #expect(preview.candidates.count == 2)
    #expect(
      try cache.read(.git, key: key("a"), maximumBytes: 8, now: now) { $0.data } == Data("a".utf8))
    let pruned = try cache.apply(preview)
    #expect(pruned.isComplete)
    #expect(pruned.removed.map(\.object) == ["b"])
    #expect(pruned.skipped.map(\.object) == ["a"])
    #expect(pruned.reclaimedBytes == pruned.removed.first?.bytes)
    #expect(
      try cache.preview(.prune(days: 0), now: now.addingTimeInterval(1)).candidates.count == 1)
    let inventory = try cache.inspect()
    #expect(inventory.bytes(in: .git) > 1)
    #expect(inventory.bytes(in: .http) > 8)
    #expect(inventory.bytes(in: .deployed) > 8)
    let cleaned = try cache.apply(cache.preview(.clean))
    #expect(cleaned.reclaimedBytes == inventory.totalBytes)
    #expect(try cache.inspect().totalBytes == 0)
  }

  @Test func rootAndPayloadReplacementInvalidateReviewedEvidence() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let cache = fixtureCache(root)
    try cache.write(Data("one".utf8), store: .git, key: key("a"), object: "one")
    let reviewed = try cache.preview(.clean)
    let file = cache.root.appendingPathComponent("git/" + key("a") + "/bytes")
    try Data("two".utf8).write(to: file)
    let changed = try cache.apply(reviewed)
    #expect(changed.skipped.count == 1)
    #expect(changed.reclaimedBytes == 0)
    try FileManager.default.moveItem(at: cache.root, to: root.appendingPathComponent("old-cache"))
    try cache.write(Data("three".utf8), store: .git, key: key("b"), object: "three")
    #expect(throws: AcquisitionCacheError.rootChanged) { try cache.apply(reviewed) }
    #expect(try cache.inspect().entries.map(\.object) == ["three"])
  }

  @Test func deployedBytesAreRehashedAndColdMissesAreHarmless() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let cache = fixtureCache(root)
    let bytes = Data("expected".utf8)
    let digest = FileHash.sha256Hex(data: bytes)
    #expect(try cache.verifiedDeployedBytes(sha256: digest) == nil)
    try cache.rememberDeployedBytes(bytes)
    #expect(try cache.verifiedDeployedBytes(sha256: digest) == bytes)
    try Data("tampered".utf8).write(
      to: cache.root.appendingPathComponent("http/verified/" + digest + "/bytes"))
    #expect(try cache.verifiedDeployedBytes(sha256: digest) == nil)
    try cache.rememberDeployedBytes(bytes)
    #expect(try cache.verifiedDeployedBytes(sha256: digest) == bytes)
  }

  @Test func unwriteableEntryReportsPartialFailureAndItsTrashCanBeRetried() throws {
    guard geteuid() != 0 else { return }
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let cache = fixtureCache(root)
    try cache.write(Data("first".utf8), store: .git, key: key("a"), object: "one")
    try cache.write(Data("second".utf8), store: .git, key: key("b"), object: "two")
    let trash = cache.root.appendingPathComponent(".trash")
    defer { makeDirectoriesWritable(root) }

    var blockedFirst = false
    let result = try cache.apply(
      cache.preview(.clean),
      afterDetach: {
        guard !blockedFirst else { return }
        blockedFirst = true
        let files = try FileManager.default.contentsOfDirectory(atPath: trash.path)
        let entry = try #require(files.first { $0.hasSuffix(".entry") })
        try FileManager.default.setAttributes(
          [.posixPermissions: 0o500], ofItemAtPath: trash.appendingPathComponent(entry).path)
      })
    #expect(!result.isComplete)
    #expect(result.removed.map(\.object) == ["two"])
    #expect(result.failures.map(\.path) == ["git/" + key("a")])
    let inventory = try cache.inspect()
    let pending = try #require(inventory.entries.first)
    #expect(pending.pendingDisposal)
    #expect(pending.bytes > 0)
    let detached = cache.root.appendingPathComponent(".trash/" + pending.id + ".entry")
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: detached.path)
    let retry = try cache.apply(cache.preview(.clean))
    #expect(retry.isComplete)
    #expect(retry.reclaimedBytes == inventory.totalBytes)
  }

  @Test(.functionalFileSystem)
  func independentReadersAndPublishersCoordinateWithCleanAndRecoverDetachedTrash() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let cache = fixtureCache(root)
    let first = try stateTestProcess(
      root: root, arguments: ["acquisition-publish"], functionalSync: true)
    let second = try stateTestProcess(
      root: root, arguments: ["acquisition-publish"], functionalSync: true)
    defer {
      terminateProcess(first)
      terminateProcess(second)
    }
    try finishProcesses([first, second], root: root)
    #expect(try cache.inspect().entries.count == 1)
    try cache.write(Data("other".utf8), store: .http, key: key("b"), object: "response")

    let reader = try stateTestProcess(
      root: root, arguments: ["acquisition-read", "leased"], functionalSync: true)
    defer { terminateProcess(reader) }
    try ProcessWait.marker(root.appendingPathComponent("ready"), child: reader, root: root)
    try ProcessWait.stopped(reader, root: root, timeout: 10)
    let partial = try cache.apply(cache.preview(.clean))
    #expect(partial.removed.map(\.store) == [.http])
    #expect(partial.failures.map(\.reason) == [AcquisitionCacheError.busy.localizedDescription])
    #expect(kill(reader.processIdentifier, SIGCONT) == 0)
    try finishProcesses([reader], root: root)
    try FileManager.default.removeItem(at: root.appendingPathComponent("ready"))

    let cleaner = try stateTestProcess(
      root: root, arguments: ["acquisition-clean", "detached"], functionalSync: true)
    defer { terminateProcess(cleaner) }
    try ProcessWait.marker(root.appendingPathComponent("ready"), child: cleaner, root: root)
    try ProcessWait.stopped(cleaner, root: root, timeout: 10)
    try ProcessWait.terminate(cleaner)
    let interrupted = try cache.inspect()
    #expect(interrupted.entries.count == 1)
    #expect(interrupted.entries.first?.pendingDisposal == true)
    let retry = try cache.apply(cache.preview(.prune(days: 0)))
    #expect(retry.reclaimedBytes == interrupted.totalBytes)
    #expect(retry.isComplete)
    #expect(try cache.inspect().entries.isEmpty)
  }

  private func fixtureCache(_ root: URL) -> AcquisitionCache {
    AcquisitionCache(
      environment: RuntimeEnvironment(
        projectDirectory: root.appendingPathComponent("project"),
        homeDirectory: root.appendingPathComponent("home"), environment: [:],
        acquisitionCacheRoot: root.appendingPathComponent("shared/cache")))
  }

  private func key(_ letter: String) -> String { String(repeating: letter, count: 64) }
}

extension AcquisitionCacheTests {
  @Test func bundlePublicationVerifiesCopiesAndRetainsNoDeploymentLinks() async throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let cache = fixtureCache(root)
    let source = try DirectoryHandle(at: root).makeDirectory("plugin")
    try source.write("tool", data: Data("run".utf8), mode: 0o755)
    try source.write(".git", data: Data("ignore".utf8))
    try source.link("link", destination: "tool")
    let key = try HostPluginBundleTree.canonicalDigest(at: source.url)
    let input = source.url
    let now = Date(timeIntervalSince1970: 123)
    try await withThrowingTaskGroup(of: String.self) { group in
      for _ in 0..<4 {
        group.addTask {
          try cache.withPublicBundle(at: input, now: now) {
            try HostPluginBundleTree.canonicalDigest(at: $0)
          }
        }
      }
      for try await digest in group { #expect(digest == key) }
    }
    let review = try cache.preview(.prune(days: 1))
    #expect(review.candidates.map(\.id) == [key])
    let owner = try DirectoryHandle(at: cache.root)
    #expect(try owner.info("bundles")!.st_mode & 0o777 == 0o700)
    try cache.withPublicBundle(at: input) { url in
      let tree = try DirectoryHandle(at: url)
      #expect(try tree.info(".git") == nil)
      #expect(try tree.readLink("link") == "tool")
      #expect(try tree.info("tool")!.st_mode & 0o777 == 0o555)
      #expect(try cache.apply(cache.preview(.clean)).failures.count == 1)
      try source.copy("copy", from: tree, named: "tool", readOnlyFiles: true)
    }
    #expect(try cache.apply(review).skipped.count == 1)
    #expect(try cache.apply(cache.preview(.clean)).removed.count == 1)
    #expect(try source.read("copy") == Data("run".utf8))
    #expect(try cache.inspect().entries.isEmpty)
  }

  @Test(arguments: ["../outside", "missing", ".", "link"])
  func bundleRejectsInvalidLinks(_ target: String) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let source = try DirectoryHandle(at: root).makeDirectory("plugin")
    try source.link("link", destination: target)
    #expect(throws: CoreError.self) { try HostPluginBundleTree.canonicalDigest(at: source.url) }
  }
}

extension AcquisitionCacheTests {
  @Test func subpathFreshnessFiltersGitIgnoredAndFinderFiles() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let repo = root.appendingPathComponent("producer")
    try FixtureGit.initialize(repo)
    let bundle = repo.appendingPathComponent("plugins/demo")
    try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
    try Data("node_modules/\n.build/\n".utf8).write(to: repo.appendingPathComponent(".gitignore"))
    let file = bundle.appendingPathComponent("plugin.json")
    try Data("{}".utf8).write(to: file)
    try FixtureGit.run(repo, ["add", "."])
    try FixtureGit.run(repo, ["commit", "-m", "fixture"])
    let digest = try HostPluginBundleTree.canonicalDigest(at: bundle)
    let tree = try #require(try BundleTreeFilter(at: bundle).cleanTree)
    try Data().write(to: repo.appendingPathComponent("outside"))
    for name in ["node_modules", ".build"] {
      let dir = bundle.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
      try Data().write(to: dir.appendingPathComponent("noise"))
    }
    for name in [".DS_Store", "._vendor", "Thumbs.db", "Desktop.ini"] {
      try Data().write(to: bundle.appendingPathComponent(name))
    }
    #expect(try BundleTreeFilter(at: bundle).cleanTree == tree)
    #expect(try HostPluginBundleTree.canonicalDigest(at: bundle) == digest)
    try fixtureCache(root).withPublicBundle(at: bundle) { cached in
      let contents = try FileManager.default.contentsOfDirectory(atPath: cached.path)
      #expect(contents == ["plugin.json"])
    }
    try Data("edited".utf8).write(to: file)
    #expect(try BundleTreeFilter(at: bundle).cleanTree == nil)
    #expect(try HostPluginBundleTree.canonicalDigest(at: bundle) != digest)
  }
}
