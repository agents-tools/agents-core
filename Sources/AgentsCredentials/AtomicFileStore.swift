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
    let fd = open(target.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else {
      let code = errno
      if code == ENOENT { return nil }
      throw CredentialError.filesystem(operation: "open credential metadata", code: code)
    }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(fd, &info) == 0 else {
      throw CredentialError.filesystem(operation: "inspect credential metadata", code: errno)
    }
    try CredentialPaths.validate(info, type: S_IFREG, mode: configuration ? nil : 0o600)
    guard info.st_mode & 0o022 == 0 else { throw CredentialError.unsafeFilesystemItem }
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

    let name = target.lastPathComponent
    var info = stat()
    if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
      try CredentialPaths.validate(info, type: S_IFREG)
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
