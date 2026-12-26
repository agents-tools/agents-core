import CPlatform
import Foundation
import Synchronization
import Testing

@testable import KagomeCore

@Suite("Portable filesystem contracts")
struct DirectoryHandleTests {
  @Test func disposableWorkspaceResolvesOnlyItsTrustedTemporaryBase() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let base = root.appendingPathComponent("temporary")
    let alias = root.appendingPathComponent("temporary-alias")
    let outside = root.appendingPathComponent("outside")
    for directory in [base, outside] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: base)

    let workspace = try FileSystem.withDisposableWorkspace(
      prefix: "kagome-pins-preview-", temporaryBase: alias
    ) { workspace in
      #expect(workspace.deletingLastPathComponent().path == base.resolvingSymlinksInPath().path)
      let content = workspace.appendingPathComponent("subdir/content")
      try FileSystem.createDirectory(at: content.deletingLastPathComponent(), durable: false)
      let bytes = Data("preview".utf8)
      try FileSystem.write(bytes, to: content, durable: false)
      #expect(try Data(contentsOf: content) == bytes)

      let childAlias = workspace.appendingPathComponent("child-alias")
      try FileManager.default.createSymbolicLink(at: childAlias, withDestinationURL: outside)
      #expect(throws: CoreError.self) {
        try FileSystem.createDirectory(at: childAlias.appendingPathComponent("new"), durable: false)
      }
      #expect(throws: CoreError.self) {
        try FileSystem.write(bytes, to: childAlias.appendingPathComponent("new"), durable: false)
      }
      #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
      return workspace
    }
    #expect(!FileManager.default.fileExists(atPath: workspace.path))
  }

  @Test func linkEvidenceHashesRawDestinationBytes() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let link = root.appendingPathComponent("link")
    let bytes = [CChar(bitPattern: 0xff), 0]
    try #require(bytes.withUnsafeBufferPointer { symlink($0.baseAddress!, link.path) } == 0)
    let directory = try DirectoryHandle(at: root)
    #expect(try directory.readLinkData("link") == Data([0xff]))
    let snapshot = try #require(try FileSnapshot.read(at: link))
    #expect(snapshot.digest == FileHash.sha256Hex(data: Data([0xff])))
    #expect(snapshot.digest != FileHash.sha256Hex(data: Data("\u{fffd}".utf8)))
  }

  @Test func enumeratesHiddenUnicodeAndLongNamesAcrossRepeatedReads() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let names = [".hidden", "目录-🌍", String(repeating: "a", count: 255)]
    for name in names { try Data(name.utf8).write(to: root.appendingPathComponent(name)) }
    let directory = try DirectoryHandle(at: root)
    #expect(try directory.names() == names.sorted())
    #expect(try directory.names() == names.sorted())
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == names.sorted())
  }

  @Test func copiesModesAndDanglingLinksWithoutFollowingThem() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let source = root.appendingPathComponent("source")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    let content = Data(repeating: 0xa5, count: 200_000)
    let file = source.appendingPathComponent("executable")
    try content.write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o751], ofItemAtPath: file.path)
    try FileManager.default.createSymbolicLink(
      atPath: source.appendingPathComponent("dangling").path, withDestinationPath: "missing")
    try FileManager.default.createSymbolicLink(
      atPath: source.appendingPathComponent("reference").path, withDestinationPath: "executable")
    let directory = try DirectoryHandle(at: root)
    try directory.copy("copy", from: directory, named: "source")
    let copy = try directory.child("copy")
    #expect(try copy.read("executable") == content)
    let executableInfo = try #require(try copy.info("executable"))
    #expect(executableInfo.st_mode & 0o7777 == 0o751)
    #expect(try copy.readLink("dangling") == "missing")
    #expect(try copy.readLink("reference") == "executable")
    #expect(
      try FileHash.folderHash(root.appendingPathComponent("copy")) == FileHash.folderHash(source))
    let dangling = root.appendingPathComponent("copy/dangling")
    #expect(!FileManager.default.fileExists(atPath: dangling.path))
    #expect(
      try FileManager.default.attributesOfItem(atPath: dangling.path)[.type] as? FileAttributeType
        == .typeSymbolicLink)
    #expect(
      try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        == 0o751)
  }

  @Test func atomicallyExchangesNonemptyDirectories() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    for name in ["first", "second"] {
      let child = root.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
      try Data(name.utf8).write(to: child.appendingPathComponent("content"))
    }
    let directory = try DirectoryHandle(at: root)
    try directory.move("first", to: directory, named: "second", mode: .exchange)
    #expect(try directory.child("first").read("content") == Data("second".utf8))
    #expect(try directory.child("second").read("content") == Data("first".utf8))
  }

  @Test(arguments: ["file", "directory", "link"])
  func exclusiveRenamePreservesConcurrentObjects(_ kind: String) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let directory = try DirectoryHandle(at: root)
    for name in ["staged", "external"] {
      if kind == "directory" {
        try directory.makeDirectory(name)
        try directory.child(name).write("content", data: Data(name.utf8))
      } else if kind == "link" {
        try directory.link(name, destination: name + "-destination")
      } else {
        try directory.write(name, data: Data(name.utf8))
      }
    }
    let staged = try FileSnapshot.read("staged", from: directory)
    let external = try FileSnapshot.read("external", from: directory)
    #expect(throws: CoreError.self) {
      try directory.move("staged", to: directory, named: "external", mode: .exclusive)
    }
    #expect(try FileSnapshot.read("staged", from: directory) == staged)
    #expect(try FileSnapshot.read("external", from: directory) == external)
    try directory.move("staged", to: directory, named: "published", mode: .exclusive)
    #expect(try FileSnapshot.read("published", from: directory) == staged)
    #expect(try directory.info("staged") == nil)
  }

  @Test func directoryAndRegularFileReadsRejectLinks() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let source = root.appendingPathComponent("source")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    try Data("content".utf8).write(to: source.appendingPathComponent("file"))
    let link = root.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
    #expect(throws: CoreError.self) { try DirectoryHandle(at: link) }
    let directory = try DirectoryHandle(at: root)
    #expect(throws: CoreError.self) { try directory.read("link") }
    let linkInfo = try #require(try directory.info("link"))
    #expect(linkInfo.st_mode & S_IFMT == S_IFLNK)
  }

  @Test(arguments: ["directory", "file", "link"])
  func ancestryCreationChecksTheWinnerWithoutChangingIt(_ kind: String) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let target = root.appendingPathComponent("winner")
    let existing = AncestryBox<stat?>(nil)
    var steps: [String] = []
    let result = DirectoryHandle.$ancestryObserver.withValue(
      DirectoryHandle.AncestryObserver(beforeCreate: { descriptor, name in
        #expect(name == "winner")
        switch kind {
        case "directory":
          try #require(mkdirat(descriptor, name, 0o750) == 0)
        case "file":
          let file = openat(descriptor, name, O_CREAT | O_EXCL | O_WRONLY, 0o640)
          try #require(file >= 0)
          close(file)
        default:
          try #require(symlinkat(".", descriptor, name) == 0)
        }
        var info = stat()
        try #require(fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0)
        existing.withLock { $0 = info }
      }),
      operation: {
        Result {
          try DirectoryHandle(at: target, create: true) { steps.append($0.name) }
        }
      })
    if kind == "directory" {
      #expect(
        try result.get().objectIdentity == existing.withLock { $0.map(FileObjectIdentity.init) })
    } else {
      #expect(throws: CoreError.self) { try result.get() }
    }
    let observed = try #require(try DirectoryHandle(at: root).info("winner"))
    #expect(observed.st_mode == existing.withLock { $0?.st_mode })
    #expect(steps.isEmpty)
  }

  #if os(macOS)
    @Test func ancestryFlushesTheOldVolumeBeforeMovingToTheNext() throws {
      let root = try temporaryDirectory().resolvingSymlinksInPath()
      defer { removeTemporaryDirectory(root) }
      let system = try DirectoryHandle(at: URL(fileURLWithPath: "/"))
      let target = try DirectoryHandle(at: root)
      var systemVolume = platform_volume_identity()
      var targetVolume = platform_volume_identity()
      guard platform_apfs_volume(system.descriptor, &systemVolume),
        platform_apfs_volume(target.descriptor, &targetVolume),
        systemVolume.fsid != targetVolume.fsid,
        platform_apfs_single_store(system.descriptor), platform_apfs_single_store(target.descriptor)
      else { return }
      let systemIdentity = try system.objectIdentity
      let lastParentIdentity = try DirectoryHandle(at: root.deletingLastPathComponent())
        .objectIdentity
      let events = AncestryBox<[(DirectoryHandle.AncestryBarrier, FileObjectIdentity, Int32)]>([])
      try DirectoryHandle.$ancestryObserver.withValue(
        DirectoryHandle.AncestryObserver(barrier: { phase, descriptor in
          var attributes = stat()
          guard fstat(descriptor, &attributes) == 0 else { return errno }
          let result =
            phase == .submit ? platform_fsync(descriptor) : platform_full_sync(descriptor)
          let error = result == 0 ? 0 : errno
          events.withLock { $0.append((phase, FileObjectIdentity(attributes), error)) }
          return error
        }),
        operation: {
          _ = try DirectoryHandle(at: root, create: true)
        })
      let trace = events.withLock { $0 }
      let systemSubmission = try #require(
        trace.firstIndex { $0.0 == .submit && $0.1 == systemIdentity })
      let systemFlush = try #require(trace.firstIndex { $0.0 == .flush && $0.1 == systemIdentity })
      let last = try #require(trace.last)
      #expect(systemFlush == systemSubmission + 1)
      #expect(last.0 == .flush && last.1 == lastParentIdentity)
      #expect(trace.filter { $0.0 == .flush }.count == 2)
      #expect(trace.allSatisfy { $0.2 == 0 })
    }

    @Test(arguments: [DirectoryHandle.AncestryBarrier.submit, .flush])
    func ancestryBarrierFailurePreventsAdmission(_ failure: DirectoryHandle.AncestryBarrier) throws
    {
      let root = try temporaryDirectory().resolvingSymlinksInPath()
      defer { removeTemporaryDirectory(root) }
      let parent = try DirectoryHandle(at: root.deletingLastPathComponent())
      guard platform_apfs_single_store(parent.descriptor) else { return }
      let identity = try parent.objectIdentity
      let attempts = AncestryBox<[DirectoryHandle.AncestryBarrier]>([])
      #expect(throws: CoreError.invalidState("cannot sync filesystem entry: \(EIO)")) {
        try DirectoryHandle.$ancestryObserver.withValue(
          DirectoryHandle.AncestryObserver(barrier: { phase, descriptor in
            var attributes = stat()
            guard fstat(descriptor, &attributes) == 0 else { return errno }
            if FileObjectIdentity(attributes) == identity {
              attempts.withLock { $0.append(phase) }
              if phase == failure { return EIO }
            }
            let result =
              phase == .submit ? platform_fsync(descriptor) : platform_full_sync(descriptor)
            return result == 0 ? 0 : errno
          }),
          operation: {
            _ = try DirectoryHandle(at: root, create: true)
          })
      }
      #expect(attempts.withLock { $0 } == (failure == .submit ? [.submit] : [.submit, .flush]))
    }
  #endif
}

private final class AncestryBox<Value: Sendable>: Sendable {
  private let storage: Mutex<Value>

  init(_ value: Value) { storage = Mutex(value) }

  func withLock<Result: Sendable>(_ body: (inout Value) throws -> Result) rethrows -> Result {
    try storage.withLock { try body(&$0) }
  }
}
