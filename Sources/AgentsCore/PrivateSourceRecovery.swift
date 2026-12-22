import CPlatform
import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Independent of shared acquisitions and any project location. Only ZIPs constitute recovery
/// authority. Each scope reservation protects both its visible generation and the pending one.
struct PrivateSourceRecovery {
  struct Reference: Hashable, Sendable {
    let transport: String
    let archive: SourceArchiveEvidence

    var key: String {
      AcquisitionCache.key([
        ("repository", Data(transport.utf8)),
        ("request", Data(archive.effectiveURL.absoluteString.utf8)),
        ("flavor", Data(archive.flavor.rawValue.utf8)),
        ("tree", Data(archive.treeDigest.utf8)),
        ("representation", Data((archive.requiredArchiveDigest ?? "tree").utf8)),
      ])
    }
  }

  let environment: RuntimeEnvironment

  private var root: URL { Self.root(environment: environment) }

  static func root(environment: RuntimeEnvironment) -> URL {
    environment.homeDirectory.appendingPathComponent(".agents-source-recovery", isDirectory: true)
  }

  static func makeWorkspace(
    prefix: String, temporaryBase: URL = FileManager.default.temporaryDirectory
  ) throws -> DirectoryHandle {
    let parent = try DirectoryHandle(at: temporaryBase.resolvingSymlinksInPath())
    return try parent.createPrivateDirectory(prefix + UUID().uuidString, durable: false)
  }

  static func removeWorkspace(_ directory: DirectoryHandle) throws {
    let parent = try DirectoryHandle(at: directory.url.deletingLastPathComponent())
    try parent.removeDisposable(directory.url.lastPathComponent, identity: directory.objectIdentity)
  }

  func requirePublicationAccess() throws {
    let home = root.deletingLastPathComponent()
    let parent = try DirectoryHandle(at: home)
    _ = try DirectoryAccessEvidence.capture(at: home)
    guard platform_access(parent.descriptor, ".", W_OK | X_OK) == 0 else {
      throw SourceAccessError.recoveryUnavailable
    }
    if let store = try directory(create: false),
      platform_access(store.descriptor, ".", W_OK | X_OK) != 0
    {
      throw SourceAccessError.recoveryUnavailable
    }
  }

  func treeURL(_ reference: Reference) -> URL {
    root.appendingPathComponent(reference.key).appendingPathComponent("tree", isDirectory: true)
  }

  func read(_ reference: Reference) throws -> (Data, VerifiedVCSArchive)? {
    guard let store = try directory(create: false),
      try store.info(reference.key) != nil
    else { return nil }
    guard try store.requirePrivateAccess(reference.key).mode == 0o700 else {
      throw SourceAccessError.recoveryUnavailable
    }
    return try read(reference, entry: store.child(reference.key))
  }

  private func read(
    _ reference: Reference, entry: DirectoryHandle
  ) throws -> (Data, VerifiedVCSArchive)? {
    guard try entry.info("archive") != nil else { return nil }
    let access = try entry.requirePrivateAccess("archive")
    guard access.mode == 0o600 else { throw SourceAccessError.recoveryUnavailable }
    let stored = try entry.read("archive", maximumBytes: VerifiedVCSArchive.compressedLimit + 71)
    guard stored.count >= 71 else { throw SourceAccessError.invalidArchive }
    let digest = String(decoding: stored.prefix(71), as: UTF8.self)
    let bytes = Data(stored.dropFirst(71))
    guard "sha256:" + FileHash.sha256Hex(data: bytes) == digest else {
      throw SourceAccessError.invalidArchive
    }
    let verified = try VerifiedVCSArchive(bytes)
    try reference.archive.verify(verified)
    return (bytes, verified)
  }

