import Foundation

/// Captures existing ancestry and the final entry without following that entry's link.
/// Missing ancestors may be created, but existing ancestors cannot be exchanged.
package struct PathIdentity: Sendable {
  fileprivate struct Parent: Sendable {
    let logical: URL
    let physical: URL
    private let ancestors: [(String, FileObjectIdentity)]

    init(_ url: URL) throws {
      logical = url
      physical = url.resolvingSymlinksInPath().standardizedFileURL
      var ancestors: [(String, FileObjectIdentity)] = []
      var components = physical.path.utf8[...]
      while components.count > 1 {
        let path = String(decoding: components, as: UTF8.self)
        if let value = try PathIdentity.read(path) { ancestors.append((path, value)) }
        guard let slash = components.lastIndex(of: 47) else { break }
        components = components[..<slash]
      }
      self.ancestors = ancestors
    }

    func validate(for target: URL) throws {
      guard
        logical.resolvingSymlinksInPath().standardizedFileURL.path.utf8.elementsEqual(
          physical.path.utf8)
      else {
        throw CoreError.invalidState("path changed during preparation: \(target.path)")
      }
      for (path, value) in ancestors where try PathIdentity.read(path) != value {
        throw CoreError.invalidState("path ancestry changed during preparation: \(target.path)")
      }
    }

    func openIfPresent() throws -> DirectoryHandle? {
      do {
        return try DirectoryHandle(at: physical, reportMissing: true)
      } catch CoreError.notFound {
        return nil
      }
    }
  }

  private let url: URL
  private let parent: Parent
  private let entry: FileObjectIdentity?
  fileprivate var exists: Bool { entry != nil }

  package init(_ url: URL) throws {
    try self.init(url, parent: Parent(url.deletingLastPathComponent()))
  }

  fileprivate init(_ url: URL, parent: Parent) throws {
    self.url = url
    self.parent = parent
    entry = try Self.read(parent.physical.appendingPathComponent(url.lastPathComponent).path)
  }

  package func validate() throws {
    try parent.validate(for: url)
    try validateEntry()
  }

  fileprivate func validateEntry(in handle: DirectoryHandle? = nil) throws {
    let current =
      if let handle {
        try handle.info(url.lastPathComponent).map(FileObjectIdentity.init)
      } else {
        try Self.read(parent.physical.appendingPathComponent(url.lastPathComponent).path)
      }
    guard current == entry else {
      throw CoreError.invalidState("path changed during preparation: \(url.path)")
    }
  }

  private static func read(_ path: String) throws -> FileObjectIdentity? {
    var value = stat()
    guard lstat(path, &value) == 0 else {
      if errno == ENOENT { return nil }
      throw CoreError.unsafePath("cannot inspect path: \(path)")
    }
    return FileObjectIdentity(value)
  }
}

/// Prepared evidence checked again before publication, except for targets that the
/// transaction journal verifies itself.
package protocol PreparedEvidence {
  func validate(excludingTargets targets: Set<String>) throws
}

