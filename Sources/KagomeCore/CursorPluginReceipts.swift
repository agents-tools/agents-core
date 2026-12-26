import Foundation

extension HostPluginConfigurationRoute {
  static let cursorReceiptsFileName = "cursor-host-plugins.json"

  private struct CursorReceipt: Codable {
    let route: NativeTargetRoute
    let sourcePath: String
    let source: FileObjectIdentity?
    let installed: FileObjectIdentity
    // FileSnapshot.digest covers names, entry types, file bytes, link text and execute bits.
    let digest: String
  }

  package struct CursorBundleStatus: Sendable {
    package enum Change: Sendable { case install, refresh, remove, clearReceipt }

    package let destination: URL
    package let installed: Bool
    package let change: Change?
  }

  private static func cursorBundleRoute(id: String) throws -> NativeTargetRoute {
    try .named(.cursorLocalPlugin, scope: .user, name: id)
  }

  package static func plannedCursorBundleURL(id: String, store: StateStore) throws -> URL {
    try store.nativeTarget(for: cursorBundleRoute(id: id)).url
  }

  private static func cursorReceipts(in store: StateStore) throws
    -> (records: [String: CursorReceipt], evidence: TargetPrecondition)
  {
    let file = store.physicalDirectory.appendingPathComponent(cursorReceiptsFileName)
    let observed = try TargetPrecondition.readingFile(
      file, maximumFileBytes: LedgerLimits.standard.encodedBytes)
    guard let bytes = observed.bytes else { return ([:], observed.evidence) }
    try LedgerAdmission.check(bytes, limits: .standard)
    return (try StateStore.decode(bytes, as: [String: CursorReceipt].self), observed.evidence)
  }

  /// A receipt binds the physical destination generation independently of the portable tree hash.
  package struct CursorPublication {
    let target: MaterializationTarget
    let route: NativeTargetRoute
    let sourcePath: String
    let source: FileObjectIdentity?
    package var refreshReceipt = false
  }

  package static func cursorPublication(
    for target: MaterializationTarget, source: URL?, previousSource: URL?,
    capture: TargetPrecondition,
    retiring: Bool, store: StateStore
  ) throws -> (publication: CursorPublication?, owned: Bool) {
    guard NativeTargetRoute.targetRoute(target.path)?.isCursorLocalPlugin == true else {
      return (nil, false)
    }
    let id = target.url.lastPathComponent
    let route = try cursorBundleRoute(id: id)
    let receipt = try cursorReceipts(in: store).records[id]
    let conflict = CoreError.unsupported("Cursor plugin directory '\(id)' has different ownership.")
    if let receipt, capture.exists {
      guard receipt.route == route, capture.snapshot?.identity == receipt.installed,
        !retiring || capture.snapshot?.digest == receipt.digest
      else { throw conflict }
      let parent = try DirectoryHandle(at: target.url.deletingLastPathComponent())
      guard try parent.names().contains(where: { $0.utf8.elementsEqual(id.utf8) }) else {
        throw conflict
      }
    }
    let owned = receipt != nil && capture.exists
    guard !retiring else { return (nil, owned) }
    let path = source.flatMap { PathSafety.realPath($0.path) }
    let identity: FileObjectIdentity?
    if let path {
      guard let destination = PathSafety.canonicalPath(target.url.path),
        let state = PathSafety.canonicalPath(store.physicalDirectory.path),
        !PathSafety.isContained(path, in: destination),
        !PathSafety.isContained(destination, in: path),
        !PathSafety.isContained(state, in: path)
      else { throw conflict }
      identity = try DirectoryHandle(at: URL(fileURLWithPath: path)).objectIdentity
      if let receipt, owned {
        // An empty Git receipt can be rebound only from the same locked checkout and intact copy.
        if receipt.source == nil, receipt.sourcePath.isEmpty,
          capture.snapshot?.digest == receipt.digest, let previousSource, let source,
          previousSource.path.utf8.elementsEqual(source.path.utf8)
        {
          return (
            .init(
              target: target, route: route, sourcePath: path, source: identity,
              refreshReceipt: true), true
          )
        }
        guard receipt.source == identity, receipt.sourcePath.utf8.elementsEqual(path.utf8) else {
          throw conflict
        }
      }
    } else if let source {
      // Cold replay may outlive the local producer. Retain its last verified identity.
      guard let missing = try missingCursorSourcePath(source),
        receipt == nil || receipt?.sourcePath == missing
      else { throw conflict }
      return (
        .init(target: target, route: route, sourcePath: missing, source: receipt?.source), owned
      )
    } else {
      // Git materializations can be reconstructed at a new inode from the locked commit.
      guard source == nil, !owned || receipt?.source == nil else { throw conflict }
      identity = nil
    }
    return (.init(target: target, route: route, sourcePath: path ?? "", source: identity), owned)
  }

