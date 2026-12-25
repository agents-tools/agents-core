import CPlatform
import Foundation

public enum RuntimeDomain: String, Codable, Equatable, Sendable {
  case native
  case container
}

public final class RuntimeSessionLease: Sendable {
  public let provider: ProviderID
  public let profile: String
  public let registrationID: UUID
  public let runtime: RuntimeDomain
  public let accountDirectory: URL
  private let lease: ProfileLease

  init(
    provider: ProviderID, profile: String, registrationID: UUID, runtime: RuntimeDomain,
    accountDirectory: URL, lease: ProfileLease
  ) {
    self.provider = provider
    self.profile = profile
    self.registrationID = registrationID
    self.runtime = runtime
    self.accountDirectory = accountDirectory
    self.lease = lease
  }

  public func release() {
    try? lease.retireMarker()
    lease.release()
  }

  deinit { release() }
}

extension CredentialOperations {
  /// Keep the lease alive until the runtime exits and any credential refresh is committed.
  /// Pass the worker PID when the lease holder supervises a separate local process.
  public func borrowRuntimeSession(
    provider: ProviderID, profile: String, runtime: RuntimeDomain,
    expectedRegistrationID: UUID? = nil, ownerPID: pid_t? = nil
  ) throws -> RuntimeSessionLease {
    try withCredentialLock {
      var state = try readState()
      var entry = try registeredProvider(
        in: state, provider: provider, profile: profile,
        expectedRegistrationID: expectedRegistrationID
      )
      let account = try paths.requireAccount(provider: provider, profile: profile)
      _ = try CredentialPaths.pinAccount(account)
      let now = clock.now()
      entry.profiles[profile]?.lastUsedAt = now
      state.providers[provider.rawValue] = entry
      let lease = try leases.acquireShared(provider: provider, profile: profile, runtime: runtime)
      let upgradesStore =
        runtime == .container && state.schemaVersion < CredentialState.containerRuntimeSchemaVersion
      if upgradesStore { try leases.requireNoExclusiveLeasesForSchemaUpgrade() }
      let session = RuntimeSessionLease(
        provider: provider, profile: profile,
        registrationID: entry.profiles[profile]!.registrationID,
        runtime: runtime, accountDirectory: account, lease: lease)
      let targetPID = ownerPID ?? getpid()
      var identity = platform_process_identity()
      let code = targetPID > 0 ? platform_process_identity_read(targetPID, &identity) : ESRCH
      guard code == 0, !identity.zombie else {
        throw CredentialError.filesystem(
          operation: "identify the runtime lease owner", code: code == 0 ? ESRCH : code)
      }
      try lease.register(identity: identity)
      if upgradesStore {
        state.schemaVersion = CredentialState.containerRuntimeSchemaVersion
      }
      try writeState(&state, at: now)
      return session
    }
  }
}
