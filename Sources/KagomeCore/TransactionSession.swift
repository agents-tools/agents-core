import Foundation

/// One commit or recovery pass over the scope journal under the writer lock.
final class TransactionSession {
  var journal: TransactionJournal
  let directory: DirectoryHandle
  let parents: [DirectoryHandle]
  let checkpoint: (String) throws -> Void
  let resources: [SharedResource]
  private let outcome: TransactionOutcome?
  /// Logical project-root authorization is checked separately from opened physical parents.
  private let roots: [String: DirectoryHandle]
  private let nativeRoots: [String: NativeRootAuthority]
  /// Devices whose atomic renames passed a probe during this session only; `st_dev` values
  /// can be reused by another filesystem after an unmount.
  var capableDevices: Set<UInt64> = []

  init(
    journal: TransactionJournal, directory: DirectoryHandle, parents: [DirectoryHandle],
    checkpoint: @escaping (String) throws -> Void, resources: [SharedResource] = [],
    roots: [String: DirectoryHandle] = [:], nativeRoots: [String: NativeRootAuthority] = [:],
    outcome: TransactionOutcome? = nil
  ) {
    self.journal = journal
    self.directory = directory
    self.parents = parents
    self.checkpoint = checkpoint
    self.resources = resources
    self.roots = roots
    self.nativeRoots = nativeRoots
    self.outcome = outcome
  }

  var privateTreeBytes = 0
  var privateNativeArrays: [Int: [PrivateNativeArrayRecord]] = [:]
  private(set) var persistedByteCount = 0
  var preimageSizes: [Int: FileSnapshot.CaptureSize] = [:]
  var stagedSizes: [Int: FileSnapshot.CaptureSize] = [:]

  func sealNativeArrays(_ arrays: [PrivateNativeArrayRecord]?, for index: Int) throws {
    var candidate = privateNativeArrays
    candidate[index] = arrays
    var count = 0
    for records in candidate.values {
      guard records.count <= LedgerLimits.standard.entries - count else {
        throw CoreError.invalidState("private array candidate exceeds limits")
      }
      count += records.count
    }
    try LedgerAdmission.check(StateStore.encode(candidate), limits: .standard)
    privateNativeArrays = candidate
  }

  func emit(_ point: TransactionCheckpoint) throws { try checkpoint(point.name) }

  func persist(_ change: TransactionCheckpoint.Change) throws {
    try requireScope()
    let bytes = try StateStore.encode(journal)
    try LedgerAdmission.check(bytes, limits: .standard)
    try directory.replaceFile(
      TransactionJournal.fileName, through: TransactionJournal.incompleteFileName,
      with: bytes,
      afterWrite: {
        try emit(.persisted(journal.phase, change, .written))
        if case .terminal = change, journal.phase == .committed {
          for index in journal.entries.indices where journal.entries[index].progress == .skipped {
            try requirePreimage(index)
          }
        }
      },
      afterRename: {
        try emit(.persisted(journal.phase, change, .renamed))
      })
    persistedByteCount = bytes.count
  }

  /// Transitions and their durable evidence promises are changed together. The first
  /// publishing entry also moves a preparing journal to applying in the same write.
  func advance(_ index: Int, to next: TransactionJournal.Progress) throws {
    let previous = journal.entries[index].progress
    let legal: [TransactionJournal.Progress: Set<TransactionJournal.Progress>] = [
      .queued: [.ready, .skipped], .ready: [.publishing, .cancelled],
      .publishing: [.applied, .restoring, .cancelled], .applied: [.restoring],
      .restoring: [.restored], .restored: [], .cancelled: [], .skipped: [],
    ]
    guard legal[previous]?.contains(next) == true else {
      throw conflict(index, "illegal progress transition: \(previous) -> \(next)")
    }
    if next == .publishing, journal.phase == .preparing { try changePhase(to: .applying) }
    journal.entries[index].progress = next
    journal.entries[index].conflict = nil
    try persist(.entry(index, next))
    if next == .publishing { outcome?.publicationStarted = true }
    try emit(.progress(index, next))
  }

