import Foundation
import KagomeManifest
import StateTestSupport
import Testing

@testable import KagomeCore

@Suite("Transaction I/O cost", .functionalFileSystem)
struct TransactionCostTests {
  enum SharedMetadataDrift: CaseIterable {
    case siblingReplacement, siblingRemoval, siblingPermissions, baseReplacement
  }

  @Test(arguments: SharedMetadataDrift.allCases)
  func sharedMetadataValidationRejectsDriftBetweenPasses(_ drift: SharedMetadataDrift) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let loader = root.appendingPathComponent("generated-claude")
    let store = StateStore(
      scope: .user,
      environment: RuntimeEnvironment(
        projectDirectory: root, homeDirectory: root,
        environment: ["CLAUDE_CONFIG_DIR": loader.path]))
    let resources = try ["first", "second"].map { name in
      let route = try NativeTargetRoute.named(.claudeSkillPlugin, scope: .user, name: name)
      return try SharedResource(store: store, route: route, create: true)
    }
    try SharedResource.validateAll(resources)
    let sibling = try #require(resources[1].metadata).url
    defer {
      if drift == .siblingPermissions {
        try? FileManager.default.setAttributes(
          [.posixPermissions: 0o700], ofItemAtPath: sibling.path)
      }
    }
    let displaced = root.appendingPathComponent("displaced")
    switch drift {
    case .siblingReplacement, .siblingRemoval:
      try FileManager.default.moveItem(at: sibling, to: displaced)
      if drift == .siblingReplacement {
        try FileManager.default.createDirectory(
          at: sibling, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      }
    case .siblingPermissions:
      try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: sibling.path)
    case .baseReplacement:
      let base = sibling.deletingLastPathComponent()
      try FileManager.default.moveItem(at: base, to: displaced)
      try FileManager.default.createDirectory(
        at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      for resource in resources {
        let metadata = try #require(resource.metadata)
        try FileManager.default.moveItem(
          at: displaced.appendingPathComponent(metadata.url.lastPathComponent), to: metadata.url)
      }
    }
    if drift != .baseReplacement { try SharedResource.validateAll([resources[0]]) }
    #expect(throws: CoreError.self) { try SharedResource.validateAll(resources) }
  }

  @Test func mixedInstallationBatchKeepsEachTargetUnderItsRegisteredRoot() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let home = root.appendingPathComponent("home")
    let loader = root.appendingPathComponent("claude")
    let physical = root.appendingPathComponent("physical-claude")
    try FileManager.default.createDirectory(at: physical, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: loader, withDestinationURL: physical)
    let source = root.appendingPathComponent("source")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    let bytes = Data("generated skill\n".utf8)
    try bytes.write(to: source.appendingPathComponent("SKILL.md"))
    let store = StateStore(
      scope: .user,
      environment: RuntimeEnvironment(
        projectDirectory: root, homeDirectory: home,
        environment: ["CLAUDE_CONFIG_DIR": loader.path]))
    try store.save(declaration: Declaration(), resolved: ResolvedState())
    let agents =
      Array(repeating: AgentID.codex, count: 16)
      + Array(repeating: AgentID.claudeCode, count: 8)
    let targets = try agents.enumerated().map {
      try store.skillInstallationTarget(for: $0.element, named: "generated-\($0.offset)")
    }
    try store.withLock(installations: targets) {
      let transaction = FileTransaction(store: store)
      for target in targets { try transaction.replaceSkill(target, with: .link(source)) }
      try transaction.commit()
    }
    for target in targets {
      let installed = try #require(try FileSnapshot.read(at: target.url))
      #expect(installed.isSymbolicLink)
      #expect(try Data(contentsOf: target.url.appendingPathComponent("SKILL.md")) == bytes)
      let expected =
        target.agent == .claudeCode
        ? physical.appendingPathComponent("skills") : home.appendingPathComponent(".codex/skills")
      #expect(target.url.deletingLastPathComponent().path == expected.path)
    }
    #expect(
      !FileManager.default.fileExists(
        atPath: store.stateDirectory.appendingPathComponent("transaction.json").path))
  }

  @Test func coincidentInstallationParentsRetainBothLoaderChecks() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let original = root.appendingPathComponent(".agents")
    let redirected = root.appendingPathComponent("redirected")
    let alias = root.appendingPathComponent(".claude")
    for parent in [original, redirected] {
      try FileManager.default.createDirectory(
        at: parent.appendingPathComponent("skills"), withIntermediateDirectories: true)
    }
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: original)
    let source = root.appendingPathComponent("source")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    try Data("generated skill\n".utf8).write(to: source.appendingPathComponent("SKILL.md"))
    let store = StateStore(
      scope: .project,
      environment: RuntimeEnvironment(
        projectDirectory: root, homeDirectory: root.appendingPathComponent("home"), environment: [:]
      ))
    try store.save(declaration: Declaration(), resolved: ResolvedState())
    let codex = try store.skillInstallationTarget(for: .codex, named: "codex-skill")
    let claude = try store.skillInstallationTarget(for: .claudeCode, named: "claude-skill")
    #expect(try #require(codex.parentIdentity) == claude.parentIdentity)
    var moved = false
    #expect(throws: CoreError.self) {
      try store.withLock(installations: [codex, claude]) {
        let transaction = FileTransaction(store: store) { point in
          if point == TransactionCheckpoint.phase(.preparing).name {
            try FileManager.default.removeItem(at: alias)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: redirected)
            moved = true
          }
        }
        try transaction.replaceSkill(codex, with: .link(source))
        try transaction.replaceSkill(claude, with: .link(source))
        try transaction.commit()
      }
    }
    #expect(moved)
    for parent in [original, redirected] {
      for target in [codex, claude] {
        let url = parent.appendingPathComponent("skills").appendingPathComponent(target.name)
        #expect(try FileSnapshot.read(at: url) == nil)
      }
    }
    let journal = store.stateDirectory.appendingPathComponent("transaction.json")
    #expect(FileManager.default.fileExists(atPath: journal.path))
    try FileManager.default.removeItem(at: alias)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: original)
    #expect(throws: CoreError.transactionRecovered(store.stateDirectory.path)) {
      try store.withLock {}
    }
    #expect(!FileManager.default.fileExists(atPath: journal.path))
    for parent in [original, redirected] {
      #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path + "/skills").isEmpty)
    }
  }

  @Test func containersOnOneDeviceShareOneProbe() throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let store = StateStore(
      scope: .project,
      environment: RuntimeEnvironment(projectDirectory: root, homeDirectory: root, environment: [:])
    )
    try store.save(declaration: Declaration(), resolved: ResolvedState())
    var steps: [String] = []
    try store.withLock {
      let transaction = FileTransaction(store: store) { steps.append($0) }
      try transaction.replace(
        store.installedStateURL, with: .data(Data("after".utf8)))
      try transaction.replace(
        store.declarationURL, with: .data(manifestText("defaultAgents: [\"codex\"]\n")))
      try transaction.commit()
    }
    #expect(steps.contains(TransactionCheckpoint.containerCreated(1).name))
    #expect(steps.contains(TransactionCheckpoint.probe(0, .verified).name))
    #expect(!steps.contains(TransactionCheckpoint.probe(1, .firstCreated).name))
  }
}
