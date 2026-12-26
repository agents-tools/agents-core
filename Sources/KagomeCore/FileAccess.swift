import CPlatform
import Foundation

/// Access metadata is separate from content generations. ACL bytes contain ordered
/// numeric identities and inheritance, never resolved account names or payload bytes.
package struct FileAccessEvidence: Codable, Equatable, Sendable {
  enum ACLFormat: String, Codable, Sendable {
    case darwinExternal
    case linuxPOSIX
  }

  let identity: FileObjectIdentity
  package let owner: UInt32
  package let group: UInt32
  package let mode: mode_t
  let aclFormat: ACLFormat
  let acl: Data
  let defaultACL: Data

  func admits(_ current: Self, removal: Bool, directoryWrite: Bool = false) -> Bool {
    if self == current { return true }
    guard removal || directoryWrite, identity.isDirectory else { return false }
    return Self(
      identity: identity, owner: owner, group: group, mode: mode | (removal ? 0o700 : 0o200),
      aclFormat: aclFormat, acl: acl, defaultACL: defaultACL) == current
  }

  static func capture(descriptor: Int32) throws -> Self {
    try read(descriptor: descriptor).evidence
  }

  func validate(descriptor: Int32) throws {
    guard try Self.capture(descriptor: descriptor) == self else {
      throw CoreError.invalidState("filesystem access changed during preparation")
    }
  }

  /// Requires a live owner-readable/writable object with no effective access for
  /// other identities. Root and same-UID adversaries are outside this boundary.
  @discardableResult
  static func requirePrivate(descriptor: Int32) throws -> Self {
    try read(descriptor: descriptor).requirePrivate()
  }

  /// Trust metadata can be readable by other identities. Only its owner may modify it.
  static func requireUserControlledFile(descriptor: Int32) throws -> Self {
    let current = try read(descriptor: descriptor)
    let externalControl = UInt32(PLATFORM_ACCESS_EXTERNAL_CONTROL | PLATFORM_ACCESS_EXTERNAL_WRITE)
    guard current.evidence.identity.kind == S_IFREG, current.evidence.owner == geteuid(),
      current.links == 1, current.assessment & externalControl == 0
    else { throw CoreError.unsafePath("file access is not controlled by its owner") }
    return current.evidence
  }

  /// Traversable ordinary ancestors are allowed. Sticky directories protect an
  /// already-owned child, but ACL deletion/control grants are never excused by sticky.
  @discardableResult
  static func requireNonReplaceableDirectory(
    descriptor: Int32, protectingOwner childOwner: UInt32
  ) throws -> Self {
    try read(descriptor: descriptor).requireNonReplaceableDirectory(
      descriptor: descriptor, protectingOwner: childOwner)
  }

  /// Administrative credentials never follow from the invocation's effective UID.
  static func requireLifecycleWriter(
    descriptor: Int32, owner: UInt32?, kind: mode_t, protectingChild: Bool = false
  ) throws -> Self {
    let current = try read(descriptor: descriptor)
    let evidence = current.evidence
    let ownership =
      owner.map { evidence.owner == $0 }
      ?? (evidence.owner == 0 || evidence.owner == geteuid())
    // Sticky protection applies to an already-owned child, never to discovery
    // membership in an administrator directory or a writable file.
    let sticky = protectingChild && evidence.mode & 0o1000 != 0
    guard ownership, evidence.identity.kind == kind,
      current.assessment & UInt32(PLATFORM_ACCESS_EXTERNAL_CONTROL) == 0,
      current.assessment & UInt32(PLATFORM_ACCESS_EXTERNAL_WRITE) == 0 || sticky,
      kind == S_IFDIR ? platform_access(descriptor, ".", X_OK) == 0 : current.links == 1
    else {
      throw CoreError.invalidState("Lifecycle source ownership or writer access cannot be proved.")
    }
    return evidence
  }

  struct Observation {
    let evidence: FileAccessEvidence
    let assessment: UInt32
    let links: UInt64

    @discardableResult
    func requirePrivate() throws -> FileAccessEvidence {
      guard evidence.owner == geteuid(), evidence.mode & 0o7000 == 0,
        assessment == 0, evidence.identity.isDirectory || links == 1
      else { throw CoreError.invalidState("private filesystem access cannot be established") }
      return evidence
    }

    @discardableResult
    func requireNonReplaceableDirectory(
      descriptor: Int32, protectingOwner childOwner: UInt32
    ) throws -> FileAccessEvidence {
      let trustedOwner = evidence.owner == geteuid() || evidence.owner == 0
      let stickyProtection =
        evidence.mode & 0o1000 != 0 && (childOwner == geteuid() || childOwner == 0)
      guard evidence.identity.isDirectory, trustedOwner,
        assessment & UInt32(PLATFORM_ACCESS_EXTERNAL_CONTROL) == 0,
        assessment & UInt32(PLATFORM_ACCESS_EXTERNAL_WRITE) == 0 || stickyProtection,
        platform_access(descriptor, ".", X_OK) == 0
      else {
        throw CoreError.invalidState("filesystem ancestry permits replacement or is unprovable")
      }
      return evidence
    }
  }

  static func read(descriptor: Int32) throws -> Observation {
    var value = platform_file_access()
    // Directory entry churn can advance ctime during the ACL read even if access is
    // unchanged. Accept only a complete kernel observation from a stable generation.
    var deadline: ContinuousClock.Instant?
    var retries = 0
    while platform_read_file_access(descriptor, &value) != 0 {
      let code = errno
      let limit = deadline ?? (.now + .milliseconds(150))
      guard code == EAGAIN, .now < limit else {
        throw CoreError.invalidState("cannot capture descriptor access evidence: \(code)")
      }
      deadline = limit
      retries += 1
      switch retries {
      case 1...3: continue
      case 4: usleep(100)
      case 5: usleep(500)
      default: usleep(1000)
      }
    }
    defer { platform_dispose_file_access(&value) }
    #if os(macOS)
      let format = ACLFormat.darwinExternal
    #else
      let format = ACLFormat.linuxPOSIX
    #endif
    let evidence = Self(
      identity: FileObjectIdentity(value.info), owner: value.info.st_uid,
      group: value.info.st_gid, mode: value.info.st_mode & 0o7777, aclFormat: format,
      acl: value.acl.map { Data(bytes: $0, count: value.acl_size) } ?? Data(),
      defaultACL: value.default_acl.map { Data(bytes: $0, count: value.default_acl_size) } ?? Data()
    )
    return Observation(
      evidence: evidence, assessment: value.assessment, links: UInt64(value.info.st_nlink))
  }
}