  package static func requireCursorComponentAuthority(
    for target: MaterializationTarget, store: StateStore
  ) throws -> String? {
    guard NativeTargetRoute.targetRoute(target.path)?.isCursorLocalPlugin == true else {
      return nil
    }
    let id = target.url.lastPathComponent
    guard let receipt = try cursorReceipts(in: store).records[id] else { return nil }
    if try TargetPrecondition(target.url).snapshot?.identity == receipt.installed {
      throw CoreError.unsupported("A host plugin owns Cursor plugin directory '\(id)'.")
    }
    return id
  }

  package static func stageCursorReceipts(
    _ publications: [CursorPublication], removing ids: Set<String>,
    in transaction: FileTransaction, store: StateStore
  ) throws {
    guard !publications.isEmpty || !ids.isEmpty else { return }
    let (receipts, evidence) = try cursorReceipts(in: store)
    var next = receipts.filter { !ids.contains($0.key) }
    if publications.isEmpty {
      guard next.count != receipts.count else { return }
      if next.isEmpty {
        try transaction.delete(evidence.url, expecting: evidence)
      } else {
        try transaction.replace(
          evidence.url, with: .data(try StateStore.encode(next)), expecting: evidence)
      }
      return
    }
    try transaction.stageCursorPluginReceipts(at: evidence, for: publications.map(\.target)) {
      installed in
      for (item, snapshot) in zip(publications, installed) {
        next[item.route.basename] = .init(
          route: item.route, sourcePath: item.sourcePath, source: item.source,
          installed: snapshot.identity, digest: snapshot.digest)
      }
      return try StateStore.encode(next)
    }
  }

  package enum CursorBundleReceiptDrift: Error {
    case missingSource, changedCopy

    package var reason: String {
      switch self {
      case .missingSource: "The declared Cursor bundle source is missing."
      case .changedCopy:
        "The installed Cursor plugin differs from its last synchronized copy; it was not removed."
      }
    }
  }

  /// Matches an unresolved source to a receipt only while the receipt's directory still
  /// belongs to this route. The declaration name does not identify a Cursor directory.
  package static func cursorMissingSourceCopyID(source: URL, store: StateStore) throws -> String? {
    guard let path = try missingCursorSourcePath(source) else { return nil }
    let ids = try store.withReadLock {
      try cursorReceipts(in: store).records.compactMap { id, receipt in
        receipt.sourcePath.utf8.elementsEqual(path.utf8) ? id : nil
      }
    }
    guard ids.count == 1, let id = ids.first else { return nil }
    do {
      _ = try cursorBundleStatus(
        id: id, source: source, enabled: false, store: store, distinguishReceiptDrift: true)
      return nil
    } catch CursorBundleReceiptDrift.missingSource {
      return id
    }
  }