  func withPublication<T>(
    store scope: StateStore, previous: Set<Reference>, next: Set<Reference>,
    acquiring: Set<Reference>? = nil,
    captures: GitAcquisitionCaptures?, policy: EffectiveSourcePolicy,
    offline: Bool, checkpoint: (String) throws -> Void, _ body: () throws -> T
  ) throws -> T {
    guard !previous.isEmpty || !next.isEmpty || FileManager.default.fileExists(atPath: root.path)
    else {
      return try body()
    }
    let store = try directory(create: true)!
    return try FileLock.withLock(in: store, named: "lock") {
      let reservation = try Reservation(scope)
      let reserved = try existingKeys(for: reservation, scope: scope, in: store) ?? []
      for (index, reference) in (acquiring ?? next).sorted(by: { $0.key < $1.key }).enumerated() {
        let route = try SourceRoute(
          SourceDeclaration(kind: .git, location: reference.transport),
          environment: environment, policy: policy)
        guard let request = try route.requireRecordedArchive(reference.archive) else {
          throw SourceAccessError.routeChanged
        }
        let entry =
          try store.info(reference.key) == nil
          ? store.createPrivateDirectory(reference.key) : store.child(reference.key)
        guard try store.requirePrivateAccess(reference.key).mode == 0o700 else {
          throw SourceAccessError.recoveryUnavailable
        }
        let verified: VerifiedVCSArchive
        if let (_, existing) = try read(reference, entry: entry) {
          verified = existing
        } else {
          let bytes: Data
          if let captured = try captures?.readArchive(reference) {
            bytes = captured
          } else {
            guard !offline else { throw SourceAccessError.recoveryUnavailable }
            bytes = try Self.download(request, route: route, environment: environment)
          }
          verified = try VerifiedVCSArchive(bytes)
          try reference.archive.verify(verified)
          try entry.removeFiles(["archive-next"])
          let file = try entry.createPrivateFile("archive-next")
          try file.write(Data(verified.byteDigest.utf8) + bytes)
          guard renameat(entry.descriptor, "archive-next", entry.descriptor, "archive") == 0 else {
            throw SourceAccessError.recoveryUnavailable
          }
          try entry.sync()
        }
        try checkpoint("archive.recovery.\(index).bytes")
        let tree = entry.url.appendingPathComponent("tree")
        if try !verified.matches(tree) {
          let staging = "tree-" + UUID().uuidString
          _ = try verified.extract(named: staging, in: entry, environment: environment)
          try entry.replaceRecoveryTree(staging: staging)
        }
      }
      // Keep both generations until the scope transaction has committed. A crashed publish
      // leaves the superset; only this scope reconciles it after its journal is recovered.
      try record(previous.union(next), retaining: reserved, reservation: reservation, in: store)
      try checkpoint("archive.recovery.reserved")
      let result = try body()
      try record(next, reservation: reservation, in: store)
      try checkpoint("archive.recovery.committed")
      try prune(store)
      return result
    }
  }

  func reconcile(scope: StateStore) throws {
    guard FileManager.default.fileExists(atPath: root.path),
      let store = try directory(create: false)
    else { return }
    try FileLock.withLock(in: store, named: "lock") {
      let reservation = try Reservation(scope)
      guard let reserved = try existingKeys(for: reservation, scope: scope, in: store) else {
        return
      }
      // Until adoption, a legacy reservation is the only evidence of the prior checkout.
      let applied = try scope.readCheckoutState()?.appliedLedger
      let references = try scope.retentionReferences(applied: applied)
      try record(
        references.archives, retaining: applied == nil ? reserved : [], reservation: reservation,
        in: store
      )
      try prune(store)
    }
  }

  private struct Reservation: Codable {
    let version: Int
    let statePath: String
    let livenessPath: String
    var keys: [String]

    var name: String { Self.name(for: statePath) }

    static func name(for path: String) -> String {
      "scope-" + FileHash.sha256Hex(data: Data(path.utf8))
    }

    init(_ scope: StateStore) throws {
      // The scope root exists before its state directory does. Keep the POSIX spelling
      // throughout so macOS Foundation cannot shorten /private/var or /private/tmp.
      let root =
        scope.scope == .project
        ? scope.environment.projectDirectory : scope.environment.homeDirectory
      guard let physical = PathSafety.realPath(root.path) else {
        throw SourceAccessError.recoveryUnavailable
      }
      version = 2
      statePath = (physical == "/" ? "" : physical) + "/" + scope.directory.lastPathComponent
      livenessPath = scope.scope == .project ? physical : statePath
      keys = []
    }
  }

  private func existingKeys(
    for reservation: Reservation, scope: StateStore, in store: DirectoryHandle
  ) throws -> [String]? {
    let name = reservation.name
    let current = try store.info(name) == nil ? nil : readReservation(name, in: store).keys
    #if os(macOS)
      // Publish the union before removing a reservation keyed by Foundation's shorter spelling.
      let legacy = Reservation.name(for: scope.physicalDirectory.standardizedFileURL.path)
      if legacy != name, try store.info(legacy) != nil {
        let keys = try readReservation(legacy, in: store).keys + (current ?? [])
        try record([], retaining: keys, reservation: reservation, in: store)
        try store.removeFiles([legacy])
        return keys
      }
    #endif
    return current
  }

  private func record(
    _ references: Set<Reference>, retaining prior: [String] = [], reservation: Reservation,
    in store: DirectoryHandle
  )
    throws
  {
    let name = reservation.name
    let keys = Set(references.map(\.key)).union(prior)
    if keys.isEmpty {
      try store.removeFiles([name])
    } else {
      var record = reservation
      record.keys = keys.sorted()
      let bytes = try StateStore.encode(record)
      try LedgerAdmission.check(bytes, limits: .standard)
      guard record.keys.count <= LedgerLimits.standard.entries else {
        throw SourceAccessError.recoveryUnavailable
      }
      try store.replaceFile(
        name, through: name + ".next", with: bytes, afterWrite: {}, afterRename: {})
    }
  }

