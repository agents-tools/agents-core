import Crypto
import Foundation

/// A host's logical copy expands internal links. This comparison is not a persisted source hash.
package enum HostPluginBundleTree {
  /// Owns a private logical copy with no links back to the source. The caller removes it.
  package struct Snapshot {
    package let url: URL
    package let digest: Data
    fileprivate let workspace: DirectoryHandle

    package func remove() throws {
      try PrivateSourceRecovery.removeWorkspace(workspace)
    }
  }

  package static func digest(at url: URL, physicalPath: String, filter: BundleTreeFilter? = nil)
    throws -> Data
  {
    try collect(
      at: url, physicalPath: physicalPath, copyingTo: nil,
      filter: filter ?? BundleTreeFilter(at: url))
  }

  package static func installedCopyDigest(
    at url: URL, physicalPath: String, filter: BundleTreeFilter = .init()
  ) throws -> Data {
    try collect(at: url, physicalPath: physicalPath, copyingTo: nil, filter: filter)
  }

  package static func stage(at url: URL, physicalPath: String) throws -> Snapshot {
    let workspace = try PrivateSourceRecovery.makeWorkspace(prefix: "agents-host-plugin-")
    do {
      let destination = try workspace.makeDirectory(url.lastPathComponent, syncParent: false)
      let digest = try collect(
        at: url, physicalPath: physicalPath, copyingTo: destination,
        filter: BundleTreeFilter(at: url))
      return Snapshot(url: destination.url, digest: digest, workspace: workspace)
    } catch {
      try? PrivateSourceRecovery.removeWorkspace(workspace)
      throw error
    }
  }

  private static func collect(
    at url: URL, physicalPath: String, copyingTo destination: DirectoryHandle?,
    filter: BundleTreeFilter
  ) throws -> Data {
    let root = try DirectoryHandle.readDirectory(at: URL(fileURLWithPath: physicalPath))
    let rootSpellings = [physicalPath, url.path]
    var tree = SHA256()
    var active = Set<FileObjectIdentity>()
    var remaining = 100_000

    func collect(_ directories: [DirectoryHandle], into destination: DirectoryHandle?, depth: Int)
      throws
    {
      try Task.checkCancellation()
      let directory = directories.last!
      guard depth <= maximumDepth, let before = try directory.info("."),
        active.insert(FileObjectIdentity(before)).inserted
      else { throw CoreError.unsafePath("Plugin bundle directory cycle or excessive depth.") }
      defer { active.remove(FileObjectIdentity(before)) }

      let names = try directory.names(maximumCount: remaining)
      remaining -= names.count
      for name in names {
        try Task.checkCancellation()
        let prefix = directories.dropFirst().map { $0.url.lastPathComponent + "/" }.joined()
        if filter.excludes(name, prefix: prefix) { continue }
        let entry = try resolve(
          name, from: directories, rootSpellings: rootSpellings, remaining: &remaining,
          filter: filter)
        tree.update(data: Data(name.utf8))
        tree.update(data: Data([0]))
        switch entry {
        case .directory(let child):
          tree.update(data: Data([1]))
          let output = try destination?.makeDirectory(name, syncParent: false)
          try collect(child, into: output, depth: depth + 1)
        case .file(let parent, let referent, let info):
          let executable = info.st_mode & 0o111
          tree.update(data: Data([executable != 0 ? 3 : 2]))
          guard let size = Int(exactly: info.st_size), size >= 0 else {
            throw CoreError.invalidState("Invalid plugin bundle file size.")
          }
          let output = try destination.map {
            try snapshotFile(name, in: $0, executable: executable)
          }
          defer { try? output?.close() }
          var content = SHA256()
          let read = try parent.readChunks(referent, matching: info, maximumBytes: size) {
            try Task.checkCancellation()
            content.update(bufferPointer: $0)
            try output?.write(contentsOf: Data($0))
          }
          guard read == size else {
            throw CoreError.invalidState("Plugin bundle file changed while reading.")
          }
          tree.update(data: Data(content.finalize()))
        }
      }
      guard let after = try directory.info("."), DirectoryHandle.sameGeneration(before, after)
      else { throw CoreError.invalidState("Plugin bundle directory changed while reading.") }
      tree.update(data: Data([0]))
    }

    try collect([root], into: destination, depth: 0)
    return Data(tree.finalize())
  }

  private static func snapshotFile(
    _ name: String, in directory: DirectoryHandle, executable: mode_t
  )
    throws -> FileHandle
  {
    let file = openat(
      directory.descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard file >= 0 else {
      throw FileSystem.posixError(
        errno, at: directory.url.appendingPathComponent(name),
        otherwise: .invalidState("Cannot stage plugin bundle file: \(name)"))
    }
    guard fchmod(file, 0o600 | executable) == 0 else {
      let error = errno
      close(file)
      throw FileSystem.posixError(
        error, at: directory.url.appendingPathComponent(name),
        otherwise: .invalidState("Cannot set staged plugin bundle file permissions: \(name)"))
    }
    return FileHandle(fileDescriptor: file, closeOnDealloc: true)
  }

  private static let maximumDepth = 64

  private enum Entry {
    case directory([DirectoryHandle])
    case file(DirectoryHandle, String, stat)
  }

  static func containedEntry(_ name: String, from parents: [DirectoryHandle], remaining: inout Int)
    throws -> [DirectoryHandle]?
  {
    switch try resolve(
      name, from: parents, rootSpellings: [parents[0].url.path], remaining: &remaining)
    {
    case .file: return nil
    case .directory(let child): return child
    }
  }

  private static func resolve(
    _ name: String, from ancestors: [DirectoryHandle], rootSpellings: [String],
    remaining: inout Int, filter: BundleTreeFilter? = nil
  ) throws -> Entry {
    var directories = ancestors
    var pending = [name]
    var links = 0
    while let component = pending.popLast() {
      if component == "." { continue }
      if component == ".." {
        guard directories.count > 1 else {
          throw CoreError.unsafePath("Plugin bundle link leaves its root.")
        }
        directories.removeLast()
        continue
      }
      if let filter,
        filter.excludes(
          component, prefix: directories.dropFirst().map { $0.url.lastPathComponent + "/" }.joined()
        )
      {
        throw CoreError.unsafePath("Plugin bundle link references an excluded entry.")
      }
      let parent = directories.last!
      guard let info = try parent.info(component) else {
        throw CoreError.unsafePath("Plugin bundle link has a missing referent.")
      }
      switch info.st_mode & S_IFMT {
      case S_IFDIR:
        guard directories.count <= maximumDepth else {
          throw CoreError.unsafePath("Plugin bundle directory depth exceeds its limit.")
        }
        try directories.append(parent.child(component, matching: info))
      case S_IFREG where pending.isEmpty:
        return .file(parent, component, info)
      case S_IFLNK:
        links += 1
        guard links <= 40,
          let path = String(data: try parent.readLinkData(component), encoding: .utf8),
          let after = try parent.info(component), DirectoryHandle.sameGeneration(info, after)
        else { throw CoreError.unsafePath("Plugin bundle link is invalid, cyclic, or changed.") }
        var relative = path.utf8[...]
        if relative.first == UInt8(ascii: "/") {
          guard let root = rootSpellings.first(where: { PathSafety.isContained(path, in: $0) })
          else { throw CoreError.unsafePath("Plugin bundle link leaves its root.") }
          relative = relative.dropFirst(root.utf8.count)
          directories = [ancestors[0]]
        }
        let components = relative.split(separator: UInt8(ascii: "/"))
        guard components.count <= remaining else {
          throw CoreError.unsafePath("Plugin bundle link expansion exceeds the entry limit.")
        }
        remaining -= components.count
        // A trailing slash requires a directory, even when the last component is a link.
        if path.utf8.last == UInt8(ascii: "/") { pending.append(".") }
        pending += components.reversed().map {
          String(decoding: $0, as: UTF8.self)
        }
      default:
        throw CoreError.unsafePath("Plugin bundle contains an unsupported filesystem entry.")
      }
    }
    return .directory(directories)
  }
}

extension HostPluginBundleTree {
  package static func installedDigest(at url: URL) throws -> String {
    try measure(DirectoryHandle(at: url)).digest
  }
  package static func canonicalDigest(at url: URL) throws -> String {
    try measure(DirectoryHandle(at: url), filter: BundleTreeFilter(at: url)).digest
  }

  /// Equal clean Git subtrees supply regular-file identity. Still check the
  /// worktree shape, executable bits, link containment and empty directories.
  package static func matchesCopy(_ source: URL, installed: URL) throws -> Bool {
    let sourceFilter = try BundleTreeFilter(at: source)
    let installedFilter = try BundleTreeFilter(at: installed, searchAncestors: false)
    let clean = sourceFilter.cleanTree != nil && sourceFilter.cleanTree == installedFilter.cleanTree
    let a = try measure(DirectoryHandle(at: source), filter: sourceFilter, gitVerified: clean)
    let b = try measure(DirectoryHandle(at: installed), filter: sourceFilter, gitVerified: clean)
    return a.digest == b.digest
  }

  /// Directory edges include link referents for cycle checks. Only the authored
  /// tree contributes records, so two links to one large file never multiply its size.
  static func measure(
    _ root: DirectoryHandle, filter: BundleTreeFilter = .init(), disposing: Bool = false,
    gitVerified: Bool = false
  )
    throws -> (digest: String, bytes: Int)
  {
    var remaining = 100_000
    var bytes = 0
    var records: [(String, Data)] = []
    var edges: [FileObjectIdentity: [FileObjectIdentity]] = [:]
    func visit(_ parents: [DirectoryHandle], prefix: String) throws {
      let directory = parents.last!
      guard parents.count <= maximumDepth, let before = try directory.info(".") else {
        throw CoreError.unsafePath("Invalid bundle depth or directory.")
      }
      let owner = FileObjectIdentity(before)
      let names = try directory.names(maximumCount: remaining)
      remaining -= names.count
      for name in names {
        try Task.checkCancellation()
        if filter.excludes(name, prefix: prefix) { continue }
        guard let info = try directory.info(name) else { throw CoreError.notFound(name) }
        let path = prefix + name
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
          let child = try directory.child(name, matching: info)
          edges[owner, default: []].append(FileObjectIdentity(info))
          records.append((path, Data([1])))
          try visit(parents + [child], prefix: path + "/")
        case S_IFREG:
          guard let size = Int(exactly: info.st_size), size >= 0, size <= Int.max - bytes else {
            throw CoreError.invalidState("Invalid bundle file size.")
          }
          bytes += size
          if gitVerified {
            records.append(
              (path, Data([info.st_mode & 0o111 == 0 ? 2 : 3]) + Data(String(size).utf8)))
            continue
          }
          var hash = SHA256()
          let read = try directory.readChunks(name, matching: info, maximumBytes: size) {
            try Task.checkCancellation()
            hash.update(bufferPointer: $0)
          }
          guard read == size else { throw CoreError.invalidState("Bundle file changed.") }
          records.append((path, Data([info.st_mode & 0o111 == 0 ? 2 : 3]) + Data(hash.finalize())))
        case S_IFLNK:
          let link = try directory.readLinkData(name)
          if !disposing,
            case .directory(let referent) = try resolve(
              name, from: parents, rootSpellings: [], remaining: &remaining,
              filter: filter)
          {
            edges[owner, default: []].append(try referent.last!.objectIdentity)
          }
          guard let after = try directory.info(name), DirectoryHandle.sameGeneration(info, after)
          else { throw CoreError.invalidState("Bundle link changed.") }
          records.append((path, Data([4]) + link))
        default: throw CoreError.unsafePath("Unsupported bundle entry: " + name)
        }
      }
      guard let after = try directory.info("."), DirectoryHandle.sameGeneration(before, after)
      else { throw CoreError.invalidState("Bundle directory changed.") }
    }
    try visit([root], prefix: "")
    var active = Set<FileObjectIdentity>()
    var checked = Set<FileObjectIdentity>()
    func validate(_ directory: FileObjectIdentity) throws {
      if checked.contains(directory) { return }
      guard active.count < maximumDepth, active.insert(directory).inserted else {
        throw CoreError.unsafePath("Plugin bundle directory cycle or excessive depth.")
      }
      for child in edges[directory] ?? [] { try validate(child) }
      active.remove(directory)
      checked.insert(directory)
    }
    try validate(root.objectIdentity)
    return (FileHash.hashRecords(records), bytes)
  }
}