  /// The terminal marker is durable before any disposal.
  func finish(_ phase: TransactionJournal.Phase) throws {
    try changePhase(to: phase)
    try persist(.terminal)
  }

  private func changePhase(to next: TransactionJournal.Phase) throws {
    let legal: [TransactionJournal.Phase: Set<TransactionJournal.Phase>] = [
      .preparing: [.applying, .rolledBack], .applying: [.committed, .rolledBack],
      .committed: [], .rolledBack: [],
    ]
    // Unchanged deferred replacements have no publication intent to enter applying.
    let unchangedCommit =
      journal.phase == .preparing && next == .committed && !journal.entries.isEmpty
      && journal.entries.allSatisfy { $0.progress == .skipped && $0.permitsDeferredSkip }
    guard legal[journal.phase]?.contains(next) == true || unchangedCommit else {
      throw CoreError.invalidState(
        "illegal transaction phase transition: \(journal.phase) -> \(next)")
    }
    journal.phase = next
  }

  func requireScope() throws {
    try SharedResource.validateAll(resources)
    // Recheck the live scope after shared-resource validation and before journal writes.
    let scopeValidated = try TransactionLockContext.validateHeldScope(
      journal.scope, matching: directory)
    guard try scopeValidated || DirectoryHandle(at: directory.url).identity == journal.scope else {
      throw CoreError.invalidState("transaction scope identity changed")
    }
  }

  func requireParent(_ index: Int) throws {
    try requireScope()
    let entry = journal.entries[index]
    let root = String(entry.path.split(separator: "/").first!)
    var validatedRoot = directory
    if let held = roots[root] {
      guard try held.identity == journal.roots[root],
        try DirectoryHandle(at: held.url).identity == journal.roots[root]
      else { throw conflict(index, "transaction root changed after preparation") }
      validatedRoot = held
    }
    if let logical = nativeRoots[root] {
      guard let current = try logical.openPhysicalDirectory().handle,
        try current.identity == journal.roots[root]
      else { throw conflict(index, "registered root changed after preparation") }
      validatedRoot = current
    }
    let url = parents[index].url
    let current: DirectoryHandle
    if let ancestry = entry.security.ancestry {
      let observed = try ancestry.validateOpening(at: url)
      guard let opened = observed.handle else {
        throw conflict(index, "destination parent changed")
      }
      current = opened
    } else {
      current = try validatedRoot.openDescendant(at: url) ?? DirectoryHandle(at: url)
    }
    guard try current.identity == entry.parentIdentity else {
      throw conflict(index, "destination parent changed")
    }
  }

  func conflict(_ index: Int, _ reason: String) -> CoreError {
    .invalidState(
      "transaction conflict at \(journal.entries[index].path): \(reason); retained container: \(containerLocation(index))"
    )
  }

  func containerLocation(_ index: Int) -> String {
    let entry = journal.entries[index]
    return journal.containerLocation(of: entry)
      ?? "<invalid container reference \(entry.container)>"
  }

  func recordConflict(_ index: Int, _ error: Error) throws {
    journal.entries[index].conflict = .init(
      reason: String(
        decoding: String(describing: error).utf8.prefix(
          TransactionJournal.Conflict.reasonBytes - 3), as: UTF8.self),
      locations: [journal.entries[index].path, containerLocation(index)])
    try persist(.conflict(index, journal.entries[index].progress))
  }

  func container(_ index: Int) throws -> DirectoryHandle {
    let record = journal.containers[index]
    let parent = parents[record.entry]
    guard let expected = record.identity, let observed = try parent.info(record.name),
      FileObjectIdentity(observed) == expected, observed.st_mode & 0o7777 == 0o700
    else {
      throw conflict(record.entry, "private container identity changed or is missing")
    }
    let handle = try parent.child(record.name, matching: observed)
    guard try handle.objectIdentity == expected else {
      throw conflict(record.entry, "private container changed while opening")
    }
    if journal.entries.contains(where: { $0.container == index && $0.security.isPrivate }) {
      guard let access = record.access else {
        throw conflict(record.entry, "missing private container access")
      }
      _ = try FileAccessEvidence.requirePrivate(descriptor: handle.descriptor)
      try access.validate(descriptor: handle.descriptor)
    }
    return handle
  }

