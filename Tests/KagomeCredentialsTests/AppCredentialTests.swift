import Foundation
import Testing

@testable import KagomeCredentials

#if os(macOS)
  import Security
#endif

private struct Fixture {
  let mocks = AppMocks()
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
}

private func fixture(_ body: (Fixture, AppCredentialOperations, MockKeychainBackend) throws -> Void)
  throws
{
  let item = Fixture()
  try FileManager.default.createDirectory(at: item.root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: item.root) }
  try body(item, item.mocks.operations(item.root), item.mocks.keychain)
}

@Test(arguments: ProviderID.allCases)
func appKeychainServiceIsScopedToFacet(_ provider: ProviderID) throws {
  try fixture { _, host, _ in
    let slot = UUID()
    let item = host.store.item(provider, slot)
    #expect(item.service == "sh.kagome.facet.app-auth." + provider.rawValue)
    #expect(item.account == slot.uuidString)
  }
}

@Test func failedBackupsAndWritesNeverMarkTheTargetApplied() throws {
  for failure in 1...4 {
    for corrupt in [false, true] {
      try fixture { _, host, keys in
        keys.seed(sentinel)
        try host.save(.agy, profile: "work")
        keys.seed("base")
        keys.state.withLock {
          $0.writes = []
          if corrupt { $0.corrupt = [failure] } else { $0.failures = [failure] }
        }
        #expect(throws: AppCredentialError.self) { try host.change(.agy, .use("work")) }
        let record = try host.store.load()[.agy]
        #expect(record.pending == nil && record.lastApplied == nil)
        if corrupt && failure == 4 {
          #expect(try keys.read(agyItem) == secret(sentinel + "wrong"))
          let original = try #require(record.original)
          let previous = try #require(record.previous)
          #expect(try host.store.snapshot(.agy, original) == secret("base"))
          #expect(try host.store.snapshot(.agy, previous) == secret("base"))
          #expect(keys.state.withLock { $0.values.count == 4 })
          try host.change(.agy, .restore)
        } else {
          #expect(record.original == nil && record.previous == nil)
          #expect(keys.state.withLock { $0.values.count == 2 })
        }
        #expect(try keys.read(agyItem) == secret("base"))
      }
    }
  }
  for failure in 1...2 {
    try fixture { cli, host, keys in
      keys.seed(sentinel)
      try host.save(.agy, profile: "work")
      keys.seed("base")
      cli.mocks.files.state.withLock {
        $0.writes = []
        $0.failures = [failure]
      }
      #expect(throws: AppCredentialError.self) { try host.change(.agy, .use("work")) }
      #expect(try keys.read(agyItem) == secret("base"))
      #expect(try host.store.load()[.agy].pending == nil)
    }
  }
}