  private func readReservation(_ name: String, in store: DirectoryHandle) throws -> (
    keys: [String], live: String?
  ) {
    guard Self.isKey(String(name.dropFirst(6))), let info = try store.info(name),
      info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
      try store.requirePrivateAccess(name).mode == 0o600
    else { throw SourceAccessError.recoveryUnavailable }
    let bytes = try store.read(
      name, matching: info, maximumBytes: LedgerLimits.standard.encodedBytes)
    try LedgerAdmission.check(bytes, limits: .standard)
    let keys: [String]
    var live: String?
    if let legacy = try? JSONDecoder().decode([String].self, from: bytes) {
      keys = legacy
    } else {
      let record = try StateStore.decode(bytes, as: Reservation.self)
      let path = record.statePath
      let root = record.livenessPath
      guard record.version == 2, name == record.name,
        root.hasPrefix("/"), !root.contains("\0"),
        root == "/"
          || root.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
        (path.utf8.elementsEqual(root.utf8) && path.hasSuffix("/.agents"))
          || path.utf8.elementsEqual((root == "/" ? "/.agent" : root + "/.agent").utf8)
      else { throw SourceAccessError.recoveryUnavailable }
      keys = record.keys
      live = root
    }
    guard keys.count <= LedgerLimits.standard.entries, keys.allSatisfy(Self.isKey) else {
      throw SourceAccessError.recoveryUnavailable
    }
    return (keys, live)
  }

  private func confirmedMissing(_ path: String) -> Bool {
    var parts = path.split(separator: "/")
    guard let leaf = parts.popLast() else { return false }
    do {
      // DirectoryHandle admits only immutable macOS root aliases for older records.
      let parent = try DirectoryHandle(
        at: URL(fileURLWithPath: "/" + parts.joined(separator: "/"), isDirectory: true))
      return try parent.info(String(leaf)) == nil
    } catch { return false }
  }

  private func prune(_ store: DirectoryHandle) throws {
    let names = try store.names()
    var retained = Set<String>()
    var expired = [String]()
    for name in names where name.hasPrefix("scope-") && !name.hasSuffix(".next") {
      let reservation = try readReservation(name, in: store)
      if let live = reservation.live, confirmedMissing(live) {
        expired.append(name)
      } else {
        retained.formUnion(reservation.keys)
      }
    }
    var disposable = [(String, FileObjectIdentity)]()
    for name in names where Self.isKey(name) && !retained.contains(name) {
      let access = try store.requirePrivateAccess(name)
      guard access.mode == 0o700, access.identity.isDirectory else {
        throw SourceAccessError.recoveryUnavailable
      }
      disposable.append((name, access.identity))
    }
    try store.removeFiles(expired)
    for (name, identity) in disposable {
      try store.removeDisposable(name, identity: identity)
    }
    try store.sync()
  }

  static func isKey(_ name: String) -> Bool {
    name.utf8.count == 64
      && name.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  private func directory(create: Bool) throws -> DirectoryHandle? {
    let home = root.deletingLastPathComponent()
    _ = try DirectoryAccessEvidence.capture(at: home)
    guard let parent = try? DirectoryHandle(at: home) else {
      if create { throw SourceAccessError.recoveryUnavailable }
      return nil
    }
    let name = root.lastPathComponent
    if try parent.info(name) == nil {
      guard create else { return nil }
      do { _ = try parent.createPrivateDirectory(name) } catch {
        guard try parent.info(name) != nil else { throw error }
      }
    }
    let access = try parent.requirePrivateAccess(name)
    guard access.mode == 0o700 else { throw SourceAccessError.recoveryUnavailable }
    return try parent.child(name)
  }

  static func download(
    _ request: VCSArchiveRequest, route: SourceRoute, environment: RuntimeEnvironment
  ) throws -> Data {
    var get = URLRequest(url: request.url)
    get.httpMethod = "GET"
    get.setValue("application/zip", forHTTPHeaderField: "Accept")
    if let binding = try route.credential(environment.sourceAccess) {
      get.setValue("Bearer " + (try binding.value()), forHTTPHeaderField: "Authorization")
    }
    let response = try PackageSourceHTTP.read(get, maximumBytes: VerifiedVCSArchive.compressedLimit)
    guard response.status == 200 else { throw SourceAccessError.requestFailed }
    return response.body
  }
}

extension DirectoryHandle {
  fileprivate func replaceRecoveryTree(staging: String) throws {
    if try info("tree") == nil {
      guard renameat(descriptor, staging, descriptor, "tree") == 0 else {
        throw SourceAccessError.recoveryUnavailable
      }
    } else {
      guard platform_exchange(descriptor, staging, descriptor, "tree") == 0 else {
        throw SourceAccessError.recoveryUnavailable
      }
      try FileManager.default.removeItem(at: url.appendingPathComponent(staging))
    }
    try sync()
  }
}
