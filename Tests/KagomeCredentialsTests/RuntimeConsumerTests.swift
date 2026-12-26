import CPlatform
import Dispatch
import Foundation
import Synchronization
import Testing

@testable import KagomeCredentials

private func withRuntimeFixture(
  keychain: (any KeychainBackend)? = nil,
  _ body: (CredentialOperations, URL) throws -> Void
) throws {
  let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: home) }
  let paths = try CredentialPaths(realHome: home)
  let operations = CredentialOperations(
    paths: paths, clock: testClock, environment: [:], currentDirectory: home.path,
    authentication: AuthenticationEvidence { _ in false }, keychain: keychain)
  try body(operations, home)
}

@discardableResult
private func registerRuntimeProfile(
  _ operations: CredentialOperations, provider: ProviderID, profile: String
) throws -> UUID {
  try operations.withCredentialLock {
    let now = operations.clock.now()
    var state = try operations.readState()
    var entry = state.providers[provider.rawValue] ?? ProviderState()
    let record = ProfileRecord(createdAt: now)
    _ = try operations.paths.prepareAccount(provider: provider, profile: profile)
    entry.profiles[profile] = record
    state.providers[provider.rawValue] = entry
    try operations.writeState(&state, at: now)
    return record.registrationID
  }
}

@Test func runtimeLeasesShareWithinDomainAndExcludeAcrossProviderProfiles() throws {
  try withRuntimeFixture { operations, _ in
    let id = try registerRuntimeProfile(operations, provider: .codex, profile: "a")
    try registerRuntimeProfile(operations, provider: .codex, profile: "b")
    try registerRuntimeProfile(operations, provider: .claude, profile: "a")
    let a = try operations.borrowRuntimeSession(
      provider: .codex, profile: "a", runtime: .container, expectedRegistrationID: id)
    let aPeer = try operations.borrowRuntimeSession(
      provider: .codex, profile: "a", runtime: .container)
    let b = try operations.borrowRuntimeSession(provider: .codex, profile: "b", runtime: .container)
    let claude = try operations.borrowRuntimeSession(
      provider: .claude, profile: "a", runtime: .native)
    #expect(a.provider == .codex && a.profile == "a" && a.runtime == .container)
    #expect(a.registrationID == id)
    #expect(
      a.accountDirectory == (try operations.paths.accountDirectory(provider: .codex, profile: "a")))
    let row = try #require(try operations.status(provider: .codex).first)
    #expect(row.activeSessionCount == 2 && row.lastUsedAt == testClock.now())
    #expect(operations.doctor().first { $0.item == "leases directory" }?.outcome == .pass)
    do {
      try operations.exec(provider: .codex, profile: "b", command: ["/usr/bin/true"])
      Issue.record("Native exec entered an active container runtime domain.")
    } catch CredentialError.runtimeDomainConflict(
      provider: .codex, active: .container, requested: .native)
    {
    }
    a.release()
    a.release()
    #expect(try operations.status(provider: .codex).first?.activeSessionCount == 1)
    aPeer.release()
    b.release()
    claude.release()
    try operations.exec(provider: .codex, profile: "b", command: ["/usr/bin/true"]) { _ in
      do {
        _ = try operations.borrowRuntimeSession(provider: .codex, profile: "a", runtime: .container)
        Issue.record("Container admission entered an active native runtime domain.")
      } catch CredentialError.runtimeDomainConflict(
        provider: .codex, active: .native, requested: .container)
      {
      } catch {
        Issue.record("Unexpected lease failure: \(error)")
      }
    }
    do {
      let a = try operations.borrowRuntimeSession(provider: .codex, profile: "a", runtime: .native)
      let b = try operations.borrowRuntimeSession(provider: .codex, profile: "b", runtime: .native)
      let counts = try operations.status(provider: .codex).map(\.activeSessionCount)
      withExtendedLifetime((a, b)) { #expect(counts == [1, 1]) }
    }
    #expect(try operations.status(provider: .codex).map(\.activeSessionCount) == [0, 0])
    #expect(operations.doctor().first { $0.item == "leases directory" }?.outcome == .pass)
  }
}

