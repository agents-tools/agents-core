import Foundation
import StateTestSupport
import Synchronization
import Testing

@testable import KagomeCore

@Suite("Scoped Git archives")
struct ScopedGitArchiveTests {
  @Test(.functionalFileSystem) func expansionKeepsTraversedDirectoriesWithoutTheirChildren() throws
  {
    let fixture = try Repository()
    try fixture.write("observed", "real/file")
    try fixture.write("unrelated", "bridge/omit")
    try FileManager.default.createSymbolicLink(
      atPath: fixture.repo.appendingPathComponent("alias").path,
      withDestinationPath: "bridge/../real")
    try fixture.commit()
    try SourceResolutionSession.withTemporaryRead(store: fixture.store) { session in
      let pin = try #require(try session.candidates(for: fixture.source, requirements: [nil]).first)
      let view = try session.snapshot(fixture.source, at: pin)
      let root = try session.resource(snapshot: view.snapshot, path: ".")
      #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
      let file = try view.resource("alias/file")
      #expect(try String(contentsOf: file, encoding: .utf8) == "observed")
      #expect(
        try FileManager.default.contentsOfDirectory(
          atPath: root.appendingPathComponent("bridge").path
        ).isEmpty)
      let evidence = try LedgerResources.capture(
        file, embed: false, limits: .standard, sourceRoot: root)
      #expect(evidence.support.map(\.path) == ["alias", "bridge", "real"])
      let record = LedgerResource(
        kind: .git, source: "fixture", path: "alias/file", hash: evidence.hash,
        entries: evidence.entries, support: evidence.support)
      #expect(
        try Set(LedgerResources.validatedEntries(record).keys) == [
          ".", "alias", "bridge", "real", "real/file",
        ])
      _ = try view.resource("bridge/omit", recursive: false)
      #expect(try session.resource(snapshot: view.snapshot, path: ".") == root)
      #expect(try String(contentsOf: file, encoding: .utf8) == "observed")
    }
  }

  @Test(.functionalFileSystem)
  func borrowedPinExpandsOrdinarySiblingsAndKeepsOrderedFailures() throws {
    let fixture = try Repository()
    let paths = ["one", "two", "three"]
    for path in paths { try fixture.write(path, "siblings/" + path) }
    try fixture.commit()
    let revision = try fixture.git(["rev-parse", "HEAD"])
    let identity = try fixture.source.identity(environment: fixture.store.environment)
    func pin(_ paths: [String]) -> LedgerGitPin {
      LedgerGitPin(
        key: .init(source: identity, revision: revision), source: fixture.source,
        resources: Dictionary(
          uniqueKeysWithValues: paths.map { path in
            (
              path,
              .init(
                kind: .git, source: identity, path: "siblings/" + path, hash: "",
                entries: [.init(path: ".", kind: .file, executable: false)])
            )
          }))
    }
    try SourceResolutionSession.withTemporaryRead(store: fixture.store) { session in
      let view = try session.snapshot(fixture.source, at: .init(revision: revision), offline: true)
      _ = try view.resource("siblings/one")
      let root = try #require(try session.borrowedGitTree(pin(paths)))
      for path in paths {
        #expect(
          try String(contentsOf: root.appendingPathComponent("siblings/" + path), encoding: .utf8)
            == path)
      }
      #expect {
        _ = try session.borrowedGitTree(pin(["four-missing", "zero-missing"] + paths))
      } throws: { error in
        String(describing: error).contains("siblings/four-missing")
      }
    }
  }

  @Test(.functionalFileSystem)
  func archiveSubstitutionsUseFullOrderAndIgnoreTagAndProducerConfiguration() throws {
    let fixture = try Repository()
    try fixture.write("*.txt export-subst\nignored export-ignore\n", ".gitattributes")
    for path in ["a.txt", "b.txt"] {
      try fixture.write("$Format:%(describe:tags=true)$ $Format:%H$\n", path)
    }
    try fixture.write("not retained", "ignored")
    try fixture.commit()
    try fixture.git(["tag", "-a", "1.0.0", "-m", "one"])
    try fixture.write("*.txt export-ignore\n", ".git/info/attributes")
    try fixture.git(["config", "tar.umask", "0777"])
    try fixture.write("uncommitted", "a.txt")
    let revision = try fixture.git(["rev-parse", "HEAD"])
    let expected: [Data] = try SourceResolutionSession.withTemporaryRead(store: fixture.store) {
      session in
      let view = try session.snapshot(fixture.source, at: .init(revision: revision))
      _ = try view.directory()
      #expect(
        !FileManager.default.fileExists(atPath: view.root.appendingPathComponent("ignored").path))
      return try ["a.txt", "b.txt"].map { try Data(contentsOf: view.resource($0)) }
    }
    try fixture.git(["tag", "-d", "1.0.0"])
    try fixture.git(["tag", "2.0.0"])
    try SourceResolutionSession.withTemporaryRead(store: fixture.store) { session in
      let view = try session.snapshot(fixture.source, at: .init(revision: revision))
      let a = try view.resource("a.txt")
      #expect(try FileManager.default.contentsOfDirectory(atPath: view.root.path) == ["a.txt"])
      let b = try view.resource("b.txt")
      #expect(try [Data(contentsOf: a), Data(contentsOf: b)] == expected)
    }
  }

  @Test(.functionalFileSystem) func substitutesASCIIFormatsInBinaryBlobs() throws {
    let fixture = try Repository()
    try fixture.write("*.bin export-subst\n", ".gitattributes")
    let prefix = Data([0xFF, 0])
    let suffix = Data([0xFE, 0])
    try (prefix + Data("$Format:%H$".utf8) + suffix).write(
      to: fixture.repo.appendingPathComponent("binary.bin"))
    try fixture.commit()
    let revision = try fixture.git(["rev-parse", "HEAD"])
    try SourceResolutionSession.withTemporaryRead(store: fixture.store) { session in
      let view = try session.snapshot(fixture.source, at: .init(revision: revision))
      let archived = try Data(contentsOf: view.resource("binary.bin"))
      #expect(archived == prefix + Data(revision.utf8) + suffix)
    }
  }

  @Test(.functionalFileSystem, arguments: ["+", "-", " "])
  func modifiedDescribeUsesFullArchiveOrder(_ modifier: String) throws {
    let fixture = try Repository()
    try fixture.write("*.txt export-subst\n", ".gitattributes")
    for path in ["a.txt", "b.txt"] {
      try fixture.write("$Format:%\(modifier)(describe:tags=true)$\n", path)
    }
    try fixture.commit()
    try fixture.git(["tag", "visible"])
    let revision = try fixture.git(["rev-parse", "HEAD"])
    let archive = GitTreeArchive(
      repository: fixture.repo, workspace: fixture.root, revision: revision,
      source: fixture.repo.path, lock: nil)
    let full = fixture.root.appendingPathComponent("full")
    let scoped = fixture.root.appendingPathComponent("scoped")
    try archive.extract([.init(path: ".")], into: full)
    try archive.extract([.init(path: "b.txt")], into: scoped)
    let first = try String(contentsOf: full.appendingPathComponent("a.txt"), encoding: .utf8)
    let second = try Data(contentsOf: full.appendingPathComponent("b.txt"))
    #expect(first.contains("visible"))
    #expect(!String(decoding: second, as: UTF8.self).contains("visible"))
    #expect(try Data(contentsOf: scoped.appendingPathComponent("b.txt")) == second)
  }

  @Test(.functionalFileSystem, arguments: ["%G?", "%GK", "%(unknown)", "%+%G?"])
  func contextualSubstitutionRejectsUncoveredSupport(_ format: String) throws {
    let fixture = try Repository()
    try fixture.write("support export-subst\n", ".gitattributes")
    try fixture.write("$Format:\(format)$\n", "support")
    try fixture.commit()
    let revision = try fixture.git(["rev-parse", "HEAD"])
    let archive = GitTreeArchive(
      repository: fixture.repo, workspace: fixture.root, revision: revision,
      source: fixture.repo.path, lock: nil)
    do {
      try archive.extract(
        [.init(path: "support", recursive: false)],
        into: fixture.root.appendingPathComponent("extracted"),
        uncoveredSupport: [Data("support".utf8)])
      Issue.record("Accepted contextual support without a covering hash")
    } catch let error as UnverifiableGitArchive {
      #expect(error.path == "support" && error.revision == revision)
    }
  }

  @Test(.functionalFileSystem) func shortDatesAuthenticateUncoveredSupport() throws {
    let fixture = try Repository()
    try fixture.write("support export-subst\n", ".gitattributes")
    try fixture.write("$Format:%as %cs %%G?$\n", "support")
    try fixture.commit()
    let revision = try fixture.git(["rev-parse", "HEAD"])
    let dates = try fixture.git(["show", "-s", "--format=%as %cs", revision])
    let archive = GitTreeArchive(
      repository: fixture.repo, workspace: fixture.root, revision: revision,
      source: fixture.repo.path, lock: nil)
    let extracted = fixture.root.appendingPathComponent("extracted")
    try archive.extract(
      [.init(path: "support", recursive: false)], into: extracted,
      uncoveredSupport: [Data("support".utf8)])
    #expect(
      try String(contentsOf: extracted.appendingPathComponent("support"), encoding: .utf8)
        == dates + " %G?\n")
  }

  @Test func disposableCopiesPreserveContentsWithoutDurabilityBarriers() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let directory = try DirectoryHandle(at: root)
    let tree = try directory.makeDirectory("origin")
    try tree.write("executable", data: Data("contents".utf8), mode: 0o755)
    let flushes = Mutex(0)
    var scratch: URL?
    try DirectoryHandle.$synchronizationObserver.withValue(
      .init(didSynchronize: { flushes.withLock { $0 += 1 } })
    ) {
      try directory.copy("copy", from: directory, named: "origin", durable: false)
      try FileSystem.withDisposableWorkspace(prefix: "agents-test-disposable-") { workspace in
        scratch = workspace
        let parent = try DirectoryHandle(at: workspace)
        let child = try parent.createPrivateDirectory("nested", durable: false)
        try child.createPrivateFile("exact", durable: false).write(Data("bytes".utf8))
        #expect(try child.read("exact") == Data("bytes".utf8))
        let path = workspace.appendingPathComponent("file-snapshot")
        try FileSystem.createDirectory(at: path, durable: false)
        try FileSystem.write(
          Data("snapshot".utf8), to: path.appendingPathComponent("file"),
          durable: false)
      }
    }
    #expect(flushes.withLock { $0 } == 0)
    #expect(!FileManager.default.fileExists(atPath: try #require(scratch).path))
    #expect(try directory.child("copy").read("executable") == Data("contents".utf8))
    #expect((try directory.child("copy").info("executable")?.st_mode ?? 0) & 0o777 == 0o755)
  }

  @Test(.functionalFileSystem) func optionalSuffixRequiresTheDirectoryLinkToResolveFirst() throws {
    let fixture = try Repository()
    try fixture.write("fixture", "real/file")
    try fixture.write("ignored export-ignore\n", ".gitattributes")
    for (name, target) in [("alias", "real"), ("broken", "absent"), ("ignored", "real")] {
      try FileManager.default.createSymbolicLink(
        atPath: fixture.repo.appendingPathComponent(name).path, withDestinationPath: target)
    }
    try fixture.commit()
    let revision = try fixture.git(["rev-parse", "HEAD"])
    try SourceResolutionSession.withTemporaryRead(store: fixture.store) { session in
      let view = try session.snapshot(fixture.source, at: .init(revision: revision))
      let absent = try view.resource("alias/missing", recursive: false, optional: true)
      #expect(!FileManager.default.fileExists(atPath: absent.path))
      #expect(throws: CoreError.self) {
        _ = try view.resource("broken/missing", recursive: false, optional: true)
      }
      _ = try view.directory()
      #expect(throws: CoreError.unsafePath("Git input is a link: ignored")) {
        _ = try view.resource("ignored", recursive: false, followsLinks: false, optional: true)
      }
      let missing = try view.resource("real/missing", optional: true)
      #expect(!FileManager.default.fileExists(atPath: missing.path))
    }
  }

  @Test(.functionalFileSystem, arguments: [false, true])
  func excludedAncestorsDoNotHideBrokenLinks(_ warm: Bool) throws {
    let fixture = try Repository()
    try fixture.write("ignored export-ignore\n", ".gitattributes")
    try fixture.write("present", "real")
    let ignored = fixture.repo.appendingPathComponent("ignored")
    try FileManager.default.createDirectory(at: ignored, withIntermediateDirectories: false)
    for (link, target) in [("rule", "../real"), ("dangling", "../missing")] {
      try FileManager.default.createSymbolicLink(
        atPath: ignored.appendingPathComponent(link).path, withDestinationPath: target)
    }
    try fixture.commit()
    let revision = try fixture.git(["rev-parse", "HEAD"])
    try SourceResolutionSession.withTemporaryRead(store: fixture.store) { session in
      let view = try session.snapshot(fixture.source, at: .init(revision: revision))
      if warm {
        _ = try view.directory()
        #expect(
          !FileManager.default.fileExists(atPath: view.root.appendingPathComponent("ignored").path))
      }
      #expect(throws: CoreError.unsafePath("Git input is a link: ignored/rule")) {
        _ = try view.resource("ignored/rule", recursive: false, followsLinks: false, optional: true)
      }
      #expect(throws: CoreError.self) {
        _ = try view.resource("ignored/dangling", recursive: false, optional: true)
      }
    }
  }

  @Test(.functionalFileSystem) func cachedLookupTestsExactSpellingBeforeSymlinkPolicy() throws {
    let fixture = try Repository()
    try fixture.write("file", "original")
    try FileManager.default.createSymbolicLink(
      atPath: fixture.repo.appendingPathComponent("Link").path, withDestinationPath: "original")
    try fixture.commit()
    let revision = try fixture.git(["rev-parse", "HEAD"])
    try SourceResolutionSession.withTemporaryRead(store: fixture.store) { session in
      let view = try session.snapshot(fixture.source, at: .init(revision: revision))
      for followsLinks in [false, true] {
        let absent = try view.resource(
          "link", recursive: false, followsLinks: followsLinks, optional: true)
        #expect(!FileManager.default.fileExists(atPath: absent.path))
      }
      _ = try view.directory()
      let exact = try view.resource("Link")
      #expect(try Data(contentsOf: exact) == Data("file".utf8))
      for miss in ["link", "LINK"] {
        let aliasesExact = FileManager.default.fileExists(
          atPath: view.root.appendingPathComponent(miss).path)
        for followsLinks in [false, true] {
          if aliasesExact {
            #expect(
              throws: CoreError.unsafePath(
                "Git input spelling collides with a snapshot entry: " + miss)
            ) {
              _ = try view.resource(
                miss, recursive: false, followsLinks: followsLinks, optional: true)
            }
          } else {
            let absent = try view.resource(
              miss, recursive: false, followsLinks: followsLinks, optional: true)
            #expect(!FileManager.default.fileExists(atPath: absent.path))
          }
        }
      }
      #expect(throws: CoreError.unsafePath("Git input is a link: Link")) {
        _ = try view.resource("Link", recursive: false, followsLinks: false, optional: true)
      }
    }
  }

  @Test(.functionalFileSystem, arguments: [false, true])
  func structuralDirectoriesAndGitlinksKeepTheirCommittedKinds(_ warm: Bool) throws {
    let fixture = try Repository()
    try fixture.write("docs export-ignore\n", ".gitattributes")
    try fixture.write("hidden", "docs/file")
    try fixture.commit()
    let linkedCommit = try fixture.git(["rev-parse", "HEAD"])
    try fixture.git(["update-index", "--add", "--cacheinfo", "160000,\(linkedCommit),submodule"])
    try fixture.git(["commit", "-m", "add gitlink"])
    let revision = try fixture.git(["rev-parse", "HEAD"])
    try SourceResolutionSession.withTemporaryRead(store: fixture.store) { session in
      let view = try session.snapshot(fixture.source, at: .init(revision: revision))
      if warm {
        let root = try view.directory()
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("docs").path))
        #expect(
          try FileManager.default.contentsOfDirectory(
            atPath: root.appendingPathComponent("submodule").path
          ).isEmpty)
      }
      let docs = try view.resource("docs", recursive: false, optional: true)
      #expect(try FileManager.default.contentsOfDirectory(atPath: docs.path).isEmpty)
      #expect(
        throws: CoreError.invalidState(
          "Git commit \(revision) at submodule: path traverses a non-directory"
        )
      ) {
        _ = try view.resource("submodule/missing", recursive: false, optional: true)
      }
    }
  }

  @Test func disposableBareMatchesGitInitAttributeBehavior() throws {
    let fixture = try Repository()
    try fixture.write("README export-subst\n", ".gitattributes")
    try fixture.write("$Format:%H$\n", "readme")
    try fixture.commit()
    let revision = try fixture.git(["rev-parse", "HEAD"])
    let baseline = fixture.root.appendingPathComponent("baseline")
    try fixture.git([
      "-c", "gc.auto=0", "-c", "maintenance.auto=false", "init", "--bare", "--template=",
      "--initial-branch=unborn", baseline.path,
    ])
    let objects = try GitObjectDirectory(repository: fixture.repo)
    try Data((objects.objects.path + "\n").utf8).write(
      to: baseline.appendingPathComponent("objects/info/alternates"))
    let tar = fixture.root.appendingPathComponent("baseline.tar")
    let expected = fixture.root.appendingPathComponent("expected")
    try FileManager.default.createDirectory(at: expected, withIntermediateDirectories: false)
    try fixture.git(["-C", baseline.path, "archive", "--output=" + tar.path, revision])
    try ProcessRunner.unpackGitArchive(tar, into: expected)
    let bytes = try Data(contentsOf: expected.appendingPathComponent("readme"))

    let flushes = Mutex(0)
    let generated = try DirectoryHandle.$synchronizationObserver.withValue(
      .init(didSynchronize: { flushes.withLock { $0 += 1 } })
    ) {
      try objects.borrow(in: fixture.root, named: "generated")
    }
    #expect(flushes.withLock { $0 } == 0)
    for setting in ["core.ignorecase", "core.precomposeunicode"] {
      let args = ["config", "--get", setting]
      #expect(
        try ProcessRunner.isolatedGit(args, in: baseline).stdout
          == ProcessRunner.isolatedGit(args, in: generated).stdout)
    }
    let cache = SourceCache(store: fixture.store)
    for historical in [false, true] {
      try cache.withGitSelection(
        fixture.source, revision: revision, selections: [.init(path: "readme")],
        offline: true, historical: historical
      ) { tree in
        let actual = try Data(contentsOf: tree.appendingPathComponent("readme"))
        #expect(actual == bytes)
      }
    }
  }

  @Test(.functionalFileSystem, arguments: [false, true])
  func narrowArchiveReadsBesideAnUnavailableTree(_ recursive: Bool) throws {
    let fixture = try Repository()
    try fixture.write("$Format:%H %T$\n", "selected/manifest")
    try fixture.write("retained sibling within the selected tree", "selected/other")
    try fixture.write("manifest export-subst\nother export-ignore\n", "selected/.gitattributes")
    try fixture.write("unavailable", "unrelated/child")
    try fixture.commit()
    let revision = try fixture.git(["rev-parse", "HEAD"])
    let tree = try fixture.git(["rev-parse", "HEAD^{tree}"])
    let missing = try fixture.git(["rev-parse", "HEAD:unrelated"])
    let objects = try GitObjectDirectory(repository: fixture.repo)
    try FileManager.default.removeItem(
      at: objects.objects.appendingPathComponent(String(missing.prefix(2)))
        .appendingPathComponent(String(missing.dropFirst(2))))
    #expect(throws: CoreError.self) { try fixture.git(["ls-tree", "-r", revision]) }
    let path = recursive ? "selected" : "selected/manifest"
    try SourceCache(store: fixture.store).withGitSelection(
      fixture.source, revision: revision, selections: [.init(path: path, recursive: recursive)],
      offline: true
    ) { archive in
      let bytes = try String(
        contentsOf: archive.appendingPathComponent("selected/manifest"), encoding: .utf8)
      #expect(bytes == "\(revision) \(tree)\n")
      #expect(
        !FileManager.default.fileExists(
          atPath: archive.appendingPathComponent("selected/other").path))
      #expect(
        !FileManager.default.fileExists(atPath: archive.appendingPathComponent("unrelated").path))
    }
  }

  @Test(.functionalFileSystem, arguments: [false, true])
  func ordinaryRootSelectionIncludesEmptyCommits(_ empty: Bool) throws {
    let fixture = try Repository()
    if !empty { try fixture.write("contents", "file") }
    try fixture.git(["add", "."])
    try fixture.git(["commit", "--allow-empty", "-m", "fixture"])
    let revision = try fixture.git(["rev-parse", "HEAD"])
    try SourceResolutionSession.withTemporaryRead(store: fixture.store) { session in
      let view = try session.snapshot(fixture.source, at: .init(revision: revision))
      let root = try view.directory()
      #expect(
        try FileManager.default.contentsOfDirectory(atPath: root.path) == (empty ? [] : ["file"]))
    }
  }

  @Test(.functionalFileSystem, arguments: [false, true])
  func advertisedTagObjectNeedsCommitTypeEvidence(_ tagFirst: Bool) throws {
    let fixture = try Repository()
    try fixture.write("contents", "file")
    try fixture.commit()
    try fixture.git(["-c", "tag.gpgsign=false", "tag", "-a", "release", "-m", "release"])
    let commit = try fixture.git(["rev-parse", "HEAD"])
    let tag = try fixture.git(["rev-parse", "release"])
    let custom = "refs/custom/release"
    try fixture.git(["update-ref", custom, tag])
    try SourceResolutionSession.withTemporaryRead(store: fixture.store) { session in
      for requirement in tagFirst ? [tag, custom] : [custom, tag] {
        if requirement == tag {
          let pins = try session.candidates(for: fixture.source, requirements: [.revision(tag)])
          #expect(pins.map(\.revision) == [commit])
        } else {
          #expect(throws: CoreError.self) {
            _ = try session.candidates(for: fixture.source, requirements: [.revision(custom)])
          }
        }
      }
    }
  }

  @Test(.functionalFileSystem) func packedBranchCanBackASymlinkHEAD() throws {
    let fixture = try Repository()
    try fixture.write("contents", "file")
    try fixture.commit()
    let bare = fixture.root.appendingPathComponent("bare")
    try fixture.git([
      "clone", "--bare", "--config", "maintenance.auto=false", "--config", "gc.auto=0",
      "--", fixture.repo.path, bare.path,
    ])
    try fixture.git(["-C", bare.path, "pack-refs", "--all", "--prune"])
    let head = bare.appendingPathComponent("HEAD")
    try FileManager.default.removeItem(at: head)
    try FileManager.default.createSymbolicLink(
      atPath: head.path, withDestinationPath: "refs/heads/main")
    #expect(!FileManager.default.fileExists(atPath: head.path))
    #expect(try SourceCache.isLocalRepository(bare))
  }

  @Test(.functionalFileSystem) func newlineBearingObjectDirectorySurvivesBorrowing() throws {
    let fixture = try Repository(name: "producer\n")
    try fixture.write("contents", "file")
    try fixture.commit()
    let revision = try fixture.git(["rev-parse", "HEAD"])
    try SourceCache(store: fixture.store).withGitSelection(
      fixture.source, revision: revision, selections: [.init(path: "file")], offline: true
    ) { archive in
      let bytes = try Data(contentsOf: archive.appendingPathComponent("file"))
      #expect(bytes == Data("contents".utf8))
    }
  }

  @Test(.functionalFileSystem, arguments: [false, true])
  func tarSelectionConsumesPAXSizeAcrossReadBoundaries(_ global: Bool) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    func header(_ name: String, size: Int, type: UInt8 = 48) -> Data {
      var bytes = Data(count: 512)
      bytes.replaceSubrange(0..<name.utf8.count, with: name.utf8)
      let octal = String(size, radix: 8).utf8
      bytes.replaceSubrange(124..<(124 + octal.count), with: octal)
      bytes[156] = type
      return bytes
    }
    func pad(_ data: Data) -> Data {
      data + Data(count: (512 - data.count % 512) % 512)
    }
    let count = 3 * 65_536 + 3
    let first = Data("15 size=\(count)\n".utf8)
    let next = Data("9 size=3\n".utf8)
    let firstPAX =
      header("PaxHeaders/skip", size: first.count, type: global ? 103 : 120) + pad(first)
    let selectedPAX = header("PaxHeaders/keep", size: next.count, type: 120) + pad(next)
    let selected = selectedPAX + header("keep", size: 0) + pad(Data("yes".utf8))
    let end = Data(count: 1024)
    let tar = root.appendingPathComponent("input.tar")
    let output = root.appendingPathComponent("output.tar")
    let omitted = firstPAX + header("skip", size: 0) + pad(Data(repeating: 42, count: count))
    try (omitted + selected + end).write(to: tar)
    let stream = try FileHandle(forReadingFrom: tar)
    defer { try? stream.close() }
    let kept = try GitTarSelection.copy(from: stream, to: output, keeping: [Data("keep".utf8)])
    #expect(kept == [Data("keep".utf8)])
    #expect(try Data(contentsOf: output) == (global ? firstPAX : Data()) + selected + end)
  }

  @Test(.functionalFileSystem) func localAdvertisementOmitsHiddenTagsAndRefExpressions() throws {
    let fixture = try Repository()
    try fixture.write("first", "value")
    try fixture.commit()
    try fixture.git(["tag", "-a", "1.1.0", "-m", "public"])
    let publicCommit = try fixture.git(["rev-parse", "HEAD"])
    try fixture.write("private", "value")
    try fixture.commit()
    let privateCommit = try fixture.git(["rev-parse", "HEAD"])
    try fixture.git(["tag", "1.9.0"])
    try fixture.git(["update-ref", "refs/heads/private", "HEAD"])
    try fixture.git(["reset", "--hard", publicCommit])
    try fixture.git(["update-ref", "refs/remotes/origin/main", publicCommit])
    try fixture.git(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"])
    let bare = fixture.root.appendingPathComponent("bare")
    try fixture.git([
      "clone", "--mirror", "--no-local", "--config", "maintenance.auto=false", "--config",
      "gc.auto=0", "--", fixture.repo.path, bare.path,
    ])
    try fixture.git(["config", "--add", "uploadpack.hideRefs", "refs/heads/private"])
    try fixture.git(["config", "--add", "uploadpack.hideRefs", "refs/tags/1.9.0"])
    try fixture.git(["-C", bare.path, "config", "--add", "uploadpack.hideRefs", "refs/tags/1.9.0"])
    var constrained = fixture.source
    constrained.requirement = .upToNextMajor(from: "1.0.0")
    #expect(
      try SourceCache(store: fixture.store).inspectRevision(constrained)
        == SourceRevision(revision: publicCommit, version: "1.1.0"))
    constrained.location = bare.path
    #expect(
      try SourceCache(store: fixture.store).inspectRevision(constrained)
        == SourceRevision(revision: publicCommit, version: "1.1.0"))
    try SourceResolutionSession.withTemporaryRead(store: fixture.store) { session in
      let pins = try session.candidates(
        for: fixture.source, requirements: [.upToNextMajor(from: "1.0.0")])
      #expect(pins.map(\.revision) == [publicCommit])
      #expect(pins.map(\.version) == ["1.1.0"])
      let peeled = try session.candidates(
        for: fixture.source, requirements: [.revision("1.1.0^{commit}")])
      #expect(peeled.map(\.revision) == [publicCommit])
      let remoteHead = try session.candidates(
        for: fixture.source, requirements: [.revision("refs/remotes/origin/HEAD^{commit}")])
      #expect(remoteHead.map(\.revision) == [publicCommit])
      let hidden = try session.candidates(
        for: fixture.source, requirements: [.revision("private^{commit}")])
      #expect(hidden.isEmpty)
      #expect(throws: CoreError.self) {
        _ = try session.candidates(for: fixture.source, requirements: [.revision(privateCommit)])
      }
      #expect(!FileManager.default.fileExists(atPath: fixture.store.cacheDirectory.path))
    }
  }

  @Test(.functionalFileSystem) func sha256PinsUseTheProducerObjectFormat() throws {
    let fixture = try Repository(format: "sha256")
    try fixture.write("sha256", "file")
    try fixture.commit()
    try SourceResolutionSession.withTemporaryRead(store: fixture.store) { session in
      let pin = try #require(try session.candidates(for: fixture.source, requirements: [nil]).first)
      #expect(pin.revision.count == 64)
      let view = try session.snapshot(fixture.source, at: pin)
      #expect(try String(contentsOf: view.resource("file"), encoding: .utf8) == "sha256")
    }
  }

  @Test(.functionalFileSystem) func packedTagsRetainCaseDistinctNames() throws {
    let fixture = try Repository()
    try fixture.write("first", "value")
    try fixture.commit()
    let first = try fixture.git(["rev-parse", "HEAD"])
    try fixture.write("second", "value")
    try fixture.commit()
    let second = try fixture.git(["rev-parse", "HEAD"])
    try fixture.write(
      "# pack-refs with: sorted\n\(second) refs/tags/1.2.0\n"
        + "\(first) refs/tags/Release\n\(second) refs/tags/release\n",
      ".git/packed-refs")
    try SourceResolutionSession.withTemporaryRead(store: fixture.store) { session in
      let visible = try session.candidates(
        for: fixture.source, requirements: [.upToNextMajor(from: "1.0.0")])
      #expect(visible == [.init(revision: second, version: "1.2.0")])
      for (tag, revision) in [("Release", first), ("release", second)] {
        let selection = try session.candidates(
          for: fixture.source, requirements: [.revision(tag + "^{commit}")])
        #expect(selection.map(\.revision) == [revision])
      }
    }
  }

  @Test(.functionalFileSystem) func fallbackExpressionIgnoresInheritedURLRewrite() throws {
    let fixture = try Repository()
    try fixture.write("original", "value")
    try fixture.commit()
    let revision = try fixture.git(["rev-parse", "HEAD"])
    let redirected = fixture.root.appendingPathComponent("unadmitted").path
    let child = try stateTestProcess(
      root: fixture.root,
      arguments: ["inspect-local-expression", String(revision.prefix(12))], functionalSync: true,
      environment: [
        "GIT_CONFIG_COUNT": "1",
        "GIT_CONFIG_KEY_0": "url.\(redirected).insteadOf",
        "GIT_CONFIG_VALUE_0": fixture.repo.path,
      ])
    defer { terminateProcess(child) }
    try ProcessWait.exit(child, root: fixture.root)
    #expect(child.terminationStatus == 0)
    #expect(
      try String(
        contentsOf: fixture.root.appendingPathComponent("selected-revision"), encoding: .utf8)
        == revision)
  }

  @Test func retentionSyncsTwoRevisionsUnderOneObjectBarrier() throws {
    let fixture = try Repository()
    try fixture.write("first", "file")
    try fixture.commit()
    let first = try fixture.git(["rev-parse", "HEAD"])
    try fixture.write("second", "file")
    try fixture.commit()
    let second = try fixture.git(["rev-parse", "HEAD"])
    var ledger = ResolvedLedger()
    for revision in [first, second] {
      ledger.sources[revision] = .init(
        kind: .local, location: .init(kind: .absolute, path: fixture.repo.path), revision: revision)
    }
    let references = try RetentionReferences(ledger: ledger, roots: [:])
    var events: [String] = []
    let cache = SourceCache(store: fixture.store, checkpoint: { events.append($0) })
    try cache.retain(references: references)
    #expect(events.filter { $0.hasSuffix(".git.objects.synced") }.count == 1)
    #expect(events.filter { $0.hasSuffix(".updated") }.count == 2)
    let identity = try fixture.source.identity(environment: fixture.store.environment)
    let mirror = cache.mirrorURL(sourceID: identity)
    for revision in [first, second] {
      let ref = "refs/kagome-pins/" + revision
      let retained = try ProcessRunner.isolatedGit(["rev-parse", "--verify", ref], in: mirror)
      #expect(retained.stdout.trimmingCharacters(in: .newlines) == revision)
    }
  }

  @Test(.functionalFileSystem, arguments: ["missing", "escape", "cycle"])
  func requiredLinksReportFailure(_ kind: String) throws {
    let fixture = try Repository()
    try fixture.write("fixture", "file")
    let link = fixture.repo.appendingPathComponent("alias")
    let target =
      switch kind {
      case "escape": "../outside"
      case "cycle": "alias"
      default: "missing"
      }
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target)
    try fixture.commit()
    let revision = try fixture.git(["rev-parse", "HEAD"])
    try SourceResolutionSession.withTemporaryRead(store: fixture.store) { session in
      let view = try session.snapshot(fixture.source, at: .init(revision: revision))
      let absent = try view.resource("absent", recursive: true, optional: true)
      #expect(!FileManager.default.fileExists(atPath: absent.path))
      #expect(throws: CoreError.self) { try view.resource("alias/file") }
    }
  }

  @Test(.functionalFileSystem) func authoringCoordinatesPreserveFilesystemOrder() throws {
    let root = URL(fileURLWithPath: "/workspace", isDirectory: true)
    let relative = LedgerLocation(
      kind: .authoringRelative, root: "project", path: "base/./alias/../edit")
    #expect(try relative.authoredPath(roots: ["project": root]) == "/workspace/base/alias/../edit")
    #expect(relative.appendingAuthoredPath(".") == relative)
    let absolute = LedgerLocation(kind: .absolute, path: "/workspace//base/.")
    #expect(try absolute.authoredPath(roots: [:]) == "/workspace/base")
    #expect(absolute.appendingAuthoredPath("nested").path == "/workspace/base/nested")
  }
}

