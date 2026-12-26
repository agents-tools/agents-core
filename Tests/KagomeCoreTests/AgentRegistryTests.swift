import Foundation
import Testing

@testable import KagomeCore

@Suite("Agent Registry")
struct AgentRegistryTests {
  @Test func resolvesAgentDirectoriesAndLockLocations() throws {
    let project = try temporaryDirectory()
    defer { removeTemporaryDirectory(project) }
    let home = try temporaryDirectory()
    defer { removeTemporaryDirectory(home) }
    let codexHome = try temporaryDirectory()
    defer { removeTemporaryDirectory(codexHome) }
    let claudeHome = try temporaryDirectory()
    defer { removeTemporaryDirectory(claudeHome) }
    let xdgConfig = try temporaryDirectory()
    defer { removeTemporaryDirectory(xdgConfig) }
    let xdgCache = try temporaryDirectory()
    defer { removeTemporaryDirectory(xdgCache) }
    let environment = RuntimeEnvironment(
      projectDirectory: project,
      homeDirectory: home,
      environment: [
        "CODEX_HOME": codexHome.path,
        "CLAUDE_CONFIG_DIR": claudeHome.path,
        "XDG_CONFIG_HOME": xdgConfig.path,
        "XDG_CACHE_HOME": xdgCache.path,
      ])

    #expect(
      StateStore(scope: .project, environment: environment).resolvedURL.standardizedFileURL.path
        == project.appendingPathComponent("facet.lock").standardizedFileURL.path)
    #expect(
      StateStore(scope: .user, environment: environment).resolvedURL.standardizedFileURL.path
        == xdgConfig.appendingPathComponent("kagome/facet.lock").standardizedFileURL.path)
    #expect(
      AgentRegistry.skillsDirectory(for: .codex, scope: .user, environment: environment).path
        == codexHome.appendingPathComponent("skills").path)
    #expect(
      AgentRegistry.skillsDirectory(for: .claudeCode, scope: .user, environment: environment).path
        == claudeHome.appendingPathComponent("skills").path)
    #expect(
      AgentRegistry.skillsDirectory(for: .cursor, scope: .user, environment: environment).path
        == home.appendingPathComponent(".cursor/skills").path)
    #expect(
      AgentRegistry.skillsDirectory(for: .geminiCLI, scope: .project, environment: environment).path
        == project.appendingPathComponent(".agents/skills").path)
    #expect(
      AgentRegistry.skillsDirectory(for: .geminiCLI, scope: .user, environment: environment).path
        == home.appendingPathComponent(".gemini/skills").path)
    #expect(try AgentID.parse("gemini") == .geminiCLI)
    #expect(try AgentID.parse("gemini-cli") == .geminiCLI)
    #expect(
      AgentRegistry.skillsDirectory(for: .opencode, scope: .user, environment: environment).path
        == xdgConfig.appendingPathComponent("opencode/skills").path)
    #expect(
      StateStore(scope: .project, environment: environment).cacheDirectory.path
        == project.appendingPathComponent(".agents/.facet/cache").path)
    #expect(
      StateStore(scope: .user, environment: environment).cacheDirectory.path
        == xdgCache.appendingPathComponent("kagome").path)
    #expect(
      AgentRegistry.canonicalSkillsDirectory(scope: .user, environment: environment).path
        == home.appendingPathComponent(".agents/skills").path)
  }

  @Test(arguments: [false, true])
  func resolvesInstallAndScanRootsForEveryAgent(_ useOverrides: Bool) throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let project = root.appendingPathComponent("project")
    let home = root.appendingPathComponent("home")
    let codexHome = home.appendingPathComponent(useOverrides ? "custom-codex" : ".codex")
    let claudeHome = home.appendingPathComponent(useOverrides ? "custom-claude" : ".claude")
    let xdgConfig = home.appendingPathComponent(useOverrides ? "custom-config" : ".config")
    let environment = RuntimeEnvironment(
      projectDirectory: project, homeDirectory: home,
      environment: useOverrides
        ? [
          "CODEX_HOME": codexHome.path, "CLAUDE_CONFIG_DIR": claudeHome.path,
          "XDG_CONFIG_HOME": xdgConfig.path,
        ] : [:])
    let privateRoots: [AgentID: URL] = [
      .codex: codexHome.appendingPathComponent("skills"),
      .claudeCode: claudeHome.appendingPathComponent("skills"),
      .cursor: home.appendingPathComponent(".cursor/skills"),
      .geminiCLI: home.appendingPathComponent(".gemini/skills"),
      .opencode: xdgConfig.appendingPathComponent("opencode/skills"),
      .antigravity: home.appendingPathComponent(".gemini/config/skills"),
    ]
    for agent in AgentID.allCases {
      let privateRoot = try #require(privateRoots[agent])
      let projectRoot = project.appendingPathComponent(
        agent == .claudeCode ? ".claude/skills" : ".agents/skills")
      for (scope, root) in [(InstallScope.project, projectRoot), (.user, privateRoot)] {
        let canonical = scope == .project && agent != .claudeCode
        #expect(
          AgentRegistry.usesCanonicalSkillsDirectory(
            for: agent, scope: scope, environment: environment) == canonical)
        #expect(
          AgentRegistry.installSkillsDirectory(for: agent, scope: scope, environment: environment)
            .path == root.path)
        let key = AgentRegistry.skillRootKey(for: agent, scope: scope)
        #expect(key == "skills-" + agent.rawValue)
        let registered = try #require(
          AgentRegistry.skillRoot(key, scope: scope, environment: environment))
        #expect(registered.agent == agent)
        #expect(registered.directory.path == root.path)
      }

      let additionalProjectScans: [URL]
      switch agent {
      case .cursor: additionalProjectScans = [project.appendingPathComponent(".cursor/skills")]
      case .geminiCLI: additionalProjectScans = [project.appendingPathComponent(".gemini/skills")]
      default: additionalProjectScans = []
      }
      #expect(
        AgentRegistry.projectScanDirectories(for: agent, environment: environment).map(\.path)
          == ([projectRoot] + additionalProjectScans).map(\.path))

      let expectedScans =
        agent == .claudeCode
        ? [privateRoot] : [privateRoot, home.appendingPathComponent(".agents/skills")]
      #expect(
        AgentRegistry.nativeUserScanDirectories(for: agent, environment: environment).map(\.path)
          == expectedScans.map(\.path))
    }

    for scope in [InstallScope.project, .user] {
      #expect(
        AgentRegistry.skillRoot("skills-codex-private", scope: scope, environment: environment)
          == nil)
    }
  }
}
