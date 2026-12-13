import CPlatform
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

private func fixture(_ body: (URL, CredentialPaths, CredentialOperations) throws -> Void) throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let paths = try CredentialPaths(realHome: root)
  let program = root.appendingPathComponent("codex")
  let script = """
    #!/bin/sh
    set -eu
    test "$1" = -c && test "$2" = 'cli_auth_credentials_store="file"' || exit 17
    echo test > "$CODEX_HOME/auth.json"
    """
  try writeScript(script, to: program)
  try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
  let operations = CredentialOperations(
    paths: paths, clock: testClock, environment: ["PATH": root.path], currentDirectory: root.path)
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

@Test func selectionCooldownAndLeases() throws {
  try fixture { root, paths, credential in
    for name in ["beta", "alpha", "gamma"] { try credential.login(provider: .codex, profile: name) }
    #expect(try credential.selectProfile(provider: .codex, requested: .auto) == "alpha")
    try credential.exec(provider: .codex, requested: .auto, command: ["codex"]) { _ in }
    #expect(try credential.selectProfile(provider: .codex, requested: .auto) == "beta")
    let lease = try LeaseStore(paths: paths).acquire(provider: .codex, profile: "beta")
    defer { lease.release() }
    #expect(throws: CredentialError.self) {
      try credential.remove(provider: .codex, profile: "beta")
    }
    #expect(throws: CredentialError.self) {
      try credential.exec(provider: .codex, requested: .profile("beta"), command: ["codex"]) { _ in
      }
    }
    #expect(try credential.selectProfile(provider: .codex, requested: .auto) == "gamma")
    let deadline = try credential.cooldown(
      provider: .codex, profile: "gamma", duration: 30, reason: "rate-limit")
    _ = try credential.cooldown(provider: .codex, profile: "alpha", duration: 60)
    do {
      _ = try credential.selectProfile(provider: .codex, requested: .auto)
      Issue.record("Expected unavailable profiles")
    } catch let error as CredentialError {
      guard case .noAvailableProfile(_, let earliest, let busy, let cooling) = error else {
        Issue.record("Unexpected error: \(error)")
        return
      }
      #expect(earliest == deadline)
      #expect(busy == 1 && cooling == 2)
    }
    let later = CredentialOperations(
      paths: paths, clock: FixedClock(deadline),
      executablePath: "/bin/true", currentDirectory: root.appendingPathComponent("work").path)
    #expect(try later.selectProfile(provider: .codex, requested: .auto) == "gamma")
    for reason in ["", "bad\nline", "bad\u{001B}", String(repeating: "a", count: 65)] {
      #expect(throws: CredentialError.self) {
        try credential.cooldown(provider: .codex, profile: "alpha", duration: 1, reason: reason)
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
    try marker.register(on: lease)
    #expect(try operations.status().first?.activeLease == true)
    lease.release()
    #expect(try operations.status().first?.activeLease == true)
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
      provider: .codex, requested: .auto, printEnvOnly: true, command: ["codex"])
    #expect(try Data(contentsOf: url) == stale)
    #expect(try Data(contentsOf: paths.state) == state)
    #expect(platform_flock(fd, LOCK_UN) == 0)
    try FileManager.default.removeItem(at: url)
    _ = try operations.status()
    _ = operations.doctor()
    #expect(try CredentialPaths.itemInfo(url) == nil)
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
    #expect(plan == ["agy-auto", "claude-auto", "codex-auto", "codex-one"])
    #expect(try operations.syncShims(executablePath: cli.path) == plan)
    #expect(try operations.shims.destination(for: "codex") == cli.path)
    #expect(ShimManager.parseInvocationName("codex") == nil)
    #expect(ShimManager.parseInvocationName("codex-one") == .profile(.codex, "one"))
    #expect(throws: CredentialError.self) {
      try operations.exec(provider: .codex, requested: .auto, command: [bare.path])
    }
  }
}

@Test func launchFailureDiffersFromExitAndSymlinksAreRefused() throws {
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
      try operations.exec(provider: .codex, requested: .auto, command: [bad.path])
      Issue.record("Missing interpreter accepted")
    } catch CredentialError.filesystem(_, ENOENT) {}
    do {
      try operations.exec(
        provider: .codex, requested: .auto, command: ["/bin/sh", "-c", "exit 126"])
      Issue.record("Exit 126 treated as success")
    } catch CredentialError.nativeFailed(status: 126) {}
    #expect(try operations.status().first?.activeLease == false)
    let account = try paths.accountDirectory(provider: .codex, profile: "one")
    try FileManager.default.createSymbolicLink(
      at: account.appendingPathComponent("link"), withDestinationURL: root)
    #expect(throws: CredentialError.self) { try accountFingerprint(at: account) }
  }
}