@Test func codexStorageAndProviderFileIntegrity() throws {
  try fixture { cli, host, keys in
    let paths = host.store.host.paths
    let untouched = [
      ".codex/sessions/thread", ".codex/state_5.sqlite", ".codex/skills/skill", ".codex/rules/rule",
      ".codex/auth.lock", ".codex/auth.json.lock", ".codex/app-server-control/socket",
      ".gemini/antigravity/conversations/thread", ".gemini/antigravity/mcp_config.json",
      ".claude/projects/session", ".claude/settings.json", ".claude/skills/work", ".claude.json",
      "Library/Application Support/Claude/Cookies",
      "Library/Application Support/Codex/Local Storage/data",
      "Library/Application Support/Antigravity/IndexedDB/data",
    ]
    for file in untouched {
      let url = cli.root.appendingPathComponent(file)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data((file + sentinel).utf8).write(to: url)
    }
    let physical = try #require(canonicalPath(paths.codex.path))
    let home = URL(fileURLWithPath: physical, isDirectory: true)
    let file = home.appendingPathComponent("auth.json")
    let config = home.appendingPathComponent("config.toml")
    let digest = CredentialDigest.hash(data: Data(physical.utf8)).map {
      String(format: "%02x", $0)
    }.joined()
    let item = KeychainItem(service: "Codex Auth", account: "cli|" + digest.prefix(16))
    for mode in ["file", "auto", "keyring"] {
      let data = Data(
        """
        # cli_auth_credentials_store = "ephemeral"
        cli_auth_credentials_store = '\(mode)' # account
        [other]
        cli_auth_credentials_store = "ephemeral"
        """.utf8)
      try data.write(to: config)
      if mode != "keyring" {
        try AtomicFileStore().write(Data(sentinel.utf8), to: file)
        try host.save(.codex, profile: "file", force: true)
        try AtomicFileStore().write(Data("before".utf8), to: file)
        try host.change(.codex, .use("file"))
        #expect(try Data(contentsOf: file) == Data(sentinel.utf8))
        #expect(
          try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            == 0o600)
        #expect(try keys.read(item) == nil)
        try host.change(.codex, .rollback)
        #expect(try Data(contentsOf: file) == Data("before".utf8))
        try FileManager.default.removeItem(at: file)
      }
      if mode != "file" {
        keys.seed(sentinel, item)
        try host.save(.codex, profile: "key", force: true)
        keys.seed("base", item)
        try host.change(.codex, .use("key"))
        #expect(try keys.read(item) == secret(sentinel))
        #expect(!FileManager.default.fileExists(atPath: file.path))
      }
      keys.seed("conflict", item)
      try AtomicFileStore().write(Data(sentinel.utf8), to: file)
      #expect(throws: AppCredentialError.ambiguous) { try host.save(.codex, profile: "dual") }
      #expect(throws: AppCredentialError.ambiguous) { try host.change(.codex, .use("file")) }
      #expect(try Data(contentsOf: config) == data)
      try FileManager.default.removeItem(at: file)
      keys.seed(nil, item)
    }
    for value in ["ephemeral", "unknown"] {
      try Data("cli_auth_credentials_store = \"\(value)\"".utf8).write(to: config)
      #expect(throws: AppCredentialError.self) { try host.change(.codex, .use("key")) }
    }
    for (id, key) in [(ProviderID.agy, agyItem), (.claude, claudeItem)] {
      keys.seed(sentinel, key)
      try host.save(id, profile: "native")
      keys.seed("base", key)
      try host.change(id, .use("native"))
      #expect(try keys.read(key) == secret(sentinel))
    }
    let row = try #require(try host.status(provider: .claude).providers.first)
    #expect(row.cli == "ready" && row.desktop == "unverified")
    try Data(sentinel.utf8).write(to: paths.fallback)
    for value in ["dual", nil] as [String?] {
      keys.seed(value, claudeItem)
      #expect(throws: AppCredentialError.ambiguous) { try host.save(.claude, profile: "other") }
      #expect(throws: AppCredentialError.ambiguous) { try host.change(.claude, .use("native")) }
    }
    #expect(try Data(contentsOf: paths.fallback) == Data(sentinel.utf8))
    #expect(
      cli.mocks.files.state.withLock { state in
        state.writes.allSatisfy { $0 == file || $0 == host.store.index }
          && state.reads.allSatisfy { $0 == file || $0 == config || $0 == host.store.index }
      })
    #expect(
      keys.state.withLock { state in
        state.writes.allSatisfy {
          [agyItem, claudeItem, item].contains($0)
            || ($0.service.hasPrefix("sh.kagome.facet.app-auth.")
              && UUID(uuidString: $0.account) != nil)
        }
      })
    for name in untouched {
      #expect(
        try Data(contentsOf: cli.root.appendingPathComponent(name)) == Data((name + sentinel).utf8))
    }
  }
}

@Test func codexRestoresAbsentFileAndRejectsUnsafeTargets() throws {
  try fixture { _, host, _ in
    let home = host.store.host.paths.codex
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let url = home.appendingPathComponent("auth.json")
    try AtomicFileStore().write(Data(sentinel.utf8), to: url)
    #expect(throws: AppCredentialError.conflict) {
      try host.store.host.insert(secret("other"), into: .file(url))
    }
    #expect(try Data(contentsOf: url) == Data(sentinel.utf8))
    try host.save(.codex, profile: "file")
    try FileManager.default.removeItem(at: url)
    try host.change(.codex, .use("file"))
    try host.change(.codex, .restore)
    #expect(!FileManager.default.fileExists(atPath: url.path))
    let other = home.appendingPathComponent("settings")
    try AtomicFileStore().write(Data("untouched".utf8), to: other)
    try FileManager.default.createSymbolicLink(at: url, withDestinationURL: other)
    #expect(throws: (any Error).self) { try host.change(.codex, .use("file")) }
    #expect(try Data(contentsOf: other) == Data("untouched".utf8))
  }
}

@Test(arguments: [false, true])
func codexInsertionSyncFailureRestoresAbsentLogin(deleteFails: Bool) throws {
  try fixture { cli, host, keys in
    let home = host.store.host.paths.codex
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let file = home.appendingPathComponent("auth.json")
    try AtomicFileStore().write(Data(sentinel.utf8), to: file)
    try host.save(.codex, profile: "work")
    try FileManager.default.removeItem(at: file)
    cli.mocks.files.state.withLock {
      // Prepare the index, insert auth.json, record ownership, then compensate.
      $0.writes = []
      $0.postRenameFailures = [2]
      if deleteFails { $0.failures = [4] }
    }

    let expected: AppCredentialError = deleteFails ? .recoveryRequired : .rolledBack
    #expect(throws: expected) { try host.change(.codex, .use("work")) }
    let writes = cli.mocks.files.state.withLock { $0.writes.map(\.lastPathComponent) }
    #expect(writes.prefix(4) == ["state.json", "auth.json", "state.json", "auth.json"])
    let next = cli.mocks.operations(cli.root)
    if deleteFails {
      let pending = try #require(try next.store.load()[.codex].pending)
      #expect(pending.phase == .inserted)
      #expect(try next.store.snapshot(.codex, pending.slot) == nil)
      #expect(try Data(contentsOf: file) == Data(sentinel.utf8))
      #expect(throws: AppCredentialError.pending) { try next.change(.codex, .use("work")) }
      try next.change(.codex, .rollback)
    }
    #expect(!FileManager.default.fileExists(atPath: file.path))
    let record = try next.store.load()[.codex]
    #expect(record.pending == nil && record.lastApplied == nil)
    #expect(record.original == nil && record.previous == nil)
    #expect(keys.state.withLock { $0.values.count == 1 })
  }
}

