import Foundation

/// Exact content identity. Discovery roots are namespaces within this content, not versions.
package struct SourceSnapshotID: Hashable, Sendable {
  package let source: String
  package let revision: String

  package init(source: String, revision: String) {
    self.source = source
    self.revision = revision
  }
}

/// A borrowed view, valid only while its source session is open. Stable output uses `snapshot`
/// and relative paths. `liveRoot` exists only for actual local authoring sources.
package struct SourceSnapshot {
  package enum Lookup: Equatable {
    case available
    case spellingMiss
    case omittedTarget
  }

  package let snapshot: SourceSnapshotID
  package let pin: SourceRevision?
  package let root: URL
  package let discoveryPath: String
  /// Actual local source root before `discoveryPath`, with its declaring home. Pinned local
  /// sources retain this origin; remote-contained syntax has none. It does not permit editing.
  package let localEnvironment: SourceEnvironment?
  package let liveRoot: URL?
  package let packageIdentity: String
  package let expand: ((String, Bool, Bool, Bool) throws -> Lookup)?

  package init(
    snapshot: SourceSnapshotID, pin: SourceRevision?, root: URL, discoveryPath: String = ".",
    localEnvironment: SourceEnvironment? = nil, liveRoot: URL? = nil,
    packageIdentity: String? = nil, expand: ((String, Bool, Bool, Bool) throws -> Lookup)? = nil
  ) throws {
    self.snapshot = snapshot
    self.packageIdentity = packageIdentity ?? snapshot.source
    self.pin = pin
    self.root = root
    self.discoveryPath = try PathSafety.sanitizeSubpath(discoveryPath)
    self.localEnvironment = localEnvironment
    self.liveRoot = liveRoot
    self.expand = expand
    _ = try directory(requiringContents: false)
  }

  package func directory(requiringContents: Bool = true) throws -> URL {
    if requiringContents { return try resource(discoveryPath, recursive: true, optional: true) }
    return try checkedResource(discoveryPath)
  }

  package func discoveryResource(
    _ path: String, recursive: Bool, followsLinks: Bool = true, optional: Bool = false
  ) throws -> URL {
    let relative =
      discoveryPath == "." ? path : path == "." ? discoveryPath : discoveryPath + "/" + path
    return try resource(
      relative, recursive: recursive, followsLinks: followsLinks, optional: optional)
  }

  /// Both authored spelling and real symlink resolution must remain in the snapshot.
  package func resource(
    _ path: String, recursive: Bool? = nil, followsLinks: Bool = true, optional: Bool = false
  ) throws -> URL {
    let file = try checkedResource(path)
    if path != "." || recursive == true, let expand {
      let safe = try PathSafety.sanitizeSubpath(path)
      switch try expand(safe, recursive ?? true, followsLinks, optional) {
      case .available:
        break
      case .spellingMiss:
        // A byte-exact Git miss can still name an existing file on a folding filesystem.
        var info = stat()
        if lstat(file.path, &info) == 0 {
          throw CoreError.unsafePath("Git input spelling collides with a snapshot entry: " + safe)
        }
      case .omittedTarget:
        // The link can be present while its target remains absent from the snapshot.
        if FileManager.default.fileExists(atPath: file.path) {
          throw CoreError.unsafePath("Git link resolves despite an archive-omitted target: " + safe)
        }
      }
      return try checkedResource(path)
    }
    return file
  }

  private func checkedResource(_ path: String) throws -> URL {
    guard !path.hasPrefix("~") else { throw CoreError.unsafePath("resource must be relative") }
    let file = try PathSafety.resolvedChild(base: root, subpath: path)
    if !PathSafety.isContained(file, in: root) {
      // Git can export a contained link while omitting its target via export-ignore.
      guard let physical = PathSafety.realPath(root.path),
        (try? PathSafety.linkStaysInside(file, root: physical)) == true
      else { throw CoreError.unsafePath("resource escapes its source snapshot: \(path)") }
    }
    return file
  }

  /// Directory resources may contain links below their top-level entry as well.
  package func validateResourceTree(_ directory: URL, filter: BundleTreeFilter? = nil) throws {
    _ = try relativePath(directory)
    guard let real = PathSafety.realPath(root.path),
      let entries = FileManager.default.enumerator(
        at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey])
    else { return }
    for case let entry as URL in entries {
      try Task.checkCancellation()
      if let filter {
        let relative = PathSafety.relativePath(entry.path, to: directory.path)
        if filter.excludes(
          entry.lastPathComponent, prefix: String(relative.dropLast(entry.lastPathComponent.count)))
        {
          entries.skipDescendants()
          continue
        }
      }
      if try entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true,
        try !PathSafety.linkStaysInside(entry, root: real)
      {
        throw CoreError.unsafePath("resource symlink escapes source snapshot")
      }
    }
  }

  package func relativePath(_ url: URL) throws -> String {
    var path = PathSafety.relativePath(url.path, to: root.path)
    // Enumeration can report a dangling link under the physical spelling of the root.
    if path == ".." || path.hasPrefix("../"), let physical = PathSafety.realPath(root.path) {
      let prefix = (physical + "/").utf8
      let spelling = url.path.utf8
      if spelling.starts(with: prefix) {
        path = String(decoding: spelling.dropFirst(prefix.count), as: UTF8.self)
      }
    }
    _ = try checkedResource(path)
    return path
  }
}

/// Stable reconstruction coordinates. Contained sources borrow the enclosing package's exact
/// tree; resource paths remain relative to that tree. No borrowed URL is part of this evidence.
package struct SourceSnapshotEvidence: Equatable, Sendable {
  package let snapshot: SourceSnapshotID
  package let pin: SourceRevision?
  package let source: LockedSource?
  package let container: SourceSnapshotID?
  package var archive: SourceArchiveEvidence? = nil
}
