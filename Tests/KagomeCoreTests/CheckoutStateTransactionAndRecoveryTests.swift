import Foundation
import StateTestSupport
import Testing

@testable import KagomeCore

@Suite("Checkout state admission")
struct CheckoutStateTransactionAndRecoveryTests {
  @Test func checkoutJSONStructure() throws {
    var state = CheckoutState(appliedLedger: ResolvedLedger())
    let ledger = String(decoding: try JSONEncoder().encode(state.appliedLedger), as: UTF8.self)
    func legacy(version: String) -> Data {
      Data(#"{"version":\#(version),"appliedLedger":\#(ledger),"driftedOrphans":[]}"#.utf8)
    }
    #expect(try CheckoutState.decode(state.encoded()) == state)
    #expect(throws: (any Error).self) { try CheckoutState.decode(legacy(version: "1")) }
    #expect(throws: (any Error).self) { try CheckoutState.decode(legacy(version: "true")) }
    state.vendorPlugins = [
      .init(
        agent: .codex, id: "example@team", enabled: false, previous: true,
        owners: [.personal, .repository])
    ]
    #expect(try CheckoutState.decode(state.encoded()) == state)
  }

  @Test(arguments: ["{", "{}", "null", "[]"])
  func malformedInstalledStateIsNotTreatedAsLegacy(_ text: String) throws {
    let root = try FixtureDirectory.path(prefix: "checkout-state-")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = StateStore(scope: .project, environment: RuntimeEnvironment(projectDirectory: root))
    try FileManager.default.createDirectory(
      at: store.cacheDirectory, withIntermediateDirectories: true)
    let bytes = Data(text.utf8)
    try bytes.write(to: store.installedStateURL)

    #expect(throws: (any Error).self) { try store.readCheckoutState() }
    #expect(try Data(contentsOf: store.installedStateURL) == bytes)
  }

  @Test func missingWorktreeReservationReleasesUnreferencedArchive() throws {
    let candidate = try FixtureDirectory.path(prefix: "recovery-worktree-")
    try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
    let root = candidate.resolvingSymlinksInPath()
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.appendingPathComponent("home")
    let project = root.appendingPathComponent("project")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let environment = RuntimeEnvironment(projectDirectory: project, homeDirectory: home)
    let store = StateStore(scope: .project, environment: environment)
    let recovery = PrivateSourceRecovery(environment: environment)
    let directory = PrivateSourceRecovery.root(environment: environment)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    let key = String(repeating: "a", count: 64)
    let archive = directory.appendingPathComponent(key)
    try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: false)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: archive.path)
    let missing = root.appendingPathComponent("removed-worktree")
    let statePath = missing.appendingPathComponent(".agents/.facet").path
    let name = "scope-" + FileHash.sha256Hex(data: Data(statePath.utf8))
    let reservation = directory.appendingPathComponent(name)
    let bytes = try JSONSerialization.data(withJSONObject: [
      "version": 2, "statePath": statePath, "livenessPath": missing.path, "keys": [key],
    ])
    try bytes.write(to: reservation)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: reservation.path)

    try recovery.withPublication(
      store: store, previous: [], next: [], captures: nil, policy: EffectiveSourcePolicy(),
      offline: true, checkpoint: { _ in }, {})
    #expect(!FileManager.default.fileExists(atPath: reservation.path))
    #expect(!FileManager.default.fileExists(atPath: archive.path))
  }

  @Test(arguments: ["hash", "file-mode", "directory-mode", "missing-parent", "symlink-parent"])
  func uncertainOrInvalidRecoveryReservationsArePreserved(_ scenario: String) throws {
    let candidate = try FixtureDirectory.path(prefix: "recovery-boundary-")
    try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: candidate) }
    let physical = try #require(PathSafety.realPath(candidate.path))
    let root = URL(fileURLWithPath: physical, isDirectory: true)
    let home = root.appendingPathComponent("home")
    let project = root.appendingPathComponent("project")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let environment = RuntimeEnvironment(projectDirectory: project, homeDirectory: home)
    let store = StateStore(scope: .project, environment: environment)
    let directory = PrivateSourceRecovery.root(environment: environment)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    let key = String(repeating: "a", count: 64)
    let archive = directory.appendingPathComponent(key)
    try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: false)
    try FileManager.default.setAttributes(
      [.posixPermissions: scenario == "directory-mode" ? 0o755 : 0o700], ofItemAtPath: archive.path)
    var live = root.appendingPathComponent("missing-parent/worktree")
    if scenario == "symlink-parent" {
      let real = root.appendingPathComponent("real")
      try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false)
      let link = root.appendingPathComponent("alias")
      try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
      live = link.appendingPathComponent("worktree")
    }
    if scenario == "directory-mode" {
      live = root.appendingPathComponent("missing-worktree")
    }
    let statePath = live.appendingPathComponent(".agents/.facet").path
    let hash =
      scenario == "hash"
      ? String(repeating: "b", count: 64)
      : FileHash.sha256Hex(data: Data(statePath.utf8))
    let reservation = directory.appendingPathComponent("scope-" + hash)
    let bytes = try JSONSerialization.data(withJSONObject: [
      "version": 2, "statePath": statePath, "livenessPath": live.path, "keys": [key],
    ])
    try bytes.write(to: reservation)
    try FileManager.default.setAttributes(
      [.posixPermissions: scenario == "file-mode" ? 0o644 : 0o600], ofItemAtPath: reservation.path)
    let recovery = PrivateSourceRecovery(environment: environment)
    if ["hash", "file-mode", "directory-mode"].contains(scenario) {
      #expect(throws: (any Error).self) {
        try recovery.withPublication(
          store: store, previous: [], next: [], captures: nil, policy: EffectiveSourcePolicy(),
          offline: true, checkpoint: { _ in }, {})
      }
    } else {
      try recovery.withPublication(
        store: store, previous: [], next: [], captures: nil, policy: EffectiveSourcePolicy(),
        offline: true, checkpoint: { _ in }, {})
    }
    #expect(try Data(contentsOf: reservation) == bytes)
    #expect(FileManager.default.fileExists(atPath: archive.path))
  }

  @Test func stateOnlyAdoptionAndUnchangedDeferredStatePreserveInode() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = StateStore(scope: .project, environment: RuntimeEnvironment(projectDirectory: root))
    try FileManager.default.createDirectory(
      at: store.cacheDirectory, withIntermediateDirectories: true)
    let state = CheckoutState(appliedLedger: ResolvedLedger())
    let first = FileTransaction(store: store)
    try first.stageCheckoutState(state, expecting: TargetPrecondition(store.installedStateURL))
    try first.commit()
    #expect(try store.readCheckoutState() == state)
    let original = try TargetPrecondition(store.installedStateURL)
    let inode = try #require(
      FileManager.default.attributesOfItem(atPath: store.installedStateURL.path)[.systemFileNumber]
        as? NSNumber)
    let second = FileTransaction(store: store)
    try second.stageCheckoutState(expecting: original) { nil }
    try second.commit()
    #expect(try store.readCheckoutState() == state)
    #expect(
      try FileManager.default.attributesOfItem(atPath: store.installedStateURL.path)[
        .systemFileNumber] as? NSNumber == inode)
  }

  @Test func changedSymlinkCannotDeleteReplacementUserDirectory() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = StateStore(scope: .project, environment: RuntimeEnvironment(projectDirectory: root))
    let target = try store.skillInstallationTarget(for: .codex, named: "stale")
    try FileManager.default.createDirectory(
      at: target.url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let outside = root.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(at: target.url, withDestinationURL: outside)
    let evidence = try TargetPrecondition(target.url)
    let transaction = FileTransaction(store: store)
    try transaction.deleteSkill(target, expecting: evidence)
    try FileManager.default.removeItem(at: target.url)
    try FileManager.default.createDirectory(at: target.url, withIntermediateDirectories: false)
    let userFile = target.url.appendingPathComponent("user.txt")
    let contents = Data("user data\n".utf8)
    try contents.write(to: userFile)
    #expect(throws: (any Error).self) { try transaction.commit() }
    #expect(try Data(contentsOf: userFile) == contents)
  }

  @Test func bareArrayReservationStopsPruning() throws {
    let candidate = try FixtureDirectory.path(prefix: "mixed-reservations-")
    try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: candidate) }
    let root = URL(fileURLWithPath: try #require(PathSafety.realPath(candidate.path)))
    let home = root.appendingPathComponent("home")
    let project = root.appendingPathComponent("project")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let environment = RuntimeEnvironment(projectDirectory: project, homeDirectory: home)
    let store = StateStore(scope: .project, environment: environment)
    let directory = PrivateSourceRecovery.root(environment: environment)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    let legacyKey = String(repeating: "a", count: 64)
    let expiredKey = String(repeating: "b", count: 64)
    for key in [legacyKey, expiredKey] {
      let archive = directory.appendingPathComponent(key)
      try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: false)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: archive.path)
    }
    let legacy = directory.appendingPathComponent("scope-" + String(repeating: "c", count: 64))
    let legacyBytes = try JSONSerialization.data(withJSONObject: [legacyKey])
    try legacyBytes.write(to: legacy)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: legacy.path)
    let live = root.appendingPathComponent("removed-worktree")
    let statePath = live.appendingPathComponent(".agents/.facet").path
    let expired = directory.appendingPathComponent(
      "scope-" + FileHash.sha256Hex(data: Data(statePath.utf8)))
    try JSONSerialization.data(withJSONObject: [
      "version": 2, "statePath": statePath, "livenessPath": live.path, "keys": [expiredKey],
    ]).write(to: expired)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: expired.path)
    #expect(throws: (any Error).self) {
      try PrivateSourceRecovery(environment: environment).withPublication(
        store: store, previous: [], next: [], captures: nil, policy: EffectiveSourcePolicy(),
        offline: true, checkpoint: { _ in }, {})
    }
    #expect(try Data(contentsOf: legacy) == legacyBytes)
    #expect(
      FileManager.default.fileExists(atPath: directory.appendingPathComponent(legacyKey).path))
    #expect(FileManager.default.fileExists(atPath: expired.path))
    #expect(
      FileManager.default.fileExists(atPath: directory.appendingPathComponent(expiredKey).path))
  }

  @Test func removedGitWorktreeReclaimsItsRecoveryReservation() throws {
    let candidate = try FixtureDirectory.path(prefix: "git-recovery-")
    try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: candidate) }
    let root = URL(fileURLWithPath: try #require(PathSafety.realPath(candidate.path)))
    let home = root.appendingPathComponent("home")
    let repo = root.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
    _ = try ProcessRunner.run(
      "/usr/bin/env",
      arguments: [
        "git", "-c", "gc.auto=0", "-c", "maintenance.auto=false", "init", "-b", "master", repo.path,
      ])
    _ = try FixtureGit.run(repo, ["config", "gc.auto", "0"])
    _ = try FixtureGit.run(repo, ["config", "maintenance.auto", "false"])
    _ = try FixtureGit.run(repo, ["config", "user.name", "Fixture"])
    _ = try FixtureGit.run(repo, ["config", "user.email", "fixture@example.invalid"])
    try Data("fixture".utf8).write(to: repo.appendingPathComponent("file"))
    _ = try FixtureGit.run(repo, ["add", "file"])
    _ = try FixtureGit.run(repo, ["commit", "-m", "initial"])
    let worktree = root.appendingPathComponent("worktree")
    _ = try FixtureGit.run(repo, ["worktree", "add", "-b", "linked", worktree.path])
    try FileManager.default.createDirectory(
      at: worktree.appendingPathComponent(".agents/.facet"), withIntermediateDirectories: true)
    let physical = try #require(PathSafety.realPath(worktree.path))
    let statePath = physical + "/.agents/.facet"
    let environment = RuntimeEnvironment(projectDirectory: repo, homeDirectory: home)
    let store = StateStore(scope: .project, environment: environment)
    let directory = PrivateSourceRecovery.root(environment: environment)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    let key = String(repeating: "a", count: 64)
    let archive = directory.appendingPathComponent(key)
    try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: false)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: archive.path)
    let reservation = directory.appendingPathComponent(
      "scope-" + FileHash.sha256Hex(data: Data(statePath.utf8)))
    try JSONSerialization.data(withJSONObject: [
      "version": 2, "statePath": statePath, "livenessPath": physical, "keys": [key],
    ]).write(to: reservation)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: reservation.path)
    _ = try FixtureGit.run(repo, ["worktree", "remove", "--force", worktree.path])
    #expect(!FileManager.default.fileExists(atPath: worktree.path))
    try PrivateSourceRecovery(environment: environment).withPublication(
      store: store, previous: [], next: [], captures: nil, policy: EffectiveSourcePolicy(),
      offline: true, checkpoint: { _ in }, {})
    #expect(!FileManager.default.fileExists(atPath: reservation.path))
    #expect(!FileManager.default.fileExists(atPath: archive.path))
  }

  @Test(arguments: ["directory", "symlink", "replaced-state", "concurrent-file"])
  func coldStateAdmissionPreservesCheckoutPreconditions(_ scenario: String) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = StateStore(scope: .project, environment: RuntimeEnvironment(projectDirectory: root))
    let manager = FileManager.default
    try manager.createDirectory(at: store.stateDirectory, withIntermediateDirectories: true)
    let baseline = try StatePrecondition(store: store)
    let state = CheckoutState(appliedLedger: ResolvedLedger())
    let transaction = FileTransaction(store: store)
    transaction.requireUnchanged(since: baseline)
    try transaction.stageCheckoutState(
      state, expecting: baseline.evidence(for: store.installedStateURL))

    if scenario == "replaced-state" {
      try manager.moveItem(at: store.stateDirectory, to: root.appendingPathComponent("original"))
      try manager.createDirectory(at: store.stateDirectory, withIntermediateDirectories: true)
    }
    if scenario == "symlink" {
      let other = root.appendingPathComponent("other")
      try manager.createDirectory(at: other, withIntermediateDirectories: false)
      try manager.moveItem(at: store.stateDirectory, to: root.appendingPathComponent("moved"))
      try manager.createSymbolicLink(at: store.stateDirectory, withDestinationURL: other)
    } else {
      try manager.createDirectory(at: store.cacheDirectory, withIntermediateDirectories: false)
    }
    if scenario == "directory" {
      try baseline.validate()
      try transaction.commit()
      #expect(try store.readCheckoutState() == state)
    } else {
      let concurrent = Data("concurrent".utf8)
      if scenario == "concurrent-file" { try concurrent.write(to: store.installedStateURL) }
      #expect(throws: (any Error).self) { try transaction.commit() }
      if scenario == "concurrent-file" {
        #expect(try Data(contentsOf: store.installedStateURL) == concurrent)
      } else {
        #expect(!manager.fileExists(atPath: store.installedStateURL.path))
      }
    }
  }

  @Test func checkoutStateRejectsReplacementOfItsStateParent() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = StateStore(scope: .project, environment: RuntimeEnvironment(projectDirectory: root))
    try FileManager.default.createDirectory(
      at: store.stateDirectory, withIntermediateDirectories: true)
    let state = CheckoutState(appliedLedger: ResolvedLedger())
    try state.encoded().write(to: store.installedStateURL)
    let evidence = try TargetPrecondition(store.installedStateURL)
    let transaction = FileTransaction(store: store)
    try transaction.stageCheckoutState(state, expecting: evidence)
    let displaced = root.appendingPathComponent("old-state")
    try FileManager.default.moveItem(at: store.stateDirectory, to: displaced)
    try FileManager.default.createDirectory(
      at: store.stateDirectory, withIntermediateDirectories: false)
    let userFile = store.stateDirectory.appendingPathComponent("user")
    let userBytes = Data("user data".utf8)
    try userBytes.write(to: userFile)
    #expect(throws: (any Error).self) { try transaction.commit() }
    #expect(try Data(contentsOf: userFile) == userBytes)
    #expect(
      try Data(contentsOf: displaced.appendingPathComponent("installed.json")) == state.encoded())
  }

  @Test func interruptedPruneAndDeferredCheckoutStateRecoverTogether() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = StateStore(scope: .project, environment: RuntimeEnvironment(projectDirectory: root))
    let pin = SourceCache(store: store).materializedURL(
      sourceID: "local:/fixture", revision: String(repeating: "a", count: 40))
    try FileManager.default.createDirectory(at: pin, withIntermediateDirectories: true)
    try Data("retired".utf8).write(to: pin.appendingPathComponent("file"))
    let initial = CheckoutState(appliedLedger: ResolvedLedger())
    try initial.encoded().write(to: store.installedStateURL)
    let next = CheckoutState(
      appliedLedger: ResolvedLedger(),
      driftedOrphans: [
        .init(
          path: root.appendingPathComponent("user").path, kind: .wholeFile,
          component: "command", name: "user", reason: "edited")
      ])
    let displaced = store.stateDirectory.appendingPathComponent("displaced-deployment")
    var reached = false
    try store.withLock {
      let transaction = FileTransaction(store: store) { point in
        if point == TransactionCheckpoint.persisted(.committed, .terminal, .renamed).name {
          reached = true
          try FileManager.default.moveItem(at: store.deploymentDirectory, to: displaced)
          throw CoreError.invalidState("injected interrupted cleanup")
        }
      }
      try transaction.delete(pin, expecting: TargetPrecondition(materializedPin: pin, store: store))
      try transaction.stageCheckoutState(expecting: TargetPrecondition(store.installedStateURL)) {
        try next.encoded()
      }
      #expect(throws: CoreError.invalidState("injected interrupted cleanup")) {
        try transaction.commit()
      }
      #expect(reached)
      #expect(
        FileManager.default.fileExists(
          atPath: store.stateDirectory.appendingPathComponent("transaction.json").path))
      try FileManager.default.moveItem(at: displaced, to: store.deploymentDirectory)
      #expect(try FileTransaction.recover(store: store))
      #expect(!FileManager.default.fileExists(atPath: pin.path))
      #expect(try store.readCheckoutState() == next)
      #expect(
        !FileManager.default.fileExists(
          atPath: store.stateDirectory.appendingPathComponent("transaction.json").path))
    }
  }

  @Test func checkoutLedgerAdmitsOnlyItsRecordedHistoricalSkillName() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = StateStore(scope: .project, environment: RuntimeEnvironment(projectDirectory: root))
    let name = "Historical Name"
    #expect(PathSafety.sanitizeName(name) != name)
    #expect(throws: (any Error).self) {
      try store.skillInstallationTarget(for: .codex, named: name)
    }
    let rootKey = AgentRegistry.skillRootKey(for: .codex, scope: .project)
    let hash = "sha256:" + String(repeating: "a", count: 64)
    var ledger = ResolvedLedger()
    ledger.sources["root"] = .init(kind: .local, revision: "live")
    ledger.components["skill"] = .init(
      declaringSource: "root", source: "root", root: ".", kind: "skills", name: "historical",
      payload: .init(), conditions: [], recipients: [.codex], chatGPT: false, resources: [])
    ledger.deployments = [
      .init(
        id: "deployment", target: .init(kind: .registered, root: rootKey, path: name),
        route: "agents/skill", owners: ["skill"], recipients: [.codex], ownership: .generated,
        expectedHash: hash, created: false)
    ]
    ledger.lowerings = [
      .init(
        id: "lowering", format: "agents/skill", inputs: ["skill"], resources: [],
        deployments: ["deployment"], layout: .init(), platform: "macos", artifacts: [])
    ]
    try ledger.validate()
    try FileManager.default.createDirectory(
      at: store.cacheDirectory, withIntermediateDirectories: true)
    try CheckoutState(appliedLedger: ledger).encoded().write(to: store.installedStateURL)
    #expect(
      try store.skillInstallationTarget(for: .codex, named: name).url.lastPathComponent == name)
    #expect(throws: (any Error).self) {
      try store.skillInstallationTarget(for: .codex, named: "Other Historical Name")
    }
  }

}