@Test func codexConfigRejectsAmbiguousStoreSyntax() throws {
  for invalid in [
    "cli_auth_credentials_store = 'keyring'\ncli_auth_credentials_store = 'file'",
    "cli_auth_credentials_store = unknown",
    "instructions = \"\"\"\ncli_auth_credentials_store = 'file'",
  ] {
    #expect(throws: AppCredentialError.ambiguous) { try CodexAuthAdapter.store(Data(invalid.utf8)) }
  }
  #expect(try CodexAuthAdapter.store(nil) == .file)
  let quoted = Data("\"cli_auth_credentials_store\" = \"keyring\" # selected".utf8)
  #expect(try CodexAuthAdapter.store(quoted) == .keyring)
}

@Test func appMutationsRejectReplacedOrRemovedSlot() throws {
  try fixture { cli, app, keys in
    let other = cli.mocks.operations(cli.root)
    keys.seed("first")
    try app.save(.agy, profile: "work")
    let old = try #require(try app.list().first?.registrationID)
    keys.seed("replacement")
    try other.save(.agy, profile: "work", force: true)
    let current = try #require(try other.list().first?.registrationID)
    try #require(current != old)
    keys.seed("native")

    func rejectStaleRequests(_ id: UUID) throws {
      let index = try Data(contentsOf: app.store.index)
      let writes = keys.state.withLock { $0.writes }
      let events = cli.mocks.apps.state.withLock { $0.events }
      #expect(throws: AppCredentialError.conflict) {
        try app.change(.agy, .use("work"), reload: true, expectedRegistrationID: id)
      }
      #expect(throws: AppCredentialError.conflict) {
        try app.remove(.agy, profile: "work", expectedRegistrationID: id)
      }
      #expect(try Data(contentsOf: app.store.index) == index)
      #expect(keys.state.withLock { $0.writes == writes })
      #expect(cli.mocks.apps.state.withLock { $0.events == events })
    }

    try rejectStaleRequests(old)
    #expect(try keys.read(agyItem) == secret("native"))
    try app.change(.agy, .use("work"), expectedRegistrationID: current)
    #expect(try keys.read(agyItem) == secret("replacement"))
    try app.remove(.agy, profile: "work", expectedRegistrationID: current)
    #expect(try app.list().isEmpty)
    try rejectStaleRequests(current)
  }
}

private func withPendingSwitch(
  _ body: (Fixture, AppCredentialOperations, MockKeychainBackend) throws -> Void
) throws {
  try fixture { cli, app, keys in
    keys.seed("target")
    try app.save(.agy, profile: "work")
    keys.seed("original")
    try app.change(.agy, .use("work"))
    keys.seed("before")
    // Fail the second switch's commit and its compensating native write.
    cli.mocks.files.state.withLock {
      $0.writes = []
      $0.failures = [2]
    }
    keys.state.withLock {
      $0.writes = []
      $0.failures = [4]
    }
    #expect(throws: AppCredentialError.recoveryRequired) { try app.change(.agy, .use("work")) }
    try #require(try app.status(provider: .agy).providers.first?.pending == true)
    try body(cli, app, keys)
  }
}

@Test func recoveryOnlyCannotFallThroughToOrdinaryRollback() throws {
  try withPendingSwitch { cli, app, keys in
    #expect(throws: AppCredentialError.conflict) {
      try app.change(.claude, .rollback, rollbackMode: .recoveryOnly)
    }
    let other = cli.mocks.operations(cli.root)
    try other.change(.agy, .rollback, rollbackMode: .recoveryOnly)
    #expect(try keys.read(agyItem) == secret("before"))

    let index = try Data(contentsOf: app.store.index)
    let writes = keys.state.withLock { $0.writes }
    let events = cli.mocks.apps.state.withLock { $0.events }
    #expect(throws: AppCredentialError.conflict) {
      try app.change(.agy, .rollback, reload: true, rollbackMode: .recoveryOnly)
    }
    #expect(throws: AppCredentialError.conflict) {
      try app.change(.agy, .restore, rollbackMode: .recoveryOnly)
    }
    #expect(throws: AppCredentialError.conflict) {
      try app.change(.agy, .rollback, expectedRegistrationID: UUID())
    }
    #expect(try Data(contentsOf: app.store.index) == index)
    #expect(keys.state.withLock { $0.writes == writes })
    #expect(cli.mocks.apps.state.withLock { $0.events == events })
    #expect(try keys.read(agyItem) == secret("before"))
    try app.change(.agy, .rollback)
    #expect(try keys.read(agyItem) == secret("original"))
  }
}

