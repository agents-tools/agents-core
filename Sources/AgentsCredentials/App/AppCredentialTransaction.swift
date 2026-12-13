import Foundation

public enum AppChange: Sendable {
  case use(String)
  case rollback
  case restore
}

/// The transaction checks the caller's rollback intent under the app lock.
public enum AppRollbackMode: Sendable {
  case any
  case recoveryOnly
  case ordinaryOnly
}

struct AppCredentialTransaction {
  let store: AppCredentialStore
  let apps: any DesktopController
  let provider: ProviderID

  func run(
    _ change: AppChange, reload: Bool, expectedRegistrationID: UUID?, rollbackMode: AppRollbackMode
  ) throws {
    try store.locked { index in
      let record = index[provider]
      if let expectedRegistrationID {
        guard case .use(let name) = change, record.profiles[name]?.slot == expectedRegistrationID
        else { throw AppCredentialError.conflict }
      }
      switch rollbackMode {
      case .any:
        break
      case .recoveryOnly:
        guard case .rollback = change, record.pending != nil else {
          throw AppCredentialError.conflict
        }
      case .ordinaryOnly:
        guard case .rollback = change, record.pending == nil else {
          throw AppCredentialError.conflict
        }
      }
      if let pending = index.pendingProvider {
        guard case .rollback = change, pending == provider.rawValue else {
          throw AppCredentialError.pending
        }
      }
      let targetSlot: UUID
      let target: SecretBlob?
      let profile: String?
      switch change {
      case .use(let name):
        guard ProviderID.isValidProfileName(name) else { throw CredentialError.invalidProfileName }
        guard let saved = record.profiles[name] else {
          throw CredentialError.unknownProfile(provider: provider, profile: name)
        }
        guard let login = try store.snapshot(provider, saved.slot) else {
          throw AppCredentialError.invalidSlot
        }
        targetSlot = saved.slot
        target = login
        profile = name
      case .rollback, .restore:
        let slot: UUID?
        if case .restore = change {
          slot = record.original
        } else {
          slot = record.pending?.slot ?? record.previous
        }
        guard let slot else { throw AppCredentialError.invalidSlot }
        targetSlot = slot
        target = try store.snapshot(provider, slot)
        profile = matchingProfile(target, record: record)
      }

      let stopped = try apps.quiesce(provider, reload: reload)
      let retired: [UUID]
      do {
        let native = try store.host.resolve(provider)
        if let pending = record.pending {
          try recover(pending, backup: target, profile: profile, native: native, index: index)
          retired = pending.slots
        } else {
          retired = try apply(
            target, targetSlot: targetSlot, profile: profile, native: native, index: index,
            change: change)
        }
      } catch {
        if let stopped, (error as? AppCredentialError) != .recoveryRequired {
          try? apps.relaunch(stopped)
        }
        throw error
      }
      let cleanup = Result { try store.discard(provider, retired) }
      if let stopped {
        do { try apps.relaunch(stopped) } catch { throw AppCredentialError.appliedRelaunchFailed }
      }
      try cleanup.get()
    }
  }

  private func recover(
    _ pending: PreparedSwitch, backup: SecretBlob?, profile: String?, native: NativeSlot,
    index: AppCredentialIndex
  ) throws {
    guard pending.backend == native.identity else { throw AppCredentialError.recoveryRequired }
    let restored: Bool
    do {
      if backup == nil && pending.phase != .inserted {
        // Even identical bytes may belong to another writer until insertion is recorded.
        restored = try store.host.metadata(native) == nil
      } else {
        guard let slot = pending.targetSlot, index[provider].slots.contains(slot) else {
          throw AppCredentialError.recoveryRequired
        }
        let target = try store.snapshot(provider, slot)
        restored = try compensate(before: backup, target: target, at: native)
      }
    } catch { throw AppCredentialError.recoveryRequired }

    guard restored else {
      try finishConflict(pending, before: backup, index: index)
    }
    var recovered = index
    recovered[provider].pending = nil
    recovered[provider].observation = store.observation(profile, at: native)
    try clearPending(recovered)
  }

  private func finishConflict(
    _ pending: PreparedSwitch, before: SecretBlob?, index: AppCredentialIndex
  ) throws -> Never {
    var record = index[provider]
    record.pending = nil
    record.observation = nil
    // A competing login and a corrupt write look alike. Keep the verified
    // pre-write login for explicit recovery without marking the switch applied.
    var retired = pending.slots
    if before != nil {
      if let previous = record.previous { retired.append(previous) }
      record.original = record.original ?? pending.firstOriginal
      // Rollback and restore stage only the transaction backup.
      record.previous = pending.nextPrevious ?? pending.slot
    }
    var cleared = index
    cleared[provider] = record
    try clearPending(cleared)
    try store.discard(provider, retired.filter { !record.slots.contains($0) })
    throw AppCredentialError.conflict
  }