  private static func missingCursorSourcePath(_ source: URL) throws -> String? {
    guard try !TargetPrecondition(source).exists else { return nil }
    var ancestor = source
    var missing: [String] = []
    while true {
      if let physical = PathSafety.realPath(ancestor.path) {
        let prefix = physical == "/" ? "" : physical
        return ([prefix] + missing.reversed()).joined(separator: "/")
      }
      guard ancestor.path != "/" else { return nil }
      missing.append(ancestor.lastPathComponent)
      ancestor.deleteLastPathComponent()
    }
  }

  package static func cursorBundleStatus(
    id: String, source: URL, enabled: Bool, store: StateStore,
    committedBundle: TargetPrecondition? = nil, distinguishReceiptDrift: Bool = false
  ) throws -> CursorBundleStatus {
    let route = try cursorBundleRoute(id: id)
    func observe() throws -> CursorBundleStatus {
      try reconcileCursorBundle(
        route, source: source, enabled: enabled, store: store,
        committedBundle: committedBundle, distinguishReceiptDrift: distinguishReceiptDrift)
    }
    if let context = TransactionLockContext.current(store) {
      if context.writable { try store.validateHeldScope() }
      guard context.requestedRoutes.contains(route) else {
        throw CoreError.invalidState("Cursor bundle inspection requires its admitted route")
      }
      return try observe()
    }
    return try store.withReadLock(footprint: [route], observe)
  }

  package static func syncCursorBundle(
    id: String, source: URL, enabled: Bool, store: StateStore,
    declarationEvidence: TargetPrecondition? = nil,
    checkpoint: @escaping (String) throws -> Void = { _ in }
  ) throws -> CursorBundleStatus.Change? {
    let route = try cursorBundleRoute(id: id)
    return try store.withLock(footprint: [route]) {
      let transaction = FileTransaction(store: store, checkpoint: checkpoint)
      if let declarationEvidence {
        try Task.checkCancellation()
        try declarationEvidence.validate()
        transaction.requireUnchanged(since: declarationEvidence)
      }
      return try reconcileCursorBundle(
        route, source: source, enabled: enabled, store: store, transaction: transaction,
        checkCancellation: declarationEvidence != nil,
        distinguishReceiptDrift: declarationEvidence != nil
      ).change
    }
  }

