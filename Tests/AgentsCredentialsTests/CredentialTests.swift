import CPlatform
import Dispatch
import Foundation
import Testing

@testable import AgentsCredentials

private func writeScript(_ script: String, to program: URL) throws {
  // Only the writer process opens the executable for writing. Concurrent forks
  // in the test runner could otherwise inherit that descriptor and cause ETXTBSY.
  let writer = try Process.run(
    URL(fileURLWithPath: "/bin/sh"),
    arguments: ["-c", #"umask 077; printf '%s' "$1" > "$2""#, "sh", script, program.path])
  writer.waitUntilExit()
  try #require(writer.terminationStatus == 0)
}

private func fixture(
  authentication: AuthenticationEvidence = AuthenticationEvidence { _ in false },
  _ body: (URL, CredentialPaths, CredentialOperations) throws -> Void
) throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let paths = try CredentialPaths(realHome: root)
  let program = root.appendingPathComponent("codex")
  let script = """
    #!/bin/sh
    set -eu
    test "$1" = -c && test "$2" = 'cli_auth_credentials_store="file"' || exit 17
    test "$3" = -c && test "$4" = "sqlite_home=\\"$CODEX_HOME\\"" || exit 18
    test "$5" = -c && test "$6" = "log_dir=\\"$CODEX_HOME/log\\"" || exit 19
    umask 077
    echo '{}' > "$CODEX_HOME/auth.json"
    """
  try writeScript(script, to: program)
  try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
  let operations = CredentialOperations(
    paths: paths, clock: testClock, environment: ["PATH": root.path],
    currentDirectory: root.path, authentication: authentication)
  try body(root, paths, operations)
}
@Test func durationFormsAndInvalidInput() throws {
  for (input, expected) in [
    ("30s", 30.0), ("15m", 900), ("2h", 7200), ("5h", 18000), ("1d", 86400), ("1h30m", 5400),
  ] {
    #expect(try DurationParser.parse(input) == expected)
  }
  for input in ["", "0s", "-1h", "1", "h", "1x", "1h-2m", "1.5h", "999999999999999999999999h"] {
    #expect(throws: CredentialError.self) { try DurationParser.parse(input) }
  }
}

@Test func cliMutationsRejectRecreatedRegistration() throws {
  try fixture { root, paths, client in
    let other = CredentialOperations(
      paths: paths, clock: testClock, environment: ["PATH": root.path], currentDirectory: root.path)
    let old = try client.login(provider: .codex, profile: "one")
    try other.remove(provider: .codex, profile: "one")
    func expectChanged(_ action: () throws -> Void) throws {
      do {
        try action()
        Issue.record("A stale registration was accepted.")
      } catch CredentialError.registrationChanged(provider: .codex, profile: "one") {}
    }
    try expectChanged {
      try client.remove(provider: .codex, profile: "one", expectedRegistrationID: old)
    }
    let current = try other.login(provider: .codex, profile: "one")
    try #require(current != old)
    let until = try other.cooldown(
      provider: .codex, profile: "one", duration: 60, reason: "busy",
      expectedRegistrationID: current)
    let state = try Data(contentsOf: paths.state)
    try expectChanged {
      _ = try client.cooldown(
        provider: .codex, profile: "one", duration: 30, expectedRegistrationID: old)
    }
    try expectChanged {
      try client.clearCooldown(provider: .codex, profile: "one", expectedRegistrationID: old)
    }
    try expectChanged {
      try client.remove(provider: .codex, profile: "one", expectedRegistrationID: old)
    }
    #expect(try Data(contentsOf: paths.state) == state)
    let live = try #require(try client.status().first)
    #expect(live.ready && live.registrationID == current && live.cooldownUntil == until)
    try client.clearCooldown(provider: .codex, profile: "one", expectedRegistrationID: current)
    #expect(try client.status().first?.cooldownUntil == nil)
    try client.remove(provider: .codex, profile: "one", expectedRegistrationID: current)
    #expect(try client.status().isEmpty)
  }
}

@Test func explicitLaunchPreservesCooldownsAndLeases() throws {
  try fixture { root, paths, credential in
    try credential.login(provider: .codex, profile: "beta")
    let lease = try credential.withCredentialLock {
      try credential.leases.acquireExclusive(
        provider: .codex, profile: "beta", launchesChild: false)
    }
    defer { lease.release() }
    #expect(throws: CredentialError.self) {
      try credential.remove(provider: .codex, profile: "beta")
    }
    do {
      try credential.exec(provider: .codex, profile: "beta", command: ["codex"])
      Issue.record("Execution acquired a profile held exclusively.")
    } catch CredentialError.profileBusy(provider: .codex, profile: "beta") {}
    lease.release()

    let deadline = try credential.cooldown(
      provider: .codex, profile: "beta", duration: 30, reason: "rate-limit")
    let row = try #require(try credential.status().first)
    #expect(!row.available)
    #expect(row.remainingCooldownSeconds == 30)
    #expect(row.cooldownUntil == deadline)
    #expect(row.cooldownReason == "rate-limit")
    let workdir = root.appendingPathComponent("work")
    try FileManager.default.createDirectory(at: workdir, withIntermediateDirectories: false)
    let command = ["/bin/sh", "-ec", #"test "${PWD##*/}" = work"#]
    let preview = try credential.exec(
      provider: .codex, profile: "beta", workdir: "work", printEnvOnly: true, command: command)
    #expect(preview?.workdir == canonicalPath(workdir.path))
    #expect(preview?.profile == "beta")
    #expect(try credential.status().first?.lastUsedAt == nil)
    try credential.exec(provider: .codex, profile: "beta", workdir: "work", command: command)
    #expect(try credential.status().first?.lastUsedAt == testClock.now())
    try credential.clearCooldown(provider: .codex, profile: "beta")
    #expect(try credential.status().first?.available == true)
    for reason in ["", "bad\nline", "bad\u{001B}", String(repeating: "a", count: 65)] {
      #expect(throws: CredentialError.self) {
        try credential.cooldown(provider: .codex, profile: "beta", duration: 1, reason: reason)
      }
    }
  }
}

@Test func pathsRejectPhysicalOverlapBeforePreparingEitherDomain() throws {
  try fixture { root, paths, _ in
    let app = paths.appRoot
    for url in [root, app.deletingLastPathComponent(), app, app.appendingPathComponent("nested")] {
      #expect(throws: CredentialError.self) { try CredentialPaths(root: url, realHome: root) }
    }
    let nestedHome = app.appendingPathComponent("uncreated")
    #expect(
      try CredentialPaths(
        root: paths.root, environment: ["HOME": nestedHome.path], realHome: root
      ).overlayHome == nil)
    #expect(try CredentialPaths.itemInfo(app.deletingLastPathComponent()) == nil)
    try FileManager.default.createDirectory(
      at: app, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let alias = root.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: app)
    #expect(throws: CredentialError.self) {
      try CredentialPaths(root: alias.appendingPathComponent("child"), realHome: root)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: app.path).isEmpty)
    let home = root.appendingPathComponent("home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      at: home.appendingPathComponent(".agents"), withDestinationURL: app)
    #expect(throws: CredentialError.self) { try CredentialPaths(root: app, realHome: home) }
  }
}

