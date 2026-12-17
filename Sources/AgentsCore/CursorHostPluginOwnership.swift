import Foundation

extension HostPluginConfigurationRoute {
  static let cursorReceiptsFileName = "cursor-host-plugins.json"

  private struct CursorReceipt: Codable {
    let route: NativeTargetRoute
    let sourcePath: String
    let source: FileObjectIdentity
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

  /// Component preparation already holds the scope and native route lock.
  /// Returns the plugin ID when a stale host-sync receipt exists for an absent or replaced target.
  @discardableResult
  package static func requireCursorComponentAuthority(
    for target: MaterializationTarget, store: StateStore
  ) throws -> String? {
    guard NativeTargetRoute.targetRoute(target.path)?.isCursorLocalPlugin == true else {
      return nil
    }
    let id = target.url.lastPathComponent
    guard let receipt = try cursorReceipts(in: store).records[id] else { return nil }
    let parent = try DirectoryAccessEvidence.captureOpening(
      at: target.url.deletingLastPathComponent()
    )
    .handle
    if let info = try parent?.info(id), receipt.installed == FileObjectIdentity(info) {
      throw CoreError.unsupported("A hostPlugin declaration owns Cursor plugin directory '\(id)'.")
    }
    return id
  }

  /// Clears stale host-sync receipts in the same transaction that publishes a component target.
  package static func stageStaleCursorReceiptCleanup(
    _ ids: Set<String>, in transaction: FileTransaction, store: StateStore
  ) throws {
    guard !ids.isEmpty else { return }
    let (receipts, receiptEvidence) = try cursorReceipts(in: store)
    var next = receipts
    for id in ids.sorted() {
      guard let receipt = next[id] else { continue }
      let target = try store.nativeTarget(for: cursorBundleRoute(id: id))
      let parent = try DirectoryAccessEvidence.captureOpening(
        at: target.url.deletingLastPathComponent()
      )
      .handle
      if let info = try parent?.info(id), receipt.installed == FileObjectIdentity(info) {
        throw CoreError.unsupported(
          "A hostPlugin declaration owns Cursor plugin directory '\(id)'.")
      }
      next.removeValue(forKey: id)
    }
    guard next.count != receipts.count else { return }
    if next.isEmpty {
      try transaction.delete(receiptEvidence.url, expecting: receiptEvidence)
    } else {
      try transaction.replace(
        receiptEvidence.url, with: .data(try StateStore.encode(next)), expecting: receiptEvidence)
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
    distinguishReceiptDrift: Bool = false
  ) throws -> CursorBundleStatus {
    let route = try cursorBundleRoute(id: id)
    return try store.withReadLock(footprint: [route]) {
      try reconcileCursorBundle(
        route, source: source, enabled: enabled, store: store,
        distinguishReceiptDrift: distinguishReceiptDrift)
    }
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
    distinguishReceiptDrift: Bool = false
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
    let ledger = try store.readLedger()
    guard
      !ledger.deployments.contains(where: {
        $0.target.kind == .registered && $0.target.root == route.root && $0.target.path == id
      })
    else { throw conflict }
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
    let origin = URL(fileURLWithPath: sourcePath, isDirectory: true).resolvingSymlinksInPath()
    guard !PathSafety.isContained(origin.path, in: target.url.path),
      !PathSafety.isContained(target.url.path, in: origin.path)
    else {
      throw CoreError.unsupported("The Cursor plugin source overlaps its local copy destination.")
    }
    guard !PathSafety.isContained(store.physicalDirectory.path, in: origin.path) else {
      throw CoreError.unsupported("The Cursor plugin source contains the user state directory.")
    }
    let destination = try TargetPrecondition(target.url)
    guard destination.snapshot?.identity == installed else { throw conflict }

    if !enabled {
      let sourceDirectory = try DirectoryHandle(at: origin)
      guard let receipt, try sourceDirectory.objectIdentity == receipt.source,
        receipt.sourcePath.utf8.elementsEqual(sourcePath.utf8),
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

    let sourceEvidence = try TargetPrecondition(origin)
    guard let snapshot = sourceEvidence.snapshot, snapshot.identity.isDirectory else {
      throw CoreError.notFound(sourcePath)
    }
    guard
      installed == nil
        || (receipt?.source == snapshot.identity
          && receipt?.sourcePath.utf8.elementsEqual(sourcePath.utf8) == true)
    else { throw conflict }
    try PathSafety.validateCopyLinks(origin)
    if installed != nil, destination.snapshot?.digest == snapshot.digest,
      receipt?.digest == snapshot.digest
    {
      return .init(destination: target.url, installed: true, change: nil)
    }
    if let transaction {
      try transaction.replace(target.url, with: .copy(origin), expecting: destination)
      transaction.requireUnchanged(since: sourceEvidence)
      try transaction.stageCursorPluginReceipt(at: receiptEvidence, for: target) {
        identity, digest in
        var next = receipts
        next[id] = .init(
          route: route, sourcePath: sourcePath, source: snapshot.identity,
          installed: identity, digest: digest)
        return try StateStore.encode(next)
      }
      try transaction.commit()
    }
    return .init(
      destination: target.url, installed: installed != nil,
      change: installed == nil ? .install : .refresh)
  }
}