@Test func ordinaryOnlyCannotRecoverAnInterruptedSwitch() throws {
  try withPendingSwitch { cli, other, keys in
    let app = cli.mocks.operations(cli.root)
    let index = try Data(contentsOf: app.store.index)
    let files = cli.mocks.files.state.withLock { $0.writes }
    let writes = keys.state.withLock { $0.writes }
    let events = cli.mocks.apps.state.withLock { $0.events }
    #expect(throws: AppCredentialError.conflict) {
      try app.change(.agy, .rollback, reload: true, rollbackMode: .ordinaryOnly)
    }
    #expect(throws: AppCredentialError.pending) {
      try app.change(.claude, .rollback, rollbackMode: .ordinaryOnly)
    }
    #expect(try Data(contentsOf: app.store.index) == index)
    #expect(cli.mocks.files.state.withLock { $0.writes == files })
    #expect(keys.state.withLock { $0.writes == writes })
    #expect(cli.mocks.apps.state.withLock { $0.events == events })
    #expect(try keys.read(agyItem) == secret("target"))

    try other.change(.agy, .rollback)
    #expect(try keys.read(agyItem) == secret("before"))
    for change in [AppChange.use("work"), .restore] {
      #expect(throws: AppCredentialError.conflict) {
        try app.change(.agy, change, rollbackMode: .ordinaryOnly)
      }
    }
    try app.change(.agy, .rollback, rollbackMode: .ordinaryOnly)
    #expect(try keys.read(agyItem) == secret("original"))
  }
}

@Test func failedForceSavePreservesPreviousSnapshot() throws {
  try fixture { cli, host, keys in
    keys.seed("base")
    try host.save(.agy, profile: "work")
    keys.seed(sentinel)
    cli.mocks.files.state.withLock { $0.failures = [2] }
    #expect(throws: AppCredentialError.self) { try host.save(.agy, profile: "work", force: true) }
    let slot = try #require(try host.store.load()[.agy].profiles["work"]?.slot)
    #expect(try host.store.snapshot(.agy, slot) == secret("base"))
    #expect(keys.state.withLock { $0.values.count == 2 })
  }
}

@Test func failedCommitAfterRenameRetainsRecoveryWhenCompensationFails() throws {
  try fixture { cli, host, keys in
    keys.seed(sentinel)
    try host.save(.agy, profile: "work")
    keys.seed("base")
    keys.state.withLock {
      $0.writes = []
      $0.failures = [5]
    }
    cli.mocks.files.state.withLock {
      $0.writes = []
      $0.postRenameFailures = [2]
    }
    #expect(throws: AppCredentialError.recoveryRequired) { try host.change(.agy, .use("work")) }
    #expect(try keys.read(agyItem) == secret(sentinel))
    let next = cli.mocks.operations(cli.root)
    let pending = try #require(try next.store.load()[.agy].pending)
    #expect(try next.store.snapshot(.agy, pending.slot) == secret("base"))
    #expect(next.doctor(provider: .agy).contains { $0.message.contains("rollback agy") })
    #expect(throws: AppCredentialError.pending) { try next.change(.agy, .use("work")) }
    #expect(throws: AppCredentialError.pending) { try next.save(.agy, profile: "blocked") }
    try next.change(.agy, .rollback)
    #expect(try keys.read(agyItem) == secret("base"))
    #expect(try next.store.load()[.agy].pending == nil)
  }
}

@Test func recoveryClearedBeforeSyncFailureDoesNotRequestAnotherRollback() throws {
  for automatic in [false, true] {
    try fixture { cli, host, keys in
      keys.seed(sentinel)
      try host.save(.agy, profile: "work")
      keys.seed("previous")
      try host.change(.agy, .use("work"))
      let previous = try #require(try host.store.load()[.agy].previous)
      keys.seed("before")
      keys.state.withLock {
        $0.writes = []
        // The second switch stages previous and pending before the native write.
        if !automatic { $0.failures = [4] }
      }
      cli.mocks.files.state.withLock {
        $0.writes = []
        // Fail the final commit, then fail directory sync while clearing the marker.
        $0.failures = [2]
        $0.postRenameFailures = [3]
      }
      if automatic {
        #expect(throws: AppCredentialError.uncertainPersistence) {
          try host.change(.agy, .use("work"))
        }
      } else {
        #expect(throws: AppCredentialError.recoveryRequired) { try host.change(.agy, .use("work")) }
        try #require(try host.store.load()[.agy].pending != nil)
        #expect(throws: AppCredentialError.uncertainPersistence) {
          try host.change(.agy, .rollback)
        }
      }
      #expect(try keys.read(agyItem) == secret("before"))
      let record = try host.store.load()[.agy]
      #expect(record.pending == nil && record.previous == previous)
      #expect(try host.store.snapshot(.agy, previous) == secret("previous"))
    }
  }
}