private final class Repository {
  let root: URL
  let repo: URL
  let store: StateStore
  var source: SourceDeclaration { .init(kind: .local, location: repo.path) }

  init(format: String = "sha1", name: String = "producer") throws {
    root = try temporaryDirectory()
    repo = root.appendingPathComponent(name)
    store = StateStore(scope: .project, environment: RuntimeEnvironment(projectDirectory: root))
    do {
      try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: false)
      try git(["init", "--initial-branch=main", "--object-format=" + format])
      try git(["config", "user.name", "Fixture"])
      try git(["config", "user.email", "fixture@example.invalid"])
      try git(["config", "maintenance.auto", "false"])
      try git(["config", "gc.auto", "0"])
    } catch {
      removeTemporaryDirectory(root)
      throw error
    }
  }

  deinit { removeTemporaryDirectory(root) }

  func write(_ text: String, _ path: String) throws {
    let file = repo.appendingPathComponent(path)
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: file)
  }

  func commit() throws {
    try git(["add", "."])
    try git(["commit", "-m", "fixture"])
  }

  @discardableResult
  func git(_ args: [String]) throws -> String {
    try ProcessRunner.run(
      "/usr/bin/env", arguments: ["git", "-C", repo.path, "-c", "commit.gpgsign=false"] + args
    ).stdout.trimmingCharacters(in: .newlines)
  }
}