extension DirectoryHandle {
  func accessEvidence() throws -> FileAccessEvidence {
    try FileAccessEvidence.capture(descriptor: descriptor)
  }

  /// The entry and ACL are read through the same no-follow descriptor. Comparing
  /// this result on every pinned ancestor detects replacement as well as access drift.
  func accessEvidence(_ name: String) throws -> FileAccessEvidence? {
    try requireAccessComponent(name)
    guard let before = try info(name) else { return nil }
    let file = openat(descriptor, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard file >= 0 else {
      if let exhaustion = OpenFileLimitError(errno, at: url.appendingPathComponent(name)) {
        throw exhaustion
      }
      throw CoreError.invalidState("cannot open entry for access evidence")
    }
    defer { close(file) }
    let result = try FileAccessEvidence.capture(descriptor: file)
    guard result.identity == FileObjectIdentity(before),
      let after = try info(name), Self.sameGeneration(before, after)
    else { throw CoreError.invalidState("entry changed while capturing access evidence") }
    return result
  }

  func requireUserControlledFile(_ name: String, matching expected: stat) throws {
    try requireAccessComponent(name)
    let file = openat(descriptor, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard file >= 0 else { throw CoreError.unsafePath("cannot open user-controlled file") }
    defer { close(file) }
    let evidence = try FileAccessEvidence.requireUserControlledFile(descriptor: file)
    guard evidence.identity == FileObjectIdentity(expected), let observed = try info(name),
      Self.sameGeneration(expected, observed)
    else { throw CoreError.invalidState("user-controlled file changed while reading") }
  }

  /// Returns an empty verified inode. No producer receives a writable payload
  /// path before verification; inherited ACLs are retained and evaluated as found.
  func createPrivateFile(
    _ name: String, executable: Bool = false, durable: Bool = true
  ) throws -> PrivateFileHandle {
    try requireAccessComponent(name)
    let parentEvidence = try privateCreationParent()
    let file = openat(
      descriptor, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
      executable ? 0o700 : 0o600)
    guard file >= 0 else {
      let code = errno
      if let exhaustion = OpenFileLimitError(code, at: url.appendingPathComponent(name)) {
        throw exhaustion
      }
      throw CoreError.invalidState("cannot create private file: \(code)")
    }
    var retained = false
    defer { if !retained { close(file) } }
    var created = stat()
    guard fstat(file, &created) == 0 else {
      throw CoreError.invalidState("cannot identify created private file")
    }
    do {
      let evidence = try FileAccessEvidence.requirePrivate(descriptor: file)
      try parentEvidence.validate(descriptor: descriptor)
      guard try accessEvidence(name) == evidence else {
        throw CoreError.invalidState("private file changed during creation")
      }
      let result = PrivateFileHandle(
        descriptor: file, parent: self, name: name, evidence: evidence,
        parentEvidence: parentEvidence, durable: durable)
      retained = true
      return result
    } catch {
      try? removeEmptyPrivateCreation(
        name, identity: FileObjectIdentity(created), directory: false,
        parentEvidence: parentEvidence, durable: durable)
      throw error
    }
  }

  func createPrivateDirectory(_ name: String, durable: Bool = true) throws -> DirectoryHandle {
    try requireAccessComponent(name)
    let parentEvidence = try privateCreationParent()
    guard mkdirat(descriptor, name, 0o700) == 0 else {
      throw CoreError.invalidState("cannot create private directory: \(errno)")
    }
    return try admitCreatedPrivateDirectory(
      name, parentEvidence: parentEvidence, durable: durable)
  }

  /// Creates a private directory or opens it if a concurrent writer created it first.
  /// Callers must still verify privacy and non-replaceability on the opened handle.
  func openOrCreatePrivateDirectory(_ name: String, durable: Bool = true) throws -> DirectoryHandle
  {
    try requireAccessComponent(name)
    if try info(name) != nil { return try child(name) }
    let parentEvidence = try privateCreationParent()
    if mkdirat(descriptor, name, 0o700) != 0 {
      let code = errno
      if code == EEXIST { return try child(name) }
      throw CoreError.invalidState("cannot create private directory: \(code)")
    }
    return try admitCreatedPrivateDirectory(
      name, parentEvidence: parentEvidence, durable: durable)
  }

  /// Creates an empty private file if absent, tolerating a concurrent creator (`EEXIST`).
  /// Callers must still call `requirePrivateAccess(_:)` before using the file.
  func ensurePrivateFile(_ name: String, executable: Bool = false, durable: Bool = true) throws {
    try requireAccessComponent(name)
    if try info(name) != nil { return }
    let parentEvidence = try privateCreationParent()
    let file = openat(
      descriptor, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
      executable ? 0o700 : 0o600)
    guard file >= 0 else {
      let code = errno
      if code == EEXIST { return }
      if let exhaustion = OpenFileLimitError(code, at: url.appendingPathComponent(name)) {
        throw exhaustion
      }
      throw CoreError.invalidState("cannot create private file: \(code)")
    }
    defer { close(file) }
    var created = stat()
    guard fstat(file, &created) == 0 else {
      throw CoreError.invalidState("cannot identify created private file")
    }
    do {
      let evidence = try FileAccessEvidence.requirePrivate(descriptor: file)
      try parentEvidence.validate(descriptor: descriptor)
      guard try accessEvidence(name) == evidence else {
        throw CoreError.invalidState("private file changed during creation")
      }
    } catch {
      try? removeEmptyPrivateCreation(
        name, identity: FileObjectIdentity(created), directory: false,
        parentEvidence: parentEvidence, durable: durable)
      throw error
    }
  }

  private func admitCreatedPrivateDirectory(
    _ name: String, parentEvidence: FileAccessEvidence, durable: Bool
  ) throws -> DirectoryHandle {
    guard let created = try info(name) else {
      throw CoreError.invalidState("private directory disappeared during creation")
    }
    do {
      let directory = try child(name, matching: created)
      let evidence = try FileAccessEvidence.requirePrivate(descriptor: directory.descriptor)
      try parentEvidence.validate(descriptor: descriptor)
      guard try accessEvidence(name) == evidence else {
        throw CoreError.invalidState("private directory changed during creation")
      }
      if durable {
        try directory.sync()
        try sync()
      }
      return directory
    } catch {
      try? removeEmptyPrivateCreation(
        name, identity: FileObjectIdentity(created), directory: true,
        parentEvidence: parentEvidence,
        durable: durable
      )
      throw error
    }
  }

  private func privateCreationParent() throws -> FileAccessEvidence {
    let evidence = try FileAccessEvidence.requireNonReplaceableDirectory(
      descriptor: descriptor, protectingOwner: geteuid())
    guard platform_access(descriptor, ".", W_OK | X_OK) == 0 else {
      throw CoreError.invalidState("private creation requires writable directory access")
    }
    return evidence
  }

  private func removeEmptyPrivateCreation(
    _ name: String, identity: FileObjectIdentity, directory: Bool,
    parentEvidence: FileAccessEvidence, durable: Bool = true
  ) throws {
    // If the namespace lost its protection, retain the empty object for its owner
    // rather than risking an unlink of an external replacement.
    try parentEvidence.validate(descriptor: descriptor)
    guard try info(name).map(FileObjectIdentity.init) == identity else { return }
    // A failed creation has never received bytes. rmdir also refuses unexpected children.
    guard unlinkat(descriptor, name, directory ? AT_REMOVEDIR : 0) == 0 else { return }
    if durable { try sync() }
  }
}

/// The parent remains pinned until the last write. Publication, full path ancestry,
/// durable journal ownership and eventual disposal remain the transaction's duties.
final class PrivateFileHandle {
  let descriptor: Int32
  let evidence: FileAccessEvidence
  private let parent: DirectoryHandle
  private let name: String
  private let parentEvidence: FileAccessEvidence
  private let durable: Bool

  fileprivate init(
    descriptor: Int32, parent: DirectoryHandle, name: String, evidence: FileAccessEvidence,
    parentEvidence: FileAccessEvidence, durable: Bool
  ) {
    self.descriptor = descriptor
    self.parent = parent
    self.name = name
    self.evidence = evidence
    self.parentEvidence = parentEvidence
    self.durable = durable
  }

  deinit { close(descriptor) }

  func write(_ data: Data) throws {
    try parentEvidence.validate(descriptor: parent.descriptor)
    guard try FileAccessEvidence.requirePrivate(descriptor: descriptor) == evidence,
      try parent.accessEvidence(name) == evidence
    else { throw CoreError.invalidState("private file access changed before writing") }
    try data.withUnsafeBytes { bytes in
      var offset = 0
      while offset < bytes.count {
        let count = CPlatform.write(
          descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { throw CoreError.invalidState("cannot write private file") }
        offset += count
      }
    }
    if durable {
      guard DirectoryHandle.descriptorBarrier(descriptor) == 0 else {
        throw CoreError.invalidState("cannot synchronize private file")
      }
      try parent.sync()
    }
  }
}

private func requireAccessComponent(_ name: String) throws {
  guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
    throw CoreError.invalidState("access operation requires one path component")
  }
}

/// Ordered physical ancestry, derived from a registered target rather than journal paths.
/// A prefix can describe a not-yet-created parent during preparation only.
struct DirectoryAccessEvidence: Codable, Equatable, Sendable {
  let directories: [FileAccessEvidence]

  static func capture(at url: URL) throws -> Self {
    try captureOpening(at: url).ancestry
  }

  /// A missing suffix contributes no evidence and leaves no open leaf descriptor.
  static func captureOpening(at url: URL) throws -> (ancestry: Self, handle: DirectoryHandle?) {
    let url = url.standardizedFileURL
    var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard descriptor >= 0 else {
      if let exhaustion = OpenFileLimitError(errno, at: url) { throw exhaustion }
      throw CoreError.unsafePath("cannot open access ancestry")
    }
    defer { if descriptor >= 0 { close(descriptor) } }
    var current = try FileAccessEvidence.read(descriptor: descriptor)
    var evidence = [current.evidence]
    for (index, name) in url.pathComponents.dropFirst().enumerated() {
      let alias = index == 0 && platform_system_alias(name)
      let next = openat(
        descriptor, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | (alias ? 0 : O_NOFOLLOW))
      if next < 0 {
        let code = errno
        if let exhaustion = OpenFileLimitError(code, at: url) { throw exhaustion }
        guard code == ENOENT else { throw CoreError.unsafePath("cannot open access ancestry") }
        try current.requireNonReplaceableDirectory(
          descriptor: descriptor, protectingOwner: geteuid())
        return (Self(directories: evidence), nil)
      }
      do {
        let child = try FileAccessEvidence.read(descriptor: next)
        try current.requireNonReplaceableDirectory(
          descriptor: descriptor, protectingOwner: child.evidence.owner)
        current = child
        evidence.append(child.evidence)
      } catch {
        close(next)
        throw error
      }
      close(descriptor)
      descriptor = next
    }
    try current.requireNonReplaceableDirectory(descriptor: descriptor, protectingOwner: geteuid())
    let handle = DirectoryHandle(owning: descriptor, at: url)
    descriptor = -1
    return (Self(directories: evidence), handle)
  }

  /// Check access on the descriptors used by durable writer admission.
  static func captureCreating(at url: URL) throws -> (ancestry: Self, handle: DirectoryHandle) {
    var current: FileAccessEvidence.Observation?
    var directories: [FileAccessEvidence] = []
    func observe(_ descriptor: Int32) throws -> FileAccessEvidence.Observation {
      if let current { return current }
      let root = try FileAccessEvidence.read(descriptor: descriptor)
      current = root
      directories.append(root.evidence)
      return root
    }
    let handle = try DirectoryHandle(
      at: url, create: true,
      access: .init(
        beforeCreation: { parent in
          try observe(parent).requireNonReplaceableDirectory(
            descriptor: parent, protectingOwner: geteuid())
        },
        openedChild: { parent, child in
          let previous = try observe(parent)
          let next = try FileAccessEvidence.read(descriptor: child)
          try previous.requireNonReplaceableDirectory(
            descriptor: parent, protectingOwner: next.evidence.owner)
          current = next
          directories.append(next.evidence)
        }))
    try observe(handle.descriptor).requireNonReplaceableDirectory(
      descriptor: handle.descriptor, protectingOwner: geteuid())
    return (Self(directories: directories), handle)
  }

  func validate(at url: URL, allowingCreation: Bool = false) throws {
    _ = try validateOpening(at: url, allowingCreation: allowingCreation)
  }

  func validateOpening(at url: URL, allowingCreation: Bool = false) throws
    -> (ancestry: Self, handle: DirectoryHandle?)
  {
    let current = try Self.captureOpening(at: url)
    guard
      allowingCreation
        ? current.ancestry.directories.starts(with: directories) : current.ancestry == self
    else { throw CoreError.invalidState("filesystem access ancestry changed during preparation") }
    return current
  }

}

extension DirectoryHandle {
  @discardableResult
  func requirePrivateAccess(_ name: String, matching expected: FileAccessEvidence? = nil) throws
    -> FileAccessEvidence
  {
    try requireAccessComponent(name)
    let file = openat(descriptor, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard file >= 0 else {
      if let exhaustion = OpenFileLimitError(errno, at: url.appendingPathComponent(name)) {
        throw exhaustion
      }
      throw CoreError.invalidState("cannot open private object")
    }
    defer { close(file) }
    let evidence = try FileAccessEvidence.requirePrivate(descriptor: file)
    guard expected == nil || expected == evidence,
      try info(name).map(FileObjectIdentity.init) == evidence.identity
    else { throw CoreError.invalidState("private object access changed") }
    return evidence
  }
}
