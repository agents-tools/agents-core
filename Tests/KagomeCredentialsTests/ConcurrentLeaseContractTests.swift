import CPlatform
import Dispatch
import Foundation
import Testing

@testable import KagomeCredentials

private struct ContractFixture {
  let root: URL
  let paths: CredentialPaths
  let operations: CredentialOperations

  init() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    paths = try CredentialPaths(realHome: root)
    operations = CredentialOperations(paths: paths, environment: [:], currentDirectory: root.path)
  }

  func login() throws {
    try operations.login(
      provider: .codex, profile: "one",
      command: ["/bin/sh", "-c", #"umask 077; echo '{}' > "$CODEX_HOME/auth.json""#])
  }

  func cleanup() { try? FileManager.default.removeItem(at: root) }
}

private func busy(provider: ProviderID = .codex, _ action: () throws -> Void) throws {
  do {
    try action()
    Issue.record("An exclusive operation acquired an active profile")
  } catch CredentialError.profileBusy(let actual, profile: "one") where actual == provider {
  }
}

private func waitForFiles(_ files: [URL]) async throws {
  let deadline = ContinuousClock.now + .seconds(15)
  while !files.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) {
    guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
    try await Task.sleep(for: .milliseconds(10))
  }
}

private func onBlockingWorker(_ operation: @escaping @Sendable () throws -> Void) async throws {
  try await withCheckedThrowingContinuation { continuation in
    DispatchQueue.global().async {
      continuation.resume(with: Result(catching: operation))
    }
  }
}