/// State bytes and presence belong to the same generation as the rendered targets.
package struct StatePrecondition: PreparedEvidence {
  private let configParent: PathIdentity.Parent
  private let stateParent: PathIdentity.Parent
  private let installed: (url: URL, evidence: TargetPrecondition, bytes: Data?)
  private let files: [(url: URL, evidence: TargetPrecondition, bytes: Data?)]

  package init(store: StateStore) throws {
    let parent = try PathIdentity.Parent(store.configDirectory)
    self.configParent = parent
    let state = try PathIdentity.Parent(store.stateDirectory)
    self.stateParent = state
    let url = store.installedStateURL
    let stateHandle = try store.openDirectoryIfPresent()
    let capture = try TargetPrecondition.readingFile(
      url, identity: PathIdentity(url, parent: state), parent: stateHandle,
      maximumFileBytes: LedgerLimits.standard.encodedBytes)
    installed = (url, capture.evidence, capture.bytes)
    try installed.evidence.validate()
    let inputs = try [store.declarationURL, store.resolvedURL].map {
      ($0, try PathIdentity($0, parent: parent))
    }
    let directory = try store.openIfPresent(store.configDirectory)
    files = try inputs.map { url, identity in
      let input = try TargetPrecondition.readingFile(url, identity: identity, parent: directory)
      return (url, input.evidence, input.bytes)
    }
    try validate(files, parent: directory, first: store.declarationURL)
  }

  package func evidence(for url: URL) throws -> TargetPrecondition {
    try file(for: url).evidence
  }

  package func bytes(for url: URL) throws -> Data? {
    try file(for: url).bytes
  }

  private func file(for url: URL) throws -> (url: URL, evidence: TargetPrecondition, bytes: Data?) {
    if url == installed.url { return installed }
    guard let file = files.first(where: { $0.url.path == url.standardizedFileURL.path }) else {
      throw CoreError.invalidState("state precondition does not include target")
    }
    return file
  }

  package func validate(excludingTargets targets: Set<String> = []) throws {
    try stateParent.validate(for: installed.url)
    try installed.evidence.validate(excludingTargets: targets)
    let selected = files.filter { !targets.contains($0.url.standardizedFileURL.path) }
    guard let first = selected.first else { return }
    let directory =
      try selected.contains(where: { $0.evidence.exists }) ? configParent.openIfPresent() : nil
    try validate(selected, parent: directory, first: first.url)
  }

  private func validate(
    _ selected: [(url: URL, evidence: TargetPrecondition, bytes: Data?)],
    parent directory: DirectoryHandle?,
    first: URL
  ) throws {
    try configParent.validate(for: first)
    for (_, evidence, _) in selected {
      try evidence.validateEntryIdentity(in: directory)
      try evidence.validateSnapshot(parent: directory)
    }
    try configParent.validate(for: first)
  }

}

