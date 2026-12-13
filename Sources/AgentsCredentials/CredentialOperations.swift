import CPlatform
import Foundation

public enum ProfileRequest: Equatable, Sendable {
  case auto
  case profile(String)
}

public struct ProfileSnapshot: Codable, Equatable, Sendable {
  public let provider: ProviderID
  public let profile: String
  public let aliasCommand: String?
  public let registrationID: UUID
  public let ready: Bool
  public let activeLease: Bool
  public let cooldownUntil: Date?
  public let remainingCooldownSeconds: Int
  public let available: Bool
  public let lastUsedAt: Date?
  public let lastLoginAt: Date?
  public let displayHint: String?
  public let cooldownReason: String?
}

public struct ExecEnvironmentPlan: Codable, Equatable, Sendable {
  public let executablePath: String
  public let env: [String: String]
  public let unsetEnv: [String]
  public let provider: ProviderID
  public let profile: String
  public let accountDirectory: String
  public let workdir: String
}

public struct CredentialOperations: Sendable {
  public let paths: CredentialPaths
  package let clock: any CredentialClock
  let executablePath: String?
  let currentDirectory: String
  let runner: NativeRunner
  let files = AtomicFileStore()
  var leases: LeaseStore { LeaseStore(paths: paths) }
  var shims: ShimManager { ShimManager(paths: paths) }

  public init(
    paths: CredentialPaths, clock: any CredentialClock = SystemClock(),
    executablePath: String? = nil,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    currentDirectory: String = FileManager.default.currentDirectoryPath
  ) {
    self.paths = paths
    self.clock = clock
    self.executablePath = executablePath
    self.currentDirectory = currentDirectory
    runner = NativeRunner(environment: environment)
  }

  func launchSpec(_ provider: ProviderID, account: URL, command: [String], workdir: String? = nil)
    throws -> NativeRunSpec
  {
    let directory = workdir ?? currentDirectory
    guard !directory.isEmpty else { throw CredentialError.invalidCommand }
    let cwd = directory.hasPrefix("/") ? directory : currentDirectory + "/" + directory
    var invocation = command
    if provider == .codex, let first = invocation.first,
      (first as NSString).lastPathComponent == "codex",
      !invocation.dropFirst().starts(with: ProviderID.nativeCodex.dropFirst())
    {
      invocation.insert(contentsOf: ProviderID.nativeCodex.dropFirst(), at: 1)
    }
    return try NativeRunSpec(
      provider: provider, account: account, command: invocation, workdir: cwd, paths: paths,
      launcher: executablePath, environment: runner.environment)
  }

  @discardableResult
  public func login(
    provider: ProviderID, profile: String, hint: String? = nil, command: [String]? = nil
  ) throws -> UUID {
    guard ProviderID.isValidProfileName(profile) else { throw CredentialError.invalidProfileName }
    let prepared = try withCredentialLock {
      _ = try readState()
      let lease = try leases.acquire(provider: provider, profile: profile)
      let account = try paths.prepareAccount(provider: provider, profile: profile)
      let spec = try launchSpec(
        provider, account: account, command: command ?? provider.defaultLoginCommand)
      return (spec: spec, lease: lease, account: account)
    }
    defer { prepared.lease.release() }
    try runner.run(prepared.spec, lease: prepared.lease)
    guard let fingerprint = try accountFingerprint(at: prepared.account) else {
      throw CredentialError.loginProducedNoAuthFiles
    }
    return try withCredentialLock {
      var state = try readState()
      let now = clock.now()
      var providerState = state.providers[provider.rawValue] ?? ProviderState()
      var record = providerState.profiles[profile] ?? ProfileRecord(createdAt: now)
      if let hint {
        let label = redactedHint(hint)
        record.displayHint = label.isEmpty ? nil : label
      }
      record.lastLoginAt = now
      record.fingerprint = fingerprint
      providerState.profiles[profile] = record
      state.providers[provider.rawValue] = providerState
      try writeState(&state, at: now)
      return record.registrationID
    }
  }

