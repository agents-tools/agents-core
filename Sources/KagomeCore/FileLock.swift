import CPlatform
import Foundation
import Synchronization

package enum FileLock {
  /// Contended acquisitions are numbered within the process, so every wait has its own
  /// checkpoint name. The ordinal only names checkpoints; it never changes locking.
  private static let contentions = Atomic<Int>(0)

  static func ancestryCheckpoint(_ step: DirectoryHandle.AncestryStep) -> String {
    "lock.ancestry." + step.name
  }

  private static func contentionCheckpoint(_ ordinal: Int) -> String {
    "lock.\(ordinal).contended"
  }

  package static func isContentionCheckpoint(_ name: String) -> Bool {
    let parts = name.split(separator: ".", omittingEmptySubsequences: false)
    return parts.count >= 3 && parts[parts.count - 3] == "lock" && parts.last == "contended"
      && Int(parts[parts.count - 2]) != nil
  }

  package static func withLock<T>(
    at url: URL, checkpoint: (String) throws -> Void = { _ in }, _ body: () throws -> T
  ) throws -> T {
    try withDescriptor(at: url, checkpoint: checkpoint) { _ in try body() }
  }

  package static func withLock<T>(
    in parent: DirectoryHandle, named name: String, _ body: () throws -> T
  ) throws -> T {
    try withDescriptor(in: parent, name: name) { _ in try body() }
  }

  package static func withPrivateLock<T>(
    in parent: DirectoryHandle, named name: String, onContention: () -> Void,
    _ body: () throws -> T
  ) throws -> T {
    try withDescriptor(
      in: parent, name: name,
      checkpoint: { point in
        if isContentionCheckpoint(point) { onContention() }
      }, privateFile: true, { _ in try body() })
  }

  /// Children may inherit this open file description. Close, never explicitly unlock it:
  /// exclusion ends only when the last owner (including a surviving child) closes it.
  package static func withDescriptor<T>(
    at url: URL, checkpoint: (String) throws -> Void = { _ in }, _ body: (Int32) throws -> T
  ) throws -> T {
    let parent = try DirectoryHandle(at: url.deletingLastPathComponent(), create: true) {
      try checkpoint(ancestryCheckpoint($0))
    }
    return try withDescriptor(in: parent, name: url.lastPathComponent, checkpoint: checkpoint, body)
  }

  /// The caller pins and authorizes the existing parent; no absolute ancestry is created.
  static func withDescriptor<T>(
    in parent: DirectoryHandle, name: String, checkpoint: (String) throws -> Void = { _ in },
    privateFile: Bool = false, _ body: (Int32) throws -> T
  ) throws -> T {
    let url = parent.url.appendingPathComponent(name)
    func openLock(_ extraFlags: Int32 = 0) -> Int32 {
      var file: Int32
      repeat {
        file = openat(
          parent.descriptor, name, O_RDWR | O_NOFOLLOW | O_CLOEXEC | extraFlags,
          S_IRUSR | S_IWUSR)
      } while file < 0 && errno == EINTR
      return file
    }
    var descriptor = openLock()
    if descriptor < 0, errno == ENOENT {
      descriptor = openLock(O_CREAT | O_EXCL)
      if descriptor < 0, errno == EEXIST { descriptor = openLock() }
    }
    guard descriptor >= 0 else {
      let failure = errno
      throw FileSystem.posixError(
        failure, at: url,
        otherwise: .invalidState("cannot open writer lock: \(url.path) (error \(failure))"))
    }
    do {
      if privateFile {
        let evidence = try FileAccessEvidence.requirePrivate(descriptor: descriptor)
        guard evidence.identity.kind == S_IFREG else {
          throw CoreError.invalidState("Private lock requires a regular file.")
        }
      }
      // O_CREAT can return a writable fd even when the inherited ACL prevents reopening it.
      try FileSystem.requireAccess(R_OK | W_OK, at: url, parent: parent.descriptor)
    } catch {
      close(descriptor)
      throw error
    }
    return try withDescriptor(descriptor, at: url, checkpoint: checkpoint, body)
  }

  /// Returns nil when no lock exists. Cached inspection must not create one or read unlocked.
  static func withExistingDescriptor<T>(at url: URL, _ body: (Int32) throws -> T) throws -> T? {
    guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) else {
      return nil
    }
    let parent = try DirectoryHandle(at: url.deletingLastPathComponent())
    let descriptor = openat(
      parent.descriptor, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    if descriptor < 0, errno == ENOENT { return nil }
    guard descriptor >= 0 else {
      throw FileSystem.posixError(
        errno, at: url, otherwise: .invalidState("cannot open existing lock: \(url.path)"))
    }
    return try withDescriptor(descriptor, at: url, checkpoint: { _ in }, body)
  }

  /// Owns an acquired file description or an absent lock observed through this exact parent.
  final class CoordinationDescriptor {
    let descriptor: Int32
    private let parent: DirectoryHandle
    private let name: String
    private var isOpen: Bool
    private var isLocked = false

    fileprivate init(_ descriptor: Int32, parent: DirectoryHandle, name: String) {
      self.descriptor = descriptor
      self.parent = parent
      self.name = name
      isOpen = descriptor >= 0
    }

    deinit { release() }

    fileprivate func acquire(mode: Int32, checkpoint: (String) throws -> Void) throws {
      while platform_flock(descriptor, mode | LOCK_NB) != 0 {
        if errno == EINTR { continue }
        guard errno == EWOULDBLOCK else {
          throw CoreError.invalidState("cannot acquire shared coordination lock")
        }
        try checkpoint("contended")
        while platform_flock(descriptor, mode) != 0 {
          if errno != EINTR {
            throw CoreError.invalidState("cannot acquire shared coordination lock")
          }
        }
        break
      }
      isLocked = true
    }

    func finish() throws {
      if descriptor >= 0 {
        release()
      } else if try parent.info(name) != nil {
        throw CoordinationReadmission.required
      }
    }

    private func release() {
      guard isOpen else { return }
      isOpen = false
      if isLocked {
        isLocked = false
        // A concurrent fork can retain the open file description until exec.
        while platform_flock(descriptor, LOCK_UN) != 0 && errno == EINTR {}
      }
      close(descriptor)
    }
  }

  static func acquireCoordinationDescriptor(
    at url: URL, writable: Bool, checkpoint: (String) throws -> Void
  ) throws -> CoordinationDescriptor {
    let parent = try DirectoryHandle(at: url.deletingLastPathComponent())
    let name = url.lastPathComponent
    let descriptor = openat(
      parent.descriptor, name, (writable ? O_RDWR : O_RDONLY) | O_NOFOLLOW | O_CLOEXEC)
    if descriptor < 0, !writable, errno == ENOENT {
      return CoordinationDescriptor(-1, parent: parent, name: name)
    }
    guard descriptor >= 0 else {
      if let exhaustion = OpenFileLimitError(errno, at: url) { throw exhaustion }
      throw CoreError.invalidState("cannot open shared coordination lock")
    }
    let acquired = CoordinationDescriptor(descriptor, parent: parent, name: name)
    let evidence = try FileAccessEvidence.requirePrivate(descriptor: descriptor)
    guard evidence.identity.kind == S_IFREG else {
      throw CoreError.invalidState("shared coordination lock is not a regular file")
    }
    try acquired.acquire(mode: writable ? LOCK_EX : LOCK_SH, checkpoint: checkpoint)
    guard try parent.info(name).map(FileObjectIdentity.init) == evidence.identity
    else {
      throw CoreError.invalidState("shared coordination lock changed")
    }
    try evidence.validate(descriptor: descriptor)
    return acquired
  }

  private static func withDescriptor<T>(
    _ descriptor: Int32, at url: URL, checkpoint: (String) throws -> Void,
    _ body: (Int32) throws -> T
  ) throws -> T {
    defer { close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & 0o170000 == 0o100000 else {
      throw CoreError.unsafePath("writer lock must be a regular file: \(url.path)")
    }
    while platform_flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
      if errno == EINTR { continue }
      guard errno == EWOULDBLOCK else {
        throw CoreError.invalidState("cannot acquire writer lock: \(url.path)")
      }
      try checkpoint(
        contentionCheckpoint(contentions.wrappingAdd(1, ordering: .relaxed).oldValue))
      while platform_flock(descriptor, LOCK_EX) != 0 {
        if errno != EINTR {
          throw CoreError.invalidState("cannot acquire writer lock: \(url.path)")
        }
      }
      break
    }
    return try body(descriptor)
  }
}