/// The generation captured by a plan is also the journal's expected preimage.
package struct TargetPrecondition: Sendable, PreparedEvidence {
  package let url: URL
  let snapshot: FileSnapshot?
  let size: FileSnapshot.CaptureSize
  private let identity: PathIdentity
  private let maximumFileBytes: Int?
  private let pinStore: StateStore?
  private(set) var access: TargetAccessPrecondition?
  package var exists: Bool { snapshot != nil }
  package var isSymbolicLink: Bool { snapshot?.identity.kind == S_IFLNK }
  package var isDirectory: Bool { snapshot?.identity.isDirectory == true }

  package func matchesDirectory(hash: String, executableFlags: [String: Bool]) throws -> Bool {
    guard isDirectory else { return false }
    let parent = try DirectoryHandle(at: physicalURL.deletingLastPathComponent())
    let observed = try FileSnapshot.capture(url.lastPathComponent, from: parent)
    guard observed.snapshot == snapshot else {
      throw CoreError.invalidState("installed directory changed during inspection")
    }
    return "sha256:" + observed.contentHash == hash && observed.executableFlags == executableFlags
  }

  var physicalURL: URL {
    url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(
      url.lastPathComponent
    ).standardizedFileURL
  }

  package init(_ url: URL) throws {
    self.url = url.standardizedFileURL
    maximumFileBytes = nil
    pinStore = nil
    identity = try PathIdentity(url)
    (snapshot, size) = try FileSnapshot.measure(at: url)
    try identity.validate()
  }

  private init(
    url: URL, snapshot: FileSnapshot?, size: FileSnapshot.CaptureSize, identity: PathIdentity,
    maximumFileBytes: Int?
  ) {
    self.url = url.standardizedFileURL
    self.snapshot = snapshot
    self.size = size
    self.identity = identity
    self.maximumFileBytes = maximumFileBytes
    self.pinStore = nil
  }

  /// A pin precondition reads the old tree through the scope's checked cache ancestry.
  package init(materializedPin url: URL, store: StateStore) throws {
    let paths = TransactionPaths(store: store)
    let path = try paths.path(for: url)
    let parent = try paths.pinParent(path)
    let receipts = try store.materializationReceipts(for: path)
    let receipt = receipts.records.targets[try store.materializationReceiptKey(for: path)]
    let observed = try parent?.info(url.lastPathComponent).map(FileObjectIdentity.init)
    let streaming = receipt == nil && observed?.isDirectory == true ? observed : nil
    self.url = url.standardizedFileURL
    identity = try PathIdentity(url)
    maximumFileBytes = nil
    pinStore = store
    if let parent {
      (snapshot, size) = try FileSnapshot.measure(
        url.lastPathComponent, from: parent, streaming: streaming)
    } else {
      (snapshot, size) = (nil, .init())
    }
    guard snapshot?.identity == observed, snapshot?.identity.isDirectory != false else {
      throw CoreError.invalidState("materialized pin is not a stable directory: \(url.path)")
    }
    try identity.validate()
  }

  package func snapshotDigest() throws -> String? {
    try snapshot.map(ResolvedLedgerCodec.digest)
  }

  /// Rendering and its expected preimage use the same opened-file bytes and inode.
  package static func readingFile(_ url: URL, maximumFileBytes: Int? = nil) throws
    -> (bytes: Data?, evidence: Self)
  {
    let identity = try PathIdentity(url)
    let result = try readingFile(url, identity: identity, maximumFileBytes: maximumFileBytes)
    try identity.validate()
    return result
  }

  fileprivate static func readingFile(
    _ url: URL, identity: PathIdentity, parent: DirectoryHandle? = nil,
    maximumFileBytes: Int? = nil
  ) throws -> (bytes: Data?, evidence: Self) {
    let capture: FileSnapshot.Capture
    if let parent {
      capture = try FileSnapshot.captureFile(
        url.lastPathComponent, from: parent, maximumFileBytes: maximumFileBytes)
    } else {
      capture = try FileSnapshot.captureFile(at: url, maximumFileBytes: maximumFileBytes)
    }
    guard capture.snapshot?.isRegular != false else {
      throw CoreError.unsafePath("expected regular file: \(url.path)")
    }
    return (
      capture.bytes,
      Self(
        url: url, snapshot: capture.snapshot, size: capture.size, identity: identity,
        maximumFileBytes: maximumFileBytes
      )
    )
  }

  func capturingAccess() throws -> Self {
    var result = self
    result.access = try TargetAccessPrecondition.capture(at: physicalURL)
    try result.validate()
    return result
  }

  package func sameGeneration(as other: Self) -> Bool {
    url.path == other.url.path && snapshot == other.snapshot && access == other.access
  }

  func validateIdentity() throws { try identity.validate() }

  fileprivate func validateEntryIdentity(in parent: DirectoryHandle?) throws {
    try identity.validateEntry(in: parent)
  }

  package func validate() throws {
    try validateIdentity()
    if let access {
      let observed = try access.validateOpening(at: physicalURL)
      try validateSnapshot(parent: observed)
    } else {
      try validateSnapshot()
    }
  }

  package func validate(excludingTargets targets: Set<String>) throws {
    if !targets.contains(url.path) { try validate() }
  }

  func validateSnapshot(parent: DirectoryHandle? = nil) throws {
    let current: FileSnapshot?
    if let pinStore {
      current = try Self(materializedPin: url, store: pinStore).snapshot
    } else if let parent {
      if let maximumFileBytes {
        current = try FileSnapshot.captureFile(
          url.lastPathComponent, from: parent, maximumFileBytes: maximumFileBytes
        ).snapshot
      } else {
        current = try FileSnapshot.read(url.lastPathComponent, from: parent)
      }
    } else {
      current =
        try maximumFileBytes.map {
          try FileSnapshot.captureFile(at: url, maximumFileBytes: $0).snapshot
        } ?? FileSnapshot.read(at: url)
    }
    guard current == snapshot else {
      throw CoreError.invalidState("target changed during preparation: \(url.path)")
    }
  }
}

struct TargetAccessPrecondition: Equatable, Sendable {
  let ancestry: DirectoryAccessEvidence
  let target: FileAccessEvidence?
  let linkOwner: UInt32?
  let linkGroup: UInt32?

  static func capture(at url: URL) throws -> Self { try captureOpening(at: url).evidence }

  private static func captureOpening(at url: URL) throws -> (
    evidence: Self, handle: DirectoryHandle?
  ) {
    let parentURL = url.deletingLastPathComponent()
    let opening = try DirectoryAccessEvidence.captureOpening(at: parentURL)
    let info = try opening.handle?.info(url.lastPathComponent)
    let link = info.flatMap { $0.st_mode & S_IFMT == S_IFLNK ? $0 : nil }
    let target = try link == nil ? opening.handle?.accessEvidence(url.lastPathComponent) : nil
    return (
      Self(
        ancestry: opening.ancestry, target: target, linkOwner: link?.st_uid, linkGroup: link?.st_gid
      ),
      opening.handle
    )
  }