@Test func doctorDetectsDriftWithoutReportingCredentials() throws {
  try fixture { _, paths, operations in
    try operations.login(provider: .codex, profile: "one")
    let account = try paths.accountDirectory(provider: .codex, profile: "one")
    let auth = account.appendingPathComponent(".codex/auth.json")
    let before = try #require(try accountFingerprint(at: account))
    #expect(operations.doctor().contains { $0.item == "codex-one auth" && $0.outcome == .pass })
    try Data(sentinel.utf8).write(to: auth)
    let checks = operations.doctor()
    #expect(checks.contains { $0.item == "codex-one auth" && $0.outcome == .warning })
    let report = try JSONEncoder().encode(checks)
    #expect(!String(decoding: report, as: UTF8.self).contains(sentinel))
    #expect(!String(decoding: report, as: UTF8.self).contains(before))
    try FileManager.default.removeItem(at: auth)
    #expect(operations.doctor().contains { $0.item == "codex-one auth" && $0.outcome == .fail })
  }
}

@Test func accountFingerprintRejectsHardlinksAndWritableFiles() throws {
  try fixture { root, paths, operations in
    try operations.login(provider: .codex, profile: "one")
    let account = try paths.accountDirectory(provider: .codex, profile: "one")
    let auth = account.appendingPathComponent(".codex/auth.json")
    let link = root.appendingPathComponent("auth-link")
    try FileManager.default.linkItem(at: auth, to: link)
    #expect(throws: CredentialError.self) { try accountFingerprint(at: account) }
    try FileManager.default.removeItem(at: link)
    #expect(try accountFingerprint(at: account) != nil)
    #expect(chmod(auth.path, 0o666) == 0)
    #expect(throws: CredentialError.self) { try accountFingerprint(at: account) }
  }
}

@Test func boundedRefreshStopsDescendantsAfterEOF() throws {
  try fixture { root, paths, operations in
    try operations.login(provider: .codex, profile: "one")
    let account = try paths.requireAccount(provider: .codex, profile: "one")
    let lease = try operations.leases.acquire(provider: .codex, profile: "one")
    defer { lease.release() }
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
    let text = try String(contentsOf: root.appendingPathComponent("descendant"), encoding: .utf8)
    let pid = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    var identity = platform_process_identity()
    let code = platform_process_identity_read(pid, &identity)
    #expect(code == ESRCH || (code == 0 && identity.zombie))
  }
}

@Test func accountPermissionsProtectEveryLevelOfTheProfile() throws {
  try fixture { _, paths, operations in
    try operations.login(provider: .codex, profile: "one")
    let account = try paths.accountDirectory(provider: .codex, profile: "one")
    let directory = account.appendingPathComponent(".codex")
    let auth = directory.appendingPathComponent("auth.json")
    let expected = try #require(try accountFingerprint(at: account))
    try #require(chmod(directory.path, 0o755) == 0)
    for mode: mode_t in [0o600, 0o644] {
      try #require(chmod(auth.path, mode) == 0)
      #expect(try accountFingerprint(at: account) == expected)
    }
    for mode: mode_t in [0o620, 0o602, 0o622, 0o666, 0o777] {
      try #require(chmod(auth.path, mode) == 0)
      #expect(throws: CredentialError.self) { try accountFingerprint(at: account) }
    }
    try #require(chmod(auth.path, 0o600) == 0)
    for mode: mode_t in [0o775, 0o757, 0o777] {
      try #require(chmod(directory.path, mode) == 0)
      #expect(throws: CredentialError.self) { try accountFingerprint(at: account) }
    }
    try #require(chmod(directory.path, 0o755) == 0)
    try #require(chmod(account.path, 0o755) == 0)
    #expect(throws: CredentialError.self) { try accountFingerprint(at: account) }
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
      provider: .codex, requested: .profile("one"), command: ["/bin/sh", "-c", script])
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
    command: ["/bin/sh", "-c", #"echo fixture > "$CODEX_HOME/auth.json""#])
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
  let marker = try Data(contentsOf: url)
  let pid = try JSONDecoder().decode(LeaseMarker.self, from: marker).pid
  let text = try String(contentsOf: root.appendingPathComponent("provider-pid"), encoding: .utf8)
  #expect(text.trimmingCharacters(in: .whitespacesAndNewlines) == String(pid))
  // No descriptor keeps the flock alive. Only the persisted identity can block reuse.
  try #require(try LeaseMarker.active(marker))
  #expect(try operations.status().first?.activeLease == true)
  do {
    try operations.exec(provider: .codex, requested: .profile("one"), command: ["/usr/bin/true"])
    Issue.record("A second provider acquired the surviving provider's lease.")
  } catch CredentialError.profileBusy(provider: .codex, profile: "one") {}
  #expect(try Data(contentsOf: url) == marker)

  try release.close()
  try await launcher
  let deadline = ContinuousClock.now + .seconds(5)
  while try LeaseMarker.active(marker) {
    guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
    try await Task.sleep(for: .milliseconds(10))
  }
  try operations.exec(provider: .codex, requested: .auto, command: ["/usr/bin/true"])
  #expect(try Data(contentsOf: url).isEmpty)
}
