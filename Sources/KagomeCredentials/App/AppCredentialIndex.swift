import CPlatform
import Foundation

struct SavedLogin: Codable {
  let slot: UUID
  let hint: String?
  let savedAt: Date
}

struct PreparedSwitch: Codable {
  enum Phase: String, Codable { case prepared, inserted }
  var phase: Phase
  let slot: UUID
  let backend: String
  // Borrowed from a saved profile or recovery backup. Cleanup owns only the staged slots.
  let targetSlot: UUID?
  let nextPrevious: UUID?
  let firstOriginal: UUID?

  var slots: [UUID] { [slot, nextPrevious, firstOriginal].compactMap { $0 } }
}

// An observation is invalidated when the provider changes its native item.
struct LoginObservation: Codable {
  let profile: String
  let backend: String
  let revision: String
}

struct AppRecord: Codable {
  var observation: LoginObservation?
  var profiles: [String: SavedLogin] = [:]
  var original: UUID?
  var previous: UUID?
  var pending: PreparedSwitch?
  var lastApplied: String?

  var slots: [UUID] {
    profiles.values.map(\.slot) + [original, previous].compactMap { $0 } + (pending?.slots ?? [])
  }
}

struct AppCredentialIndex: Codable {
  var schemaVersion = 1
  var providers: [String: AppRecord] = [:]

  subscript(_ id: ProviderID) -> AppRecord {
    get { providers[id.rawValue] ?? AppRecord() }
    set { providers[id.rawValue] = newValue }
  }

  var pendingProvider: String? { providers.first { $0.value.pending != nil }?.key }

  func validate() throws {
    guard schemaVersion == 1, providers.values.filter({ $0.pending != nil }).count <= 1 else {
      throw AppCredentialError.unavailable
    }
    for (name, record) in providers {
      guard ProviderID(rawValue: name) != nil,
        record.profiles.keys.allSatisfy(ProviderID.isValidProfileName),
        record.observation.map({ record.profiles[$0.profile] != nil }) ?? true,
        record.lastApplied.map(ProviderID.isValidProfileName) ?? true,
        Set(record.slots).count == record.slots.count
      else { throw AppCredentialError.unavailable }
    }
  }
}

struct AppCredentialStore: Sendable {
  let host: AppCredentials
  var directory: URL { host.paths.control }
  var lock: URL { directory.appendingPathComponent(".app.lock") }
  var index: URL { directory.appendingPathComponent("state.json") }

  func locked<T>(readOnly: Bool = false, _ body: (AppCredentialIndex) throws -> T) throws -> T {
    do {
      try CredentialPaths.checkParents(of: directory, create: !readOnly)
      if readOnly {
        guard let info = try CredentialPaths.itemInfo(directory) else {
          return try body(AppCredentialIndex())
        }
        try CredentialPaths.validate(info, type: S_IFDIR, mode: 0o700)
        return try FileLock(url: lock).reading { try body(load()) }
      }
      try CredentialPaths.ensureDirectory(directory, mode: 0o700)
      return try FileLock(url: lock).withExclusiveLock { try body(load()) }
    } catch let error as AppCredentialError {
      throw error
    } catch let error as CredentialError {
      throw error
    } catch {
      throw AppCredentialError.unavailable
    }
  }

  func load() throws -> AppCredentialIndex {
    guard let data = try host.files.read(index) else { return AppCredentialIndex() }
    return try Self.decodeIndex(data)
  }

  static func decodeIndex(_ data: Data) throws -> AppCredentialIndex {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let value = try decoder.decode(AppCredentialIndex.self, from: data)
    try value.validate()
    return value
  }

  func persist(_ value: AppCredentialIndex) throws {
    try value.validate()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(value)
    do { try host.files.replace(data, at: index) } catch {
      if (try? host.files.read(index)) == data { throw AppCredentialError.uncertainPersistence }
      throw error
    }
  }

  func item(_ provider: ProviderID, _ slot: UUID) -> KeychainItem {
    KeychainItem(service: "sh.kagome.facet.app-auth." + provider.rawValue, account: slot.uuidString)
  }

  func observation(_ profile: String?, at native: NativeSlot) -> LoginObservation? {
    guard let profile, let revision = try? host.metadata(native)?.revision else { return nil }
    return LoginObservation(profile: profile, backend: native.identity, revision: revision)
  }

  func snapshot(_ provider: ProviderID, _ slot: UUID) throws -> SecretBlob? {
    guard let data = try host.keychain.read(item(provider, slot)) else {
      throw AppCredentialError.invalidSlot
    }
    return try data.credential()
  }

  func discard(_ provider: ProviderID, _ slots: [UUID]) throws {
    for slot in slots {
      do { try host.keychain.write(nil, to: item(provider, slot)) } catch {
        throw AppCredentialError.cleanupFailed
      }
    }
  }

  // A directory fsync can fail after rename. Only reclaim new slots proven unreferenced on disk.
  func staging<T>(
    _ provider: ProviderID, _ body: (_ backup: (SecretBlob?) throws -> UUID) throws -> T
  ) throws -> T {
    var created: [UUID] = []
    do {
      return try body { credential in
        let slot = UUID()
        try host.keychain.insert(.snapshot(credential), into: item(provider, slot))
        created.append(slot)
        guard try snapshot(provider, slot) == credential else {
          throw AppCredentialError.invalidSlot
        }
        return slot
      }
    } catch {
      if let live = try? load()[provider].slots {
        try? discard(provider, created.filter { !live.contains($0) })
      }
      throw error
    }
  }
}
