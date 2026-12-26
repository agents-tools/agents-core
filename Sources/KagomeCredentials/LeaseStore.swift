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
}

struct LeaseInspection {
  let mode: LeaseMode
  let activeSessionCount: Int
}

private struct LeaseEntry {
  enum Kind {
    case primary, mutator, session, staging
    case runtime(RuntimeDomain, processMarker: String)
  }

  let stem: String
  let provider: ProviderID
  let profile: String
  let kind: Kind

  init?(_ name: String) {
    let hidden = name.hasPrefix(".")
    let parts = (hidden ? name.dropFirst() : name[...]).split(
      separator: ".", omittingEmptySubsequences: false)
    guard let first = parts.first, let invocation = parseLeaseStem(String(first))
    else {
      return nil
    }
    stem = String(first)
    provider = invocation.provider
    profile = invocation.profile
    switch (hidden, Array(parts.dropFirst())) {
    case (false, ["lock"]): kind = .primary
    case (false, ["mutator", "lease"]): kind = .mutator
    case (false, let suffix)
    where suffix.count == 3 && suffix[2] == "runtime"
      && (suffix[0] == "mutator" || UUID(uuidString: String(suffix[0])) != nil):
      guard let domain = RuntimeDomain(rawValue: String(suffix[1])) else { return nil }
      kind = .runtime(domain, processMarker: "\(stem).\(suffix[0]).lease")
    case (false, let suffix)
    where suffix.count == 2 && suffix[1] == "lease"
      && UUID(uuidString: String(suffix[0])) != nil:
      kind = .session
    case (true, let suffix)
    where (suffix.count == 3 || (suffix.count == 4 && suffix[0] == "mutator"))
      && suffix.suffix(2) == ["lease", "tmp"]
      && UUID(uuidString: String(suffix[suffix.count - 3])) != nil:
      kind = .staging
    default: return nil
    }
  }
}

struct LeaseStore {
  let paths: CredentialPaths

  func inspect(provider: ProviderID, profile: String) throws -> LeaseInspection {
    let stem = try paths.leaseStem(provider: provider, profile: profile)
    let directory = try openDirectory()
    defer { close(directory) }

    var primary: LockHandle?
    defer { primary?.release() }
    if let fd = try FileLock.openDescriptor(
      at: directory, name: stem + ".lock", flags: O_RDONLY, allowMissing: true)
    {
      primary = try FileLock.lockDescriptor(fd, operation: LOCK_SH | LOCK_NB)
      guard let primary, try !LeaseMarker.active(readMarker(primary)) else {
        return LeaseInspection(mode: .exclusive, activeSessionCount: 0)
      }
    }

    if try isActive(at: directory, name: stem + ".mutator.lease") {
      return LeaseInspection(mode: .exclusive, activeSessionCount: 0)
    }
    var count = 0
    for name in try names(in: directory) {
      guard let entry = LeaseEntry(name), entry.stem == stem, case .session = entry.kind else {
        continue
      }
      if try isActive(at: directory, name: name) { count += 1 }
    }
    return LeaseInspection(mode: count > 0 ? .shared : .idle, activeSessionCount: count)
  }

  func acquireShared(provider: ProviderID, profile: String, runtime: RuntimeDomain? = nil) throws
    -> ProfileLease
  {
    try acquire(
      provider: provider, profile: profile, exclusive: false, recordsProcess: true, runtime: runtime
    )
  }

  func acquireExclusive(
    provider: ProviderID, profile: String, launchesChild: Bool, runtime: RuntimeDomain? = nil
  ) throws
    -> ProfileLease
  {
    try acquire(
      provider: provider, profile: profile, exclusive: true, recordsProcess: launchesChild,
      runtime: runtime)
  }

  // The caller holds .cli.lock through the schema write.
  func requireNoExclusiveLeasesForSchemaUpgrade() throws {
    let directory = try openDirectory()
    defer { close(directory) }
    for name in try names(in: directory) {
      guard let entry = LeaseEntry(name) else { continue }
      switch entry.kind {
      case .primary, .mutator:
        if try isActive(at: directory, name: name) {
          throw CredentialError.profileBusy(provider: entry.provider, profile: entry.profile)
        }
      case .session, .staging, .runtime:
        break
      }
    }
  }