  private static func reconcileCursorBundle(
    _ route: NativeTargetRoute, source: URL, enabled: Bool, store: StateStore,
    transaction: FileTransaction? = nil, checkCancellation: Bool = false,
    committedBundle: TargetPrecondition? = nil, distinguishReceiptDrift: Bool = false
  ) throws -> CursorBundleStatus {
    let target = try store.nativeTarget(for: route)
    let id = route.basename
    let conflict = CoreError.unsupported(
      "A different Cursor plugin already uses directory name '\(id)'.")
    let parent = try DirectoryAccessEvidence.captureOpening(
      at: target.url.deletingLastPathComponent()
    )
    .handle
    let installed = try parent?.info(id).map(FileObjectIdentity.init)
    let (receipts, receiptEvidence) = try cursorReceipts(in: store)
    let receipt = receipts[id]
    func stageReceiptRemoval(in transaction: FileTransaction) throws {
      var next = receipts
      next.removeValue(forKey: id)
      if next.isEmpty {
        try transaction.delete(receiptEvidence.url, expecting: receiptEvidence)
      } else {
        try transaction.replace(
          receiptEvidence.url, with: .data(try StateStore.encode(next)), expecting: receiptEvidence)
      }
    }

    if installed == nil && !enabled {
      if let transaction, receipt != nil {
        let destination = try TargetPrecondition(target.url)
        guard destination.snapshot == nil else { throw conflict }
        transaction.requireUnchanged(since: destination)
        try stageReceiptRemoval(in: transaction)
        if checkCancellation { try Task.checkCancellation() }
        try transaction.commit()
      }
      return .init(
        destination: target.url, installed: false, change: receipt == nil ? nil : .clearReceipt)
    }

    if let installed {
      guard installed.isDirectory, receipt?.route == route, receipt?.installed == installed,
        try parent?.names().contains(where: { $0.utf8.elementsEqual(id.utf8) }) == true
      else { throw conflict }
    }

    guard let sourcePath = PathSafety.realPath(source.path) else {
      if distinguishReceiptDrift, let receipt, let missing = try missingCursorSourcePath(source),
        receipt.sourcePath.utf8.elementsEqual(missing.utf8)
      {
        throw CursorBundleReceiptDrift.missingSource
      }
      throw CoreError.notFound(source.path)
    }
    let origin = URL(fileURLWithPath: sourcePath, isDirectory: true)
    guard let targetPath = PathSafety.canonicalPath(target.url.path),
      !PathSafety.isContained(sourcePath, in: targetPath),
      !PathSafety.isContained(targetPath, in: sourcePath)
    else {
      throw CoreError.unsupported("The Cursor plugin source overlaps its local copy destination.")
    }
    guard let state = PathSafety.canonicalPath(store.physicalDirectory.path),
      !PathSafety.isContained(state, in: sourcePath)
    else {
      throw CoreError.unsupported("The Cursor plugin source contains the user state directory.")
    }
    let destination = try TargetPrecondition(target.url)
    guard destination.snapshot?.identity == installed else { throw conflict }

    func matchesSource(_ identity: FileObjectIdentity) -> Bool {
      guard let receipt else { return false }
      if receipt.source == nil {
        let cache = store.deploymentDirectory.appendingPathComponent("materialized")
        guard receipt.sourcePath.isEmpty, let root = PathSafety.realPath(cache.path) else {
          return false
        }
        return PathSafety.isContained(sourcePath, in: root)
      }
      return receipt.source == identity && receipt.sourcePath.utf8.elementsEqual(sourcePath.utf8)
    }
    if !enabled {
      let sourceDirectory = try DirectoryHandle(at: origin)
      guard let receipt, try matchesSource(sourceDirectory.objectIdentity),
        destination.snapshot?.digest == receipt.digest
      else {
        let drift = CursorBundleReceiptDrift.changedCopy
        if distinguishReceiptDrift { throw drift }
        throw CoreError.unsupported(drift.reason)
      }
      if let transaction {
        try transaction.delete(target.url, expecting: destination)
        try stageReceiptRemoval(in: transaction)
        if checkCancellation { try Task.checkCancellation() }
        try transaction.commit()
      }
      return .init(destination: target.url, installed: true, change: .remove)
    }

    // A local Git checkout owns the copy, but only committed bytes are deployed.
    let sourceEvidence = try committedBundle ?? TargetPrecondition(origin)
    guard let snapshot = sourceEvidence.snapshot, snapshot.identity.isDirectory else {
      throw CoreError.notFound(sourcePath)
    }
    if installed != nil {
      let owner =
        try committedBundle == nil
        ? snapshot.identity : DirectoryHandle(at: origin).objectIdentity
      guard matchesSource(owner) else { throw conflict }
    }
    if committedBundle == nil { try PathSafety.validateCopyLinks(origin) }
    if installed != nil, destination.snapshot?.digest == snapshot.digest,
      receipt?.digest == snapshot.digest
    {
      return .init(destination: target.url, installed: true, change: nil)
    }
    if let transaction {
      try transaction.replace(target.url, with: .copy(origin), expecting: destination)
      transaction.requireUnchanged(since: sourceEvidence)
      try transaction.stageCursorPluginReceipts(at: receiptEvidence, for: [target]) { snapshots in
        var next = receipts
        next[id] = .init(
          route: route, sourcePath: sourcePath, source: snapshot.identity,
          installed: snapshots[0].identity, digest: snapshots[0].digest)
        return try StateStore.encode(next)
      }
      try transaction.commit()
    }
    return .init(
      destination: target.url, installed: installed != nil,
      change: installed == nil ? .install : .refresh)
  }
}
