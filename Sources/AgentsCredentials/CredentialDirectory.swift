import CPlatform
import Foundation

final class CredentialDirectory {
  static let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

  let fd: Int32
  let info: stat

  init(_ fd: Int32) throws {
    guard fd >= 0 else { throw CredentialError.unsafeFilesystemItem }
    var info = stat()
    guard fstat(fd, &info) == 0 else {
      close(fd)
      throw CredentialError.unsafeFilesystemItem
    }
    self.fd = fd
    self.info = info
  }

  convenience init(_ path: String) throws {
    try self.init(open(path, Self.flags))
  }

  private convenience init(at parent: Int32, name: UnsafePointer<CChar>, matching info: stat)
    throws
  {
    try self.init(openat(parent, name, Self.flags))
    guard Self.sameItem(self.info, info) else { throw CredentialError.unsafeFilesystemItem }
  }

  deinit { close(fd) }

  static func sameItem(_ lhs: stat, _ rhs: stat) -> Bool {
    lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
  }

  func item(_ name: String, follow: Bool = false) throws -> stat? {
    try name.withCString { try item($0, follow: follow) }
  }

  private func item(_ name: UnsafePointer<CChar>, follow: Bool = false) throws -> stat? {
    var info = stat()
    if fstatat(fd, name, &info, follow ? 0 : AT_SYMLINK_NOFOLLOW) == 0 { return info }
    let code = errno
    if code == ENOENT { return nil }
    throw CredentialError.filesystem(operation: "inspect a directory entry", code: code)
  }

  func directory(_ name: String) throws -> CredentialDirectory? {
    guard let info = try item(name) else { return nil }
    return try name.withCString { try CredentialDirectory(at: fd, name: $0, matching: info) }
  }

  func providerContainer(_ name: String, privateOnly: Bool = false) throws -> CredentialDirectory? {
    guard let directory = try directory(name) else { return nil }
    try CredentialPaths.validate(directory.info, type: S_IFDIR)
    let mode = directory.info.st_mode & 0o7777
    guard mode == 0o700 || (!privateOnly && mode == 0o755) else {
      throw CredentialError.unsafeFilesystemItem
    }
    return directory
  }

  func createProviderContainer(_ name: String, privateOnly: Bool = false) throws
    -> CredentialDirectory
  {
    if mkdirat(fd, name, 0o700) != 0, errno != EEXIST {
      throw CredentialError.filesystem(operation: "create a provider directory", code: errno)
    }
    guard let directory = try providerContainer(name, privateOnly: privateOnly) else {
      throw CredentialError.unsafeFilesystemItem
    }
    return directory
  }

  func contains(_ other: CredentialDirectory) throws -> Bool {
    var contains = false
    guard platform_directory_contains(fd, other.fd, &contains) == 0 else {
      throw CredentialError.unsafeFilesystemItem
    }
    return contains
  }

  // A fresh directory description gives each scan its own iteration position.
  private func scan(_ visit: (UnsafePointer<CChar>) throws -> Bool) throws {
    let descriptor = openat(fd, ".", Self.flags)
    guard descriptor >= 0 else {
      throw CredentialError.filesystem(operation: "open a directory scan", code: errno)
    }
    guard let stream = fdopendir(descriptor) else {
      let code = errno
      close(descriptor)
      throw CredentialError.filesystem(operation: "open a directory scan", code: code)
    }
    defer { closedir(stream) }
    while true {
      errno = 0
      guard let entry = readdir(stream) else {
        let code = errno
        guard code == 0 else {
          throw CredentialError.filesystem(operation: "scan a profile directory", code: code)
        }
        return
      }
      let name = platform_entry_name(entry)!
      if strcmp(name, ".") != 0, strcmp(name, "..") != 0, try !visit(name) { return }
    }
  }

  func isEmpty() throws -> Bool {
    var empty = true
    try scan { _ in
      empty = false
      return false
    }
    return empty
  }

  func requireDeletionChild(
    _ child: CredentialDirectory,
    sharesMount: (Int32, Int32) -> Bool = platform_directories_share_mount
  ) throws {
    guard child.info.st_dev == info.st_dev,
      let dotdot = try? child.item(".."), Self.sameItem(dotdot, info),
      sharesMount(fd, child.fd)
    else { throw CredentialError.unsafeFilesystemItem }
  }

  func removeTree(
    _ name: String, matching directory: CredentialDirectory,
    sharesMount: (Int32, Int32) -> Bool = platform_directories_share_mount
  ) throws {
    try name.withCString { try removeTree($0, matching: directory, sharesMount: sharesMount) }
  }

  private func removeTree(
    _ name: UnsafePointer<CChar>, matching directory: CredentialDirectory,
    sharesMount: (Int32, Int32) -> Bool
  ) throws {
    func verifyIdentity() throws {
      guard let current = try item(name), Self.sameItem(current, directory.info) else {
        throw CredentialError.unsafeFilesystemItem
      }
    }
    try verifyIdentity()
    try requireDeletionChild(directory, sharesMount: sharesMount)
    var entries: [[CChar]] = []
    try directory.scan { child in
      entries.append(Array(UnsafeBufferPointer(start: child, count: strlen(child) + 1)))
      return true
    }
    for entry in entries {
      try entry.withUnsafeBufferPointer { bytes in
        let child = bytes.baseAddress!
        if let info = try directory.item(child) {
          if info.st_mode & S_IFMT == S_IFDIR {
            let opened = try CredentialDirectory(at: directory.fd, name: child, matching: info)
            try directory.removeTree(child, matching: opened, sharesMount: sharesMount)
          } else if unlinkat(directory.fd, child, 0) != 0 {
            throw CredentialError.filesystem(operation: "remove a profile entry", code: errno)
          }
        }
      }
    }
    try verifyIdentity()
    guard unlinkat(fd, name, AT_REMOVEDIR) == 0 else {
      throw CredentialError.filesystem(operation: "remove a profile directory", code: errno)
    }
  }
}

// Compare physical ancestors first, retaining the names of uncreated components.
struct CredentialDirectoryPrefix {
  let directory: CredentialDirectory
  let tail: [String]
  let canonicalURL: URL

  init(_ url: URL) throws {
    var cursor = url.standardizedFileURL
    var tail: [String] = []
    while try CredentialPaths.itemInfo(cursor) == nil {
      guard cursor.path != "/" else { throw CredentialError.unsafeFilesystemItem }
      tail.insert(cursor.lastPathComponent, at: 0)
      cursor.deleteLastPathComponent()
    }
    guard let path = canonicalPath(cursor.path) else { throw CredentialError.unsafeFilesystemItem }
    directory = try CredentialDirectory(path)
    self.tail = tail.map { $0.lowercased() }
    canonicalURL = tail.reduce(URL(fileURLWithPath: path, isDirectory: true)) {
      $0.appendingPathComponent($1, isDirectory: true)
    }
  }

  func contains(_ other: CredentialDirectoryPrefix) throws -> Bool {
    if tail.isEmpty { return try directory.contains(other.directory) }
    return CredentialDirectory.sameItem(directory.info, other.directory.info)
      && other.tail.starts(with: tail)
  }

  func contains(_ existing: CredentialDirectory) throws -> Bool {
    if !tail.isEmpty { return false }
    return try directory.contains(existing)
  }

  func overlaps(_ existing: CredentialDirectory) throws -> Bool {
    try contains(existing) || existing.contains(directory)
  }
}