  // The caller holds .cli.lock exclusively during admission.
  private func acquire(
    provider: ProviderID, profile: String, exclusive: Bool, recordsProcess: Bool,
    runtime: RuntimeDomain?
  ) throws -> ProfileLease {
    let stem = try paths.leaseStem(provider: provider, profile: profile)
    let directory = try openDirectory()
    var transferred = false
    defer { if !transferred { close(directory) } }
    if let runtime {
      try checkRuntimeAdmission(at: directory, provider: provider, runtime: runtime)
    }
    let busy = CredentialError.profileBusy(provider: provider, profile: profile)
    let flags = (exclusive ? O_RDWR : O_RDONLY) | O_CREAT
    guard
      let fd = try FileLock.openDescriptor(
        at: directory, name: stem + ".lock", flags: flags, allowMissing: false),
      let primary = try FileLock.lockDescriptor(
        fd, operation: (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB)
    else { throw busy }
    defer { if !transferred { primary.release() } }
    let legacy = try readMarker(primary)
    if try LeaseMarker.active(legacy) { throw busy }
    if exclusive, !legacy.isEmpty {
      try primary.withDescriptor { fd in
        guard ftruncate(fd, 0) == 0 else {
          throw CredentialError.filesystem(operation: "retire a legacy lease", code: errno)
        }
      }
    }

    let mutator = stem + ".mutator.lease"
    if exclusive {
      if try sweep(at: directory, name: mutator) { throw busy }
    } else if try isActive(at: directory, name: mutator) {
      throw busy
    }
    for name in try names(in: directory) {
      guard let entry = LeaseEntry(name), entry.stem == stem else { continue }
      switch entry.kind {
      case .session:
        if try sweep(at: directory, name: name), exclusive { throw busy }
      case .staging:
        // A shared launch may already be preparing its marker outside .cli.lock.
        _ = try sweep(at: directory, name: name, staging: true)
      case .primary, .mutator, .runtime:
        break
      }
    }

    var marker: ProfileLease.Marker?
    var reservation: ProfileLease.RuntimeReservation?
    defer {
      if !transferred, let marker { try? unlinkLease(at: directory, name: marker.staged) }
    }
    if recordsProcess {
      let session = UUID().uuidString
      let published = exclusive ? mutator : "\(stem).\(session).lease"
      let staged =
        exclusive ? ".\(stem).mutator.\(session).lease.tmp" : ".\(published).tmp"
      let lock = try reserve(at: directory, name: staged, busy: busy)
      marker = ProfileLease.Marker(staged: staged, published: published, lock: lock)
      if let runtime {
        let name = "\(published.dropLast(".lease".count)).\(runtime.rawValue).runtime"
        let lock = try reserve(at: directory, name: name, busy: busy)
        reservation = ProfileLease.RuntimeReservation(name: name, lock: lock)
      }
    }
    transferred = true
    return ProfileLease(
      primary: primary, directory: directory, marker: marker, runtime: reservation)
  }

  private func checkRuntimeAdmission(
    at directory: Int32, provider: ProviderID, runtime: RuntimeDomain
  )
    throws
  {
    let entries = try names(in: directory).compactMap { name -> (String, LeaseEntry)? in
      guard let entry = LeaseEntry(name), entry.provider == provider else { return nil }
      return (name, entry)
    }
    var containerMarkers: Set<String> = []
    for (name, entry) in entries {
      guard case .runtime(let active, let processMarker) = entry.kind,
        try sweep(at: directory, name: name, processMarker: processMarker)
      else { continue }
      guard active == runtime else {
        throw CredentialError.runtimeDomainConflict(
          provider: provider, active: active, requested: runtime)
      }
      containerMarkers.insert(processMarker)
    }
    guard runtime == .container else { return }

    let conflict = CredentialError.runtimeDomainConflict(
      provider: provider, active: .native, requested: .container)
    // Legacy launches publish outside .cli.lock. Check staging entries before
    // rescanning so a concurrently renamed marker is visible at its final name.
    for (name, entry) in entries {
      switch entry.kind {
      case .primary:
        if try isActive(at: directory, name: name) { throw conflict }
      case .staging:
        if try sweep(at: directory, name: name, staging: true) { throw conflict }
      case .mutator, .session, .runtime:
        break
      }
    }
    for name in try names(in: directory) {
      guard let entry = LeaseEntry(name), entry.provider == provider else { continue }
      switch entry.kind {
      case .session, .mutator:
        if !containerMarkers.contains(name), try isActive(at: directory, name: name) {
          throw conflict
        }
      case .primary, .staging, .runtime:
        break
      }
    }
  }

  private func reserve(at directory: Int32, name: String, busy: CredentialError)
    throws -> LockHandle
  {
    let flags = O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
    let opened = openat(directory, name, flags, mode_t(0o600))
    guard opened >= 0 else {
      throw CredentialError.filesystem(operation: "stage a lease", code: errno)
    }
    var transferred = false
    defer { if !transferred { unlinkat(directory, name, 0) } }
    let fd = try FileLock.aboveStandardStreams(opened)
    guard let lock = try FileLock.lockDescriptor(fd, operation: LOCK_EX | LOCK_NB) else {
      throw busy
    }
    try lock.withDescriptor { fd in
      guard fchmod(fd, 0o600) == 0 else {
        throw CredentialError.filesystem(operation: "set lease permissions", code: errno)
      }
    }
    transferred = true
    return lock
  }

  private func isActive(at directory: Int32, name: String) throws -> Bool {
    var busy = false
    var buffer = [UInt8](repeating: 0, count: 1024)
    var length = 0
    let result = platform_probe_lease(directory, name, &busy, &buffer, buffer.count, &length)
    if result == ENOENT { return false }
    guard result == 0 else {
      throw CredentialError.filesystem(operation: "inspect a lease", code: result)
    }
    return busy ? true : try LeaseMarker.active(Data(buffer.prefix(length)))
  }

  // Returns whether the entry still reserves the profile or session.
  private func sweep(
    at directory: Int32, name: String, staging: Bool = false, processMarker: String? = nil
  ) throws -> Bool {
    guard
      let fd = try FileLock.openDescriptor(
        at: directory, name: name, flags: O_RDWR, allowMissing: true)
    else { return false }
    guard let lock = try FileLock.lockDescriptor(fd, operation: LOCK_EX | LOCK_NB) else {
      return true
    }
    defer { lock.release() }
    if let processMarker {
      // The reservation's name is stable during launch. After its flock is gone,
      // the published profile marker is the authority for a surviving child.
      if try isActive(at: directory, name: processMarker) { return true }
    } else if !staging, try LeaseMarker.active(readMarker(lock)) {
      return true
    }
    try unlinkLease(at: directory, name: name)
    return false
  }

  func validateDirectory(provider: ProviderID?) throws {
    let directory = try openDirectory()
    defer { close(directory) }
    for name in try names(in: directory) {
      var info = stat()
      if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
        let code = errno
        if code == ENOENT { continue }
        throw CredentialError.filesystem(operation: "inspect a lease entry", code: code)
      }
      if info.st_nlink == 0 { continue }
      guard let entry = LeaseEntry(name), info.st_mode & S_IFMT == S_IFREG else {
        throw CredentialError.unsafeFilesystemItem
      }
      if let provider, entry.provider != provider { continue }
      try CredentialPaths.validate(info, type: S_IFREG, mode: 0o600)
    }
  }

