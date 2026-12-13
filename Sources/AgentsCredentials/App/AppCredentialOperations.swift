import Foundation

public struct AppStatus: Encodable, Sendable {
  public let provider: ProviderID
  public let cli: String
  public let desktop: String
  public let bundleID: String
  public let backend: String?
  public let active: String?
  public let lastApplied: String?
  public let pending: Bool
}

public struct AppProfileSnapshot: Encodable, Sendable {
  public let provider: ProviderID
  public let profile: String
  public let registrationID: UUID
  public let savedAt: Date
  public let displayHint: String?
  public let active: Bool
  public let available: Bool
}

public struct AppCredentialReport: Encodable, Sendable {
  public let schemaVersion = 1
  public let profiles: [AppProfileSnapshot]
  public let providers: [AppStatus]
}

public struct AppCredentialOperations: Sendable {
  let store: AppCredentialStore
  let apps: any DesktopController
  let clock: any CredentialClock

  public static func live() throws -> Self {
    #if os(macOS)
      Self(
        store: AppCredentialStore(
          host: AppCredentials(
            paths: try .current(), files: LocalAppCredentialFileSystem(),
            keychain: SecurityKeychainBackend())),
        apps: MacDesktopController(), clock: SystemClock())
    #else
      throw AppCredentialError.unsupported
    #endif
  }

  public func save(
    _ provider: ProviderID, profile: String, force: Bool = false, hint: String? = nil
  ) throws {
    guard ProviderID.isValidProfileName(profile) else { throw CredentialError.invalidProfileName }
    if provider == .codex { _ = try store.host.paths.checkedCodexHome() }
    try store.locked { index in
      guard index.pendingProvider == nil else { throw AppCredentialError.pending }
      let old = index[provider].profiles[profile]
      guard force || old == nil else { throw AppCredentialError.duplicate }
      let native = try store.host.resolve(provider)
      let observation = store.observation(profile, at: native)
      guard let login = try store.host.read(native) else {
        throw AppCredentialError.missing
      }
      try store.staging(provider) { backup in
        var next = index
        next[provider].observation = observation
        next[provider].profiles[profile] = try SavedLogin(
          slot: backup(login), hint: hint.map(redactedHint), savedAt: clock.now())
        try store.persist(next)
      }
      if let old { try store.discard(provider, [old.slot]) }
    }
  }

  /// Bind a use request to a saved slot or a rollback to the confirmed recovery state.
  public func change(
    _ provider: ProviderID, _ change: AppChange, reload: Bool = false,
    expectedRegistrationID: UUID? = nil, rollbackMode: AppRollbackMode = .any
  ) throws {
    if provider == .codex { _ = try store.host.paths.checkedCodexHome() }
    try AppCredentialTransaction(store: store, apps: apps, provider: provider).run(
      change, reload: reload, expectedRegistrationID: expectedRegistrationID,
      rollbackMode: rollbackMode)
  }

  public func remove(
    _ provider: ProviderID, profile: String, expectedRegistrationID: UUID? = nil
  ) throws {
    guard ProviderID.isValidProfileName(profile) else { throw CredentialError.invalidProfileName }
    try store.locked { index in
      if let expectedRegistrationID,
        index[provider].profiles[profile]?.slot != expectedRegistrationID
      {
        throw AppCredentialError.conflict
      }
      guard index.pendingProvider == nil else { throw AppCredentialError.pending }
      var next = index
      guard let saved = next[provider].profiles.removeValue(forKey: profile) else {
        throw CredentialError.unknownProfile(provider: provider, profile: profile)
      }
      if next[provider].observation?.profile == profile { next[provider].observation = nil }
      if next[provider].lastApplied == profile { next[provider].lastApplied = nil }
      try store.persist(next)
      try store.discard(provider, [saved.slot])
    }
  }

  public func list(provider: ProviderID? = nil) throws -> [AppProfileSnapshot] {
    try status(provider: provider).profiles
  }

  public func status(provider filter: ProviderID? = nil) throws -> AppCredentialReport {
    return try store.locked(readOnly: true) { index in
      var profiles: [AppProfileSnapshot] = []
      var providers: [AppStatus] = []
      for id in ProviderID.allCases where filter == nil || filter == id {
        let record = index[id]
        let native = try? store.host.resolve(id)
        var cli = "unavailable"
        var metadata: CredentialMetadata?
        if let native {
          do {
            metadata = try store.host.metadata(native)
            cli = metadata == nil ? "empty" : "ready"
          } catch { cli = "unavailable" }
        }
        var active: String?
        for (name, saved) in record.profiles.sorted(by: { $0.key < $1.key }) {
          let available = (try? store.host.keychain.metadata(store.item(id, saved.slot))) != nil
          if available, let seen = record.observation, seen.profile == name, record.pending == nil,
            seen.backend == native?.identity, seen.revision == metadata?.revision
          {
            active = name
          }
          profiles.append(
            AppProfileSnapshot(
              provider: id, profile: name, registrationID: saved.slot, savedAt: saved.savedAt,
              displayHint: saved.hint.map(redactedHint), active: active == name,
              available: available))
        }
        providers.append(
          AppStatus(
            provider: id, cli: cli, desktop: id == .claude ? "unverified" : cli,
            bundleID: id.bundleID, backend: native?.kind, active: active,
            lastApplied: record.lastApplied, pending: record.pending != nil))
      }
      return AppCredentialReport(profiles: profiles, providers: providers)
    }
  }

  public func doctor(provider filter: ProviderID? = nil) -> [DoctorCheck] {
    do {
      return try store.locked(readOnly: true) { index in
        var checks = [
          DoctorCheck(item: "app credential permissions", outcome: .pass, message: "OK")
        ]
        for id in ProviderID.allCases where filter == nil || filter == id {
          let record = index[id]
          let label = id.rawValue + " app"
          if record.pending != nil {
            checks.append(
              DoctorCheck(
                item: label + " transaction", outcome: .fail,
                message: "Run agents credentials app rollback " + id.rawValue))
          }
          do {
            let slot = try store.host.resolve(id)
            let exists = try store.host.metadata(slot) != nil
            checks.append(
              DoctorCheck(
                item: label + " " + slot.kind, outcome: exists ? .pass : .warning,
                message: exists ? "Native credential available." : "No native login."))
          } catch {
            checks.append(
              DoctorCheck(
                item: label + " backend", outcome: .fail,
                message: (error as? AppCredentialError)?.rawValue ?? "Credential unavailable."))
          }
          do {
            for slot in record.slots {
              if try store.host.keychain.metadata(store.item(id, slot)) == nil {
                throw AppCredentialError.invalidSlot
              }
            }
            checks.append(DoctorCheck(item: label + " slots", outcome: .pass, message: "OK"))
          } catch {
            checks.append(
              DoctorCheck(
                item: label + " slots", outcome: .fail,
                message: AppCredentialError.invalidSlot.rawValue)
            )
          }
        }
        return checks
      }
    } catch {
      return [
        DoctorCheck(
          item: "app credential permissions and index", outcome: .fail,
          message: AppCredentialError.unavailable.rawValue)
      ]
    }
  }
}
