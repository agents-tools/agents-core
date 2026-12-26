import CPlatform
import Foundation

struct FileLock: Sendable {
  let url: URL

  func withExclusiveLock<T>(_ body: () throws -> T) throws -> T {
    guard let handle = try acquire(nonBlocking: false, create: true) else {
      throw CredentialError.filesystem(operation: "lock a credential file", code: EAGAIN)
    }
    defer { handle.release() }
    return try body()
  }

  func tryAcquireExclusiveLock() throws -> LockHandle? {
    try acquire(nonBlocking: true, create: true)
  }

  func openDescriptor(create: Bool, readOnly: Bool) throws -> Int32? {
    let flags =
      (readOnly ? O_RDONLY : O_RDWR) | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (create ? O_CREAT : 0)
    return try Self.validateDescriptor(
      open(url.path, flags, mode_t(0o600)), allowMissing: !create)
  }

  static func openDescriptor(at directory: Int32, name: String, flags: Int32, allowMissing: Bool)
    throws -> Int32?
  {
    try validateDescriptor(
      openat(directory, name, flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, mode_t(0o600)),
      allowMissing: allowMissing)
  }

  static func validateDescriptor(_ opened: Int32, allowMissing: Bool) throws -> Int32? {
    var fd = opened
    if fd < 0 {
      let code = errno
      if allowMissing, code == ENOENT { return nil }
      throw CredentialError.filesystem(operation: "open a credential lock", code: code)
    }

    fd = try aboveStandardStreams(fd)
    do {
      var info = stat()
      guard fstat(fd, &info) == 0 else {
        throw CredentialError.filesystem(operation: "inspect a credential lock", code: errno)
      }
      if allowMissing, info.st_nlink == 0 {
        close(fd)
        return nil
      }
      try CredentialPaths.validate(info, type: S_IFREG, mode: 0o600)
      return fd
    } catch {
      close(fd)
      throw error
    }
  }

  // Keep lease descriptors out of the streams inherited by native commands.
  static func aboveStandardStreams(_ fd: Int32) throws -> Int32 {
    guard fd <= STDERR_FILENO else { return fd }
    let moved = fcntl(fd, F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
    let code = errno
    close(fd)
    guard moved >= 0 else {
      throw CredentialError.filesystem(operation: "move a credential lock descriptor", code: code)
    }
    return moved
  }

  func acquire(nonBlocking: Bool, create: Bool) throws -> LockHandle? {
    guard let fd = try openDescriptor(create: create, readOnly: false) else { return nil }
    return try Self.lockDescriptor(fd, operation: LOCK_EX | (nonBlocking ? LOCK_NB : 0))
  }

  // Consumes the opened descriptor, including on contention or failure.
  static func lockDescriptor(_ fd: Int32, operation: Int32) throws -> LockHandle? {
    while platform_flock(fd, operation) != 0 {
      let code = errno
      if code == EINTR { continue }
      close(fd)
      if operation & LOCK_NB != 0, code == EWOULDBLOCK { return nil }
      throw CredentialError.filesystem(operation: "lock a credential file", code: code)
    }
    return LockHandle(descriptor: fd)
  }

  func reading<T>(_ body: () throws -> T) throws -> T {
    guard let fd = try openDescriptor(create: false, readOnly: true) else {
      throw CredentialError.unsafeFilesystemItem
    }
    defer { close(fd) }
    while platform_flock(fd, LOCK_SH) != 0 {
      if errno != EINTR {
        throw CredentialError.filesystem(operation: "read a credential lock", code: errno)
      }
    }
    return try body()
  }
}

final class LockHandle: @unchecked Sendable {
  private let lock = NSLock()
  private var descriptor: Int32

  fileprivate init(descriptor: Int32) {
    self.descriptor = descriptor
  }

  func withDescriptor<T>(_ body: (Int32) throws -> T) throws -> T {
    lock.lock()
    defer { lock.unlock() }
    guard descriptor >= 0 else {
      throw CredentialError.filesystem(operation: "access a released lock", code: EBADF)
    }
    return try body(descriptor)
  }

  func release() {
    lock.lock()
    defer { lock.unlock() }
    if descriptor >= 0 {
      _ = platform_flock(descriptor, LOCK_UN)
      close(descriptor)
      descriptor = -1
    }
  }

  deinit {
    release()
  }
}