  private func openDirectory() throws -> Int32 {
    let opened = open(paths.leases.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard opened >= 0 else {
      throw CredentialError.filesystem(operation: "open the leases directory", code: errno)
    }
    let fd = try FileLock.aboveStandardStreams(opened)
    do {
      var info = stat()
      guard fstat(fd, &info) == 0 else {
        throw CredentialError.filesystem(operation: "inspect the leases directory", code: errno)
      }
      try CredentialPaths.validate(info, type: S_IFDIR, mode: 0o700)
      return fd
    } catch {
      close(fd)
      throw error
    }
  }

  private func names(in directory: Int32) throws -> [String] {
    let opened = openat(directory, ".", CredentialDirectory.flags)
    guard opened >= 0 else {
      throw CredentialError.filesystem(
        operation: "open a scan of the leases directory", code: errno)
    }
    let fd = try FileLock.aboveStandardStreams(opened)
    guard let stream = fdopendir(fd) else {
      let code = errno
      close(fd)
      throw CredentialError.filesystem(operation: "scan the leases directory", code: code)
    }
    defer { closedir(stream) }
    var names: [String] = []
    while true {
      errno = 0
      guard let entry = readdir(stream) else {
        let code = errno
        guard code == 0 else {
          throw CredentialError.filesystem(operation: "scan the leases directory", code: code)
        }
        return names
      }
      guard let name = String(validatingCString: platform_entry_name(entry)) else {
        throw CredentialError.unsafeFilesystemItem
      }
      if name != "." && name != ".." { names.append(name) }
    }
  }
}

private func readMarker(_ lock: LockHandle) throws -> Data {
  try lock.withDescriptor { fd in
    var buffer = [UInt8](repeating: 0, count: 1025)
    var count: Int
    repeat { count = pread(fd, &buffer, buffer.count, 0) } while count < 0 && errno == EINTR
    guard count >= 0, count < buffer.count else {
      throw CredentialError.invalidMetadata(file: "lease")
    }
    return Data(buffer.prefix(count))
  }
}

private func unlinkLease(at directory: Int32, name: String) throws {
  if unlinkat(directory, name, 0) != 0, errno != ENOENT {
    throw CredentialError.filesystem(operation: "unlink a lease", code: errno)
  }
}

final class ProfileLease: @unchecked Sendable {
  struct Marker {
    let staged: String
    let published: String
    let lock: LockHandle
    var isPublished = false
  }