@Test func pendingRollbackPreservesNewerLoginOverNonemptyBackup() throws {
  try fixture { cli, host, keys in
    keys.seed("target")
    try host.save(.agy, profile: "work")
    keys.seed("before")
    keys.state.withLock {
      $0.writes = []
      $0.failures = [5]
    }
    cli.mocks.files.state.withLock {
      $0.writes = []
      $0.failures = [2]
    }
    #expect(throws: AppCredentialError.recoveryRequired) { try host.change(.agy, .use("work")) }
    let pending = try #require(try host.store.load()[.agy].pending)
    #expect(try host.store.snapshot(.agy, pending.slot) == secret("before"))
    keys.seed("newer")
    let next = cli.mocks.operations(cli.root)
    #expect(throws: AppCredentialError.conflict) { try next.change(.agy, .rollback) }
    #expect(try keys.read(agyItem) == secret("newer"))
    let record = try next.store.load()[.agy]
    #expect(record.pending == nil && record.observation == nil)
    #expect(record.original == pending.firstOriginal && record.previous == pending.nextPrevious)
    #expect(keys.state.withLock { $0.values.count == 4 })
    try cli.mocks.operations(cli.root).change(.agy, .rollback)
    #expect(try keys.read(agyItem) == secret("before"))
  }
}

@Test(arguments: [true, false])
func compensationPreservesReplacementBeforeVerification(initiallyEmpty: Bool) throws {
  try fixture { _, host, keys in
    keys.seed("target")
    try host.save(.agy, profile: "work")
    keys.seed(initiallyEmpty ? nil : "before")
    keys.state.withLock { $0.replaceAfterWrite = agyItem }
    #expect(throws: AppCredentialError.conflict) { try host.change(.agy, .use("work")) }
    #expect(try keys.read(agyItem) == secret("newer"))
    #expect(keys.state.withLock { $0.writes.filter { $0 == agyItem }.count == 1 })
    let record = try host.store.load()[.agy]
    #expect(record.pending == nil && record.observation == nil)
    if initiallyEmpty {
      #expect(record.original == nil && record.previous == nil)
      #expect(keys.state.withLock { $0.values.count == 2 })
    } else {
      #expect(keys.state.withLock { $0.values.count == 4 })
      try host.change(.agy, .rollback)
      #expect(try keys.read(agyItem) == secret("before"))
    }
  }
}

@Test(arguments: [AppChange.use("work"), .rollback, .restore])
func conflictKeepsOriginalAndLatestLogin(change: AppChange) throws {
  try fixture { cli, host, keys in
    keys.seed("target")
    try host.save(.agy, profile: "work")
    keys.seed("original")
    try host.change(.agy, .use("work"))
    let saved = try host.store.load()[.agy]
    keys.seed("before")
    keys.state.withLock { $0.replaceAfterWrite = agyItem }
    #expect(throws: AppCredentialError.conflict) { try host.change(.agy, change) }
    #expect(try keys.read(agyItem) == secret("newer"))
    let next = cli.mocks.operations(cli.root)
    let record = try next.store.load()[.agy]
    #expect(record.original == saved.original && record.previous != saved.previous)
    #expect(record.pending == nil && record.observation == nil)
    #expect(keys.state.withLock { $0.values.count == 4 })
    try next.change(.agy, .rollback)
    #expect(try keys.read(agyItem) == secret("before"))
    try next.change(.agy, .restore)
    #expect(try keys.read(agyItem) == secret("original"))
  }
}

@Test func failedConflictIndexWriteKeepsStagedBackupsRecoverable() throws {
  try fixture { cli, host, keys in
    keys.seed("target")
    try host.save(.agy, profile: "work")
    keys.seed("before")
    keys.state.withLock { $0.replaceAfterWrite = agyItem }
    cli.mocks.files.state.withLock {
      $0.writes = []
      $0.failures = [2]
    }
    #expect(throws: AppCredentialError.recoveryRequired) { try host.change(.agy, .use("work")) }
    let next = cli.mocks.operations(cli.root)
    let pending = try #require(try next.store.load()[.agy].pending)
    for slot in pending.slots {
      #expect(try next.store.snapshot(.agy, slot) == secret("before"))
    }
    #expect(throws: AppCredentialError.conflict) { try next.change(.agy, .rollback) }
    #expect(try keys.read(agyItem) == secret("newer"))
    try next.change(.agy, .restore)
    #expect(try keys.read(agyItem) == secret("before"))
  }
}

@Test func competingKeychainInsertSurvivesFailedSwitch() throws {
  try fixture { cli, host, keys in
    keys.seed(sentinel)
    try host.save(.agy, profile: "work")
    keys.seed(nil)
    keys.state.withLock { $0.competingInsert = agyItem }
    #expect(throws: AppCredentialError.conflict) { try host.change(.agy, .use("work")) }
    #expect(try keys.read(agyItem) == secret("competing"))
    let record = try host.store.load()[.agy]
    #expect(record.pending == nil && record.original == nil && record.previous == nil)
    #expect(record.lastApplied == nil)
    #expect(keys.state.withLock { $0.values.count == 2 && !$0.writes.contains(agyItem) })
  }
}