  func validateRecords(store: StateStore) throws {
    try requireScope()
    try journal.validateCoordination()
    if !journal.footprint.isEmpty {
      guard let context = TransactionLockContext.current(store) else {
        throw CoreError.invalidState("shared transaction is outside its held writer context")
      }
      try context.validate(journal, scope: directory)
    }
    let paths = TransactionPaths(store: store)
    let keys = try Set(journal.entries.map { try paths.components($0.path).root })
    guard keys == Set(journal.roots.keys), !journal.entries.isEmpty else {
      throw CoreError.invalidState("invalid transaction roots")
    }
    var targets: [URL] = []
    for (index, entry) in journal.entries.enumerated() {
      try requireParent(index)
      try entry.security.validate(entry: entry)
      let target = parents[index].url.appendingPathComponent(entry.name)
      if try paths.coordinationRoute(for: entry.path) != nil, entry.coordination == nil {
        throw CoreError.invalidState("shared target lacks physical coordination")
      }
      if let coordination = entry.coordination {
        let identity = journal.footprint[coordination]
        if let route = NativeTargetRoute.metadataRoute(entry.path) {
          guard let resource = resources.first(where: { $0.identity == identity }),
            resource.route.basename.utf8.elementsEqual(route.basename.utf8),
            try resource.metadata?.objectIdentity == parents[index].objectIdentity,
            entry.name == "receipt"
          else { throw CoreError.invalidState("invalid coordinated receipt entry") }
        } else {
          guard try parents[index].objectIdentity == identity.parent,
            entry.name.utf8.elementsEqual(identity.basename.utf8)
          else { throw CoreError.invalidState("entry contradicts physical coordination") }
        }
      }
      guard
        !targets.contains(where: {
          PathSafety.isLexicallyContained(target, in: $0)
            || PathSafety.isLexicallyContained($0, in: target)
        }),
        journal.containers.indices.contains(entry.container)
      else {
        throw conflict(index, "overlapping destinations or invalid container")
      }
      targets.append(target)
      try validateProgress(index)
      try entry.preimage?.validate()
      try entry.staged?.validate()
    }
    for index in journal.containers.indices { try validateContainerRecord(index) }
    for (index, entry) in journal.entries.enumerated() {
      if let conflict = entry.conflict,
        conflict.locations != [entry.path, containerLocation(index)]
      {
        throw CoreError.invalidState("invalid transaction conflict locations")
      }
    }
  }

  private func validateContainerRecord(_ index: Int) throws {
    let record = journal.containers[index]
    guard journal.entries.indices.contains(record.entry),
      journal.entries[record.entry].container == index,
      record.name == TransactionJournal.containerName(id: journal.id, index: index),
      record.identity?.isDirectory != false
    else {
      throw CoreError.invalidState("invalid private transaction container evidence")
    }
    for entry in journal.entries where entry.container == index {
      guard entry.parentIdentity == journal.entries[record.entry].parentIdentity else {
        throw CoreError.invalidState("private container belongs to another parent")
      }
      guard entry.progress == .queued || record.identity != nil else {
        throw CoreError.invalidState("sealed operation is missing private container identity")
      }
    }
    let needsPrivate = journal.entries.contains { $0.container == index && $0.security.isPrivate }
    guard !needsPrivate || record.identity == nil || record.access?.identity == record.identity
    else {
      throw CoreError.invalidState("private container is missing access evidence")
    }
    try record.disposal?.validate()
    if let disposal = record.disposal {
      guard disposal.identity == record.identity else {
        throw CoreError.invalidState("terminal container evidence has another identity")
      }
    }
    if journal.phase == .committed || journal.phase == .rolledBack {
      let containsUserData = journal.entries.filter { $0.container == index }.contains { entry in
        [.applied, .restored].contains(entry.progress)
          && TransactionLayout.expected(entry).contains { !$0.objects.isEmpty }
      }
      guard !containsUserData || record.disposal != nil else {
        throw CoreError.invalidState("terminal container is missing user-object disposal evidence")
      }
    }
  }