  public func remove(
    provider: ProviderID, profile: String, expectedRegistrationID: UUID? = nil
  ) throws {
    let account = try paths.accountDirectory(provider: provider, profile: profile)
    try withCredentialLock {
      var state = try readState()
      var providerState = try registeredProvider(
        in: state, provider: provider, profile: profile,
        expectedRegistrationID: expectedRegistrationID)
      let lease = try leases.acquire(provider: provider, profile: profile)
      defer { lease.release() }

      if try CredentialPaths.itemInfo(paths.providerDirectory(provider)) != nil {
        try paths.requireExistingDirectory(paths.providerDirectory(provider), mode: 0o700)
        if try CredentialPaths.itemInfo(account) != nil {
          _ = try paths.requireAccount(provider: provider, profile: profile)
          do {
            try FileManager.default.removeItem(at: account)
          } catch {
            throw CredentialError.filesystem(operation: "remove the account directory", code: 0)
          }
        }
      }
      providerState.profiles.removeValue(forKey: profile)
      state.providers[provider.rawValue] = providerState
      try writeState(&state, at: clock.now())
    }
  }

  public func list(provider: ProviderID? = nil) throws -> [ProfileSnapshot] {
    let state = try readState()
    let now = clock.now()
    var snapshots: [ProfileSnapshot] = []
    for id in ProviderID.allCases where provider == nil || provider == id {
      guard let data = state.providers[id.rawValue] else { continue }
      for name in data.profiles.keys.sorted() {
        let record = data.profiles[name]!
        let active = try leases.isActive(provider: id, profile: name)
        let ready = (try? paths.requireAccount(provider: id, profile: name)) != nil
        let remaining =
          record.cooldownUntil.map {
            Int(max(0, $0.timeIntervalSince(now)).rounded(.up))
          } ?? 0
        snapshots.append(
          ProfileSnapshot(
            provider: id, profile: name, aliasCommand: "\(id.rawValue)-\(name)",
            registrationID: record.registrationID, ready: ready, activeLease: active,
            cooldownUntil: record.cooldownUntil, remainingCooldownSeconds: remaining,
            available: ready && !record.isCoolingDown(at: now) && !active,
            lastUsedAt: record.lastUsedAt, lastLoginAt: record.lastLoginAt,
            displayHint: record.displayHint,
            cooldownReason: record.cooldownReason))
      }
    }
    return snapshots
  }

  public func status(provider: ProviderID? = nil) throws -> [ProfileSnapshot] {
    try list(provider: provider)
  }

  public func selectProfile(provider: ProviderID, requested: ProfileRequest) throws -> String {
    try selectProfile(in: readState(), provider: provider, requested: requested, now: clock.now()) {
      name, automatic in
      if automatic, try leases.isActive(provider: provider, profile: name) {
        throw CredentialError.profileBusy(provider: provider, profile: name)
      }
    }.profile
  }

  @discardableResult
  public func exec(
    provider: ProviderID, requested: ProfileRequest, workdir: String? = nil,
    printEnvOnly: Bool = false,
    command: [String], stderrWriter: (String) -> Void = { _ in }
  ) throws -> ExecEnvironmentPlan? {
    func spec(for account: URL) throws -> NativeRunSpec {
      try launchSpec(provider, account: account, command: command, workdir: workdir)
    }
    if printEnvOnly {
      let profile = try selectProfile(provider: provider, requested: requested)
      let account = try paths.requireAccount(provider: provider, profile: profile)
      let preview = try spec(for: account)
      try preview.validatePreview()
      return ExecEnvironmentPlan(
        executablePath: preview.executablePath, env: preview.env, unsetEnv: preview.unsetEnv,
        provider: provider, profile: profile, accountDirectory: account.path,
        workdir: preview.workdir)
    }
    let prepared = try withCredentialLock {
      var state = try readState()
      let now = clock.now()
      let (profile, lease) = try selectProfile(
        in: state, provider: provider, requested: requested, now: now
      ) { name, _ in try leases.acquire(provider: provider, profile: name) }
      let account = try paths.requireAccount(provider: provider, profile: profile)
      let spec = try spec(for: account)
      state.providers[provider.rawValue]?.profiles[profile]?.lastUsedAt = now
      try writeState(&state, at: now)
      return (profile, lease, spec)
    }
    defer { prepared.1.release() }
    stderrWriter("[agents] selected provider=\(provider.rawValue) profile=\(prepared.0)\n")
    try runner.run(prepared.2, lease: prepared.1)
    return nil
  }