@Test(arguments: [true, false])
func pendingRollbackPreservesCompetingInsertAfterCleanupFailure(identical: Bool) throws {
  try fixture { cli, host, keys in
    keys.seed(identical ? "competing" : sentinel)
    try host.save(.agy, profile: "work")
    keys.seed(nil)
    keys.state.withLock { $0.competingInsert = agyItem }
    cli.mocks.files.state.withLock {
      $0.writes = []
      $0.failures = [2]
    }
    #expect(throws: AppCredentialError.recoveryRequired) { try host.change(.agy, .use("work")) }
    let pending = try #require(try host.store.load()[.agy].pending)
    #expect(pending.phase == .prepared)
    #expect(try host.store.snapshot(.agy, pending.slot) == nil)
    keys.state.withLock { $0.reads = [] }
    #expect(throws: AppCredentialError.conflict) { try host.change(.agy, .rollback) }
    #expect(keys.state.withLock { !$0.reads.contains(agyItem) })
    #expect(try keys.read(agyItem) == secret("competing"))
    #expect(try host.store.load()[.agy].pending == nil)
    #expect(keys.state.withLock { $0.values.count == 2 && !$0.writes.contains(agyItem) })
  }
}

@Test(arguments: [2, 3])
func pendingRollbackCanUndoItsOwnInsertion(failedIndexWrite: Int) throws {
  try fixture { cli, host, keys in
    keys.seed(sentinel)
    try host.save(.agy, profile: "work")
    keys.seed(nil)
    keys.state.withLock {
      $0.writes = []
      $0.failures = [5]
    }
    cli.mocks.files.state.withLock {
      $0.writes = []
      // Fail either the insertion marker or the final commit, then fail compensation.
      $0.failures = [failedIndexWrite]
    }
    #expect(throws: AppCredentialError.recoveryRequired) { try host.change(.agy, .use("work")) }
    #expect(try keys.read(agyItem) == secret(sentinel))
    #expect(try host.store.load()[.agy].pending?.phase == .inserted)
    try cli.mocks.operations(cli.root).change(.agy, .rollback)
    #expect(try keys.read(agyItem) == nil)
    #expect(try host.store.load()[.agy].pending == nil)
  }
}

@Test func failedRemovalLeavesReferencedSnapshotIntact() throws {
  try fixture { cli, host, keys in
    keys.seed(sentinel)
    try host.save(.agy, profile: "work")
    let slot = try #require(try host.store.load()[.agy].profiles["work"]?.slot)
    cli.mocks.files.state.withLock { $0.failures = [2] }
    #expect(throws: AppCredentialError.unavailable) { try host.remove(.agy, profile: "work") }
    #expect(try host.store.load()[.agy].profiles["work"]?.slot == slot)
    #expect(try host.store.snapshot(.agy, slot) == secret(sentinel))
  }
}

@Test func codexHomeMustResolveToDesktopHomeBeforeSwitching() throws {
  try fixture { cli, host, keys in
    let desktop = host.store.host.paths.codex
    let alias = cli.root.appendingPathComponent("alias")
    let other = cli.root.appendingPathComponent("other")
    for directory in [desktop, other] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: desktop)
    let file = desktop.appendingPathComponent("auth.json")
    let alternate = other.appendingPathComponent("auth.json")
    try AtomicFileStore().write(Data(sentinel.utf8), to: file)
    try AtomicFileStore().write(Data("outside".utf8), to: alternate)
    try cli.mocks.operations(cli.root, codexHome: desktop.path).save(.codex, profile: "work")
    try AtomicFileStore().write(Data("base".utf8), to: file)
    let mismatch = cli.mocks.operations(cli.root, codexHome: other.path)
    #expect(throws: AppCredentialError.differentHome) {
      try mismatch.save(.codex, profile: "other")
    }
    for change in [AppChange.use("work"), .rollback, .restore] {
      #expect(throws: AppCredentialError.differentHome) {
        try mismatch.change(.codex, change, reload: true)
      }
    }
    #expect(cli.mocks.apps.state.withLock { $0.events.isEmpty })
    #expect(try Data(contentsOf: file) == Data("base".utf8))
    #expect(try Data(contentsOf: alternate) == Data("outside".utf8))
    let match = cli.mocks.operations(cli.root, codexHome: alias.path)
    try match.change(.codex, .use("work"))
    #expect(try Data(contentsOf: file) == Data(sentinel.utf8))
    try FileManager.default.removeItem(at: file)
    try Data("cli_auth_credentials_store = 'keyring'".utf8).write(
      to: desktop.appendingPathComponent("config.toml"))
    let item = CodexAuthAdapter.item(home: try host.store.host.paths.checkedCodexHome())
    keys.seed(sentinel, item)
    #expect(try match.store.host.resolve(.codex) == .keychain(item))
  }
}