@Test func runtimeAdmissionValidatesAndSweepsPersistedProcessIdentity() throws {
  try withRuntimeFixture { operations, _ in
    try registerRuntimeProfile(operations, provider: .codex, profile: "a")
    let stem = "codex-a.\(UUID())"
    let marker = operations.paths.leases.appendingPathComponent(stem + ".lease")
    let reservation = operations.paths.leases.appendingPathComponent(stem + ".native.runtime")
    let files = AtomicFileStore()
    try files.write(Data(), to: reservation)
    var identity = platform_process_identity()
    try #require(platform_process_identity_read(getpid(), &identity) == 0)
    try files.write(JSONEncoder().encode(LeaseMarker(identity)), to: marker)
    do {
      _ = try operations.borrowRuntimeSession(provider: .codex, profile: "a", runtime: .container)
      Issue.record("A live process identity failed to reserve the native runtime domain.")
    } catch CredentialError.runtimeDomainConflict(
      provider: .codex, active: .native, requested: .container)
    {
    }
    let stale = Data(#"{"pid":\#(getpid()),"start":"stale"}"#.utf8)
    try files.write(stale, to: marker)
    let child = try Process.run(URL(fileURLWithPath: "/usr/bin/true"), arguments: [])
    child.waitUntilExit()
    let deadStem = "codex-a.\(UUID())"
    let crashed = operations.paths.leases.appendingPathComponent(deadStem + ".lease")
    let deadReservation = operations.paths.leases.appendingPathComponent(
      deadStem + ".native.runtime")
    let dead = Data(#"{"pid":\#(child.processIdentifier),"start":"dead"}"#.utf8)
    try files.write(dead, to: crashed)
    try files.write(Data(), to: deadReservation)
    let lease = try operations.borrowRuntimeSession(
      provider: .codex, profile: "a", runtime: .container)
    #expect(try CredentialPaths.itemInfo(marker) == nil)
    #expect(try CredentialPaths.itemInfo(crashed) == nil)
    #expect(try CredentialPaths.itemInfo(reservation) == nil)
    #expect(try CredentialPaths.itemInfo(deadReservation) == nil)
    lease.release()
  }
}

@Test func runtimeWorkerKeepsOneLeaseAfterSupervisorExit() async throws {
  let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: home) }
  let operations = CredentialOperations(
    paths: try CredentialPaths(realHome: home), environment: [:])
  try registerRuntimeProfile(operations, provider: .codex, profile: "test")
  let worker = try Process.run(URL(fileURLWithPath: "/bin/sleep"), arguments: ["15"])
  defer {
    if worker.isRunning { worker.terminate() }
    worker.waitUntilExit()
  }
  let workerPID = worker.processIdentifier
  try await #require(processExitsWith: .exitCode(42)) {
    [home = home as URL, workerPID = workerPID as pid_t] in
    let supervisor = CredentialOperations(
      paths: try CredentialPaths(realHome: home), environment: [:])
    let lease = try supervisor.borrowRuntimeSession(
      provider: .codex, profile: "test", runtime: .container, ownerPID: workerPID)
    withExtendedLifetime(lease) {
      guard (try? supervisor.status().first?.activeSessionCount) == 1 else { _exit(1) }
      _exit(42)
    }
  }

  #expect(try operations.status().first?.activeSessionCount == 1)
  do {
    _ = try operations.borrowRuntimeSession(provider: .codex, profile: "test", runtime: .native)
    Issue.record("Native admission ignored the surviving runtime worker.")
  } catch CredentialError.runtimeDomainConflict(.codex, .container, .native) {}

  worker.terminate()
  worker.waitUntilExit()
  #expect(try operations.status().first?.activeSessionCount == 0)
  let lease = try operations.borrowRuntimeSession(
    provider: .codex, profile: "test", runtime: .native)
  lease.release()
}

