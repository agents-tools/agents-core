import Foundation

extension TransactionSession {
  /// Admission uses the sealed generations and the same container grouping as recovery.
  func admitDisposal(journalLimits: LedgerLimits = .standard) throws {
    let groups = Dictionary(grouping: journal.entries.indices) { journal.entries[$0].container }
    let standard = LedgerLimits.standard
    // The ready journal already passed standard admission. A node takes at least one
    // byte. The disposal graph adds at most four JSON levels per filesystem level,
    // and the existing capture bound includes the new container level.
    var remaining =
      max(0, min(journalLimits.encodedBytes, journalLimits.nodes)) - persistedByteCount
    let standardStructure =
      journalLimits.depth >= standard.depth && journalLimits.objectBytes >= standard.objectBytes
      && journalLimits.entries >= standard.entries && journalLimits.keyBytes >= standard.keyBytes
    func charge(_ bytes: Int) {
      if remaining >= 0 { remaining = bytes <= remaining ? remaining - bytes : -1 }
    }
    charge(16)  // The longest phase plus a newline.
    for (containerIndex, record) in journal.containers.enumerated() {
      let handle = try container(containerIndex)
      var size = FileSnapshot.CaptureSize(entries: 1, bytes: record.name.utf8.count)
      var readyNames: [String] = []
      var staged = false
      // A snapshot has at most 20 lines per member, including its wrapper and
      // identity. 8 KiB covers those lines at up to 128 levels of indentation,
      // fixed fields, and their separators. Names can expand to six bytes per byte.
      charge(8_192)
      for index in groups[containerIndex, default: []] {
        let entry = journal.entries[index]
        charge(
          1_024 + 6
            * (TransactionJournal.Conflict.reasonBytes + entry.path.utf8.count
              + containerLocation(index).utf8.count))
        if entry.progress == .skipped { continue }
        staged = true
        let staging = TransactionSlot.staging(for: entry)
        let displaced: TransactionSlot = entry.action == .delete ? .deleted : .exchanged
        var old = preimageSizes[index, default: .init()]
        var new = stagedSizes[index, default: .init()]
        if entry.preimage != nil {
          old.bytes += displaced.name(index).utf8.count - entry.name.utf8.count
          old.depth += 1
        }
        if entry.staged != nil {
          readyNames.append(staging.name(index))
          let rollbackSlot = entry.preimage == nil ? TransactionSlot.withdrawn : staging
          new.bytes += max(0, rollbackSlot.name(index).utf8.count - staging.name(index).utf8.count)
          new.depth += 1
        }
        size.entries += max(old.entries, new.entries)
        size.bytes += max(old.bytes, new.bytes)
        size.depth = max(size.depth, old.depth, new.depth)
        try size.validate()
        charge(8_192 * (old.entries + new.entries) + 6 * (old.bytes + new.bytes))
      }
      guard try handle.names() == readyNames.sorted() else {
        throw conflict(record.entry, "unexpected work or probe before publication")
      }
      // A container whose deferred entries were all skipped has no stage barrier.
      if !staged { try handle.sync() }
    }
    if standardStructure, persistedByteCount > 0, remaining >= 0 { return }

    var upper = journal
    upper.phase = .rolledBack
    let reason = String(repeating: "\u{0}", count: TransactionJournal.Conflict.reasonBytes)
    for (containerIndex, record) in journal.containers.enumerated() {
      var members: [FileSnapshot.Member] = []
      for index in groups[containerIndex, default: []] {
        let entry = journal.entries[index]
        upper.entries[index].conflict = .init(
          reason: reason,
          locations: [
            entry.path, containerLocation(index),
          ])
        if entry.progress == .skipped { continue }
        let staging = TransactionSlot.staging(for: entry)
        let displaced: TransactionSlot = entry.action == .delete ? .deleted : .exchanged
        if let snapshot = entry.preimage {
          members.append(.init(name: displaced.name(index), snapshot: snapshot))
        }
        if let snapshot = entry.staged {
          let rollbackSlot = entry.preimage == nil ? TransactionSlot.withdrawn : staging
          members.append(.init(name: rollbackSlot.name(index), snapshot: snapshot))
        }
        upper.entries[index].progress = .publishing
      }
      upper.containers[containerIndex].disposal = .init(
        identity: record.identity!, digest: String(repeating: "0", count: 64),
        executable: false, mode: 0o700, children: members)
    }
    try LedgerAdmission.check(StateStore.encode(upper), limits: journalLimits)
  }