@Test func codexDetectsOnlyStructuralRootSettings() throws {
  let nested = "extra = [\n  [1],\n]\ncli_auth_credentials_store = \"ephemeral\""
  #expect(try CodexAuthAdapter.store(Data(nested.utf8)) == .ephemeral)
  try fixture { _, host, _ in
    let home = host.store.host.paths.codex
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try Data(nested.utf8).write(to: home.appendingPathComponent("config.toml"))
    #expect(throws: AppCredentialError.ephemeral) { try host.save(.codex, profile: "test") }
  }
  for prefix in [
    "# A Unicode separator stays in the comment \u{2028}[table]\r\nextra = 1",
    "extra = [ # ]\n [1], { token = '[#]', list = [2,3] },\n] # [table]",
    "instructions = \"\"\"\n[table]\ncli_auth_credentials_store = 'file'\n\"\"\"",
    "instructions = '''\n[[table]]\ncli_auth_credentials_store = \"keyring\"\n'''",
    "text = \"escaped \\\" # [table]\"",
    "nested . 'cli_auth_credentials_store' = 'file'",
    "\"cli_auth_credentials_store.other\" = 'file'",
  ] {
    let source = prefix + "\ncli_auth_credentials_store = 'auto' # trailing"
    #expect(try CodexAuthAdapter.store(Data(source.utf8)) == .auto)
  }
  for table in ["[profile]", "[[profile]]", "[profile.cli_auth_credentials_store]"] {
    let source = table + "\ncli_auth_credentials_store = 'ephemeral'"
    #expect(try CodexAuthAdapter.store(Data(source.utf8)) == .file)
  }
  for broken in [
    "extra = [\ncli_auth_credentials_store = 'ephemeral'\n]",
    "extra = [ [1],\n", "extra = [{]}", "x = 'open", "x = '''open",
    "cli_auth_credentials_store.mode = 'file'", "[cli_auth_credentials_store]",
    "cli_auth_credentials_store = 'file' extra", "['malformed'",
    "\"cli_auth\\u005fcredentials_store\" = 'auto'",
  ] {
    #expect(throws: AppCredentialError.ambiguous) { try CodexAuthAdapter.store(Data(broken.utf8)) }
  }
}

#if os(macOS)
  @Test func processOwnershipRequiresDesktopAncestry() {
    let bundle = URL(fileURLWithPath: "/Applications/ChatGPT.app", isDirectory: true)
    let helper = DesktopProcess(
      pid: 12, parent: 11, executable: bundle.path + "/Contents/Resources/codex")
    let owner = DesktopProcess(pid: 11, parent: 10, executable: "/bin/helper")
    let activity = DesktopProcess.activity(
      .codex, desktop: 10, bundle: bundle, processes: [helper, owner])
    #expect(activity.helpers && !activity.independent)
    #expect(
      DesktopProcess.activity(.codex, desktop: nil, bundle: bundle, processes: [helper]).independent
    )
    let server = DesktopProcess(pid: 13, parent: 10, executable: "/bin/codex", appServer: true)
    let owned = DesktopProcess.activity(.codex, desktop: 10, bundle: bundle, processes: [server])
    #expect(owned.helpers && !owned.independent)
    for path in [
      "/bin/claude", "/fixture/.local/share/claude/versions/1.2.3",
      "/modules/@anthropic-ai/claude-code/cli.js",
    ] {
      let process = DesktopProcess(pid: 20, parent: 1, executable: path)
      #expect(
        DesktopProcess.activity(.claude, desktop: 10, bundle: bundle, processes: [process])
          .independent)
    }
    for provider in ProviderID.allCases {
      let session = DesktopProcess(pid: 42, parent: 1, executable: "/bin/" + provider.rawValue)
      #expect(
        DesktopProcess.activity(provider, desktop: 10, bundle: bundle, processes: [session])
          .independent)
    }
  }

  @Test func keychainQueriesForbidInteractionAndSanitizeFailures() throws {
    let query = KeychainPolicy.query(agyItem)
    #expect(query[kSecUseAuthenticationUI] as? String == kSecUseAuthenticationUIFail as String)
    #expect(query[kSecAttrSynchronizable] as? Bool == false)
    #expect(throws: AppCredentialError.interaction) {
      try KeychainPolicy.check(errSecInteractionNotAllowed)
    }
    #expect(throws: AppCredentialError.conflict) { try KeychainPolicy.check(errSecDuplicateItem) }
    #expect(throws: AppCredentialError.unavailable) { try KeychainPolicy.check(errSecAuthFailed) }
  }

  @Test func nodeSessionDetectionUsesScriptAndWorkingDirectory() throws {
    let claude = "./node_modules/@anthropic-ai/claude-code/cli.js"
    let cwd = "/app/node_modules/@anthropic-ai/claude-code"
    for (arguments, expected) in [
      ([claude], ProviderID.claude),
      (["--dns-result-order", "ipv4first", claude], .claude),
      (
        [
          "--permission", "--allow-fs-read=./node_modules", "--allow-fs-read", "./config.js",
          claude,
        ],
        .claude
      ),
      (["--allow-fs-write", "claude", "--no-warnings", "./bin/codex.js"], .codex),
      (["--trace-warnings", "--report-directory", "./codex.js", "agy"], .agy),
      (["--watch", "--watch-path=./config.js", "--", "codex"], .codex),
      (["--no-warnings", claude, "--help"], .claude),
      (["-r", "preload.js", "./cli.js"], .claude),
      (["--require=preload.js", "--", "/bin/codex"], .codex),
      (["--import", "mod", "./node_modules/@openai/codex/bin/codex.js"], .codex),
      (["--loader", "mod", "./node_modules/@google/antigravity-cli/cli.js"], .agy),
      (["--no-warnings", "../bin/agy"], .agy),
    ] {
      let script = try #require(DesktopProcess.nodeScript(arguments))
      let provider = DesktopProcess.scriptProvider(script, cwd: cwd)
      #expect(provider == expected)
      let process = DesktopProcess(
        pid: 8, parent: 1, executable: "/bin/node", nodeProvider: provider)
      #expect(
        DesktopProcess.activity(expected, desktop: nil, bundle: nil, processes: [process])
          .independent)
    }
    for args in [
      ["--eval", claude], ["--print", claude], ["--require", claude, "server.js"],
      ["--dns-result-order", "ipv4first", "server.js", claude],
      ["--trace-warnings", "./worker", "codex"],
      ["--permission", "--allow-fs-read", claude, "./worker", "agy"],
      ["--watch", "./worker", "claude"], ["--trace-warnings", "-e", claude], ["-p", "codex"],
      ["--eval=codex", "claude"], ["--print=claude", "codex"],
      ["--no-warnings", "./app.js", claude], ["--", "worker", "agy"],
      ["./app.js", claude], ["--no-warnings", "./cli.js"], ["./claude-tool.js"],
      ["./node_modules/@anthropic-ai/claude-code-other/cli.js"], ["-r", "codex.js"],
      ["./node_modules/@anthropic-ai/claude-code/node_modules/other/cli.js"],
    ] {
      let provider = DesktopProcess.nodeScript(args).flatMap {
        DesktopProcess.scriptProvider($0, cwd: "/app")
      }
      #expect(provider == nil)
    }
  }