@Test func invalidRuntimeOwnerLeavesProfileIdle() throws {
  try withRuntimeFixture { operations, _ in
    try registerRuntimeProfile(operations, provider: .codex, profile: "test")
    let worker = try Process.run(URL(fileURLWithPath: "/usr/bin/true"), arguments: [])
    worker.waitUntilExit()
    for pid in [0, -1, worker.processIdentifier] {
      do {
        _ = try operations.borrowRuntimeSession(
          provider: .codex, profile: "test", runtime: .container, ownerPID: pid)
        Issue.record("Admission accepted an invalid runtime owner.")
      } catch CredentialError.filesystem(operation: "identify the runtime lease owner", code: ESRCH)
      {}
    }
    #expect(try operations.status().first?.activeSessionCount == 0)
    #expect(try operations.readState().schemaVersion == 2)
  }
}

@Test func oppositeRuntimeAdmissionsRaceForOneProvider() throws {
  try withRuntimeFixture { operations, _ in
    try registerRuntimeProfile(operations, provider: .codex, profile: "a")
    try registerRuntimeProfile(operations, provider: .codex, profile: "b")
    let requests: [(String, RuntimeDomain)] = [("a", .native), ("b", .container)]
    let attempts = Mutex<[Result<RuntimeSessionLease, any Error>]>([])
    DispatchQueue.concurrentPerform(iterations: requests.count) { index in
      let (profile, runtime) = requests[index]
      let result = Result {
        try operations.borrowRuntimeSession(provider: .codex, profile: profile, runtime: runtime)
      }
      attempts.withLock { $0.append(result) }
    }
    let results = attempts.withLock { $0 }
    let admitted = results.compactMap { try? $0.get() }
    try #require(admitted.count == 1)
    let winner = admitted[0]
    defer { winner.release() }
    for case .failure(let error) in results {
      guard case CredentialError.runtimeDomainConflict(.codex, let active, let requested) = error
      else {
        Issue.record("Unexpected lease failure: \(error)")
        continue
      }
      #expect(active == winner.runtime && requested != active)
    }
  }
}