  // The app lock cannot exclude native sign-ins. Undo only a value we intended
  // to install, and leave an already restored login untouched.
  private func compensate(before: SecretBlob?, target: SecretBlob?, at native: NativeSlot) throws
    -> Bool
  {
    let live = try store.host.read(native)
    if live == before { return true }
    guard live == target else { return false }
    if live == nil, let before {
      do {
        guard try store.host.insert(before, into: native) == .complete,
          try store.host.read(native) == before
        else { throw AppCredentialError.recoveryRequired }
      } catch AppCredentialError.conflict { return false }
    } else {
      try store.host.apply(before, to: native)
    }
    return true
  }

  private func clearPending(_ index: AppCredentialIndex) throws {
    do {
      try store.persist(index)
    } catch {
      // A directory sync can fail after rename. Once the marker is gone, another
      // rollback would select the previous backup instead of the interrupted switch.
      guard let visible = try? store.load(), visible.providers[provider.rawValue] != nil else {
        throw AppCredentialError.uncertainPersistence
      }
      if visible[provider].pending != nil { throw AppCredentialError.recoveryRequired }
      throw AppCredentialError.uncertainPersistence
    }
  }

  private func matchingProfile(_ credential: SecretBlob?, record: AppRecord) -> String? {
    guard let credential else { return nil }
    for name in record.profiles.keys.sorted() {
      if let saved = record.profiles[name],
        (try? store.snapshot(provider, saved.slot)) == credential
      {
        return name
      }
    }
    return nil
  }

  private func apply(
    _ target: SecretBlob?, targetSlot: UUID, profile: String?, native: NativeSlot,
    index: AppCredentialIndex,
    change: AppChange
  ) throws -> [UUID] {
    let before = try store.host.read(native)
    let record = index[provider]
    var prepared = index
    var pending = try store.staging(provider) { backup in
      let original = try record.original == nil ? backup(before) : nil
      let previous: UUID?
      if case .use = change { previous = try backup(before) } else { previous = nil }
      let pending = try PreparedSwitch(
        phase: .prepared, slot: backup(before), backend: native.identity, targetSlot: targetSlot,
        nextPrevious: previous, firstOriginal: original)
      prepared[provider].pending = pending
      try store.persist(prepared)
      return pending
    }

    var final = index
    final[provider].original = record.original ?? pending.firstOriginal
    final[provider].previous = pending.nextPrevious ?? record.previous
    final[provider].lastApplied = profile
    do {
      _ = try apps.quiesce(provider, reload: false)
      guard try store.host.resolve(provider) == native, try store.host.read(native) == before else {
        throw AppCredentialError.busy
      }
    } catch {
      try clearPending(index)
      try store.discard(provider, pending.slots)
      throw error
    }
    do {
      if before == nil {
        if let target {
          let insertion = try store.host.insert(target, into: native)
          pending.phase = .inserted
          prepared[provider].pending = pending
          try store.persist(prepared)
          guard insertion == .complete else { throw AppCredentialError.unavailable }
        }
        guard try store.host.read(native) == target else { throw AppCredentialError.unavailable }
      } else {
        try store.host.apply(target, to: native)
      }
      final[provider].observation = store.observation(profile, at: native)
      try store.persist(final)
    } catch AppCredentialError.conflict where pending.phase == .prepared {
      try finishConflict(pending, before: before, index: index)
    } catch let error where pending.phase == .prepared && before == nil {
      // No successful insertion means we have no authority to delete anything.
      try clearPending(index)
      try store.discard(provider, pending.slots)
      throw error
    } catch {
      // A failed directory sync can leave the final index visible after rename.
      // Re-establish the recovery marker before attempting a compensating write.
      let visible = try? store.load()[provider].pending
      if visible?.slot != pending.slot || visible?.phase != pending.phase {
        do { try store.persist(prepared) } catch {
          guard (try? store.load()[provider].pending?.slot) == pending.slot else {
            throw AppCredentialError.uncertainPersistence
          }
          throw AppCredentialError.recoveryRequired
        }
      }
      let restored: Bool
      do {
        restored = try compensate(before: before, target: target, at: native)
      } catch { throw AppCredentialError.recoveryRequired }
      guard restored else {
        try finishConflict(pending, before: before, index: index)
      }
      var cleared = index
      cleared[provider].observation = store.observation(
        matchingProfile(before, record: record), at: native)
      try clearPending(cleared)
      try store.discard(provider, pending.slots)
      throw AppCredentialError.rolledBack
    }
    return [pending.slot, pending.nextPrevious == nil ? nil : record.previous].compactMap { $0 }
  }
}