#endif

@Test func appStatusUsesOnlyMetadataAndDeletionIsIndependent() throws {
  try fixture { fixture, app, keys in
    let paths = try CredentialPaths(realHome: fixture.root)
    let cli = CredentialOperations(
      paths: paths, environment: [:], currentDirectory: fixture.root.path)
    _ = try app.status()
    _ = app.doctor()
    #expect(try CredentialPaths.itemInfo(paths.appRoot) == nil)
    try cli.login(
      provider: .agy, profile: "work",
      command: [
        "/bin/sh", "-ec",
        #"""
        umask 077
        /bin/mkdir "$GEMINI_HOME/antigravity-cli"
        echo fixture > "$GEMINI_HOME/antigravity-cli/antigravity-oauth-token"
        """#,
      ])
    keys.seed(sentinel)
    try app.save(.agy, profile: "work")
    let id = try #require(try app.list().first?.registrationID)
    keys.state.withLock { $0.reads = [] }
    let before = try Data(contentsOf: app.store.index)
    _ = try app.status()
    _ = app.doctor()
    #expect(keys.state.withLock { $0.reads.isEmpty })
    #expect(try Data(contentsOf: app.store.index) == before)
    #expect(!String(decoding: before, as: UTF8.self).contains(sentinel))
    let state = try Data(contentsOf: paths.state)
    try app.remove(.agy, profile: "work")
    #expect(try Data(contentsOf: paths.state) == state)
    try app.save(.agy, profile: "work")
    #expect(try app.list().first?.registrationID != id)
    try cli.remove(provider: .agy, profile: "work")
    #expect(try app.list().count == 1)
  }
}

@Test func reloadAndCleanupFailuresDescribeCommittedChanges() throws {
  try fixture { fixture, app, keys in
    keys.seed(sentinel)
    try app.save(.agy, profile: "work")
    keys.seed("base")
    fixture.mocks.apps.state.withLock {
      $0.activity.desktop = 42
      $0.failRelaunch = true
    }
    #expect(throws: AppCredentialError.running) { try app.change(.agy, .use("work")) }
    #expect(throws: AppCredentialError.appliedRelaunchFailed) {
      try app.change(.agy, .use("work"), reload: true)
    }
    #expect(try keys.read(agyItem) == secret(sentinel))
    try app.change(.agy, .rollback)
    #expect(try keys.read(agyItem) == secret("base"))
    keys.state.withLock { $0.failures = [$0.writes.count + 1] }
    #expect(throws: AppCredentialError.cleanupFailed) { try app.remove(.agy, profile: "work") }
    #expect(try app.list().isEmpty)
  }
}

#if os(Linux)
  @Test func appCapabilityIsExplicitlyUnsupported() {
    #expect(throws: AppCredentialError.unsupported) { try AppCredentialOperations.live() }
  }
#endif

@Test func appIndexOmitsNativeUsernameAndUntrustedHint() throws {
  try fixture { _, app, keys in
    keys.seed("base", claudeItem)
    try app.save(.claude, profile: "personal", hint: sentinel)
    let state = try String(contentsOf: app.store.index, encoding: .utf8)
    #expect(!state.contains(claudeItem.account))
    #expect(!state.contains(sentinel))
    #expect(try app.list(provider: .claude).first?.active == true)
  }
}