@Test func resolutionAndPrivatePermissions() throws {
  try fixture { root, paths, operations in
    let other = root.appendingPathComponent("other")
    let environment = ["HOME": other.path, "XDG_CONFIG_HOME": root.path]
    #expect(
      try CredentialPaths(environment: environment, realHome: root).root.path == other.path
        + "/.agents/credentials/cli")
    #expect(
      try CredentialPaths(environment: ["AGENTS_CREDENTIALS_DIR": other.path], realHome: root).root
        .path == other.path)
    #expect(
      try CredentialPaths(
        root: other, environment: ["AGENTS_CREDENTIALS_DIR": "bad"], realHome: root
      ).root.path == other.path)
    for bad in ["", "relative", "/", "/tmp/../foo", "/tmp/a\u{0}b"] {
      #expect(throws: CredentialError.self) {
        try CredentialPaths(environment: ["AGENTS_CREDENTIALS_DIR": bad], realHome: root)
      }
    }
    #expect(try operations.list().isEmpty)
    _ = operations.doctor()
    #expect(try CredentialPaths.itemInfo(paths.root) == nil)
    try operations.login(provider: .codex, profile: "one")
    for directory in [
      paths.root.deletingLastPathComponent(), paths.root, paths.profiles, paths.leases, paths.bin,
    ] {
      #expect(try CredentialPaths.itemInfo(directory)!.st_mode & 0o777 == 0o700)
    }
    for file in [paths.state, paths.cliLock] {
      #expect(try CredentialPaths.itemInfo(file)!.st_mode & 0o777 == 0o600)
    }
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
    #expect(chmod(other.path, 0o755) == 0)
    #expect(throws: CredentialError.self) {
      try CredentialPaths(root: other, realHome: root).prepare()
    }
    #expect(try CredentialPaths.itemInfo(other)!.st_mode & 0o777 == 0o755)
  }
}

@Test func exactIdentityAndNonMutatingInspection() throws {
  try fixture { _, paths, operations in
    try operations.login(provider: .codex, profile: "one")
    let url = try paths.leaseFile(provider: .codex, profile: "one")
    var current = platform_process_identity()
    #expect(platform_process_identity_read(getpid(), &current) == 0)
    let marker = LeaseMarker(current)
    let lease = try #require(try FileLock(url: url).tryAcquireExclusiveLock())
    let bytes = try JSONEncoder().encode(marker)
    try lease.withDescriptor { fd in
      #expect(bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) } == bytes.count)
    }
    #expect(try operations.status().first?.activeLease == true)
    #expect(try operations.status().first?.leaseMode == .exclusive)
    lease.release()
    #expect(try operations.status().first?.activeLease == true)
    do {
      try operations.exec(provider: .codex, profile: "one", command: ["/usr/bin/true"])
      Issue.record("Execution ignored a live legacy marker.")
    } catch CredentialError.profileBusy(provider: .codex, profile: "one") {}
    #expect(throws: CredentialError.self) {
      try operations.remove(provider: .codex, profile: "one")
    }
    #if os(Linux)
      #expect(marker.start.hasSuffix(":\(current.start_ticks)"))
      #expect(
        marker.start.hasPrefix(
          String(
            decoding: try Data(contentsOf: URL(fileURLWithPath: "/proc/sys/kernel/random/boot_id"))
              .prefix(36), as: UTF8.self)))
      current.start_ticks += 1
    #else
      current.start_microseconds += 1
    #endif
    let stale = try JSONEncoder().encode(LeaseMarker(current))
    try AtomicFileStore().write(stale, to: url)
    let fd = open(url.path, O_RDONLY | O_CLOEXEC)
    defer { close(fd) }
    #expect(platform_flock(fd, LOCK_SH | LOCK_NB) == 0)
    let state = try Data(contentsOf: paths.state)
    #expect(try operations.status().first?.activeLease == false)
    _ = operations.doctor()
    _ = try operations.exec(
      provider: .codex, profile: "one", printEnvOnly: true, command: ["codex"])
    #expect(try Data(contentsOf: url) == stale)
    #expect(try Data(contentsOf: paths.state) == state)
    #expect(platform_flock(fd, LOCK_UN) == 0)
    try operations.exec(provider: .codex, profile: "one", command: ["/usr/bin/true"])
    #expect(try Data(contentsOf: url) == stale)
    try operations.remove(provider: .codex, profile: "one")
    #expect(try Data(contentsOf: url).isEmpty)
    try FileManager.default.removeItem(at: url)
    _ = try operations.status()
    _ = operations.doctor()
    #expect(try CredentialPaths.itemInfo(url) == nil)
  }
}

@Test func sharedMarkersCountSessionsAndRetireBeforeReleasingPrimary() throws {
  try fixture { _, paths, operations in
    try operations.login(provider: .codex, profile: "one")
    let stale = paths.leases.appendingPathComponent(".codex-one.\(UUID()).lease.tmp")
    try AtomicFileStore().write(Data(), to: stale)
    var identity = platform_process_identity()
    try #require(platform_process_identity_read(getpid(), &identity) == 0)
    let (first, second) = try operations.withCredentialLock {
      let first = try operations.leases.acquireShared(provider: .codex, profile: "one")
      try first.register(identity: identity)
      let second = try operations.leases.acquireShared(provider: .codex, profile: "one")
      return (first, second)
    }
    defer {
      first.release()
      second.release()
    }
    #expect(try CredentialPaths.itemInfo(stale) == nil)
    #expect(try operations.status().first?.activeSessionCount == 1)
    #expect(operations.doctor().contains { $0.item == "leases directory" && $0.outcome == .pass })
    try second.register(identity: identity)
    let row = try #require(try operations.status().first)
    #expect(
      row.activeLease && row.activeSessionCount == 2 && row.leaseMode == .shared && row.available)
    #expect(
      operations.doctor().contains {
        $0.item == "codex-one auth" && $0.message == "Account is in use (2 active session(s))."
      })
    #expect(try JSONDecoder().decode(ProfileSnapshot.self, from: JSONEncoder().encode(row)) == row)
    try first.retireMarker()
    first.release()
    #expect(try operations.status().first?.activeSessionCount == 1)
    try second.retireMarker()
    #expect(try operations.status().first?.leaseMode == .idle)
    #expect(throws: CredentialError.self) {
      try operations.remove(provider: .codex, profile: "one")
    }
    second.release()
    try operations.remove(provider: .codex, profile: "one")
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: paths.leases.path) == ["codex-one.lock"])
  }
}