  func validateOpening(at url: URL) throws -> DirectoryHandle? {
    let observed = try Self.captureOpening(at: url)
    guard observed.evidence == self else {
      throw CoreError.invalidState("target or ancestry access changed during preparation")
    }
    return observed.handle
  }

}

/// An existing selected project, captured without creating lock or state ancestry.
/// Passing this observation never grants authority outside registered transaction targets.
public struct ExistingProjectRoot: Sendable {
  public let directory: URL
  private let identity: FileObjectIdentity

  fileprivate init(directory: URL) throws {
    self.directory = directory.standardizedFileURL
    identity = try DirectoryHandle(at: directory.resolvingSymlinksInPath()).objectIdentity
  }

  func validate() throws { _ = try openValidated() }

  func openValidated() throws -> DirectoryHandle {
    let opened = try DirectoryHandle(at: directory.resolvingSymlinksInPath())
    guard try opened.objectIdentity == identity else {
      throw CoreError.invalidState("selected project root changed")
    }
    return opened
  }

  package func validateForLifecycle() throws { try validate() }

  /// Returns nil for a separately registered external loader; selected-root descendants
  /// are opened from the pinned descriptor and never recreate the selected pathname.
  func descendant(
    at url: URL, from root: DirectoryHandle, create: Bool,
    checkpoint: (DirectoryHandle.AncestryStep) throws -> Void = { _ in }
  ) throws -> DirectoryHandle? {
    try validate()
    let prefix = Array(root.url.path.utf8)
    let bytes = Array(url.path.utf8)
    guard bytes == prefix || bytes.starts(with: prefix + [47]) else { return nil }
    let relative = String(
      decoding: bytes.dropFirst(min(prefix.count + 1, bytes.count)), as: UTF8.self)
    let parts = relative.split(separator: "/").map(String.init)
    var current = root
    for (index, name) in parts.enumerated() {
      current =
        try create
        ? current.admitChild(name, depth: parts.count - index - 1, checkpoint: checkpoint)
        : current.child(name)
      try validate()
    }
    return current
  }

  func open(for store: StateStore) throws -> DirectoryHandle {
    guard store.scope == .project,
      directory.path.utf8.elementsEqual(
        store.environment.projectDirectory.standardizedFileURL.path.utf8)
    else { throw CoreError.invalidState("project observation belongs to another scope") }
    return try openValidated()
  }
}

extension StateStore {
  public func captureExistingProjectRoot() throws -> ExistingProjectRoot {
    guard scope == .project else {
      throw CoreError.invalidState("existing project root requires project scope")
    }
    return try ExistingProjectRoot(directory: environment.projectDirectory)
  }
}

/// Exact, absent authoring file owned by one explicit local skill initialization.
package struct SkillInitializationTarget {
  package let file: URL
  let scope: URL
  let descendants: [String]
  let evidence: TargetPrecondition

  fileprivate init(store: StateStore, name: String?, selectedDirectory: String? = nil) throws {
    guard store.scope == .project,
      name == nil || (name == PathSafety.sanitizeName(name!) && !name!.contains("/")),
      selectedDirectory.map({
        !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/")
          && !$0.contains("\\") && !$0.contains("\0")
      }) ?? true
    else { throw CoreError.unsafePath("invalid local skill initialization target") }
    scope = store.stateDirectory
    descendants =
      (selectedDirectory.map { [$0] } ?? [])
      + (name.map { [$0] } ?? []) + ["SKILL.md"]
    file = descendants.reduce(store.environment.projectDirectory.resolvingSymlinksInPath()) {
      $0.appendingPathComponent($1)
    }
    evidence = try TargetPrecondition(file)
    guard evidence.snapshot == nil else {
      throw CoreError.invalidSkill("skill file already exists")
    }
  }
}

extension StateStore {
  package func skillInitializationTarget(named name: String? = nil) throws
    -> SkillInitializationTarget
  {
    try SkillInitializationTarget(store: self, name: name)
  }

  /// Preserves an explicitly selected directory spelling below the observed existing parent.
  package func skillInitializationTarget(
    inChildDirectory directory: String, named name: String? = nil
  ) throws
    -> SkillInitializationTarget
  {
    try SkillInitializationTarget(store: self, name: name, selectedDirectory: directory)
  }
}
