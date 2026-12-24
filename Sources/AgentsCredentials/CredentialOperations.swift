import CPlatform
import Foundation

public enum LeaseMode: String, Codable, Equatable, Sendable {
  case idle, shared, exclusive
}

public struct ProfileSnapshot: Codable, Equatable, Sendable {
  public let provider: ProviderID
  public let profile: String
  public let aliasCommand: String?
  public let registrationID: UUID
  public let ready: Bool
  public let activeLease: Bool
  public let activeSessionCount: Int
  public let leaseMode: LeaseMode
  public let cooldownUntil: Date?
  public let remainingCooldownSeconds: Int
  public let available: Bool
  public let lastUsedAt: Date?
  public let lastLoginAt: Date?
  public let displayHint: String?
  public let cooldownReason: String?

  init(
    provider: ProviderID, profile: String, aliasCommand: String?, registrationID: UUID,
    ready: Bool, activeLease: Bool = false, activeSessionCount: Int = 0,
    leaseMode: LeaseMode? = nil,
    cooldownUntil: Date?, remainingCooldownSeconds: Int, available: Bool, lastUsedAt: Date?,
    lastLoginAt: Date?, displayHint: String?, cooldownReason: String?
  ) {
    self.provider = provider
    self.profile = profile
    self.aliasCommand = aliasCommand
    self.registrationID = registrationID
    self.ready = ready
    self.activeSessionCount = activeSessionCount
    self.leaseMode = leaseMode ?? (activeLease ? .exclusive : .idle)
    self.activeLease = activeSessionCount > 0 || self.leaseMode == .exclusive
    self.cooldownUntil = cooldownUntil
    self.remainingCooldownSeconds = remainingCooldownSeconds
    self.available = available
    self.lastUsedAt = lastUsedAt
    self.lastLoginAt = lastLoginAt
    self.displayHint = displayHint
    self.cooldownReason = cooldownReason
  }

  public init(from decoder: any Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      provider: try fields.decode(ProviderID.self, forKey: .provider),
      profile: try fields.decode(String.self, forKey: .profile),
      aliasCommand: try fields.decodeIfPresent(String.self, forKey: .aliasCommand),
      registrationID: try fields.decode(UUID.self, forKey: .registrationID),
      ready: try fields.decode(Bool.self, forKey: .ready),
      activeLease: try fields.decode(Bool.self, forKey: .activeLease),
      activeSessionCount: try fields.decodeIfPresent(Int.self, forKey: .activeSessionCount) ?? 0,
      leaseMode: try fields.decodeIfPresent(LeaseMode.self, forKey: .leaseMode),
      cooldownUntil: try fields.decodeIfPresent(Date.self, forKey: .cooldownUntil),
      remainingCooldownSeconds: try fields.decode(Int.self, forKey: .remainingCooldownSeconds),
      available: try fields.decode(Bool.self, forKey: .available),
      lastUsedAt: try fields.decodeIfPresent(Date.self, forKey: .lastUsedAt),
      lastLoginAt: try fields.decodeIfPresent(Date.self, forKey: .lastLoginAt),
      displayHint: try fields.decodeIfPresent(String.self, forKey: .displayHint),
      cooldownReason: try fields.decodeIfPresent(String.self, forKey: .cooldownReason))
  }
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
  let authentication: AuthenticationEvidence
  let files = AtomicFileStore()
  var leases: LeaseStore { LeaseStore(paths: paths) }
  var shims: ShimManager { ShimManager(paths: paths) }

  public init(
    paths: CredentialPaths, clock: any CredentialClock = SystemClock(),
    executablePath: String? = nil,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    currentDirectory: String = FileManager.default.currentDirectoryPath
  ) {
    self.init(
      paths: paths, clock: clock, executablePath: executablePath, environment: environment,
      currentDirectory: currentDirectory, authentication: .live)
  }

  init(
    paths: CredentialPaths, clock: any CredentialClock = SystemClock(),
    executablePath: String? = nil, environment: [String: String],
    currentDirectory: String, authentication: AuthenticationEvidence
  ) {
    self.paths = paths
    self.clock = clock
    self.executablePath = executablePath
    self.currentDirectory = currentDirectory
    self.authentication = authentication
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
      var state = try readState()
      try writeState(&state, at: state.updatedAt)
      let lease = try leases.acquireExclusive(
        provider: provider, profile: profile, launchesChild: true)
      let account = try paths.prepareAccount(provider: provider, profile: profile)
      let spec = try launchSpec(
        provider, account: account, command: command ?? provider.defaultLoginCommand)
      return (spec: spec, lease: lease, account: account)
    }
    defer { prepared.lease.release() }
    try runner.run(prepared.spec, lease: prepared.lease)
    guard try authentication.isPresent(for: provider, in: prepared.account) else {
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
      let lease = try leases.acquireExclusive(
        provider: provider, profile: profile, launchesChild: false)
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
        let lease = try leases.inspect(provider: id, profile: name)
        let ready = (try? paths.requireAccount(provider: id, profile: name)) != nil
        let remaining =
          record.cooldownUntil.map {
            Int(max(0, $0.timeIntervalSince(now)).rounded(.up))
          } ?? 0
        snapshots.append(
          ProfileSnapshot(
            provider: id, profile: name, aliasCommand: "\(id.rawValue)-\(name)",
            registrationID: record.registrationID, ready: ready,
            activeSessionCount: lease.activeSessionCount, leaseMode: lease.mode,
            cooldownUntil: record.cooldownUntil, remainingCooldownSeconds: remaining,
            available: ready && !record.isCoolingDown(at: now) && lease.mode != .exclusive,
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

  @discardableResult
  public func exec(
    provider: ProviderID, profile: String, workdir: String? = nil,
    printEnvOnly: Bool = false,
    command: [String], stderrWriter: (String) -> Void = { _ in }
  ) throws -> ExecEnvironmentPlan? {
    func spec(for account: URL) throws -> NativeRunSpec {
      try launchSpec(provider, account: account, command: command, workdir: workdir)
    }
    if printEnvOnly {
      _ = try registeredProvider(in: readState(), provider: provider, profile: profile)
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
      _ = try registeredProvider(in: state, provider: provider, profile: profile)
      let account = try paths.requireAccount(provider: provider, profile: profile)
      let spec = try spec(for: account)
      try writeState(&state, at: state.updatedAt)
      let lease = try leases.acquireShared(provider: provider, profile: profile)
      state.providers[provider.rawValue]?.profiles[profile]?.lastUsedAt = now
      try writeState(&state, at: now)
      return (lease: lease, spec: spec)
    }
    defer { prepared.lease.release() }
    stderrWriter("[agents] selected provider=\(provider.rawValue) profile=\(profile)\n")
    try runner.run(prepared.spec, lease: prepared.lease)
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