  struct RuntimeReservation {
    let name: String
    let lock: LockHandle
  }

  private let primary: LockHandle
  private let mutex = NSLock()
  private var directory: Int32
  private var marker: Marker?
  private var runtime: RuntimeReservation?

  init(
    primary: LockHandle, directory: Int32, marker: Marker?, runtime: RuntimeReservation?
  ) {
    self.primary = primary
    self.directory = directory
    self.marker = marker
    self.runtime = runtime
  }

  func register(identity: platform_process_identity) throws {
    mutex.lock()
    defer { mutex.unlock() }
    guard let marker, !marker.isPublished else {
      throw CredentialError.filesystem(operation: "access a staged lease", code: EBADF)
    }
    let data = try JSONEncoder().encode(LeaseMarker(identity))
    try marker.lock.withDescriptor { fd in
      try data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
          let count = pwrite(fd, bytes.baseAddress! + offset, bytes.count - offset, off_t(offset))
          if count < 0, errno == EINTR { continue }
          guard count > 0 else {
            throw CredentialError.filesystem(
              operation: "write a lease", code: count == 0 ? EIO : errno)
          }
          offset += count
        }
      }
      guard ftruncate(fd, off_t(data.count)) == 0, fsync(fd) == 0 else {
        throw CredentialError.filesystem(operation: "sync a staged lease", code: errno)
      }
    }
    guard platform_rename_exclusive(directory, marker.staged, directory, marker.published) == 0
    else {
      throw CredentialError.filesystem(operation: "publish a lease", code: errno)
    }
    self.marker?.isPublished = true
    guard fsync(directory) == 0 else {
      throw CredentialError.filesystem(operation: "sync the leases directory", code: errno)
    }
  }

  func retireMarker() throws {
    mutex.lock()
    defer { mutex.unlock() }
    guard let marker else { return }
    defer {
      self.marker = nil
      marker.lock.release()
    }
    if marker.isPublished {
      let code = try marker.lock.withDescriptor { fd in ftruncate(fd, 0) == 0 ? 0 : errno }
      try unlinkLease(at: directory, name: marker.published)
      guard code == 0 else {
        throw CredentialError.filesystem(operation: "retire a lease", code: code)
      }
    } else {
      try unlinkLease(at: directory, name: marker.staged)
    }
  }

  func release() {
    mutex.lock()
    defer { mutex.unlock() }
    guard directory >= 0 else { return }
    let published = marker?.isPublished == true
    if let marker {
      if !marker.isPublished { try? unlinkLease(at: directory, name: marker.staged) }
      marker.lock.release()
      self.marker = nil
    }
    primary.release()
    releaseRuntime(removing: !published)
    close(directory)
    directory = -1
  }

  private func releaseRuntime(removing: Bool) {
    guard let runtime else { return }
    if removing { try? unlinkLease(at: directory, name: runtime.name) }
    runtime.lock.release()
    self.runtime = nil
  }

  deinit { release() }
}

private func parseLeaseStem(_ name: String) -> (provider: ProviderID, profile: String)? {
  guard let separator = name.firstIndex(of: "-"),
    let provider = ProviderID(rawValue: String(name[..<separator]))
  else { return nil }

  let profile = String(name[name.index(after: separator)...])
  return ProviderID.isValidProfileName(profile) ? (provider, profile) : nil
}
