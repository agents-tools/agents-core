import CPlatform
import Dispatch
import Foundation
import Synchronization
import Testing

@testable import AgentsCredentials

@Suite struct RuntimeSeamSDTTests {
  private func fixture(
    keychain: (any KeychainBackend)? = nil,
    _ body: (CredentialOperations, URL) throws -> Void
  ) throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: home) }
    let operations = CredentialOperations(
      paths: try CredentialPaths(realHome: home), clock: testClock, environment: [:],
      currentDirectory: home.path, authentication: AuthenticationEvidence { _ in true },
      keychain: keychain)
    try body(operations, home)
  }

  @discardableResult
  private func register(_ ops: CredentialOperations, _ provider: ProviderID, _ profile: String)
    throws -> UUID
  {
    try ops.withCredentialLock {
      var state = try ops.readState()
      var entry = state.providers[provider.rawValue] ?? ProviderState()
      let record = ProfileRecord(createdAt: ops.clock.now())
      _ = try ops.paths.prepareAccount(provider: provider, profile: profile)
      entry.profiles[profile] = record
      state.providers[provider.rawValue] = entry
      try ops.writeState(&state, at: ops.clock.now())
      return record.registrationID
    }
  }

  @Test func domainMatrixAndRelease() throws {
    try fixture { ops, _ in
      for provider in [ProviderID.codex, .claude, .agy] {
        try register(ops, provider, "a")
      }
      try register(ops, .codex, "b")
      let first = try ops.borrowRuntimeSession(provider: .codex, profile: "a", runtime: .container)
      let peer = try ops.borrowRuntimeSession(provider: .codex, profile: "a", runtime: .container)
      let other = try ops.borrowRuntimeSession(provider: .codex, profile: "b", runtime: .container)
      let independent = try [ProviderID.claude, .agy].map {
        try ops.borrowRuntimeSession(provider: $0, profile: "a", runtime: .native)
      }
      #expect(try ops.status(provider: .codex).map(\.activeSessionCount) == [2, 1])
      for profile in ["a", "b"] {
        do {
          _ = try ops.borrowRuntimeSession(provider: .codex, profile: profile, runtime: .native)
          Issue.record("Native lease admitted during container lease")
        } catch CredentialError.runtimeDomainConflict(.codex, .container, .native) {}
        do {
          try ops.exec(
            provider: .codex, profile: profile,
            command: ["/usr/bin/true"])
          Issue.record("Native exec admitted during container lease")
        } catch CredentialError.runtimeDomainConflict(.codex, .container, .native) {}
      }
      first.release()
      first.release()
      #expect(try ops.status(provider: .codex).map(\.activeSessionCount) == [1, 1])
      peer.release()
      other.release()
      for lease in independent { lease.release() }
      let native = try ops.borrowRuntimeSession(provider: .codex, profile: "a", runtime: .native)
      defer { native.release() }
      do {
        _ = try ops.borrowRuntimeSession(provider: .codex, profile: "b", runtime: .container)
        Issue.record("Container lease admitted during native lease")
      } catch CredentialError.runtimeDomainConflict(.codex, .native, .container) {}
    }
  }

  @Test func concurrentOppositeAdmissionsNeverOverlap() throws {
    try fixture { ops, _ in
      try register(ops, .codex, "a")
      try register(ops, .codex, "b")
      for _ in 0..<20 {
        let results = Mutex<[Result<RuntimeSessionLease, any Error>]>([])
        DispatchQueue.concurrentPerform(iterations: 12) { index in
          let result = Result {
            try ops.borrowRuntimeSession(
              provider: .codex, profile: index.isMultiple(of: 2) ? "a" : "b",
              runtime: index.isMultiple(of: 2) ? .native : .container)
          }
          results.withLock { $0.append(result) }
        }
        let all = results.withLock { $0 }
        let leases = all.compactMap { try? $0.get() }
        let winner = try #require(leases.first?.runtime)
        #expect(leases.allSatisfy { $0.runtime == winner })
        for case .failure(let error) in all {
          guard
            case CredentialError.runtimeDomainConflict(.codex, let active, let requested) = error
          else {
            Issue.record("Unexpected admission error: \(error)")
            continue
          }
          #expect(active == winner && requested != winner)
        }
        for lease in leases { lease.release() }
      }
    }
  }

  @Test(arguments: [RuntimeDomain.native, .container])
  func deadOwnerRecovery(domain: RuntimeDomain) throws {
    try fixture { ops, _ in
      try register(ops, .codex, "a")
      let child = try Process.run(URL(fileURLWithPath: "/usr/bin/true"), arguments: [])
      child.waitUntilExit()
      let stem = "codex-a.\(UUID())"
      let marker = ops.paths.leases.appendingPathComponent(stem + ".lease")
      let reservation = ops.paths.leases.appendingPathComponent(
        stem + ".\(domain.rawValue).runtime")
      try AtomicFileStore().write(
        Data(#"{"pid":\#(child.processIdentifier),"start":"dead"}"#.utf8), to: marker)
      try AtomicFileStore().write(Data(), to: reservation)
      let opposite: RuntimeDomain = domain == .native ? .container : .native
      let lease = try ops.borrowRuntimeSession(provider: .codex, profile: "a", runtime: opposite)
      defer { lease.release() }
      #expect(try CredentialPaths.itemInfo(marker) == nil)
      #expect(try CredentialPaths.itemInfo(reservation) == nil)
    }
  }

  @Test func doctorAcceptsLiveAndReleasedLease() throws {
    try fixture { ops, home in
      try ops.login(
        provider: .codex, profile: "a",
        command: ["/bin/sh", "-c", "umask 077; echo '{}' > \"$CODEX_HOME/auth.json\""])
      let executable = home.appendingPathComponent("agents")
      try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o700], ofItemAtPath: executable.path)
      _ = try ops.syncShims(executablePath: executable.path)
      try ops.commitRefreshedCredential(Data("{}".utf8), provider: .codex, profile: "a")
      let lease = try ops.borrowRuntimeSession(provider: .codex, profile: "a", runtime: .container)
      let active = ops.doctor()
      #expect(active.allSatisfy { $0.outcome != .fail })
      #expect(
        active.filter { $0.outcome == .warning }.map(\.message) == [
          "Account is in use (1 active session(s))."
        ])
      lease.release()
      #expect(ops.doctor().filter { $0.outcome != .pass }.isEmpty)
    }
  }

  @Test(arguments: [
    (ProviderID.codex, ".codex/auth.json"),
    (.claude, ".claude/.credentials.json"),
    (.agy, ".gemini/antigravity-cli/antigravity-oauth-token"),
  ])
  func credentialSymlinksAndPermissions(provider: ProviderID, path: String) throws {
    try fixture { ops, home in
      try register(ops, provider, "a")
      let account = try ops.paths.accountDirectory(provider: provider, profile: "a")
      let target = account.appendingPathComponent(path)
      try FileManager.default.createDirectory(
        at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      let outside = home.appendingPathComponent("outside")
      try Data("secret".utf8).write(to: outside)
      try FileManager.default.createSymbolicLink(at: target, withDestinationURL: outside)
      #expect(throws: CredentialError.self) {
        try ops.readCredentialPayload(provider: provider, profile: "a")
      }
      #expect(throws: CredentialError.self) {
        try ops.commitRefreshedCredential(Data("new".utf8), provider: provider, profile: "a")
      }
      #expect(try Data(contentsOf: outside) == Data("secret".utf8))
      try FileManager.default.removeItem(at: target)
      try Data("secret".utf8).write(to: target)
      try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
      #expect(throws: CredentialError.self) {
        try ops.readCredentialPayload(provider: provider, profile: "a")
      }
      #expect(throws: CredentialError.self) {
        try ops.commitRefreshedCredential(Data(), provider: provider, profile: "a")
      }
    }
  }

  @Test func auxiliarySymlinkAndProviderBoundary() throws {
    try fixture { ops, home in
      try register(ops, .claude, "a")
      try register(ops, .codex, "a")
      let target = try ops.paths.accountDirectory(provider: .claude, profile: "a")
        .appendingPathComponent(".claude.json")
      let outside = home.appendingPathComponent("outside")
      try Data("secret".utf8).write(to: outside)
      try FileManager.default.createSymbolicLink(at: target, withDestinationURL: outside)
      #expect(throws: CredentialError.self) {
        try ops.readAuxiliaryState(provider: .claude, profile: "a", name: .claudeAccountMetadata)
      }
      #expect(throws: CredentialError.self) {
        try ops.commitAuxiliaryState(
          Data("new".utf8), provider: .claude, profile: "a", name: .claudeAccountMetadata)
      }
      #expect(try Data(contentsOf: outside) == Data("secret".utf8))
      #expect(throws: CredentialError.self) {
        try ops.readAuxiliaryState(provider: .codex, profile: "a", name: .claudeAccountMetadata)
      }
      #expect(throws: CredentialError.self) {
        try ops.commitAuxiliaryState(
          Data("new".utf8), provider: .codex, profile: "a", name: .claudeAccountMetadata)
      }
    }
  }

  @Test func replacedRegistrationRejectsOldIdentity() throws {
    try fixture { ops, _ in
      let old = try ops.login(
        provider: .codex, profile: "a",
        command: ["/bin/sh", "-c", "umask 077; echo '{}' > \"$CODEX_HOME/auth.json\""])
      try ops.remove(provider: .codex, profile: "a")
      let new = try ops.login(
        provider: .codex, profile: "a",
        command: ["/bin/sh", "-c", "umask 077; echo '{}' > \"$CODEX_HOME/auth.json\""])
      #expect(old != new)
      for action in [
        {
          _ = try ops.borrowRuntimeSession(
            provider: .codex, profile: "a", runtime: .container, expectedRegistrationID: old)
        },
        {
          _ = try ops.readCredentialPayload(
            provider: .codex, profile: "a", expectedRegistrationID: old)
        },
        {
          try ops.commitRefreshedCredential(
            Data("new".utf8), provider: .codex, profile: "a", expectedRegistrationID: old)
        },
      ] {
        do {
          try action()
          Issue.record("Stale registration accepted")
        } catch CredentialError.registrationChanged(.codex, "a") {}
      }
    }
  }

  @Test func keychainRedactionRefreshAndFilePrecedence() throws {
    let backend = MockKeychainBackend()
    try fixture(keychain: backend) { ops, _ in
      try register(ops, .claude, "a")
      let account = try ops.paths.accountDirectory(provider: .claude, profile: "a")
      let config = account.appendingPathComponent(".claude")
      let file = config.appendingPathComponent(".credentials.json")
      let item = KeychainItem(
        service: ProviderID.claudeKeychainService(for: config),
        account: try AppPaths.current().username)
      backend.seed("old", item)
      let payload = try ops.readCredentialPayload(provider: .claude, profile: "a")
      #expect(payload.kind == .keychain && payload.bytes == Data("old".utf8))
      #expect(String(describing: payload) == "<redacted>")
      try ops.commitRefreshedCredential(Data("new".utf8), provider: .claude, profile: "a")
      #expect(backend.state.withLock { $0.values[item]?.bytes } == Data("new".utf8))
      #expect(backend.state.withLock { $0.writes } == [item])
      #expect(try CredentialPaths.itemInfo(file) == nil)
      try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
      try AtomicFileStore().write(Data("file".utf8), to: file)
      let fromFile = try ops.readCredentialPayload(provider: .claude, profile: "a")
      #expect(fromFile.kind == .file && fromFile.bytes == Data("file".utf8))
      try ops.commitRefreshedCredential(Data("updated".utf8), provider: .claude, profile: "a")
      #expect(try Data(contentsOf: file) == Data("updated".utf8))
      #expect(backend.state.withLock { $0.writes } == [item])
    }
  }
}