@Test(arguments: [".lock", ".mutator.lease", ".00000000-0000-0000-0000-000000000001.lease"])
func containerAdmissionChecksLegacyMarkersAcrossProfiles(suffix: String) throws {
  try withRuntimeFixture { operations, _ in
    try registerRuntimeProfile(operations, provider: .codex, profile: "legacy")
    try registerRuntimeProfile(operations, provider: .codex, profile: "container")
    let marker = operations.paths.leases.appendingPathComponent("codex-legacy" + suffix)
    var identity = platform_process_identity()
    try #require(platform_process_identity_read(getpid(), &identity) == 0)
    let files = AtomicFileStore()
    try files.write(JSONEncoder().encode(LeaseMarker(identity)), to: marker)
    do {
      _ = try operations.borrowRuntimeSession(
        provider: .codex, profile: "container", runtime: .container)
      Issue.record("Container admission ignored a live legacy lease.")
    } catch CredentialError.runtimeDomainConflict(.codex, .native, .container) {}
    #expect(try operations.readState().schemaVersion == 2)

    try files.write(Data(#"{"pid":\#(getpid()),"start":"stale"}"#.utf8), to: marker)
    let lease = try operations.borrowRuntimeSession(
      provider: .codex, profile: "container", runtime: .container)
    lease.release()
  }
}

@Test func unpublishedLegacyLaunchBlocksContainerAdmission() throws {
  try withRuntimeFixture { operations, _ in
    try registerRuntimeProfile(operations, provider: .codex, profile: "legacy")
    try registerRuntimeProfile(operations, provider: .codex, profile: "container")
    try registerRuntimeProfile(operations, provider: .claude, profile: "container")
    let legacy = try operations.withCredentialLock {
      try operations.leases.acquireShared(provider: .codex, profile: "legacy")
    }
    defer { legacy.release() }
    func expectConflict() throws {
      do {
        _ = try operations.borrowRuntimeSession(
          provider: .codex, profile: "container", runtime: .container)
        Issue.record("Container admission ignored a legacy launch before marker publication.")
      } catch CredentialError.runtimeDomainConflict(.codex, .native, .container) {}
    }
    try expectConflict()
    #expect(try operations.readState().schemaVersion == 2)
    let otherProvider = try operations.borrowRuntimeSession(
      provider: .claude, profile: "container", runtime: .container)
    defer { otherProvider.release() }
    #expect(try operations.readState().schemaVersion == 3)
    try expectConflict()
    legacy.release()
    let lease = try operations.borrowRuntimeSession(
      provider: .codex, profile: "container", runtime: .container)
    lease.release()
  }
}

@Test func statusDoesNotInitializeTheCredentialStore() throws {
  try withRuntimeFixture { operations, _ in
    #expect(try operations.list().isEmpty)
    #expect(try CredentialPaths.itemInfo(operations.paths.root) == nil)

    try operations.paths.prepare()
    #expect(try operations.status().isEmpty)
    #expect(try CredentialPaths.itemInfo(operations.paths.cliLock) == nil)
    #expect(try CredentialPaths.itemInfo(operations.paths.state) == nil)
  }
}

@Test func statusReadersDoNotBlockContainerAdmission() throws {
  try withRuntimeFixture { operations, _ in
    try registerRuntimeProfile(operations, provider: .codex, profile: "observed")
    try registerRuntimeProfile(operations, provider: .codex, profile: "container")
    let primary = try operations.paths.leaseFile(provider: .codex, profile: "observed")
    try AtomicFileStore().write(Data(), to: primary)
    let failures = Mutex<[String]>([])
    // Keep an observational lock open so every admission encounters it.
    try FileLock(url: primary).reading {
      DispatchQueue.concurrentPerform(iterations: 2) { worker in
        for _ in 0..<100 {
          do {
            if worker == 0 {
              _ = try operations.status(provider: .codex)
            } else {
              try operations.borrowRuntimeSession(
                provider: .codex, profile: "container", runtime: .container
              ).release()
            }
          } catch {
            failures.withLock { $0.append(String(describing: error)) }
          }
        }
      }
    }
    #expect(failures.withLock { $0 }.isEmpty)
    #expect(try operations.readState().schemaVersion == 3)
  }
}

@Test func firstContainerAdmissionWaitsForLegacyLoginOnAnotherProvider() throws {
  try withRuntimeFixture { operations, _ in
    try registerRuntimeProfile(operations, provider: .claude, profile: "work")
    try registerRuntimeProfile(operations, provider: .codex, profile: "container")
    let legacyLogin = try operations.withCredentialLock {
      try operations.leases.acquireExclusive(
        provider: .claude, profile: "work", launchesChild: true)
    }
    defer { legacyLogin.release() }
    let before = try Data(contentsOf: operations.paths.state)
    do {
      _ = try operations.borrowRuntimeSession(
        provider: .codex, profile: "container", runtime: .container)
      Issue.record("Container admission upgraded the store during a legacy login.")
    } catch CredentialError.profileBusy(.claude, "work") {}
    #expect(try Data(contentsOf: operations.paths.state) == before)
    #expect(try operations.readState().schemaVersion == 2)

    legacyLogin.release()
    let lease = try operations.borrowRuntimeSession(
      provider: .codex, profile: "container", runtime: .container)
    defer { lease.release() }
    #expect(try operations.readState().schemaVersion == 3)
  }
}

@Test func firstContainerAdmissionPersistsTheLegacyClientBarrier() throws {
  try withRuntimeFixture { operations, _ in
    let registration = try registerRuntimeProfile(operations, provider: .codex, profile: "one")
    func legacyRead() throws -> CredentialState {
      try operations.withCredentialLock {
        let data = try #require(try AtomicFileStore().read(from: operations.paths.state))
        return try operations.decode(
          CredentialState.self, from: data, file: "state.json", allowedVersions: 1...2)
      }
    }
    func expectLegacySchemaRejection() throws {
      do {
        _ = try legacyRead()
        Issue.record("The schema-v2 reader accepted a runtime-enabled store.")
      } catch CredentialError.unsupportedSchema(file: "state.json") {}
    }
    #expect(try legacyRead().schemaVersion == 2)
    let lease = try operations.borrowRuntimeSession(
      provider: .codex, profile: "one", runtime: .container, expectedRegistrationID: registration)
    defer { lease.release() }
    try expectLegacySchemaRejection()
    #expect(try operations.status().first?.activeSessionCount == 1)

    lease.release()
    _ = try operations.cooldown(provider: .codex, profile: "one", duration: 60)
    try operations.exec(provider: .codex, profile: "one", command: ["/usr/bin/true"])
    #expect(try operations.readState().schemaVersion == 3)
    #expect(try operations.list().first?.registrationID == registration)
    try expectLegacySchemaRejection()
  }
}

@Test(arguments: [
  (ProviderID.codex, ".codex/auth.json"),
  (.claude, ".claude/.credentials.json"),
  (.agy, ".gemini/antigravity-cli/antigravity-oauth-token"),
])
func runtimeFileCredentialsRoundTrip(provider: ProviderID, relativePath: String) throws {
  try withRuntimeFixture { operations, _ in
    let id = try registerRuntimeProfile(operations, provider: provider, profile: "test")
    let bytes = Data("private provider payload".utf8)
    try operations.commitRefreshedCredential(
      bytes, provider: provider, profile: "test", expectedRegistrationID: id)
    let payload = try operations.readCredentialPayload(
      provider: provider, profile: "test", expectedRegistrationID: id)
    #expect(payload == CredentialPayload(bytes: bytes, kind: .file, relativePath: relativePath))
    #expect(payload.description == "<redacted>" && payload.debugDescription == "<redacted>")
    #expect(Mirror(reflecting: payload).children.isEmpty)
    let account = try operations.paths.accountDirectory(provider: provider, profile: "test")
    let target = account.appendingPathComponent(relativePath)
    let info = try #require(try CredentialPaths.itemInfo(target))
    #expect(info.st_mode & 0o7777 == 0o600)
    #expect(throws: CredentialError.self) {
      try operations.commitRefreshedCredential(Data(), provider: provider, profile: "test")
    }
    #expect(throws: CredentialError.self) {
      try operations.readCredentialPayload(
        provider: provider, profile: "test", expectedRegistrationID: UUID())
    }
  }
}

