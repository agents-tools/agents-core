import CPlatform
import Foundation

package struct AtomicFileStore: Sendable {
  // The destination belongs to the caller even though its durability is uncertain.
  struct ExclusiveInsertSyncFailure: Error {}

  package init() {}

  package func read(from target: URL) throws -> Data? {
    try read(from: target, configuration: false)
  }

  func read(from target: URL, configuration: Bool) throws -> Data? {
    guard
      let (file, _) = try openForReading(
        at: AT_FDCWD, name: target.path,
        validating: {
          try CredentialPaths.validate($0, type: S_IFREG, mode: configuration ? nil : 0o600)
        })
    else { return nil }
    return try read(file)
  }

  func readProfileFile(at directory: CredentialDirectory, name: String) throws -> Data? {
    guard let (file, _) = try openProfileFile(at: directory, name: name) else { return nil }
    return try read(file)
  }

  func openProfileFile(at directory: CredentialDirectory, name: String) throws -> (
    FileHandle, stat
  )? {
    do {
      return try openForReading(at: directory.fd, name: name, validating: Self.validateProfileFile)
    } catch CredentialError.filesystem(_, ELOOP) {
      throw CredentialError.unsafeFilesystemItem
    }
  }

  static func validateProfileFile(_ info: stat) throws {
    try CredentialPaths.validate(info, type: S_IFREG)
    guard info.st_mode & 0o066 == 0 else { throw CredentialError.unsafeFilesystemItem }
  }

  private func openForReading(at directory: Int32, name: String, validating: (stat) throws -> Void)
    throws -> (FileHandle, stat)?
  {
    let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else {
      let code = errno
      if code == ENOENT { return nil }
      throw CredentialError.filesystem(operation: "open credential metadata", code: code)
    }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0 else {
      throw CredentialError.filesystem(operation: "inspect credential metadata", code: errno)
    }
    try validating(info)
    return (file, info)
  }

  private func read(_ file: FileHandle) throws -> Data {
    defer { try? file.close() }
    do {
      return try file.readToEnd() ?? Data()
    } catch {
      throw CredentialError.filesystem(operation: "read credential metadata", code: 0)
    }
  }

  package func write(_ data: Data, to target: URL) throws {
    try write(data, to: target, exclusive: false)
  }

  func write(_ data: Data, to target: URL, exclusive: Bool) throws {
    let parent = target.deletingLastPathComponent()
    let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard directory >= 0 else {
      throw CredentialError.filesystem(
        operation: "open the credential metadata directory", code: errno)
    }
    defer { close(directory) }

    try write(data, at: directory, name: target.lastPathComponent, exclusive: exclusive) {
      try CredentialPaths.validate($0, type: S_IFREG)
    }
  }

  func writeProfileFile(_ data: Data, at directory: CredentialDirectory, name: String) throws {
    try write(
      data, at: directory.fd, name: name, exclusive: false, validating: Self.validateProfileFile)
  }

  private func write(
    _ data: Data, at directory: Int32, name: String, exclusive: Bool,
    validating: (stat) throws -> Void
  ) throws {
    var info = stat()
    if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
      try validating(info)
    } else if errno != ENOENT {
      throw CredentialError.filesystem(operation: "inspect credential metadata", code: errno)
    }

    let temporary = ".\(name).\(UUID().uuidString).tmp"
    let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
    let fd = openat(directory, temporary, flags, mode_t(0o600))
    guard fd >= 0 else {
      throw CredentialError.filesystem(
        operation: "create temporary credential metadata", code: errno)
    }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var installed = false
    defer {
      if !installed { unlinkat(directory, temporary, 0) }
    }

    guard fchmod(fd, 0o600) == 0 else {
      throw CredentialError.filesystem(
        operation: "set credential metadata permissions", code: errno)
    }
    do {
      try file.write(contentsOf: data)
    } catch {
      throw CredentialError.filesystem(operation: "write credential metadata", code: 0)
    }
    guard fsync(fd) == 0 else {
      throw CredentialError.filesystem(operation: "sync credential metadata", code: errno)
    }
    let result =
      exclusive
      ? platform_rename_exclusive(directory, temporary, directory, name)
      : renameat(directory, temporary, directory, name)
    guard result == 0 else {
      throw CredentialError.filesystem(operation: "replace credential metadata", code: errno)
    }
    installed = true
    guard fsync(directory) == 0 else {
      if exclusive { throw ExclusiveInsertSyncFailure() }
      throw CredentialError.filesystem(
        operation: "sync the credential metadata directory", code: errno)
    }
  }
}