private func crashLauncher(root: URL, login: Bool) async throws {
  try await #require(processExitsWith: .signal(SIGKILL)) {
    [root = root as URL, login = login as Bool] in
    let operations = CredentialOperations(
      paths: try CredentialPaths(realHome: root), environment: [:], currentDirectory: root.path)
    let script = #"""
      exec >/dev/null 2>&1
      exec 3<hold
      echo $$ > child-pid
      kill -KILL "$PPID"
      : > child-ready
      IFS= read -r line <&3 || :
      """#
    if login {
      try operations.login(provider: .codex, profile: "one", command: ["/bin/sh", "-c", script])
    } else {
      try operations.exec(provider: .codex, profile: "one", command: ["/bin/sh", "-c", script])
    }
  }
}

@Suite struct ConcurrentLeaseContractTests {
  @Test func overlappingSessionsAndBoundedRefresh() async throws {
    let fixture = try ContractFixture()
    defer { fixture.cleanup() }
    try fixture.login()
    let operations = fixture.operations
    let registration = try operations.withRegistrations(.cli) { rows, _ in try #require(rows.first)
    }
    let fifo = fixture.root.appendingPathComponent("barrier")
    try #require(mkfifo(fifo.path, 0o600) == 0)
    let descriptor = open(fifo.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
    try #require(descriptor >= 0)
    defer { close(descriptor) }
    let script = #"echo ready > "$1"; IFS= read -r line < "$2""#
    let ready = (0..<3).map { fixture.root.appendingPathComponent("ready\($0)") }
    let commands = ready.map { ["/bin/sh", "-c", script, "sh", $0.path, fifo.path] }
    let release = Data("release\nrelease\nrelease\n".utf8)
    func releaseWorkers() -> Int {
      release.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
    }
    try await withThrowingTaskGroup(of: Void.self) { workers in
      var released = false
      defer { if !released { _ = releaseWorkers() } }
      for command in commands.prefix(2) {
        workers.addTask {
          try await onBlockingWorker {
            try operations.exec(provider: .codex, profile: "one", command: command)
          }
        }
      }
      workers.addTask {
        try await onBlockingWorker {
          try operations.runBounded(registration, command: commands[2]) { streams in
            while try streams.read() != nil {}
          }
        }
      }
      try await waitForFiles(ready)
      let row = try #require(try operations.status().first)
      #expect(row.leaseMode == .shared)
      #expect(row.activeLease && row.available && row.activeSessionCount == 3)
      let state = try Data(contentsOf: fixture.paths.state)
      let auth = try fixture.paths.requireAccount(provider: .codex, profile: "one")
        .appendingPathComponent(".codex/auth.json")
      let authBytes = try Data(contentsOf: auth)
      try busy { try fixture.login() }
      try busy { try operations.remove(provider: .codex, profile: "one") }
      let afterBusy = try Data(contentsOf: fixture.paths.state)
      #expect(
        afterBusy == state,
        "Before: \(String(decoding: state, as: UTF8.self)); after: \(String(decoding: afterBusy, as: UTF8.self))"
      )
      #expect(try Data(contentsOf: auth) == authBytes)
      #expect(
        operations.doctor().contains {
          $0.item == "codex-one auth" && $0.outcome == .warning
            && $0.message == "Account is in use (3 active session(s))."
        })
      try #require(releaseWorkers() == release.count)
      released = true
      try await workers.waitForAll()
    }
    let idle = try #require(try operations.status().first)
    #expect(idle.leaseMode == .idle && !idle.activeLease && idle.activeSessionCount == 0)
    let names = try FileManager.default.contentsOfDirectory(atPath: fixture.paths.leases.path)
    #expect(names.allSatisfy { !$0.hasSuffix(".lease") && !$0.hasSuffix(".tmp") })
  }

  @Test(arguments: [true, false]) func legacySnapshot(active: Bool) throws {
    let json = Data(
      """
      {"provider":"codex","profile":"one","registrationID":"\(UUID())","ready":true,
      "activeLease":\(active),"remainingCooldownSeconds":0,"available":\(!active)}
      """.utf8)
    let row = try JSONDecoder().decode(ProfileSnapshot.self, from: json)
    #expect(row.activeLease == active)
    #expect(row.activeSessionCount == 0)
    #expect(row.leaseMode == (active ? .exclusive : .idle))
  }

  @Test func corruptMarkerFailsClosedAndStagingIsSwept() throws {
    let fixture = try ContractFixture()
    defer { fixture.cleanup() }
    try fixture.login()
    let marker = fixture.paths.leases.appendingPathComponent("codex-one.\(UUID()).lease")
    try Data("{broken".utf8).write(to: marker)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
    do {
      _ = try fixture.operations.status()
      Issue.record("A malformed published marker was accepted")
    } catch CredentialError.invalidMetadata {
    }
    try FileManager.default.removeItem(at: marker)
    let staging = fixture.paths.leases.appendingPathComponent(".codex-one.\(UUID()).lease.tmp")
    try Data("abandoned".utf8).write(to: staging)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
    #expect(try fixture.operations.status().first?.leaseMode == .idle)
    _ = fixture.operations.doctor()
    #expect(FileManager.default.fileExists(atPath: staging.path))
    try fixture.operations.exec(provider: .codex, profile: "one", command: ["/usr/bin/true"])
    #expect(!FileManager.default.fileExists(atPath: staging.path))
    let next = fixture.paths.leases.appendingPathComponent(".codex-one.\(UUID()).lease.tmp")
    try Data("abandoned".utf8).write(to: next)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: next.path)
    try fixture.login()
    #expect(!FileManager.default.fileExists(atPath: next.path))
  }

  @Test func removalPreservesPrimaryLockIdentity() throws {
    let fixture = try ContractFixture()
    defer { fixture.cleanup() }
    try fixture.login()
    let lock = try fixture.paths.leaseFile(provider: .codex, profile: "one")
    let before = try #require(try CredentialPaths.itemInfo(lock))
    try fixture.operations.remove(provider: .codex, profile: "one")
    try fixture.login()
    let after = try #require(try CredentialPaths.itemInfo(lock))
    #expect(before.st_dev == after.st_dev && before.st_ino == after.st_ino)
    try fixture.operations.exec(provider: .codex, profile: "one", command: ["/usr/bin/true"])
    try fixture.operations.remove(provider: .codex, profile: "one")
  }

  @Test func loginHoldsExclusionDuringAuthentication() throws {
    let fixture = try ContractFixture()
    defer { fixture.cleanup() }
    let operations = fixture.operations
    try operations.login(
      provider: .claude, profile: "one",
      command: ["/bin/sh", "-c", #"umask 077; echo '{}' > "$CLAUDE_CONFIG_DIR/.credentials.json""#])
    let account = try fixture.paths.requireAccount(provider: .claude, profile: "one")
    try FileManager.default.removeItem(
      at: account.appendingPathComponent(".claude/.credentials.json"))
    let checking = CredentialOperations(
      paths: fixture.paths, environment: [:], currentDirectory: fixture.root.path,
      authentication: AuthenticationEvidence { _ in
        #expect(
          operations.doctor().contains {
            $0.item == "claude-one auth" && $0.outcome == .warning
              && $0.message == "Account is locked for login or removal."
          })
        try busy(provider: .claude) { try operations.remove(provider: .claude, profile: "one") }
        try busy(provider: .claude) {
          try operations.exec(provider: .claude, profile: "one", command: ["/usr/bin/true"])
        }
        return true
      })
    try checking.login(provider: .claude, profile: "one", command: ["/usr/bin/true"])
  }

  @Test func doctorRejectsForeignAndSymlinkLeaseEntries() throws {
    let fixture = try ContractFixture()
    defer { fixture.cleanup() }
    try fixture.login()
    let foreign = fixture.paths.leases.appendingPathComponent("foreign")
    try Data().write(to: foreign)
    #expect(
      fixture.operations.doctor(provider: .codex).contains {
        $0.item == "leases directory" && $0.outcome == .fail
      })
    try FileManager.default.removeItem(at: foreign)
    let link = fixture.paths.leases.appendingPathComponent("agy-one.\(UUID()).lease")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.paths.state)
    #expect(
      fixture.operations.doctor(provider: .codex).contains {
        $0.item == "leases directory" && $0.outcome == .fail
      })
  }

  @Test func doctorScopesLeasePermissionsToSelectedProvider() throws {
    let fixture = try ContractFixture()
    defer { fixture.cleanup() }
    try fixture.login()
    let id = UUID()
    for name in [
      "agy-one.lock", "agy-one.mutator.lease", "agy-one.\(id).lease",
      ".agy-one.\(id).lease.tmp", ".agy-one.mutator.\(id).lease.tmp",
    ] {
      let file = fixture.paths.leases.appendingPathComponent(name)
      try Data().write(to: file)
      try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
    }
    func outcome(_ provider: ProviderID?) -> DoctorCheck.Outcome? {
      fixture.operations.doctor(provider: provider).first { $0.item == "leases directory" }?.outcome
    }
    #expect(outcome(.codex) == .pass)
    #expect(outcome(.agy) == .fail)
    #expect(outcome(nil) == .fail)
  }

  @Test func inspectionLeavesDeadMarkersUntouchedAndDoesNotInterruptLaunches() async throws {
    let fixture = try ContractFixture()
    defer { fixture.cleanup() }
    try fixture.login()
    var identity = platform_process_identity()
    try #require(platform_process_identity_read(getpid(), &identity) == 0)
    #if os(Linux)
      identity.start_ticks += 1
    #else
      identity.start_microseconds += 1
    #endif
    let stale = fixture.paths.leases.appendingPathComponent("codex-one.\(UUID()).lease")
    let bytes = try JSONEncoder().encode(LeaseMarker(identity))
    try bytes.write(to: stale)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stale.path)
    for _ in 0..<10 {
      #expect(try fixture.operations.status().first?.leaseMode == .idle)
      _ = fixture.operations.doctor()
      #expect(try Data(contentsOf: stale) == bytes)
    }
    let operations = fixture.operations
    async let launches: Void = {
      try await withThrowingTaskGroup(of: Void.self) { group in
        for _ in 0..<10 {
          group.addTask {
            try operations.exec(provider: .codex, profile: "one", command: ["/usr/bin/true"])
          }
        }
        try await group.waitForAll()
      }
    }()
    for _ in 0..<30 {
      _ = try operations.status()
      let checks = operations.doctor()
      #expect(!checks.contains { $0.item == "leases directory" && $0.outcome == .fail })
      #expect(!checks.contains { $0.item == "codex-one auth" && $0.outcome == .fail })
    }
    try await launches
  }

  @Test func launchesMigrateStateBeforeChildObservesLease() throws {
    let fixture = try ContractFixture()
    defer { fixture.cleanup() }
    try fixture.login()
    let operations = fixture.operations
    let registration = try operations.withRegistrations(.cli) { rows, _ in try #require(rows.first)
    }
    var old = try operations.readState()
    old.schemaVersion = 1
    let legacy = try operations.encode(old)
    let script = #"""
      /usr/bin/grep -Eq '"schemaVersion"[[:space:]]*:[[:space:]]*2' "$1"
      set -- "$2"/codex-one.*.lease
      test -s "$1"
      """#
    let command = [
      "/bin/sh", "-ec", script, "sh", fixture.paths.state.path, fixture.paths.leases.path,
    ]
    try operations.files.write(legacy, to: fixture.paths.state)
    try operations.exec(provider: .codex, profile: "one", command: command)
    #expect(try operations.readState().schemaVersion == 2)
    try operations.files.write(legacy, to: fixture.paths.state)
    try operations.runBounded(registration, command: command) { streams in
      while try streams.read() != nil {}
    }
    #expect(try operations.readState().schemaVersion == 2)
    try operations.files.write(legacy, to: fixture.paths.state)
    let login = [
      "/bin/sh", "-ec",
      #"""
      /usr/bin/grep -Eq '"schemaVersion"[[:space:]]*:[[:space:]]*2' "$1"
      test -s "$2/codex-one.mutator.lease"
      """#, "sh", fixture.paths.state.path, fixture.paths.leases.path,
    ]
    try operations.login(provider: .codex, profile: "one", command: login)
    #expect(try operations.readState().schemaVersion == 2)
  }

  @Test func firstLoginPublishesV2StateBeforeChildStarts() throws {
    let fixture = try ContractFixture()
    defer { fixture.cleanup() }
    let command = [
      "/bin/sh", "-ec",
      #"""
      /usr/bin/grep -Eq '"schemaVersion"[[:space:]]*:[[:space:]]*2' "$1"
      test -s "$2/codex-one.mutator.lease"
      umask 077
      echo '{}' > "$CODEX_HOME/auth.json"
      """#, "sh", fixture.paths.state.path, fixture.paths.leases.path,
    ]
    try fixture.operations.login(provider: .codex, profile: "one", command: command)
    #expect(try fixture.operations.readState().schemaVersion == 2)
  }

  @Test(arguments: [true, false]) func orphanedChildRetainsLease(login: Bool) async throws {
    let fixture = try ContractFixture()
    defer { fixture.cleanup() }
    try fixture.login()
    let fifo = fixture.root.appendingPathComponent("hold")
    try #require(mkfifo(fifo.path, 0o600) == 0)
    let fd = open(fifo.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
    try #require(fd >= 0)
    defer {
      _ = write(fd, "release\n", 8)
      close(fd)
    }
    async let launcher: Void = crashLauncher(root: fixture.root, login: login)
    try await waitForFiles([fixture.root.appendingPathComponent("child-ready")])
    try await launcher
    let names = try FileManager.default.contentsOfDirectory(atPath: fixture.paths.leases.path)
    let markerName = try #require(
      names.first {
        login
          ? $0 == "codex-one.mutator.lease" : $0.hasPrefix("codex-one.") && $0.hasSuffix(".lease")
      })
    let markerURL = fixture.paths.leases.appendingPathComponent(markerName)
    let bytes = try Data(contentsOf: markerURL)
    let marker = try JSONDecoder().decode(LeaseMarker.self, from: bytes)
    let childPID = try String(
      contentsOf: fixture.root.appendingPathComponent("child-pid"), encoding: .utf8
    )
    .trimmingCharacters(in: .whitespacesAndNewlines)
    #expect(String(marker.pid) == childPID)
    let row = try #require(try fixture.operations.status().first)
    #expect(row.activeLease && row.leaseMode == (login ? .exclusive : .shared))
    #expect(row.available == !login)
    #expect(login ? row.activeSessionCount == 0 : row.activeSessionCount >= 1)
    try busy { try fixture.login() }
    try busy { try fixture.operations.remove(provider: .codex, profile: "one") }
    if login {
      try busy {
        try fixture.operations.exec(provider: .codex, profile: "one", command: ["/usr/bin/true"])
      }
    } else {
      try fixture.operations.exec(provider: .codex, profile: "one", command: ["/usr/bin/true"])
    }
    #expect(try Data(contentsOf: markerURL) == bytes)
    if login {
      let primary = try fixture.paths.leaseFile(provider: .codex, profile: "one")
      try bytes.write(to: primary)
      try FileManager.default.removeItem(at: markerURL)
      let legacy = try #require(try fixture.operations.status().first)
      #expect(legacy.leaseMode == .exclusive && legacy.activeLease && !legacy.available)
      #expect(legacy.activeSessionCount == 0)
      try busy { try fixture.login() }
      try busy { try fixture.operations.remove(provider: .codex, profile: "one") }
      try busy {
        try fixture.operations.exec(provider: .codex, profile: "one", command: ["/usr/bin/true"])
      }
    }
    try #require(write(fd, "release\n", 8) == 8)
    let deadline = ContinuousClock.now + .seconds(15)
    while try LeaseMarker.active(bytes) {
      guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
      try await Task.sleep(for: .milliseconds(10))
    }
    try fixture.login()
    try fixture.operations.remove(provider: .codex, profile: "one")
    #expect(!FileManager.default.fileExists(atPath: markerURL.path))
  }

}