@Test func firstLoginPersistsSchemaBeforePublishingAndHoldsPrimaryDuringAuthentication() throws {
  try fixture { root, paths, _ in
    let primary = try paths.leaseFile(provider: .claude, profile: "new")
    let mutator = paths.leases.appendingPathComponent("claude-new.mutator.lease")
    let operations = CredentialOperations(
      paths: paths, environment: [:], currentDirectory: root.path,
      authentication: AuthenticationEvidence { _ in
        let marker = try CredentialPaths.itemInfo(mutator)
        let writer = try FileLock(url: primary).tryAcquireExclusiveLock()
        #expect(marker == nil)
        #expect(writer == nil)
        return true
      })
    try operations.login(
      provider: .claude, profile: "new",
      command: [
        "/bin/sh", "-ec",
        #"""
        /usr/bin/grep -Eq '"schemaVersion"[[:space:]]*:[[:space:]]*2' "$1"
        if /usr/bin/grep -q '"new"' "$1"; then exit 1; fi
        test -s "$2"
        test -f "$3"
        test ! -s "$3"
        """#,
        "sh", paths.state.path, mutator.path, primary.path,
      ])
    let row = try #require(try operations.status().first)
    #expect(row.profile == "new" && row.leaseMode == .idle)
  }
}

@Test func publishedMutatorBlocksBothModesAfterRelease() throws {
  try fixture { _, paths, operations in
    try operations.login(provider: .codex, profile: "one")
    let lease = try operations.withCredentialLock {
      try operations.leases.acquireExclusive(provider: .codex, profile: "one", launchesChild: true)
    }
    defer { lease.release() }
    var identity = platform_process_identity()
    try #require(platform_process_identity_read(getpid(), &identity) == 0)
    try lease.register(identity: identity)
    lease.release()

    let marker = paths.leases.appendingPathComponent("codex-one.mutator.lease")
    let bytes = try Data(contentsOf: marker)
    let row = try #require(try operations.status().first)
    #expect(row.leaseMode == .exclusive && row.activeSessionCount == 0 && !row.available)
    #expect(
      operations.doctor().contains {
        $0.item == "codex-one auth" && $0.message == "Account is locked for login or removal."
      })
    do {
      try operations.exec(provider: .codex, profile: "one", command: ["/usr/bin/true"])
      Issue.record("Execution ignored a live mutator marker.")
    } catch CredentialError.profileBusy(provider: .codex, profile: "one") {}
    do {
      try operations.remove(provider: .codex, profile: "one")
      Issue.record("Removal ignored a live mutator marker.")
    } catch CredentialError.profileBusy(provider: .codex, profile: "one") {}
    #expect(try Data(contentsOf: marker) == bytes)
  }
}

@Test(arguments: [true, false])
func snapshotDecodesLegacyLeaseFlag(active: Bool) throws {
  let bytes = Data(
    """
    {"provider":"codex","profile":"one","registrationID":"\(UUID())","ready":true,
    "activeLease":\(active),"remainingCooldownSeconds":0,"available":\(!active)}
    """.utf8)
  let row = try JSONDecoder().decode(ProfileSnapshot.self, from: bytes)
  #expect(row.activeLease == active)
  #expect(row.activeSessionCount == 0)
  #expect(row.leaseMode == (active ? .exclusive : .idle))
}

@Test func sharedLaunchesValidateCommandThenMigrateLegacyState() throws {
  try fixture { _, paths, operations in
    try operations.login(provider: .codex, profile: "one")
    var legacy = try operations.readState()
    legacy.schemaVersion = 1
    let bytes = try operations.encode(legacy)
    let command = [
      "/bin/sh", "-ec",
      #"/usr/bin/grep -Eq '"schemaVersion"[[:space:]]*:[[:space:]]*2' "$1""#,
      "sh", paths.state.path,
    ]
    let registration = try operations.withRegistrations(.cli) { rows, _ in
      try #require(rows.first)
    }

    try operations.files.write(bytes, to: paths.state)
    #expect(throws: CredentialError.self) {
      try operations.exec(provider: .codex, profile: "one", command: [])
    }
    #expect(throws: CredentialError.self) {
      try operations.runBounded(registration, command: []) { _ in }
    }
    #expect(try Data(contentsOf: paths.state) == bytes)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: paths.leases.path) == ["codex-one.lock"])
    try operations.exec(provider: .codex, profile: "one", command: command)
    #expect(try operations.readState().schemaVersion == 2)

    try operations.files.write(bytes, to: paths.state)
    try operations.runBounded(registration, command: command) { _ in }
    #expect(try operations.readState().schemaVersion == 2)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: paths.leases.path) == ["codex-one.lock"])
  }
}

@Test func nativeProviderIsolationAndShims() throws {
  try fixture { root, paths, operations in
    for name in [
      "auto", "all", "default", "help", "", "../x", "-x", "A", "x_y",
      String(repeating: "x", count: 65),
    ] {
      #expect(!ProviderID.isValidProfileName(name))
    }
    #expect(ProviderID.agy.defaultLoginCommand == ["agy", "acp", "--login"])
    for id in ProviderID.allCases {
      let account = try paths.accountDirectory(provider: id, profile: "one")
      let spec = try operations.launchSpec(id, account: account, command: ["/bin/sh"])
      let env = spec.applying(
        to: Dictionary(uniqueKeysWithValues: spec.unsetEnv.map { ($0, sentinel) }))
      #expect(!env.values.contains(sentinel))
      switch id {
      case .codex: #expect(env["CODEX_HOME"] == account.path + "/.codex")
      case .claude: #expect(env["CLAUDE_CONFIG_DIR"] == account.path + "/.claude")
      case .agy:
        #expect(env["HOME"] == account.path && env["GEMINI_HOME"] == account.path + "/.gemini")
        #expect(
          env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1"
            && env["AGY_CLI_DISABLE_AUTO_UPDATE"] == "true")
      }
    }
    try operations.login(provider: .codex, profile: "one", hint: "alice@example.org")
    #expect(try operations.list().first?.displayHint == "a***@example.org")
    #expect(try FileManager.default.contentsOfDirectory(atPath: paths.bin.path).isEmpty)
    let cli = root.appendingPathComponent("agents")
    try FileManager.default.copyItem(at: root.appendingPathComponent("codex"), to: cli)
    let bare = paths.bin.appendingPathComponent("codex")
    try FileManager.default.createSymbolicLink(at: bare, withDestinationURL: cli)
    let plan = try operations.plannedShims()
    #expect(plan == ["codex-one"])
    let retired = paths.bin.appendingPathComponent("codex-auto")
    try FileManager.default.createSymbolicLink(at: retired, withDestinationURL: cli)
    let retiredIndirect = paths.bin.appendingPathComponent("agy-auto")
    try FileManager.default.createSymbolicLink(
      atPath: retiredIndirect.path, withDestinationPath: "codex-one")
    let foreign = paths.bin.appendingPathComponent("claude-auto")
    let foreignDirectory = root.appendingPathComponent("foreign")
    try FileManager.default.createDirectory(
      at: foreignDirectory, withIntermediateDirectories: false)
    let foreignExecutable = foreignDirectory.appendingPathComponent("agents")
    try FileManager.default.copyItem(at: cli, to: foreignExecutable)
    try FileManager.default.createSymbolicLink(at: foreign, withDestinationURL: foreignExecutable)
    try FileManager.default.createSymbolicLink(
      at: paths.bin.appendingPathComponent("claude-unmanaged"),
      withDestinationURL: foreignExecutable)
    try FileManager.default.createSymbolicLink(
      at: paths.bin.appendingPathComponent("codex-removed"), withDestinationURL: cli)
    let unrelated = paths.bin.appendingPathComponent("agy-unmanaged")
    try FileManager.default.copyItem(at: cli, to: unrelated)
    #expect(try operations.syncShims(executablePath: cli.path) == plan)
    #expect(try operations.shims.destination(for: "codex") == cli.path)
    #expect(try CredentialPaths.itemInfo(retired) == nil)
    #expect(try CredentialPaths.itemInfo(retiredIndirect) == nil)
    #expect(try operations.shims.destination(for: "claude-auto") == foreignExecutable.path)
    #expect(try operations.shims.destination(for: "claude-unmanaged") == foreignExecutable.path)
    #expect(try operations.shims.destination(for: "codex-removed") == nil)
    #expect(FileManager.default.isExecutableFile(atPath: unrelated.path))
    for provider in ProviderID.allCases {
      let name = paths.bin.appendingPathComponent(provider.rawValue + "-auto").path
      #expect(ShimManager.isRetiredAutoInvocationName(name))
      #expect(ShimManager.parseInvocationName(name) == nil)
    }
    #expect(!ShimManager.isRetiredAutoInvocationName("codex-auto-work"))
    #expect(ShimManager.parseInvocationName("codex") == nil)
    #expect(ShimManager.parseInvocationName("codex-one") == .profile(.codex, "one"))
    #expect(throws: CredentialError.self) {
      try operations.exec(provider: .codex, profile: "one", command: [bare.path])
    }
  }
}

@Test func syncRejectsForeignExecutableAtExpectedAlias() throws {
  try fixture { root, paths, operations in
    try operations.login(provider: .codex, profile: "first")
    try operations.login(provider: .codex, profile: "one")
    let current = root.appendingPathComponent("agents")
    try FileManager.default.copyItem(at: root.appendingPathComponent("codex"), to: current)
    let foreign = root.appendingPathComponent("foreign/agents")
    try FileManager.default.createDirectory(
      at: foreign.deletingLastPathComponent(), withIntermediateDirectories: false)
    try FileManager.default.copyItem(at: current, to: foreign)
    let alias = paths.bin.appendingPathComponent("codex-one")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: foreign)

    do {
      _ = try operations.syncShims(executablePath: current.path)
      Issue.record("Sync accepted an alias pointing to a foreign executable.")
    } catch CredentialError.shimConflict {}
    #expect(try operations.shims.destination(for: "codex-one") == foreign.path)
    #expect(try CredentialPaths.itemInfo(paths.bin.appendingPathComponent("codex-first")) == nil)
  }
}

@Test func syncReconcilesOwnedAliasesAfterInstalledSymlinkMoves() throws {
  try fixture { root, paths, operations in
    try operations.login(provider: .codex, profile: "one")
    let previous = root.appendingPathComponent("Cellar/agents/0.3.7/bin/agents")
    let current = root.appendingPathComponent("Cellar/agents/0.3.8/bin/agents")
    let installed = root.appendingPathComponent("bin/agents")
    for path in [previous, current, installed] {
      try FileManager.default.createDirectory(
        at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
    }
    let fixtureExecutable = root.appendingPathComponent("codex")
    for path in [previous, current] {
      try FileManager.default.copyItem(at: fixtureExecutable, to: path)
    }
    try FileManager.default.createSymbolicLink(at: installed, withDestinationURL: previous)
    #expect(try operations.syncShims(executablePath: installed.path) == ["codex-one"])
    let retired = paths.bin.appendingPathComponent("codex-auto")
    try FileManager.default.createSymbolicLink(at: retired, withDestinationURL: installed)

    try FileManager.default.removeItem(at: installed)
    try FileManager.default.createSymbolicLink(at: installed, withDestinationURL: current)
    #expect(try operations.syncShims(executablePath: current.path) == ["codex-one"])
    #expect(try operations.shims.destination(for: "codex-one") == current.path)
    #expect(try CredentialPaths.itemInfo(retired) == nil)
    #expect(try operations.syncShims(executablePath: current.path) == ["codex-one"])
  }
}

@Test func launchFailureDiffersFromChildExit() throws {
  try fixture { root, paths, operations in
    #expect(throws: CredentialError.self) {
      try operations.login(provider: .agy, profile: "empty", command: ["/bin/sh", "-c", "exit 0"])
    }
    #expect(try operations.list().isEmpty)
    try operations.login(provider: .codex, profile: "one")
    let bad = root.appendingPathComponent("bad")
    try writeScript("#!/missing/interpreter\n", to: bad)
    #expect(chmod(bad.path, 0o700) == 0)
    do {
      try operations.exec(provider: .codex, profile: "one", command: [bad.path])
      Issue.record("Missing interpreter accepted")
    } catch CredentialError.filesystem(_, ENOENT) {}
    do {
      try operations.exec(
        provider: .codex, profile: "one", command: ["/bin/sh", "-c", "exit 126"])
      Issue.record("Exit 126 treated as success")
    } catch CredentialError.nativeFailed(status: 126) {}
    #expect(try operations.status().first?.activeLease == false)

  }
}

private let agyAuth = ".gemini/antigravity-cli/antigravity-oauth-token"

private func fakeAgyLogin(_ operations: CredentialOperations, profile: String = "one") throws {
  try operations.login(
    provider: .agy, profile: profile,
    command: [
      "/bin/sh", "-ec",
      #"""
      umask 077
      cd "$GEMINI_HOME"
      /bin/mkdir -p antigravity-cli/log antigravity-cli/cache
      cd antigravity-cli
      echo fixture > log/cli-1.log
      /bin/ln -s log/cli-1.log cli.log
      echo cache > cache/entry
      echo token > antigravity-oauth-token
      /bin/chmod 755 .
      """#,
    ])
}

private func syncAliases(in root: URL, using operations: CredentialOperations) throws {
  let cli = root.appendingPathComponent("agents")
  try FileManager.default.copyItem(at: root.appendingPathComponent("codex"), to: cli)
  _ = try operations.syncShims(executablePath: cli.path)
}

@Test func doctorAcceptsProviderRuntimeFilesAndTokenRefresh() throws {
  try fixture { root, paths, operations in
    try fakeAgyLogin(operations)
    try operations.login(provider: .codex, profile: "one")
    try syncAliases(in: root, using: operations)
    for (provider, relative) in [(ProviderID.agy, agyAuth), (.codex, ".codex/auth.json")] {
      let account = try paths.accountDirectory(provider: provider, profile: "one")
      let auth = account.appendingPathComponent(relative)
      let handle = try FileHandle(forWritingTo: auth)
      try handle.truncate(atOffset: 0)
      try handle.write(contentsOf: Data(sentinel.utf8))
      try handle.close()
    }
    let checks = operations.doctor()
    #expect(checks.contains { $0.item == "agy-one auth" && $0.outcome == .pass })
    #expect(checks.contains { $0.item == "codex-one auth" && $0.outcome == .pass })
    #expect(checks.allSatisfy { $0.outcome == .pass })
    let report = try JSONEncoder().encode(checks)
    #expect(!String(decoding: report, as: UTF8.self).contains(sentinel))
  }
}

@Test func runtimeLogsAloneDoNotVerifyAuthentication() throws {
  try fixture { root, paths, operations in
    let logsOnly = [
      "/bin/sh", "-ec", #"echo fixture > "$GEMINI_HOME/cli.log""#,
    ]
    do {
      try operations.login(provider: .agy, profile: "logs-only", command: logsOnly)
      Issue.record("A log file registered an unauthenticated profile.")
    } catch CredentialError.loginProducedNoAuthFiles {}
    #expect(try operations.status().isEmpty)

    try fakeAgyLogin(operations)
    try syncAliases(in: root, using: operations)
    let account = try paths.accountDirectory(provider: .agy, profile: "one")
    try FileManager.default.removeItem(at: account.appendingPathComponent(agyAuth))
    #expect(operations.doctor().filter { $0.outcome != .pass }.map(\.item) == ["agy-one auth"])
    #expect(operations.doctor().contains { $0.item == "agy-one auth" && $0.outcome == .fail })
  }
}

private enum UnsafeAuthentication: CaseIterable {
  case fileSymlink, geminiSymlink, cliSymlink, hardLink, readableFile, writableFile
  case writableGemini, writableCLI, emptyFile, fifo

  func apply(in account: URL, target: URL) throws {
    let gemini = account.appendingPathComponent(".gemini")
    let cli = gemini.appendingPathComponent("antigravity-cli")
    let auth = account.appendingPathComponent(agyAuth)
    switch self {
    case .fileSymlink, .geminiSymlink, .cliSymlink:
      let path = self == .fileSymlink ? auth : (self == .geminiSymlink ? gemini : cli)
      try FileManager.default.moveItem(at: path, to: target)
      try FileManager.default.createSymbolicLink(at: path, withDestinationURL: target)
    case .hardLink: try FileManager.default.linkItem(at: auth, to: target)
    case .readableFile: try #require(chmod(auth.path, 0o644) == 0)
    case .writableFile: try #require(chmod(auth.path, 0o620) == 0)
    case .writableGemini: try #require(chmod(gemini.path, 0o720) == 0)
    case .writableCLI: try #require(chmod(cli.path, 0o702) == 0)
    case .emptyFile: try Data().write(to: auth)
    case .fifo:
      try FileManager.default.removeItem(at: auth)
      try #require(mkfifo(auth.path, 0o600) == 0)
    }
  }
}

@Test(arguments: UnsafeAuthentication.allCases)
private func unsafeAuthenticationFailsLoginAndDoctor(_ unsafe: UnsafeAuthentication) throws {
  try fixture { root, paths, operations in
    try fakeAgyLogin(operations)
    try syncAliases(in: root, using: operations)
    let account = try paths.accountDirectory(provider: .agy, profile: "one")
    try unsafe.apply(in: account, target: root.appendingPathComponent("target"))
    #expect(throws: CredentialError.self) {
      try operations.login(provider: .agy, profile: "one", command: ["/usr/bin/true"])
    }
    #expect(operations.doctor().contains { $0.item == "agy-one auth" && $0.outcome == .fail })
  }
}

@Test func doctorReadsLegacyRegistrationWithoutChangingState() throws {
  try fixture { root, paths, operations in
    let registration = try operations.login(provider: .codex, profile: "one")
    try syncAliases(in: root, using: operations)
    let fingerprint = "sha256:" + String(repeating: "a", count: 64)
    let legacy = Data(
      """
      {"schemaVersion":1,"updatedAt":"2026-01-02T03:04:05Z","providers":{"codex":{"profiles":{
      "one":{"fingerprint":"\(fingerprint)","registrationID":"\(registration.uuidString)",
      "createdAt":"2026-01-02T03:04:05Z"}}}}}
      """.utf8)
    try legacy.write(to: paths.state)
    let checks = operations.doctor()
    #expect(checks.contains { $0.item == "codex-one auth" && $0.outcome == .pass })
    #expect(checks.allSatisfy { $0.outcome == .pass })
    #expect(try Data(contentsOf: paths.state) == legacy)
    #expect(try operations.status().first?.registrationID == registration)
    #expect(try operations.login(provider: .codex, profile: "one") == registration)
  }
}

@Test func claudeVerifiesProfileScopedKeychainMetadataUnderDoctorReadLock() throws {
  try fixture { root, paths, operations in
    let configuration = try paths.accountDirectory(provider: .claude, profile: "keychain")
      .appendingPathComponent(".claude")
    let digest = CredentialDigest.hash(data: Data(configuration.path.utf8))
      .map { String(format: "%02x", $0) }.joined()
    let service = "Claude Code-credentials-" + digest.prefix(8)
    let login = CredentialOperations(
      paths: paths, environment: [:], currentDirectory: root.path,
      authentication: AuthenticationEvidence { $0 == service })
    let id = try login.login(provider: .claude, profile: "keychain", command: ["/usr/bin/true"])
    try syncAliases(in: root, using: operations)

    let doctor = CredentialOperations(
      paths: paths, environment: [:], currentDirectory: root.path,
      authentication: AuthenticationEvidence { requested in
        let writer = try FileLock(url: paths.cliLock).tryAcquireExclusiveLock()
        #expect(writer == nil)
        writer?.release()
        return requested == service
      })
    #expect(doctor.doctor().contains { $0.item == "claude-keychain auth" && $0.outcome == .pass })
    #expect(try doctor.status().first?.registrationID == id)
    #expect(
      operations.doctor().contains { $0.item == "claude-keychain auth" && $0.outcome == .fail })

    try operations.login(
      provider: .claude, profile: "file",
      command: [
        "/bin/sh", "-ec", #"umask 077; echo '{}' > "$CLAUDE_CONFIG_DIR/.credentials.json""#,
      ])
    _ = try operations.syncShims(executablePath: root.appendingPathComponent("agents").path)
    #expect(doctor.doctor().allSatisfy { $0.outcome == .pass })
  }
}

@Test func boundedRefreshStopsDescendantsAfterEOF() throws {
  try fixture { root, paths, operations in
    try operations.login(provider: .codex, profile: "one")
    let account = try paths.requireAccount(provider: .codex, profile: "one")
    let lease = try operations.withCredentialLock {
      try operations.leases.acquireShared(provider: .codex, profile: "one")
    }
    let script = """
      trap '' TERM
      /bin/sleep 15 >/dev/null 2>&1 &
      echo $! > descendant
      exec 1>&-
      wait
      """
    let spec = try operations.launchSpec(
      .codex, account: account, command: ["/bin/sh", "-c", script])
    var reachedEOF = false
    #expect(throws: TransportError.failed) {
      try operations.runner.runBounded(spec, lease: lease, timeout: .seconds(1)) { streams in
        try streams.closeInput()
        reachedEOF = try streams.read() == nil
      }
    }
    #expect(reachedEOF)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: paths.leases.path) == ["codex-one.lock"])
    let text = try String(contentsOf: root.appendingPathComponent("descendant"), encoding: .utf8)
    let pid = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    var identity = platform_process_identity()
    let code = platform_process_identity_read(pid, &identity)
    #expect(code == ESRCH || (code == 0 && identity.zombie))
  }
}

@Test(arguments: [true, false])
func delegatedReapReleasesLocksAccordingToWaitOwnership(waitOwned: Bool) throws {
  try fixture { _, paths, operations in
    try operations.login(provider: .codex, profile: "one")
    let account = try paths.requireAccount(provider: .codex, profile: "one")
    let spec = try operations.launchSpec(.codex, account: account, command: ["/usr/bin/true"])
    let lease = try operations.withCredentialLock {
      try operations.leases.acquireShared(provider: .codex, profile: "one")
    }
    let primary = FileLock(url: try paths.leaseFile(provider: .codex, profile: "one"))
    let reaper = DispatchQueue(label: "credential-test.reaper")
    var child: pid_t = -1
    reaper.suspend()
    let outstanding = Result {
      #expect(throws: TransportError.failed) {
        try operations.runner.runBounded(
          spec, lease: lease,
          terminateGroup: { pid, _ in
            child = pid
            return ETIMEDOUT
          },
          reaperQueue: reaper
        ) { _ in }
      }
      try #require(child > 0)
      let names = try FileManager.default.contentsOfDirectory(atPath: paths.leases.path)
      let name = try #require(names.first { $0.hasSuffix(".lease") })
      let marker = paths.leases.appendingPathComponent(name)
      let bytes = try Data(contentsOf: marker)
      #expect(try JSONDecoder().decode(LeaseMarker.self, from: bytes).pid == child)
      #expect(try primary.tryAcquireExclusiveLock() == nil)
      #expect(try FileLock(url: marker).tryAcquireExclusiveLock() == nil)
      if !waitOwned {
        var waited: pid_t
        repeat { waited = waitpid(child, nil, 0) } while waited < 0 && errno == EINTR
        try #require(waited == child)
      }
      return (marker, bytes)
    }
    let finished = DispatchSemaphore(value: 0)
    reaper.async { finished.signal() }
    reaper.resume()
    try #require(finished.wait(timeout: .now() + 5) == .success)
    let (marker, bytes) = try outstanding.get()
    let waited = waitpid(child, nil, WNOHANG)
    let waitError = errno
    #expect(waited == -1 && waitError == ECHILD)
    let primaryLock = try #require(try primary.tryAcquireExclusiveLock())
    primaryLock.release()
    if waitOwned {
      #expect(try CredentialPaths.itemInfo(marker) == nil)
    } else {
      #expect(try Data(contentsOf: marker) == bytes)
      let markerLock = try #require(try FileLock(url: marker).tryAcquireExclusiveLock())
      markerLock.release()
    }
  }
}

private func exitAfterProviderStarts(_ root: URL) async throws {
  // Exit without unwinding the launcher's lease once the real child has executed.
  try await #require(processExitsWith: .exitCode(42)) { [root = root as URL] in
    let launcher = CredentialOperations(
      paths: try CredentialPaths(realHome: root), environment: [:], currentDirectory: root.path)
    let script = """
      exec <hold >/dev/null 2>&1
      echo $$ > provider-pid
      : > ready
      read -r release || exit 0
      """
    DispatchQueue.global().async {
      let ready = root.appendingPathComponent("ready")
      let deadline = ContinuousClock.now + .seconds(5)
      while ContinuousClock.now < deadline {
        if FileManager.default.fileExists(atPath: ready.path) { _exit(42) }
        usleep(10_000)
      }
      _exit(1)
    }
    try launcher.exec(
      provider: .codex, profile: "one", command: ["/bin/sh", "-c", script])
  }
}

@Test func survivingProviderKeepsLeaseAfterLauncherDeath() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: root) }
  let paths = try CredentialPaths(realHome: root)
  let operations = CredentialOperations(paths: paths, environment: [:], currentDirectory: root.path)
  try operations.login(
    provider: .codex, profile: "one",
    command: ["/bin/sh", "-c", #"umask 077; echo '{}' > "$CODEX_HOME/auth.json""#])
  let hold = root.appendingPathComponent("hold")
  try #require(mkfifo(hold.path, 0o600) == 0)
  let fd = open(hold.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
  try #require(fd >= 0)
  let release = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  async let launcher: Void = exitAfterProviderStarts(root)
  defer { try? release.close() }

  // The provider announces readiness only after opening the FIFO. Acquiring
  // the lock then proves the launcher has released it, independently of when
  // Swift Testing finishes collecting the exit test's output.
  let url = try paths.leaseFile(provider: .codex, profile: "one")
  let ready = root.appendingPathComponent("ready")
  let startedBy = ContinuousClock.now + .seconds(10)
  while true {
    if FileManager.default.fileExists(atPath: ready.path),
      let lock = try FileLock(url: url).tryAcquireExclusiveLock()
    {
      lock.release()
      break
    }
    guard ContinuousClock.now < startedBy else { throw POSIXError(.ETIMEDOUT) }
    try await Task.sleep(for: .milliseconds(5))
  }
  let names = try FileManager.default.contentsOfDirectory(atPath: paths.leases.path)
  let session = try #require(names.first { $0.hasSuffix(".lease") })
  let sessionURL = paths.leases.appendingPathComponent(session)
  let marker = try Data(contentsOf: sessionURL)
  let pid = try JSONDecoder().decode(LeaseMarker.self, from: marker).pid
  let text = try String(contentsOf: root.appendingPathComponent("provider-pid"), encoding: .utf8)
  #expect(text.trimmingCharacters(in: .whitespacesAndNewlines) == String(pid))
  // No descriptor keeps the flock alive. Only the persisted identity can block reuse.
  try #require(try LeaseMarker.active(marker))
  let row = try #require(try operations.status().first)
  #expect(
    row.activeLease && row.activeSessionCount == 1 && row.leaseMode == .shared && row.available)
  try operations.exec(provider: .codex, profile: "one", command: ["/usr/bin/true"])
  do {
    try operations.remove(provider: .codex, profile: "one")
    Issue.record("Removal ignored a surviving session.")
  } catch CredentialError.profileBusy(provider: .codex, profile: "one") {}
  #expect(try Data(contentsOf: sessionURL) == marker)

  try release.close()
  try await launcher
  let deadline = ContinuousClock.now + .seconds(5)
  while try LeaseMarker.active(marker) {
    guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
    try await Task.sleep(for: .milliseconds(10))
  }
  try operations.exec(provider: .codex, profile: "one", command: ["/usr/bin/true"])
  #expect(try CredentialPaths.itemInfo(sessionURL) == nil)
  #expect(try Data(contentsOf: url).isEmpty)
}

private func overlayFixture(
  _ body: (URL, URL, CredentialPaths, CredentialOperations) throws -> Void
) throws {
  try fixture { root, originalPaths, _ in
    let home = root.appendingPathComponent("global")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
    let alias = root.appendingPathComponent("global-alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: home)
    let env = ["HOME": alias.path, "PATH": root.path]
    let paths = try CredentialPaths(root: originalPaths.root, environment: env, realHome: root)
    let operations = CredentialOperations(
      paths: paths, clock: testClock, environment: env, currentDirectory: root.path)
    try body(root, home, paths, operations)
  }
}

@Test func codexOverlayUsesCanonicalHomeAndPreservesLocalState() throws {
  try overlayFixture { root, home, paths, operations in
    let fs = FileManager.default
    let source = home.appendingPathComponent(".codex")
    for directory in ["skills", "sessions"] {
      try fs.createDirectory(
        at: source.appendingPathComponent(directory), withIntermediateDirectories: true)
    }
    let config = source.appendingPathComponent("config.toml")
    try Data("test = true".utf8).write(to: config)
    try Data("instructions".utf8).write(to: source.appendingPathComponent("AGENTS.md"))
    try #require(chmod(config.path, 0o664) == 0)

    let isolatedPaths = try CredentialPaths(root: paths.root, environment: [:], realHome: root)
    #expect(isolatedPaths.overlayHome == nil)
    let isolated = CredentialOperations(
      paths: isolatedPaths, clock: testClock, environment: ["PATH": root.path],
      currentDirectory: root.path)
    try isolated.login(provider: .codex, profile: "work")
    let account = try paths.requireAccount(provider: .codex, profile: "work")
    let destination = account.appendingPathComponent(".codex")
    let local = destination.appendingPathComponent("AGENTS.md")
    try Data().write(to: local)
    try fs.createDirectory(
      at: destination.appendingPathComponent("skills"), withIntermediateDirectories: false)

    let registration = try operations.withRegistrations(.cli) { rows, _ in
      try #require(rows.first)
    }
    let state = try Data(contentsOf: paths.state)
    _ = try operations.exec(
      provider: .codex, profile: "work", printEnvOnly: true, command: ["/usr/bin/true"])
    #expect(try Data(contentsOf: paths.state) == state)
    #expect(try CredentialPaths.itemInfo(destination.appendingPathComponent("config.toml")) == nil)
    let nestedPaths = try CredentialPaths(
      root: paths.root, environment: ["HOME": account.path], realHome: root)
    #expect(nestedPaths.overlayHome == nil)
    let nested = CredentialOperations(paths: nestedPaths, clock: testClock)
    let unrecordedLink = destination.appendingPathComponent("config.toml")
    try fs.createSymbolicLink(at: unrecordedLink, withDestinationURL: config)
    do {
      try nested.exec(provider: .codex, profile: "work", command: ["/usr/bin/true"])
      Issue.record("Nested admission trusted a link without a recorded overlay home.")
    } catch CredentialError.unsafeFilesystemItem {}
    try fs.removeItem(at: unrecordedLink)
    try operations.runBounded(registration, command: ["/usr/bin/true"]) { _ in }

    let record = try operations.readState().providers["codex"]?.profiles["work"]
    #expect(record?.overlayHome == canonicalPath(home.path))
    #expect(record?.lastUsedAt == nil)
    #expect(try Data(contentsOf: local).isEmpty)
    #expect(
      try fs.destinationOfSymbolicLink(
        atPath: destination.appendingPathComponent("config.toml").path)
        == canonicalPath(config.path))
    #expect(
      try fs.destinationOfSymbolicLink(atPath: destination.appendingPathComponent("skills").path)
        == canonicalPath(source.appendingPathComponent("skills").path))
    #expect(try CredentialPaths.itemInfo(destination.appendingPathComponent("sessions")) == nil)
    #expect(
      operations.doctor().contains {
        $0.outcome == .warning && $0.message.contains(".codex/AGENTS.md")
          && $0.message.contains("Move it aside")
      })

    let prompts = source.appendingPathComponent("prompts")
    try fs.createDirectory(at: prompts, withIntermediateDirectories: false)
    try nested.exec(provider: .codex, profile: "work", command: ["/usr/bin/true"])
    #expect(try CredentialPaths.itemInfo(destination.appendingPathComponent("prompts")) == nil)
    #expect(
      try nested.readState().providers["codex"]?.profiles["work"]?.overlayHome
        == record?.overlayHome)

    let log = destination.appendingPathComponent("log/child")
    try fs.createDirectory(at: log, withIntermediateDirectories: true)
    try fs.createSymbolicLink(at: log.appendingPathComponent("global"), withDestinationURL: home)
    try operations.remove(provider: .codex, profile: "work")
    #expect(try CredentialPaths.itemInfo(account) == nil)
    #expect(try Data(contentsOf: config) == Data("test = true".utf8))
    #expect(try CredentialPaths.itemInfo(prompts) != nil)
  }
}

@Test func claudeOverlayDefersBenignChangesButRequiresExclusiveSafetyCorrection() throws {
  try overlayFixture { root, home, paths, operations in
    let fs = FileManager.default
    let source = home.appendingPathComponent(".claude")
    try fs.createDirectory(at: source, withIntermediateDirectories: false)
    let settings = source.appendingPathComponent("settings.json")
    let localSettings = source.appendingPathComponent("settings.local.json")
    try Data("{}".utf8).write(to: settings)
    try Data(#"{"apiKeyHelper":null}"#.utf8).write(to: localSettings)
    try operations.login(
      provider: .claude, profile: "work",
      command: [
        "/bin/sh", "-ec", #"umask 077; echo '{}' > "$CLAUDE_CONFIG_DIR/.credentials.json""#,
      ])
    let account = try paths.requireAccount(provider: .claude, profile: "work")
    let destination = account.appendingPathComponent(".claude")
    let link = destination.appendingPathComponent("settings.json")
    #expect(try fs.destinationOfSymbolicLink(atPath: link.path) == canonicalPath(settings.path))
    #expect(
      try CredentialPaths.itemInfo(destination.appendingPathComponent("settings.local.json")) == nil
    )
    #expect(
      try operations.readState().providers["claude"]?.profiles["work"]?.overlayHome
        == canonicalPath(home.path))

    let peer = try operations.withCredentialLock {
      try operations.leases.acquireShared(provider: .claude, profile: "work")
    }
    defer { peer.release() }
    try Data("instructions".utf8).write(to: source.appendingPathComponent("CLAUDE.md"))
    let command = ["/usr/bin/true"]
    try operations.exec(provider: .claude, profile: "work", command: command)
    #expect(try CredentialPaths.itemInfo(destination.appendingPathComponent("CLAUDE.md")) == nil)

    let ineligible = Data(#"{"env":{"ANTHROPIC_PROFILE":null}}"#.utf8)
    try ineligible.write(to: settings)
    do {
      try operations.exec(provider: .claude, profile: "work", command: command)
      Issue.record("A shared launch admitted ineligible Claude settings.")
    } catch CredentialError.profileBusy(provider: .claude, profile: "work") {}
    let registration = try operations.withRegistrations(.cli) { rows, _ in
      try #require(rows.first)
    }
    do {
      try operations.runBounded(registration, command: command) { _ in }
      Issue.record("A bounded launch admitted ineligible Claude settings.")
    } catch CredentialError.profileBusy(provider: .claude, profile: "work") {}
    let nestedPaths = try CredentialPaths(
      root: paths.root, environment: ["HOME": account.path], realHome: root)
    let nested = CredentialOperations(paths: nestedPaths, clock: testClock)
    do {
      try nested.exec(provider: .claude, profile: "work", command: command)
      Issue.record("A nested launch admitted ineligible Claude settings.")
    } catch CredentialError.unsafeFilesystemItem {}
    #expect(try fs.destinationOfSymbolicLink(atPath: link.path) == canonicalPath(settings.path))
    peer.release()

    try operations.exec(provider: .claude, profile: "work", command: command)
    #expect(try CredentialPaths.itemInfo(link) == nil)
    #expect(try Data(contentsOf: settings) == ineligible)
    #expect(try CredentialPaths.itemInfo(destination.appendingPathComponent("CLAUDE.md")) != nil)
  }
}

@Test func agyOverlaySupportsDefaultRootAndSkipsDirectoriesContainingRelocatedRoots() throws {
  try fixture { home, paths, operations in
    let fs = FileManager.default
    let sourceHome = try #require(paths.overlayHome)
    #expect(paths.root == home.appendingPathComponent(".agents/credentials/cli"))
    let directories = [".gemini/config", ".agents/skills", ".ssh"]
    let entries = directories + [".gitconfig", ".gitignore_global"]
    for path in directories {
      try fs.createDirectory(
        at: home.appendingPathComponent(path), withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    }
    try Data("[core]\n".utf8).write(to: home.appendingPathComponent(".gitconfig"))
    let ignores = home.appendingPathComponent("ignores")
    try Data("*.log\n".utf8).write(to: ignores)
    try fs.createSymbolicLink(
      at: home.appendingPathComponent(".gitignore_global"), withDestinationURL: ignores)

    try fakeAgyLogin(operations, profile: "default-root")
    let account = try paths.requireAccount(provider: .agy, profile: "default-root")
    for path in entries {
      #expect(
        try fs.destinationOfSymbolicLink(atPath: account.appendingPathComponent(path).path)
          == sourceHome.appendingPathComponent(path).path)
    }

    for path in [".ssh", ".agents/skills"] {
      let relocatedPaths = try CredentialPaths(
        root: home.appendingPathComponent(path + "/credentials"), environment: ["HOME": home.path],
        realHome: home)
      let relocated = CredentialOperations(
        paths: relocatedPaths, environment: [:], currentDirectory: home.path)
      try fakeAgyLogin(relocated, profile: "relocated")
      let relocatedAccount = try relocatedPaths.requireAccount(provider: .agy, profile: "relocated")
      #expect(try CredentialPaths.itemInfo(relocatedAccount.appendingPathComponent(path)) == nil)
      #expect(
        relocated.doctor().contains {
          $0.item == "agy-relocated overlay \(path)" && $0.outcome == .warning
        })
    }
  }
}

@Test func agyOverlayUsesRealContainersAndRejectsAnUnsafeManagedTarget() throws {
  try overlayFixture { _, home, paths, operations in
    let fs = FileManager.default
    for path in [".gemini/config", ".agents/skills", ".ssh", ".aws"] {
      try fs.createDirectory(
        at: home.appendingPathComponent(path), withIntermediateDirectories: true)
    }
    let ssh = home.appendingPathComponent(".ssh")
    try #require(chmod(ssh.path, 0o700) == 0)
    try fakeAgyLogin(operations, profile: "work")
    let account = try paths.requireAccount(provider: .agy, profile: "work")
    for path in [".gemini", ".agents"] {
      let info = try #require(try CredentialPaths.itemInfo(account.appendingPathComponent(path)))
      #expect(info.st_mode & S_IFMT == S_IFDIR)
      #expect(info.st_mode & 0o7777 == 0o700)
    }
    for path in [".gemini/config", ".agents/skills", ".ssh"] {
      #expect(
        try fs.destinationOfSymbolicLink(atPath: account.appendingPathComponent(path).path)
          == canonicalPath(home.appendingPathComponent(path).path))
    }
    #expect(try CredentialPaths.itemInfo(account.appendingPathComponent(".aws")) == nil)
    try #require(chmod(ssh.path, 0o770) == 0)
    let command = ["/usr/bin/true"]
    do {
      try operations.exec(provider: .agy, profile: "work", command: command)
      Issue.record("An unsafe shared SSH directory was admitted.")
    } catch CredentialError.unsafeFilesystemItem {}
    #expect(
      operations.doctor().contains { $0.item == "agy-work overlay .ssh" && $0.outcome == .fail })
    try operations.remove(provider: .agy, profile: "work")
    #expect(try CredentialPaths.itemInfo(ssh) != nil)
  }
}

@Test func codexIsolationEncodesPathsAndConsolidatesProtectedOverrides() {
  let configuration = URL(fileURLWithPath: "/tmp/quote\"slash\\tab\t/.codex")
  let command = [
    "/usr/local/bin/codex", "--config", #"cli_auth_credentials_store="file""#,
    "-csqlite_home=\"/tmp/external\"", "--config=log_dir=\"/tmp/external\"",
    "-c", "\nsqlite_home=\"/tmp/external\"", "--config=\r\nlog_dir=\"/tmp/external\"",
    "-c", "cli_auth_credentials_store\n=\"keyring\"",
    "-c", "model=test", "exec", "--", "-c",
  ]
  #expect(
    ProviderID.isolateCodex(command, configuration: configuration) == [
      command[0], "-c", #"cli_auth_credentials_store="file""#,
      "-c", #"sqlite_home="/tmp/quote\"slash\\tab\u0009/.codex""#,
      "-c", #"log_dir="/tmp/quote\"slash\\tab\u0009/.codex/log""#,
      "-c", "model=test", "exec", "--", "-c",
    ])
  #expect(
    ProviderID.isolateCodex(["codex-wrapper", "-c", "foo=1"], configuration: configuration)
      == ["codex-wrapper", "-c", "foo=1"])
}
