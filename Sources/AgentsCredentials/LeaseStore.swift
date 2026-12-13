import CPlatform
import Foundation

struct LeaseMarker: Codable, Equatable {
  let pid: pid_t
  let start: String

  init(_ value: platform_process_identity) {
    pid = value.pid
    #if os(macOS)
      start = "\(value.start_seconds):\(value.start_microseconds)"
    #else
      let boot = withUnsafeBytes(of: value.boot_id) {
        String(decoding: $0.prefix(36), as: UTF8.self)
      }
      start = "\(boot):\(value.start_ticks)"
    #endif
  }

  static func active(_ bytes: Data) throws -> Bool {
    guard !bytes.isEmpty else { return false }
    guard let marker = try? JSONDecoder().decode(Self.self, from: bytes), marker.pid > 0 else {
      throw CredentialError.invalidMetadata(file: "lease")
    }
    var value = platform_process_identity()
    let code = platform_process_identity_read(marker.pid, &value)
    if code == ESRCH { return false }
    guard code == 0 else { return true }
    return !value.zombie && marker == Self(value)
  }

  // Only the child owner can retire a marker after reaping. A launcher
  // crash leaves the recorded identity for the next exclusive acquisition.
  static func retire(on lease: LockHandle) throws {
    try lease.withDescriptor { fd in
      guard ftruncate(fd, 0) == 0 else {
        throw CredentialError.filesystem(operation: "retire a lease", code: errno)
      }
    }
  }

  func register(on lease: LockHandle) throws {
    let data = try JSONEncoder().encode(self)
    try lease.withDescriptor { fd in
      guard data.withUnsafeBytes({ pwrite(fd, $0.baseAddress, $0.count, 0) }) == data.count,
        ftruncate(fd, off_t(data.count)) == 0, fsync(fd) == 0
      else {
        throw CredentialError.filesystem(operation: "register a provider", code: errno)
      }
    }
  }
}

struct LeaseStore {
  let paths: CredentialPaths

  func isActive(provider: ProviderID, profile: String) throws -> Bool {
    let name = try paths.leaseFile(provider: provider, profile: profile).lastPathComponent
    try paths.requireExistingDirectory(paths.leases, mode: 0o700)
    let fd = open(paths.leases.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw CredentialError.unsafeFilesystemItem }
    defer { close(fd) }
    var busy = false
    var buffer = [UInt8](repeating: 0, count: 1024)
    var length = 0
    let result = platform_probe_lease(fd, name, &busy, &buffer, buffer.count, &length)
    if result == ENOENT { return false }
    guard result == 0 else {
      throw CredentialError.filesystem(operation: "inspect a lease", code: result)
    }
    if busy { return true }
    return try LeaseMarker.active(Data(buffer.prefix(length)))
  }

  func acquire(provider: ProviderID, profile: String) throws -> LockHandle {
    let url = try paths.leaseFile(provider: provider, profile: profile)
    let busy = CredentialError.profileBusy(provider: provider, profile: profile)
    guard let lease = try FileLock(url: url).tryAcquireExclusiveLock() else { throw busy }
    try lease.withDescriptor { fd in
      var buffer = [UInt8](repeating: 0, count: 1024)
      let count = pread(fd, &buffer, buffer.count, 0)
      guard count >= 0, count < buffer.count else {
        throw CredentialError.invalidMetadata(file: "lease")
      }
      if try LeaseMarker.active(Data(buffer.prefix(count))) { throw busy }
      if count > 0, ftruncate(fd, 0) != 0 {
        throw CredentialError.filesystem(operation: "retire a lease", code: errno)
      }
    }
    return lease
  }
}