  private func streamingDisposalMembers(_ container: Int) -> [String: FileObjectIdentity] {
    var result: [String: FileObjectIdentity] = [:]
    for (index, entry) in journal.entries.enumerated() where entry.container == container {
      guard let identity = entry.streamingPreimage else { continue }
      for layout in TransactionLayout.expected(entry) {
        for (slot, member) in layout.objects where member.identity == identity {
          result[slot.name(index)] = identity
        }
      }
    }
    return result
  }

  /// Verifies every expected distribution and seals disposal evidence for containers that
  /// hold user data. A failure is recorded on the entry or container that caused it.
  func sealDisposal(rollingBack: Bool = false) throws {
    let layouts = try journal.entries.indices.map { index in
      do { return try distribution(index, rollingBack: rollingBack) } catch {
        try recordConflict(index, error)
        throw error
      }
    }
    var userContainers: Set<Int> = []
    for (index, layout) in layouts.enumerated()
    where [.installed, .reverted].contains(layout.kind) && !layout.objects.isEmpty {
      userContainers.insert(journal.entries[index].container)
    }
    for index in journal.containers.indices {
      do {
        try sealContainerDisposal(
          index, userData: userContainers.contains(index), layouts: layouts)
      } catch {
        try recordConflict(journal.containers[index].entry, error)
        throw error
      }
    }
    for index in journal.entries.indices { journal.entries[index].conflict = nil }
  }

  /// Conflicts name the container's representative entry, where they are recorded.
  private func sealContainerDisposal(_ index: Int, userData: Bool, layouts: [TransactionLayout])
    throws
  {
    let record = journal.containers[index]
    guard record.identity != nil else { return try validateContainerForDisposal(index) }
    let handle = try container(index)
    guard userData else {
      journal.containers[index].disposal = nil
      return
    }
    let snapshot = try FileSnapshot.read(
      record.name, from: parents[record.entry], streamingChildren: streamingDisposalMembers(index))
    guard try handle.objectIdentity == snapshot?.identity else {
      throw conflict(record.entry, "container changed while sealing disposal")
    }
    for entryIndex in journal.entries.indices where journal.entries[entryIndex].container == index {
      for (slot, expected) in layouts[entryIndex].objects {
        let name = slot.name(entryIndex)
        guard snapshot?.child(named: name) == expected else {
          throw conflict(record.entry, "user object \(name) changed while sealing disposal")
        }
      }
    }
    journal.containers[index].disposal = snapshot
  }

  /// Recovery revalidates terminal evidence before disposal.
  func revalidateDisposal() throws {
    try requireScope()
    for index in journal.entries.indices {
      do {
        if journal.disposing {
          try verifyTarget(index)
        } else {
          _ = try distribution(index)
        }
      } catch {
        try recordConflict(index, error)
        throw error
      }
    }
    for index in journal.containers.indices {
      do { try validateContainerForDisposal(index) } catch {
        try recordConflict(journal.containers[index].entry, error)
        throw error
      }
    }
    try dispose()
  }

