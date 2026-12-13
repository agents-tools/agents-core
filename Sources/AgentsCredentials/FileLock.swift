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
    var fd = open(url.path, flags, mode_t(0o600))
    if fd < 0 {
      let code = errno
      if !create, code == ENOENT { return nil }
      throw CredentialError.filesystem(operation: "open a credential lock", code: code)
    }

    // A caller may have closed a standard stream. Keep locks outside the
    // descriptors explicitly passed through to interactive commands.
    if fd <= STDERR_FILENO {
      let moved = fcntl(fd, F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
      let code = errno
      close(fd)
      guard moved >= 0 else {
        throw CredentialError.filesystem(operation: "move a credential lock descriptor", code: code)
      }
      fd = moved
    }
    do {
      var info = stat()
      guard fstat(fd, &info) == 0 else {
        throw CredentialError.filesystem(operation: "inspect a credential lock", code: errno)
      }
      try CredentialPaths.validate(info, type: S_IFREG, mode: 0o600)
      return fd
    } catch {
      close(fd)
      throw error
    }
  }

  func acquire(nonBlocking: Bool, create: Bool) throws -> LockHandle? {
    guard let fd = try openDescriptor(create: create, readOnly: false) else { return nil }
    while platform_flock(fd, LOCK_EX | (nonBlocking ? LOCK_NB : 0)) != 0 {
      let code = errno
      if code == EINTR { continue }
      close(fd)
      if nonBlocking, code == EWOULDBLOCK { return nil }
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