@Test(arguments: [false, true])
func runtimeClaudeKeychainRefreshUsesTheProfileItemAndFileTakesPrecedence(emptyFile: Bool) throws {
  let backend = MockKeychainBackend()
  try withRuntimeFixture(keychain: backend) { operations, _ in
    try registerRuntimeProfile(operations, provider: .claude, profile: "test")
    let account = try operations.paths.accountDirectory(provider: .claude, profile: "test")
    let config = account.appendingPathComponent(".claude")
    let fallback = config.appendingPathComponent(".credentials.json")
    let item = KeychainItem(
      service: ProviderID.claudeKeychainService(for: config),
      account: try AppPaths.current().username)
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: false)
    if emptyFile {
      try AtomicFileStore().write(Data(), to: fallback)
    }
    backend.seed("before", item)
    let original = try operations.readCredentialPayload(provider: .claude, profile: "test")
    #expect(original.kind == .keychain && original.bytes == Data("before".utf8))
    let refreshed = Data("after".utf8)
    try operations.commitRefreshedCredential(refreshed, provider: .claude, profile: "test")
    #expect(backend.state.withLock { $0.writes } == [item])
    #expect(backend.state.withLock { $0.values[item]?.bytes } == refreshed)
    #expect(try AtomicFileStore().read(from: fallback) == (emptyFile ? Data() : nil))
    try AtomicFileStore().write(Data("file".utf8), to: fallback)
    #expect(try operations.readCredentialPayload(provider: .claude, profile: "test").kind == .file)
    try operations.commitRefreshedCredential(refreshed, provider: .claude, profile: "test")
    #expect(try Data(contentsOf: fallback) == refreshed)
    #expect(backend.state.withLock { $0.writes } == [item])
  }
}