  /// Commit disposes directly: `sealDisposal` verified the distribution and sealed this
  /// evidence immediately before the terminal marker. Deletion still verifies every object.
  func dispose(checkingComplete: Bool = false) throws {
    try requireScope()
    if !journal.disposing {
      // A checkpoint can interrupt or change the tree after sealing. Admit complete
      // evidence before enabling partial removal, then let the deleter check each object.
      if checkingComplete {
        for index in journal.containers.indices { try validateContainerForDisposal(index) }
      }
      journal.disposing = true
      try persist(.disposing)
      try emit(.disposalIntent)
    }
    for index in journal.containers.indices {
      try disposeContainer(index)
    }
    try requireScope()
    journal.finalized = true
    try persist(.finalized)
    try checkpoint("journal.finalized")
    try releaseReservations()
    try directory.removeFiles(
      [TransactionJournal.incompleteFileName, TransactionJournal.fileName]
    ) { name in
      if name == TransactionJournal.fileName { try emit(.journalUnlinked) }
    }
    try emit(.journalRemoved)
  }

  func verifyTarget(_ index: Int) throws {
    let entry = journal.entries[index]
    try requireParent(index)
    let target = TransactionLayout.expected(
      entry, checkingSkippedPreimage: journal.phase == .committed)[0].target
    if case .object(let expected) = target {
      try entry.security.validateObject(expected, named: entry.name, in: parents[index])
    }
    // Terminal phases have a single distribution; disposal may have removed its slots.
    guard
      try target.matches(
        entry.name, from: parents[index], streamingPreimage: entry.streamingPreimage)
    else {
      throw conflict(
        index,
        journal.phase == .committed
          ? "committed destination changed" : "restored destination changed")
    }
  }

  /// The only disposal check of a container: its identity and sealed evidence, or, without
  /// a durable identity, that it is absent or empty.
  func validateContainerForDisposal(_ index: Int) throws {
    let record = journal.containers[index]
    let parent = parents[record.entry]
    try requireParent(record.entry)
    guard let actual = try parent.info(record.name) else {
      if journal.disposing || record.identity == nil { return }
      throw conflict(record.entry, "private container disappeared before disposal intent")
    }
    guard let identity = record.identity else {
      guard try parent.child(record.name).names().isEmpty else {
        throw conflict(record.entry, "unidentified private container is not empty")
      }
      return
    }
    guard FileObjectIdentity(actual) == identity, actual.st_mode & 0o7777 == 0o700 else {
      throw conflict(record.entry, "private container identity changed")
    }
    if journal.entries.contains(where: { $0.container == index && $0.security.isPrivate }) {
      let handle = try container(index)
      for (entryIndex, entry) in journal.entries.enumerated() where entry.container == index {
        for slot in TransactionSlot.objectSlots {
          let name = slot.name(entryIndex)
          guard let info = try handle.info(name) else { continue }
          if let expected = [entry.preimage, entry.staged].compactMap({ $0 }).first(where: {
            $0.identity == FileObjectIdentity(info)
          }) {
            try entry.security.validateObject(
              expected, named: name, in: handle, remaining: journal.disposing)
          } else if entry.progress == .queued
            && entry.security.replacement == .privateMaterialization
            && slot == TransactionSlot.staging(for: entry)
          {
            _ = try handle.requirePrivateAccess(name)
            if let snapshot = try FileSnapshot.read(name, from: handle) {
              _ = try TreeMemberAccess.capture(
                name, in: handle, snapshot: snapshot, requirePrivate: true)
            }
          }
        }
      }
    }
    if let expected = record.disposal {
      let current = try FileSnapshot.read(
        record.name, from: parent, streamingChildren: streamingDisposalMembers(index))
      let matches =
        journal.disposing
        ? current.map(expected.containsRemaining) == true : current == expected
      guard matches else { throw conflict(record.entry, "terminal disposal evidence changed") }
    }
  }

  private func disposeContainer(_ index: Int) throws {
    let record = journal.containers[index]
    let parent = parents[record.entry]
    try requireScope()
    try requireParent(record.entry)
    try validateContainerForDisposal(index)
    if let identity = record.identity {
      try parent.remove(
        record.name, expecting: record.disposal, identity: identity,
        streamingChildren: streamingDisposalMembers(index)
      ) { point in
        try emit(
          point.step == .synced
            ? .containerRemoved(index) : .unlinked(container: index, path: point.path))
      }
    } else {
      try parent.removeEmptyDirectory(record.name)
      try emit(.containerRemoved(index))
    }
  }
}
