import Foundation

public enum PathSafety {
  package static func sanitizeSubpath(_ subpath: String) throws -> String {
    let normalized = subpath.replacingOccurrences(of: "\\", with: "/")
    if normalized.contains("\0") {
      throw CoreError.unsafePath("subpath contains null byte: \(subpath)")
    }
    if normalized.isEmpty || normalized == "." {
      return "."
    }
    if normalized.hasPrefix("/")
      || normalized.range(of: #"^[A-Za-z]:/"#, options: .regularExpression) != nil
    {
      throw CoreError.unsafePath("subpath must be relative: \(subpath)")
    }
    let segments = normalized.split(separator: "/", omittingEmptySubsequences: true).map(
      String.init)
    for segment in segments where segment == ".." {
      throw CoreError.unsafePath("subpath contains path traversal segment: \(subpath)")
    }
    let safe = segments.filter { $0 != "." }.joined(separator: "/")
    return safe.isEmpty ? "." : safe
  }

  package static func isSubpathSafe(base: URL, subpath: String) -> Bool {
    let normalized = subpath.replacingOccurrences(of: "\\", with: "/")
    let target = base.appendingPathComponent(normalized).standardizedFileURL
    return isLexicallyContained(target, in: base)
  }

  package static func resolvedChild(base: URL, subpath: String) throws -> URL {
    let safe = try sanitizeSubpath(subpath)
    let target = safe == "." ? base : base.appendingPathComponent(safe)
    guard isLexicallyContained(target, in: base) else {
      throw CoreError.unsafePath("\(subpath) escapes \(base.path)")
    }
    return target
  }

  /// A managed link may name the authored location or the physical location emitted at
  /// installation. Relative destinations are interpreted from the link's physical parent.
  package static func matchesSymbolicLink(at link: URL, destination: URL) -> Bool {
    guard let spelling = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)
    else { return false }
    let parent = link.deletingLastPathComponent().resolvingSymlinksInPath()
    let observed = URL(fileURLWithPath: spelling, relativeTo: parent).standardizedFileURL.path
    let authored = destination.standardizedFileURL.path
    let physical = destination.resolvingSymlinksInPath().path
    guard
      observed.utf8.elementsEqual(authored.utf8)
        || observed.utf8.elementsEqual(physical.utf8)
    else { return false }
    // Normalizing ".." in the spelling alone can hide an intermediate directory link.
    if let expected = realPath(destination.path) {
      return realPath(link.path).map { $0.utf8.elementsEqual(expected.utf8) } ?? false
    }
    return realPath(link.path) == nil
  }

