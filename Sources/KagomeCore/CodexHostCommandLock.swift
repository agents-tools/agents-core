import CPlatform
import Foundation
import Synchronization

/// The pathname is scoped by the physical settings parent. Keep the lock file in place
/// so successive commands and transactions always contend on the same inode.
final class CodexHostCommandLock: Sendable {
  private static let directoryName = ".agents-host-commands"
  private static let contention = CoreError.invalidState(
    "a host plugin command is currently modifying this configuration; retry after it completes")
  @TaskLocal static var contentionObserverForTesting: (@Sendable () -> Void)?

  private let descriptor: Atomic<Int32>

  private init(descriptor: Int32) { self.descriptor = Atomic(descriptor) }

  deinit { release() }

  var fileDescriptor: Int32 { descriptor.load(ordering: .relaxed) }

  func release() {
    // A surviving child may own this open file description. Close, never unlock.
    let open = descriptor.exchange(-1, ordering: .relaxed)
    if open >= 0 { close(open) }
  }

  static func acquire(for target: URL) throws -> CodexHostCommandLock {
    let url = target.deletingLastPathComponent()
    let parent: DirectoryHandle
    do {
      parent = try DirectoryHandle(at: url, reportMissing: true)
    } catch CoreError.notFound {
      do {
        parent = try DirectoryHandle(at: url, create: true)
      } catch {
        // A concurrent first writer may have created the settings parent.
        guard let existing = try? DirectoryHandle(at: url) else { throw error }
        parent = existing
      }
    }
    return try acquire(in: parent, url: url, target: target)
  }

  /// Acquires the command lock only when the settings parent already exists,
  /// avoiding directory creation during preparation before precondition checks.
  static func acquireIfParentExists(for target: URL) throws -> CodexHostCommandLock? {
    let url = target.deletingLastPathComponent()
    let parent: DirectoryHandle
    do {
      parent = try DirectoryHandle(at: url, reportMissing: true)
    } catch CoreError.notFound {
      return nil
    }
    return try acquire(in: parent, url: url, target: target)
  }

  private static func acquire(
    in parent: DirectoryHandle, url: URL, target: URL
  ) throws -> CodexHostCommandLock {
    _ = try FileAccessEvidence.requireNonReplaceableDirectory(
      descriptor: parent.descriptor, protectingOwner: geteuid())
    if mkdirat(parent.descriptor, directoryName, 0o700) != 0, errno != EEXIST {
      throw FileSystem.posixError(
        errno, at: url.appendingPathComponent(directoryName),
        otherwise: .invalidState("cannot create the Codex host command lock directory"))
    }
    let directory = try parent.child(directoryName)
    let directoryAccess = try FileAccessEvidence.requirePrivate(descriptor: directory.descriptor)
    let name = target.lastPathComponent + ".lock"
    var descriptor: Int32
    repeat {
      descriptor = openat(
        directory.descriptor, name, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK,
        S_IRUSR | S_IWUSR)
    } while descriptor < 0 && errno == EINTR
    guard descriptor >= 0 else {
      throw FileSystem.posixError(
        errno, at: directory.url.appendingPathComponent(name),
        otherwise: .invalidState("cannot open the Codex host command lock"))
    }
    let lock = CodexHostCommandLock(descriptor: descriptor)
    let access = try FileAccessEvidence.requirePrivate(descriptor: descriptor)
    guard access.identity.kind == S_IFREG else {
      throw CoreError.unsafePath("the Codex host command lock must be a regular file")
    }
    while platform_flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
      let failure = errno
      if failure == EINTR { continue }
      if failure == EWOULDBLOCK || failure == EAGAIN { throw contention }
      throw CoreError.invalidState("cannot acquire the Codex host command lock")
    }
    guard try parent.info(directoryName).map(FileObjectIdentity.init) == directoryAccess.identity,
      try directory.info(name).map(FileObjectIdentity.init) == access.identity
    else { throw CoreError.invalidState("the Codex host command lock changed") }
    try access.validate(descriptor: descriptor)
    return lock
  }

  static func acquireForHost(_ targets: [URL]) async throws -> [CodexHostCommandLock] {
    while true {
      try Task.checkCancellation()
      var locks: [CodexHostCommandLock] = []
      do {
        for target in targets {
          try Task.checkCancellation()
          locks.append(try acquire(for: target))
        }
        return locks
      } catch {
        for lock in locks { lock.release() }
        guard (error as? CoreError) == contention else { throw error }
      }
      contentionObserverForTesting?()
      try await Task.sleep(for: .milliseconds(20))
    }
  }
}