  private func validateProgress(_ index: Int) throws {
    let entry = journal.entries[index]
    let allowed: Set<TransactionJournal.Progress>
    switch journal.phase {
    case .preparing: allowed = [.queued, .ready, .skipped]
    case .applying:
      allowed = [.ready, .publishing, .applied, .restoring, .restored, .cancelled, .skipped]
    case .committed: allowed = [.applied, .skipped]
    case .rolledBack: allowed = [.queued, .ready, .restored, .cancelled, .skipped]
    }
    let skipped = entry.progress == .skipped
    let requiresStaging = entry.action == .install && entry.progress != .queued && !skipped
    guard allowed.contains(entry.progress),
      (entry.staged != nil) == requiresStaging,
      !skipped || entry.permitsDeferredSkip,
      !journal.disposing || journal.phase == .committed || journal.phase == .rolledBack
    else {
      throw conflict(index, "operation progress contradicts its evidence or journal phase")
    }
  }

  /// Matches the target and every recovery slot against the operation/progress table.
  /// Only interrupted publishing or restoring may observe a leased owner-write bit.
  func distribution(
    _ index: Int, permittingDirectoryWrite: Bool = false, rollingBack: Bool = false
  ) throws
    -> TransactionLayout
  {
    let entry = journal.entries[index]
    try requireParent(index)
    let layouts = TransactionLayout.expected(
      entry, checkingSkippedPreimage: !rollingBack && journal.phase != .rolledBack)
    if entry.progress == .queued {
      if entry.security.preimage == .privateMaterialization, let original = entry.preimage {
        try entry.security.validateObject(original, named: entry.name, in: parents[index])
      }
      return layouts[0]
    }
    let container = try self.container(entry.container)
    let permitsWrite = permittingDirectoryWrite && entry.progress.permitsDirectoryWrite
    var objects: [TransactionSlot: FileSnapshot] = [:]
    for slot in TransactionSlot.objectSlots {
      let streaming = entry.streamingPreimage.flatMap { identity in
        layouts.contains { $0.objects[slot]?.identity == identity } ? identity : nil
      }
      if let value = try FileSnapshot.read(slot.name(index), from: container, streaming: streaming)
      {
        try entry.security.validateObject(
          value, named: slot.name(index), in: container, permittingDirectoryWrite: permitsWrite)
        objects[slot] = value
      }
    }
    for layout in layouts where Set(layout.objects.keys) == Set(objects.keys) {
      guard
        layout.objects.allSatisfy({ slot, expected in
          guard let actual = objects[slot] else { return false }
          return expected.matches(actual, permittingDirectoryWrite: permitsWrite)
        })
      else { continue }
      if layout.kind == .prepared, let original = entry.preimage {
        try entry.security.validateObject(
          original, named: entry.name, in: parents[index], permittingDirectoryWrite: permitsWrite)
      }
      if case .object(let expected) = layout.target,
        try parents[index].info(entry.name).map(FileObjectIdentity.init) == expected.identity
      {
        try entry.security.validateObject(
          expected, named: entry.name, in: parents[index], permittingDirectoryWrite: permitsWrite)
      }
      if try layout.target.matches(
        entry.name, from: parents[index], permittingDirectoryWrite: permitsWrite,
        streamingPreimage: entry.streamingPreimage)
      {
        return layout
      }
    }
    let expected = Set(layouts.flatMap(\.objects.keys)).map { $0.name(index) }.sorted()
    throw conflict(
      index,
      "missing or changed expected target or recovery slot object; expected slots: "
        + (expected.isEmpty ? "none" : expected.joined(separator: ", ")))
  }
}

extension TransactionSession {
  func createReservations(owner: String) throws {
    guard !journal.footprint.isEmpty else { return }
    for (index, resource) in resources.enumerated() {
      try resource.reserve(journal, owner: owner) { try checkpoint("shared.\(index)." + $0) }
    }
    journal.reservationsReady = true
    try persist(.reservationsReady)
    try checkpoint("shared.ready")
  }

  func releaseReservations() throws {
    for (index, resource) in resources.enumerated() {
      try resource.release(journal) { try checkpoint("shared.\(index)." + $0) }
    }
  }
}
