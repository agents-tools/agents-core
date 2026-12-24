import CPlatform
import Foundation

package struct Registration: Sendable {
  package let domain: CredentialDomain
  package let provider: ProviderID
  package let profile: String
  package let id: UUID
  package let account: URL?
  package let cooldownUntil: Date?
  package let cooldownReason: String?
}

extension CredentialOperations {
  // The registration and its sidecar must be read or replaced under the same lock.
  // Never run a provider or scan session logs inside the callback.
  package func withRegistrations<T>(
    _ domain: CredentialDomain, writing: Bool = false,
    _ body: ([Registration], URL) throws -> T
  ) throws -> T {
    let directory: URL
    let lock: FileLock
    switch domain {
    case .cli:
      directory = paths.root
      guard try paths.requireExistingRoot() else { return try body([], directory) }
      lock = FileLock(url: paths.cliLock)
    case .app:
      guard paths.supportsApp else { throw AppCredentialError.unsupported }
      directory = paths.appRoot
      try CredentialPaths.checkParents(of: directory, create: false)
      guard let info = try CredentialPaths.itemInfo(directory) else {
        return try body([], directory)
      }
      try CredentialPaths.validate(info, type: S_IFDIR, mode: 0o700)
      lock = FileLock(url: directory.appendingPathComponent(".app.lock"))
    }
    func perform() throws -> T {
      var rows: [Registration] = []
      switch domain {
      case .cli:
        let state = try readState()
        for id in ProviderID.allCases {
          for (name, record) in state.providers[id.rawValue]?.profiles ?? [:] {
            rows.append(
              Registration(
                domain: domain, provider: id, profile: name, id: record.registrationID,
                account: try? paths.requireAccount(provider: id, profile: name),
                cooldownUntil: record.cooldownUntil, cooldownReason: record.cooldownReason))
          }
        }
      case .app:
        if let data = try files.read(from: directory.appendingPathComponent("state.json")) {
          let index = try AppCredentialStore.decodeIndex(data)
          for id in ProviderID.allCases {
            for (name, saved) in index[id].profiles {
              rows.append(
                Registration(
                  domain: domain, provider: id, profile: name, id: saved.slot,
                  account: nil, cooldownUntil: nil, cooldownReason: nil))
            }
          }
        }
      }
      return try body(rows, directory)
    }
    if !writing, try CredentialPaths.itemInfo(lock.url) == nil {
      guard try CredentialPaths.itemInfo(directory.appendingPathComponent("state.json")) == nil
      else {
        throw CredentialError.unsafeFilesystemItem
      }
      return try body([], directory)
    }
    return try writing ? lock.withExclusiveLock(perform) : lock.reading(perform)
  }

  package func runBounded(
    _ registration: Registration, command: [String],
    exchange: (any ProviderStreams) throws -> Void
  ) throws {
    let provider = registration.provider
    let profile = registration.profile
    let (spec, lease) = try withCredentialLock {
      guard registration.domain == .cli else {
        throw CredentialError.unknownProfile(provider: provider, profile: profile)
      }
      var state = try readState()
      let providerState = try registeredProvider(
        in: state, provider: provider, profile: profile,
        expectedRegistrationID: registration.id)
      let account = try paths.requireAccount(provider: provider, profile: profile)
      let spec = try launchSpec(provider, account: account, command: command)
      try ensureSchemaV2OnDisk(&state)
      let record = providerState.profiles[profile]
      let lease = try prepareLaunch(
        provider: provider, profile: profile, account: account, record: record)
      if let home = paths.overlayHome,
        !(record?.overlayHome?.utf8.elementsEqual(home.path.utf8) ?? false)
      {
        state.providers[provider.rawValue]?.profiles[profile]?.overlayHome = home.path
        try writeState(&state, at: clock.now())
      }
      return (spec, lease)
    }
    try runner.runBounded(spec, lease: lease, exchange: exchange)
  }
}