  /// Whether the symbolic link at `link` stays inside the real directory `root` wherever that
  /// tree is placed. Its destination is resolved from the link's directory as the kernel does,
  /// byte by byte and following links inside `root`. An absolute destination, a step above `root`
  /// and a link loop leave it. Resolution may stop at a missing entry, since the kernel cannot pass
  /// it, but only when no `..` follows: another filesystem may look the name up differently, as
  /// another entry of the same directory, which is itself checked.
  package static func linkStaysInside(_ link: URL, root: String) throws -> Bool {
    guard let directory = realPath(link.deletingLastPathComponent().path),
      directory.utf8.elementsEqual(root.utf8) || directory.utf8.starts(with: (root + "/").utf8)
    else { return false }
    let relative = directory.utf8.dropFirst(min(root.utf8.count + 1, directory.utf8.count))
    var current = components(String(decoding: relative, as: UTF8.self)).compactMap { $0 }
    var pending = try components(FileManager.default.destinationOfSymbolicLink(atPath: link.path))
    var expansions = 0
    func isParent(_ component: String?) -> Bool { component?.utf8.elementsEqual("..".utf8) == true }
    while !pending.isEmpty {
      guard let next = pending.removeFirst() else { return false }
      if next.utf8.elementsEqual(".".utf8) { continue }
      if isParent(next) {
        guard current.popLast() != nil else { return false }
        continue
      }
      let path = ([root] + current + [next]).joined(separator: "/")
      if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: path) {
        expansions += 1
        guard expansions <= 32 else { return false }
        pending = components(destination) + pending
        continue
      }
      guard FileManager.default.fileExists(atPath: path) else {
        return !pending.contains { $0 == nil || isParent($0) }
      }
      current.append(next)
    }
    return true
  }

  /// A copied subtree keeps only relative links that stay inside it, dangling ones included.
  package static func validateCopyLinks(_ source: URL) throws {
    let files = FileManager.default
    guard let root = realPath(source.path) else { throw CoreError.notFound(source.path) }
    var directory: ObjCBool = false
    guard files.fileExists(atPath: root, isDirectory: &directory), directory.boolValue else {
      return
    }
    var traversalError: (any Error)?
    guard
      let entries = files.enumerator(
        at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.isSymbolicLinkKey],
        errorHandler: { _, error in
          traversalError = error
          return false
        })
    else { throw CoreError.unsafePath("Cannot enumerate copied subtree: \(root)") }
    for case let entry as URL in entries
    where try entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
      entries.skipDescendants()
      guard try linkStaysInside(entry, root: root) else {
        throw CoreError.unsafePath("copy symlink escapes installed subtree: \(entry.path)")
      }
    }
    if let traversalError { throw traversalError }
  }

  /// A path's components split at `/` bytes, so no Unicode grapheme hides a separator; an
  /// absolute path yields a single nil.
  private static func components(_ path: String) -> [String?] {
    guard path.utf8.first != UInt8(ascii: "/") else { return [nil] }
    return path.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }
  }

  /// The path as the kernel resolves it for a reader, or nil when it does not exist.
  package static func realPath(_ path: String) -> String? {
    guard let real = realpath(path, nil) else { return nil }
    defer { free(real) }
    return String(cString: real)
  }

  package static func isContained(_ target: URL, in base: URL) -> Bool {
    guard let child = canonicalPath(target.path), let root = canonicalPath(base.path) else {
      return false
    }
    return isContained(child, in: root)
  }

  /// Compare authored coordinates or directory entries without following the final link.
  package static func isLexicallyContained(_ target: URL, in base: URL) -> Bool {
    isContained(target.standardized.path, in: base.standardized.path)
  }

  /// Compares resolved path spellings without a Foundation URL round trip.
  package static func isContained(_ targetPath: String, in basePath: String) -> Bool {
    let prefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
    return targetPath.utf8.elementsEqual(basePath.utf8) || targetPath.utf8.starts(with: prefix.utf8)
  }

  public static func sanitizeName(_ name: String) -> String {
    let lowercased = name.lowercased()
    let replaced = lowercased.replacingOccurrences(
      of: #"[^a-z0-9._]+"#,
      with: "-",
      options: .regularExpression
    )
    let trimmed = replaced.trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
    let limited = String(trimmed.prefix(255))
    return limited.isEmpty ? "unnamed-skill" : limited
  }

  package static func relativePath(_ path: String, to base: String) -> String {
    let pathComponents = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
    let baseComponents = URL(fileURLWithPath: base).standardizedFileURL.pathComponents
    var index = 0
    while index < pathComponents.count, index < baseComponents.count,
      pathComponents[index].utf8.elementsEqual(baseComponents[index].utf8)
    {
      index += 1
    }
    let up = Array(repeating: "..", count: max(0, baseComponents.count - index))
    let down = pathComponents.dropFirst(index)
    let components = up + down
    return components.isEmpty ? "." : components.joined(separator: "/")
  }
}

extension PathSafety {
  /// Resolve the longest existing prefix as the kernel does. Only absent entries can
  /// extend it. A dangling symlink, inaccessible ancestor or unresolved parent step fails.
  package static func canonicalPath(_ path: String) -> String? {
    guard let (physical, suffix) = resolvedPrefix(path) else { return nil }
    return suffix.reduce(physical) { $0 + ($0 == "/" ? "" : "/") + $1 }
  }

  static func resolvedPrefix(_ path: String) -> (String, [String])? {
    guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
    var prefix = path.utf8[...]
    while true {
      let candidate = String(decoding: prefix, as: UTF8.self)
      if let physical = realPath(candidate) {
        let suffix = path.utf8.dropFirst(prefix.count).split(separator: UInt8(ascii: "/"))
        return (physical, suffix.map { String(decoding: $0, as: UTF8.self) })
      }
      var info = stat()
      guard lstat(candidate, &info) != 0, errno == ENOENT, prefix.count > 1,
        let slash = prefix.lastIndex(of: UInt8(ascii: "/"))
      else { return nil }
      let name = prefix[prefix.index(after: slash)...]
      guard !name.elementsEqual("..".utf8), !name.elementsEqual(".".utf8) else { return nil }
      prefix = prefix[..<(slash == prefix.startIndex ? prefix.index(after: slash) : slash)]
    }
  }

  static func resolvedDirectoryBoundary(_ directory: URL) throws -> URL {
    guard let physical = canonicalPath(directory.path) else {
      throw CoreError.unsafePath("cannot resolve registered loader boundary")
    }
    return URL(fileURLWithPath: physical, isDirectory: true)
  }
}
