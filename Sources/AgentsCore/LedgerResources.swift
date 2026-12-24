import Foundation

/// Resource trees retain empty directories, symlink spellings and executable files separately.
package enum LedgerResources {
  /// The snapshot must have been extracted from the pinned commit when it includes support
  /// outside the resource's hashed tree. The saved hash is compared to the captured bytes.
  package static func captureLockedGit(
    _ resource: LedgerResource, snapshotRoot: URL
  ) throws -> (entries: [LedgerEntry], support: [LedgerEntry], objects: [String: Data]) {
    if resource.support.contains(where: { $0.kind == .symlink })
      || resource.entries.first?.kind == .symlink
    {
      let file = try PathSafety.resolvedChild(base: snapshotRoot, subpath: resource.path)
      let captured = try Self.capture(
        file, embed: true, limits: .standard, sourceRoot: snapshotRoot)
      func coordinates(_ entries: [LedgerEntry]) -> [LedgerEntry] {
        entries.map { original in
          var entry = original
          entry.object = nil
          return entry
        }
      }
      guard captured.hash == resource.hash, coordinates(captured.entries) == resource.entries,
        coordinates(captured.support) == resource.support
      else { throw CoreError.invalidState("locked resource changed: " + resource.path) }
      return (captured.entries, captured.support, captured.objects)
    }
    let root = try DirectoryHandle.readDirectory(at: snapshotRoot)
    var limits = LedgerLimits.standard
    var objects: [String: Data] = [:]
    func capture(
      _ path: String, matching expected: [LedgerEntry], recursive: Bool
    ) throws -> [LedgerEntry] {
      try ledgerPath(path)
      var parent = root
      let name: String
      if path == "." {
        parent = try DirectoryHandle.readDirectory(at: snapshotRoot.deletingLastPathComponent())
        name = snapshotRoot.lastPathComponent
      } else {
        let parts = path.split(separator: "/").map(String.init)
        for part in parts.dropLast() {
          guard let child = try parent.directory(part) else { throw CoreError.notFound(path) }
          parent = child
        }
        name = parts.last!
      }
      let expected = Dictionary(uniqueKeysWithValues: expected.map { ($0.path, $0) })
      let result = try parent.capturePortableTree(name, limits: limits, recursive: recursive) {
        relative in
        guard expected[relative.isEmpty ? "." : relative] != nil else {
          throw CoreError.invalidState("unexpected entry in locked resource: " + path)
        }
      }
      guard expected.count == result.entries.count,
        result.entries.allSatisfy({ entry in
          var recorded = entry
          recorded.object = nil
          return expected[entry.path] == recorded
        })
      else { throw CoreError.invalidState("locked resource shape changed: " + path) }
      for (digest, data) in result.objects where objects[digest] == nil {
        guard data.count <= limits.objectBytes else {
          throw CoreError.invalidState("locked object budget")
        }
        limits.objectBytes -= data.count
        objects[digest] = data
      }
      limits.entries -= result.entries.count
      limits.resourceBytes -= result.entries.reduce(0) { $0 + ($1.byteCount ?? 0) }
      return result.entries
    }
    let entries = try capture(resource.path, matching: resource.entries, recursive: true)
    let digest: String
    if entries.first?.kind == .file {
      digest = entries[0].object!
    } else {
      digest = try "sha256:" + FileHash.portableTreeHash(entries, objects: objects)
    }
    guard digest == resource.hash else {
      throw CoreError.invalidState("locked resource digest changed: " + resource.path)
    }
    var support: [LedgerEntry] = []
    for record in resource.support {
      var expected = record
      expected.path = "."
      var entry = try capture(record.path, matching: [expected], recursive: false)[0]
      entry.path = record.path
      support.append(entry)
    }
    return (entries, support, objects)
  }

  /// A live resource keeps its authored alias for link matching and uses its checked directory
  /// for reads and new links.
  package static func liveEditSource(
    _ resource: LedgerResource, ledger: ResolvedLedger, roots: [String: URL]
  ) throws -> (authored: URL, directory: URL) {
    guard resource.kind == .liveEdit, let location = resource.location,
      let source = ledger.sources[resource.source], source.kind == .local,
      let sourceLocation = source.location
    else { throw CoreError.invalidState("live edit skill needs a recorded local source") }
    let authoredPath = try location.authoredPath(roots: roots)
    let sourceSpelling = try sourceLocation.authoredPath(roots: roots)
    let authored = URL(fileURLWithPath: authoredPath)
    guard let sourcePath = PathSafety.realPath(sourceSpelling),
      let directoryPath = PathSafety.realPath(authoredPath)
    else { throw CoreError.notFound("live edit skill source: \(authored.path)") }
    guard
      sourcePath == "/" || directoryPath.utf8.elementsEqual(sourcePath.utf8)
        || directoryPath.utf8.starts(with: (sourcePath + "/").utf8)
    else {
      throw CoreError.unsafePath(
        "Live edit source \(authored.path) resolves outside its recorded source directory "
          + "\(sourceSpelling). Point the source alias inside that directory and retry.")
    }
    var directory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: directoryPath, isDirectory: &directory),
      directory.boolValue
    else { throw CoreError.notFound("live edit skill source: \(authored.path)") }
    return (authored, URL(fileURLWithPath: directoryPath, isDirectory: true))
  }

  package static func capture(
    _ url: URL, embed: Bool, limits: LedgerLimits, sourceRoot: URL? = nil,
    filter: BundleTreeFilter? = nil
  )
    throws -> (
      entries: [LedgerEntry], support: [LedgerEntry], objects: [String: Data], hash: String,
      flags: [String: Bool]
    )
  {
    var entries: [LedgerEntry] = []
    var objects: [String: Data] = [:]
    var support: [String: LedgerEntry] = [:]
    var visiting = Set<String>()
    var bytes = 0
    var expandedBytes = 0
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
      throw CoreError.notFound("locked resource")
    }
    let selected = url.deletingLastPathComponent().resolvingSymlinksInPath()
      .appendingPathComponent(url.lastPathComponent)
    let root = sourceRoot?.resolvingSymlinksInPath()
    func coordinate(_ path: String) throws -> LedgerEntry? {
      guard let root else { return nil }
      let file = try PathSafety.resolvedChild(base: root, subpath: path)
      var info = stat()
      guard lstat(file.path, &info) == 0 else {
        if errno == ENOENT { return nil }
        throw FileSystem.posixError(
          errno, at: file, otherwise: .unsafePath("cannot inspect support"))
      }
      switch info.st_mode & S_IFMT {
      case S_IFDIR: return .init(path: path, kind: .directory, executable: false)
      case S_IFLNK:
        let link = try FileManager.default.destinationOfSymbolicLink(atPath: file.path)
        return .init(path: path, kind: .symlink, link: link, executable: false)
      case S_IFREG:
        return .init(path: path, kind: .file, executable: info.st_mode & 0o111 != 0)
      default: throw CoreError.invalidState("unsupported locked resource entry at " + path)
      }
    }
    if let sourceRoot, let root, url.path != sourceRoot.path {
      let spelling = PathSafety.relativePath(
        url.deletingLastPathComponent().path, to: sourceRoot.path)
      var visited: [LedgerEntry] = []
      _ = try walkResourcePath(spelling, lookup: coordinate) { entry, throughLink in
        if entry.kind == .symlink || throughLink { visited.append(entry) }
      }
      if visited.contains(where: { $0.kind == .symlink }) {
        for entry in visited {
          let file = try PathSafety.resolvedChild(base: root, subpath: entry.path)
          if !PathSafety.isLexicallyContained(file, in: selected) {
            support[entry.path] = entry
          }
        }
      }
    }
    func collect(_ file: URL, path: String, supporting: Bool = false) throws {
      if supporting {
        if !visiting.insert(path).inserted { return }
        let parts = path.split(separator: "/")
        for count in 1..<parts.count {
          let ancestor = parts.prefix(count).joined(separator: "/")
          if support[ancestor] == nil {
            support[ancestor] = .init(path: ancestor, kind: .directory, executable: false)
          }
        }
      }
      func append(_ entry: LedgerEntry) {
        if supporting { support[entry.path] = entry } else { entries.append(entry) }
      }
      try Task.checkCancellation()
      guard entries.count + support.count < limits.entries else {
        throw CoreError.invalidState("resource entry budget")
      }
      let info = try FileManager.default.attributesOfItem(atPath: file.path)
      let type = info[.type] as? FileAttributeType
      if type == .typeDirectory {
        append(.init(path: path, kind: .directory, executable: false))
        for name in try FileManager.default.contentsOfDirectory(atPath: file.path).sorted() {
          if filter?.excludes(name, prefix: path == "." ? "" : path + "/") == true { continue }
          try collect(
            file.appendingPathComponent(name), path: path == "." ? name : path + "/" + name,
            supporting: supporting)
        }
      } else if type == .typeSymbolicLink {
        let link = try FileManager.default.destinationOfSymbolicLink(atPath: file.path)
        append(.init(path: path, kind: .symlink, link: link, executable: false))
        if let root {
          let spelling = PathSafety.relativePath(file.path, to: root.path)
          let relative = try walkResourcePath(spelling, lookup: coordinate) { entry, throughLink in
            guard entry.kind == .symlink || (entry.kind == .directory && throughLink) else {
              return
            }
            let traversed = try PathSafety.resolvedChild(base: root, subpath: entry.path)
            if !PathSafety.isLexicallyContained(traversed, in: selected) {
              support[entry.path] = support[entry.path] ?? entry
            }
          }
          let resolved = try PathSafety.resolvedChild(base: root, subpath: relative)
          if !PathSafety.isLexicallyContained(resolved, in: selected) {
            try collect(resolved, path: relative, supporting: true)
          }
        }
      } else if type == .typeRegular {
        let size = (info[.size] as? NSNumber)?.intValue ?? 0
        guard size >= 0, size <= limits.resourceBytes - expandedBytes else {
          throw CoreError.invalidState("expanded resource byte budget")
        }
        expandedBytes += size
        let object: String?
        if embed {
          guard size <= limits.objectBytes else {
            throw CoreError.invalidState("resource byte budget")
          }
          let data = try FileSystem.read(at: file)
          guard data.count == size else {
            throw CoreError.invalidState("resource changed during freeze")
          }
          let digest = "sha256:" + FileHash.sha256Hex(data: data)
          if objects[digest] == nil {
            guard size <= limits.objectBytes - bytes else {
              throw CoreError.invalidState("resource aggregate byte budget")
            }
            bytes += size
            objects[digest] = data
          }
          object = digest
        } else {
          object = nil
        }
        append(
          .init(
            path: path, kind: .file, object: object,
            executable: ((info[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o111 != 0,
            byteCount: size))
      } else {
        throw CoreError.invalidState("unsupported locked resource entry")
      }
    }
    try collect(selected, path: ".")
    let hash =
      try "sha256:"
      + (isDirectory.boolValue
        ? FileHash.folderHash(url, filter: filter) : FileHash.sha256Hex(file: url))
    let flags =
      try isDirectory.boolValue
      ? FileHash.executableFlags(url, filter: filter)
      : [
        ".":
          ((FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?
          .intValue ?? 0) & 0o111 != 0
      ]
    return (entries, support.keys.sorted().map { support[$0]! }, objects, hash, flags)
  }

  /// Writes only beneath a caller-owned disposable directory. This is not publication.
  package static func materialize(
    _ resource: LedgerResource, objects: [String: Data], at destination: URL
  ) throws {
    guard resource.kind == .embedded else {
      throw CoreError.invalidState("resource is not embedded")
    }
    let unique = try validatedEntries(resource)
    for entry in unique.values.sorted(by: { $0.path < $1.path }) {
      try Task.checkCancellation()
      let file =
        entry.path == "."
        ? destination
        : try PathSafety.resolvedChild(base: destination, subpath: entry.path)
      switch entry.kind {
      case .directory: try FileSystem.createDirectory(at: file, durable: false)
      case .file:
        guard let id = entry.object, let bytes = objects[id],
          "sha256:" + FileHash.sha256Hex(data: bytes) == id
        else {
          throw CoreError.invalidState("missing or corrupt content object")
        }
        try FileSystem.createDirectory(at: file.deletingLastPathComponent(), durable: false)
        try FileSystem.write(bytes, to: file, durable: false)
        try FileManager.default.setAttributes(
          [.posixPermissions: entry.executable ? 0o755 : 0o644], ofItemAtPath: file.path)
      case .symlink:
        try FileSystem.createDirectory(at: file.deletingLastPathComponent(), durable: false)
        guard let link = entry.link else { throw CoreError.invalidState("missing link") }
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: link)
      }
    }
  }
}