@Test(arguments: [
  AuxiliaryProfileFile.claudeAccountMetadata, .agyJetskiState,
])
func runtimeAuxiliaryStateIsOptionalAndProviderBound(name: AuxiliaryProfileFile) throws {
  try withRuntimeFixture { operations, _ in
    let provider = name.provider
    let registration = try registerRuntimeProfile(operations, provider: provider, profile: "test")
    #expect(
      try operations.readAuxiliaryState(provider: provider, profile: "test", name: name) == nil)
    let bytes = Data("private account state".utf8)
    try operations.commitAuxiliaryState(bytes, provider: provider, profile: "test", name: name)
    #expect(
      try operations.readAuxiliaryState(provider: provider, profile: "test", name: name) == bytes)
    #expect(throws: CredentialError.self) {
      try operations.commitAuxiliaryState(bytes, provider: .codex, profile: "test", name: name)
    }
    try operations.remove(provider: provider, profile: "test")
    let replacement = try registerRuntimeProfile(operations, provider: provider, profile: "test")
    try operations.commitAuxiliaryState(
      bytes, provider: provider, profile: "test", name: name, expectedRegistrationID: replacement)
    do {
      _ = try operations.readAuxiliaryState(
        provider: provider, profile: "test", name: name, expectedRegistrationID: registration)
      Issue.record("A stale registration could read auxiliary state.")
    } catch CredentialError.registrationChanged(provider: provider, profile: "test") {}
    do {
      try operations.commitAuxiliaryState(
        Data(), provider: provider, profile: "test", name: name,
        expectedRegistrationID: registration)
      Issue.record("A stale registration could replace auxiliary state.")
    } catch CredentialError.registrationChanged(provider: provider, profile: "test") {}
    #expect(
      try operations.readAuxiliaryState(
        provider: provider, profile: "test", name: name, expectedRegistrationID: replacement)
        == bytes)
  }
}

private func raceRevisionCommits(
  previous: Data, provider: ProviderID,
  commit: @Sendable (Data, Data) throws -> Void
) throws -> Data {
  let digest = Data(CredentialDigest.hash(data: previous))
  let committed = Mutex<[Data]>([])
  DispatchQueue.concurrentPerform(iterations: 2) { index in
    let update = Data("revision \(index)".utf8)
    do {
      try commit(update, digest)
      committed.withLock { $0.append(update) }
    } catch CredentialError.credentialRevisionConflict(let actual, "test") where actual == provider
    {
    } catch {
      Issue.record("Unexpected conditional commit error: \(error)")
    }
  }
  let winners = committed.withLock { $0 }
  try #require(winners.count == 1)
  return winners[0]
}

@Test(arguments: [CredentialStorageKind.file, .keychain])
func runtimeConditionalCredentialCommitAllowsOnlyOneWriter(kind: CredentialStorageKind) throws {
  let backend = MockKeychainBackend()
  try withRuntimeFixture(keychain: backend) { operations, _ in
    let provider: ProviderID = kind == .file ? .codex : .claude
    let id = try registerRuntimeProfile(operations, provider: provider, profile: "test")
    let initial = Data("before".utf8)
    let account = try operations.paths.accountDirectory(provider: provider, profile: "test")
    let config = ProviderID.claude.configurationDirectory(in: account)
    let item = KeychainItem(
      service: ProviderID.claudeKeychainService(for: config),
      account: try AppPaths.current().username)
    if kind == .keychain {
      try FileManager.default.createDirectory(at: config, withIntermediateDirectories: false)
      try AtomicFileStore().write(Data(), to: config.appendingPathComponent(".credentials.json"))
      backend.seed("before", item)
    } else {
      try operations.commitRefreshedCredential(
        initial, provider: provider, profile: "test", expectedPreviousDigest: Data())
    }
    let observed = try operations.readCredentialPayload(provider: provider, profile: "test")
    #expect(observed.kind == kind)
    let winner = try raceRevisionCommits(previous: observed.bytes, provider: provider) {
      bytes, digest in
      try operations.commitRefreshedCredential(
        bytes, provider: provider, profile: "test", expectedRegistrationID: id,
        expectedPreviousDigest: digest)
    }
    let persisted = try operations.readCredentialPayload(provider: provider, profile: "test")
    #expect(persisted.kind == kind && persisted.bytes == winner)
    if kind == .keychain {
      #expect(backend.state.withLock { $0.writes } == [item])
    }
  }
}

