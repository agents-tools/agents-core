import Foundation
import KagomeCore
import KagomeSkills
import KagomeUpdates
import StateTestSupport
import Testing

@Suite("User skill isolation", .functionalFileSystem)
struct UserSkillIsolationTests {
  @Test(arguments: [false, true])
  func installsEveryHostInItsPrivateRoot(_ useOverrides: Bool) throws {
    let fixture = try SkillFixture()
    try fixture.skill("demo", body: "private skill")
    var environment = fixture.environment
    let home = environment.homeDirectory
    let codexHome = home.appendingPathComponent(useOverrides ? "custom-codex" : ".codex")
    let claudeHome = home.appendingPathComponent(useOverrides ? "custom-claude" : ".claude")
    let xdgConfig = home.appendingPathComponent(useOverrides ? "custom-config" : ".config")
    if useOverrides {
      environment.environment["CODEX_HOME"] = codexHome.path
      environment.environment["CLAUDE_CONFIG_DIR"] = claudeHome.path
      environment.environment["XDG_CONFIG_HOME"] = xdgConfig.path
    }
    let expected: [AgentID: URL] = [
      .codex: codexHome.appendingPathComponent("skills/demo"),
      .claudeCode: claudeHome.appendingPathComponent("skills/demo"),
      .cursor: home.appendingPathComponent(".cursor/skills/demo"),
      .geminiCLI: home.appendingPathComponent(".gemini/skills/demo"),
      .opencode: xdgConfig.appendingPathComponent("opencode/skills/demo"),
      .antigravity: home.appendingPathComponent(".gemini/config/skills/demo"),
    ]
    _ = try SkillOperations.add(
      AddOptions(
        source: fixture.repo.path, agents: AgentID.allCases, scope: .user, mode: .edit, all: true,
        environment: environment))
    let ledger = try StateStore(scope: .user, environment: environment).loadLedger()
    let deployments = ledger.deployments.filter { $0.route == "agents/skill" }
    #expect(deployments.count == AgentID.allCases.count)
    for agent in AgentID.allCases {
      let target = try #require(expected[agent])
      #expect(try fixture.body(target).contains("private skill"))
      let deployment = try #require(deployments.first { $0.recipients == [agent] })
      #expect(deployment.target.root == "skills-" + agent.rawValue)
      #expect(deployment.target.path == "demo")
    }
    #expect(
      !FileManager.default.fileExists(atPath: home.appendingPathComponent(".agents/skills").path))
    if useOverrides {
      for path in [".codex/skills", ".claude/skills", ".config/opencode/skills"] {
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(path).path))
      }
    }
  }

  @Test(arguments: [AgentID.cursor, .geminiCLI, .opencode])
  func privateInstallsAreVisibleOnlyToTheirRecipient(_ agent: AgentID) throws {
    let fixture = try SkillFixture()
    try fixture.skill("demo", body: "private skill")
    let environment = fixture.environment
    _ = try SkillOperations.add(
      AddOptions(
        source: fixture.repo.path, agents: [agent], scope: .user, mode: .edit, all: true,
        environment: environment))
    for reader in AgentID.allCases {
      let names = try SkillOperations.listInstalled(
        scope: .user, agents: [reader], environment: environment
      ).map(\.name)
      #expect(names == (reader == agent ? ["demo"] : []))
    }
  }

  @Test(arguments: [false, true])
  func rejectsCodexInstallsIntoAnAliasedCursorRoot(_ useSymlink: Bool) throws {
    let fixture = try SkillFixture()
    try fixture.skill("demo", body: "private skill")
    var environment = fixture.environment
    let home = environment.homeDirectory
    let cursor = home.appendingPathComponent(".cursor/skills")
    try FileManager.default.createDirectory(at: cursor, withIntermediateDirectories: true)
    if useSymlink {
      let codex = home.appendingPathComponent(".codex/skills")
      try FileManager.default.createDirectory(
        at: codex.deletingLastPathComponent(), withIntermediateDirectories: true)
      try FileManager.default.createSymbolicLink(at: codex, withDestinationURL: cursor)
    } else {
      environment.environment["CODEX_HOME"] = cursor.deletingLastPathComponent().path
    }

    #expect(
      throws: CoreError.unsafePath(
        "user skill installation aliases another host's skills directory")
    ) {
      try SkillOperations.add(
        AddOptions(
          source: fixture.repo.path, agents: [.codex], scope: .user, mode: .edit, all: true,
          environment: environment))
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: cursor.path).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: fixture.store(.user).resolvedURL.path))
  }

  @Test func readsManagedSkillsAtAnAliasedSharedRootAndRejectsRemoval() throws {
    let fixture = try SkillFixture()
    try fixture.skill("demo", body: "shared skill")
    _ = try fixture.add(mode: .edit, scope: .user)
    var environment = fixture.environment
    let state = fixture.store(.user)
    let shared = state.authoredDirectory.appendingPathComponent("skills")
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    let target = shared.appendingPathComponent("demo")
    try FileManager.default.moveItem(at: fixture.target("demo", scope: .user), to: target)
    environment.environment["CODEX_HOME"] = state.authoredDirectory.path
    let before = try Data(contentsOf: state.resolvedURL)

    for (agent, status) in [
      (AgentID.codex, InstalledSkillStatus.editLinked), (.cursor, .installedOnly),
    ] {
      let skills = try SkillOperations.listInstalled(
        scope: .user, agents: [agent], environment: environment)
      #expect(skills.map(\.name) == ["demo"])
      #expect(skills.map(\.status) == [status])
      _ = try SkillOperations.doctor(scope: .user, agents: [agent], environment: environment)
    }
    #expect(
      throws: CoreError.unsafePath("user skill installation aliases the shared skills directory")
    ) {
      try SkillOperations.remove(
        skillNames: ["demo"], scope: .user, agents: [.codex], environment: environment)
    }
    #expect(try fixture.body(target).contains("shared skill"))
    #expect(try Data(contentsOf: state.resolvedURL) == before)
  }

  @Test func reportsSharedSkillsOnceWithHostAttributionAndFiltering() throws {
    let fixture = try SkillFixture()
    try fixture.skill("demo", body: "visible skill")
    try fixture.skill("shared-only", body: "shared skill")
    let environment = fixture.environment
    let home = environment.homeDirectory
    let shared = home.appendingPathComponent(".agents/skills")
    let files = FileManager.default
    let source = fixture.repo.appendingPathComponent("skills/demo")
    try files.createDirectory(at: shared, withIntermediateDirectories: true)
    var ownerPaths: [String: (agent: AgentID, target: String)] = [:]
    for agent in AgentID.allCases.reversed() {
      let root = AgentRegistry.userSkillsDirectory(for: agent, environment: environment)
      try files.createDirectory(at: root, withIntermediateDirectories: true)
      let target = root.appendingPathComponent("demo")
      try files.copyItem(at: source, to: target)
      try files.createSymbolicLink(
        atPath: shared.appendingPathComponent(agent.rawValue).path,
        withDestinationPath: PathSafety.relativePath(target.path, to: shared.path))
      ownerPaths[agent.rawValue] = (agent, target.path)
    }
    let alias = home.appendingPathComponent("claude-alias")
    let claudeTarget = try #require(ownerPaths[AgentID.claudeCode.rawValue]?.target)
    try files.createSymbolicLink(atPath: alias.path, withDestinationPath: claudeTarget)
    try files.createSymbolicLink(
      at: shared.appendingPathComponent("resolved-claude"), withDestinationURL: alias)
    ownerPaths["resolved-claude"] = (.claudeCode, try #require(PathSafety.realPath(claudeTarget)))
    let claudeDirectory = URL(fileURLWithPath: claudeTarget).deletingLastPathComponent()
    let missingClaude = claudeDirectory.appendingPathComponent("missing")
    try files.createSymbolicLink(
      at: shared.appendingPathComponent("missing-claude"), withDestinationURL: missingClaude)
    ownerPaths["missing-claude"] = (.claudeCode, missingClaude.path)
    let claudeSkillsAlias = home.appendingPathComponent("claude-skills")
    try files.createSymbolicLink(at: claudeSkillsAlias, withDestinationURL: claudeDirectory)
    try files.createSymbolicLink(
      at: shared.appendingPathComponent("missing-alias"),
      withDestinationURL: claudeSkillsAlias.appendingPathComponent("missing/child"))
    let physicalClaude = try #require(PathSafety.realPath(claudeDirectory.path))
    ownerPaths["missing-alias"] = (.claudeCode, physicalClaude + "/missing/child")

    let unmanaged = [
      ".hidden", ".hidden-dangling", "Copied", "dangling", "external", "looping", "shared-link",
    ]
    try files.copyItem(
      at: fixture.repo.appendingPathComponent("skills/shared-only"),
      to: shared.appendingPathComponent("Copied"))
    try files.createSymbolicLink(
      atPath: shared.appendingPathComponent("dangling").path, withDestinationPath: "missing")
    try files.createSymbolicLink(
      at: shared.appendingPathComponent("external"), withDestinationURL: source)
    try files.createSymbolicLink(
      atPath: shared.appendingPathComponent("looping").path, withDestinationPath: "looping")
    try files.createSymbolicLink(
      atPath: shared.appendingPathComponent("shared-link").path, withDestinationPath: "Copied")
    try files.copyItem(at: source, to: shared.appendingPathComponent(".hidden"))
    try files.createSymbolicLink(
      atPath: shared.appendingPathComponent(".hidden-dangling").path, withDestinationPath: "missing"
    )
    try Data().write(to: shared.appendingPathComponent(".DS_Store"))
    try files.createDirectory(
      at: shared.appendingPathComponent("empty"), withIntermediateDirectories: false)
    try Data().write(to: shared.appendingPathComponent("file"))
    let before = try FileHash.folderHash(fixture.root)

    func warnings(for agents: [AgentID]? = nil) throws -> [SkillGovernanceCheck] {
      try SkillGovernance.inspect(scope: .user, agents: agents, environment: environment)
        .checks.filter { $0.id == "shared-user-skill" }
    }
    func entryName(_ warning: SkillGovernanceCheck) -> String? {
      warning.path.map { URL(fileURLWithPath: $0).lastPathComponent }
    }

    let expectedNames = (Array(ownerPaths.keys) + unmanaged).sorted {
      $0.utf8.lexicographicallyPrecedes($1.utf8)
    }
    let all = try warnings()
    #expect(all.compactMap(entryName) == expectedNames)
    #expect(try warnings() == all)
    for warning in all {
      let name = try #require(entryName(warning))
      #expect(warning.path == shared.appendingPathComponent(name).path)
      #expect(warning.status == .warning)
      #expect(warning.agent == (ownerPaths[name]?.agent ?? .codex))
      #expect(warning.relatedPath == ownerPaths[name]?.target)
    }
    for agent in AgentID.allCases {
      let selected = try warnings(for: [agent])
      let names =
        agent == .claudeCode
        ? expectedNames.filter { ownerPaths[$0]?.agent == agent } : expectedNames
      #expect(selected.compactMap(entryName) == names)
      #expect(selected.allSatisfy { $0.agent == agent })
      #expect(selected.map(\.relatedPath) == names.map { ownerPaths[$0]?.target })
      let installed = try SkillOperations.listInstalled(
        scope: .user, agents: [agent], environment: environment)
      #expect(installed.contains { $0.name == "Copied" } == (agent != .claudeCode))
    }
    let mixed = try warnings(for: [.opencode, .cursor, .claudeCode])
    #expect(mixed.compactMap(entryName) == expectedNames)
    for warning in mixed {
      let name = try #require(entryName(warning))
      let owner = ownerPaths[name]?.agent
      let preferred = owner.flatMap { [.opencode, .cursor, .claudeCode].contains($0) ? $0 : nil }
      #expect(warning.agent == (preferred ?? .cursor))
    }
    #expect(try FileHash.folderHash(fixture.root) == before)
    #expect(
      try SkillGovernance.inspect(scope: .project, environment: environment)
        .checks.allSatisfy { $0.id != "shared-user-skill" })
  }

  @Test(arguments: [AgentID.opencode, .claudeCode])
  func onlyScanningRecipientsArePreferredForUnownedSharedEntries(_ recipient: AgentID) throws {
    let fixture = try SkillFixture()
    try fixture.skill("demo", body: "managed skill")
    let environment = fixture.environment
    _ = try SkillOperations.add(
      AddOptions(
        source: fixture.repo.path, agents: [recipient], scope: .user, mode: .edit, all: true,
        environment: environment))
    let shared = environment.homeDirectory.appendingPathComponent(".agents/skills")
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    try FileManager.default.copyItem(
      at: fixture.repo.appendingPathComponent("skills/demo"),
      to: shared.appendingPathComponent("demo"))
    let report = try SkillGovernance.inspect(scope: .user, environment: environment)
    let expected: AgentID = recipient == .claudeCode ? .codex : recipient
    #expect(report.checks.filter { $0.id == "shared-user-skill" }.map(\.agent) == [expected])
  }
}