  public func cooldown(
    provider: ProviderID, profile: String, duration: TimeInterval, reason: String? = nil,
    expectedRegistrationID: UUID? = nil
  ) throws -> Date {
    guard duration.isFinite, duration > 0 else { throw CredentialError.invalidDuration }
    if let reason, !Self.validTag(reason) { throw CredentialError.invalidCooldownReason }
    return try updateProfile(
      provider: provider, profile: profile, expectedRegistrationID: expectedRegistrationID
    ) { record, now in
      let deadline = now.addingTimeInterval(duration)
      guard deadline > now, deadline.timeIntervalSince1970 <= 253_402_300_799 else {
        throw CredentialError.invalidDuration
      }
      record.cooldownUntil = deadline
      record.cooldownReason = reason
      return deadline
    }
  }

  public func clearCooldown(
    provider: ProviderID, profile: String, expectedRegistrationID: UUID? = nil
  ) throws {
    try updateProfile(
      provider: provider, profile: profile, expectedRegistrationID: expectedRegistrationID
    ) { record, _ in
      record.cooldownUntil = nil
      record.cooldownReason = nil
    }
  }

  public func plannedShims() throws -> [String] {
    try ShimManager.namedShims(state: readState()).sorted()
  }

  public func syncShims(executablePath: String) throws -> [String] {
    guard executablePath.hasPrefix("/"), (executablePath as NSString).lastPathComponent == "agents",
      let real = canonicalPath(executablePath), (real as NSString).lastPathComponent == "agents",
      executableOnPath(real, pathEnv: "") != nil
    else { throw CredentialError.invalidCommand }
    return try withCredentialLock {
      try shims.sync(state: readState(), executablePath: executablePath)
    }
  }

  private func selectProfile<T>(
    in state: CredentialState, provider: ProviderID, requested: ProfileRequest, now: Date,
    reserve: (_ name: String, _ automatic: Bool) throws -> T
  ) throws -> (profile: String, reservation: T) {
    let data = state.providers[provider.rawValue] ?? ProviderState()
    if case .profile(let name) = requested {
      _ = try registeredProvider(in: state, provider: provider, profile: name)
      return (name, try reserve(name, false))
    }

    let sorted = data.profiles.sorted { left, right in
      let a = left.value.lastUsedAt ?? .distantPast
      let b = right.value.lastUsedAt ?? .distantPast
      return a == b ? left.key < right.key : a < b
    }
    var busyCount = 0
    var coolingCount = 0
    var earliestRecovery: Date?
    for (name, record) in sorted {
      if let cooldown = record.cooldownUntil, cooldown > now {
        coolingCount += 1
        earliestRecovery = min(earliestRecovery ?? cooldown, cooldown)
        if try leases.isActive(provider: provider, profile: name) { busyCount += 1 }
        continue
      }
      do {
        return (name, try reserve(name, true))
      } catch CredentialError.profileBusy {
        busyCount += 1
      }
    }
    throw CredentialError.noAvailableProfile(
      provider: provider, earliestRecovery: earliestRecovery, busyCount: busyCount,
      coolingCount: coolingCount)
  }

  func registeredProvider(
    in state: CredentialState, provider: ProviderID, profile: String,
    expectedRegistrationID: UUID? = nil
  ) throws -> ProviderState {
    guard ProviderID.isValidProfileName(profile) else { throw CredentialError.invalidProfileName }
    let entry = state.providers[provider.rawValue]
    let record = entry?.profiles[profile]
    if let expectedRegistrationID, record?.registrationID != expectedRegistrationID {
      throw CredentialError.registrationChanged(provider: provider, profile: profile)
    }
    guard let entry, record != nil else {
      throw CredentialError.unknownProfile(provider: provider, profile: profile)
    }
    return entry
  }

  private func updateProfile<T>(
    provider: ProviderID, profile: String, expectedRegistrationID: UUID?,
    _ update: (inout ProfileRecord, Date) throws -> T
  ) throws -> T {
    guard ProviderID.isValidProfileName(profile) else { throw CredentialError.invalidProfileName }
    return try withCredentialLock {
      var state = try readState()
      var entry = try registeredProvider(
        in: state, provider: provider, profile: profile,
        expectedRegistrationID: expectedRegistrationID)
      let now = clock.now()
      let result = try update(&entry.profiles[profile]!, now)
      state.providers[provider.rawValue] = entry
      try writeState(&state, at: now)
      return result
    }
  }

  func withCredentialLock<T>(_ body: () throws -> T) throws -> T {
    try paths.prepare()
    return try FileLock(url: paths.cliLock).withExclusiveLock(body)
  }
}