@Test func runtimeConditionalAuxiliaryCommitDistinguishesAbsenceAndAllowsOnlyOneWriter() throws {
  try withRuntimeFixture { operations, _ in
    let id = try registerRuntimeProfile(operations, provider: .agy, profile: "test")
    let name = AuxiliaryProfileFile.agyJetskiState
    let emptyDigest = Data(CredentialDigest.hash(data: Data()))
    do {
      try operations.commitAuxiliaryState(
        Data("stale".utf8), provider: .agy, profile: "test", name: name,
        expectedPreviousDigest: emptyDigest)
      Issue.record("A missing auxiliary file matched the digest of an empty file.")
    } catch CredentialError.credentialRevisionConflict(.agy, "test") {}
    #expect(try operations.readAuxiliaryState(provider: .agy, profile: "test", name: name) == nil)
    try operations.commitAuxiliaryState(
      Data(), provider: .agy, profile: "test", name: name, expectedPreviousDigest: Data())
    let observed = try #require(
      try operations.readAuxiliaryState(provider: .agy, profile: "test", name: name))
    let winner = try raceRevisionCommits(previous: observed, provider: .agy) { bytes, digest in
      try operations.commitAuxiliaryState(
        bytes, provider: .agy, profile: "test", name: name, expectedRegistrationID: id,
        expectedPreviousDigest: digest)
    }
    #expect(
      try operations.readAuxiliaryState(provider: .agy, profile: "test", name: name) == winner)
  }
}

@Test func profileFilesRejectExclusiveLoginAndAllowSharedRuntimeAccess() throws {
  try withRuntimeFixture { operations, _ in
    try registerRuntimeProfile(operations, provider: .claude, profile: "one")
    let credential = Data("credential".utf8)
    let metadata = Data("metadata".utf8)
    let name = AuxiliaryProfileFile.claudeAccountMetadata
    let login = try operations.withCredentialLock {
      try operations.leases.acquireExclusive(provider: .claude, profile: "one", launchesChild: true)
    }
    defer { login.release() }
    func writeCredential() throws {
      try operations.commitRefreshedCredential(credential, provider: .claude, profile: "one")
    }
    func writeMetadata() throws {
      try operations.commitAuxiliaryState(metadata, provider: .claude, profile: "one", name: name)
    }
    let actions: [() throws -> Void] = [
      { _ = try operations.readCredentialPayload(provider: .claude, profile: "one") },
      writeCredential,
      { _ = try operations.readAuxiliaryState(provider: .claude, profile: "one", name: name) },
      writeMetadata,
    ]
    for action in actions {
      do {
        try action()
        Issue.record("Exclusive login allowed access to profile files.")
      } catch CredentialError.profileBusy(.claude, "one") {}
    }
    login.release()
    let shared = try operations.borrowRuntimeSession(
      provider: .claude, profile: "one", runtime: .container)
    defer { shared.release() }
    try writeCredential()
    try writeMetadata()
    #expect(
      try operations.readCredentialPayload(provider: .claude, profile: "one").bytes == credential)
    #expect(
      try operations.readAuxiliaryState(provider: .claude, profile: "one", name: name) == metadata)
  }
}
