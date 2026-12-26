import Foundation
@_exported import KagomePaths

public enum AgentID: String, Codable, CaseIterable, Sendable {
  case codex
  case claudeCode = "claude-code"
  case cursor
  case geminiCLI = "gemini-cli"
  case opencode
  case antigravity

  public var displayName: String {
    switch self {
    case .codex:
      return "Codex"
    case .claudeCode:
      return "Claude Code"
    case .cursor:
      return "Cursor"
    case .geminiCLI:
      return "Gemini CLI"
    case .opencode:
      return "OpenCode"
    case .antigravity:
      return "Antigravity"
    }
  }

  public var supportsSkills: Bool { true }

  /// Cursor discovers user rules through HOME as an ancestor of the project. Open a new
  /// Cursor session or reload it to pick up changes to those rules.
  public func supportsInstructions(in scope: InstallScope) -> Bool {
    true
  }

  public static func parse(_ raw: String) throws -> AgentID {
    if raw == "claude" || raw == "claude-code" {
      return .claudeCode
    }
    if raw == "gemini" || raw == "gemini-cli" {
      return .geminiCLI
    }
    guard let id = AgentID(rawValue: raw) else {
      throw CoreError.unsupported(
        "unsupported agent '\(raw)'. Supported agents: \(AgentID.supportedList)")
    }
    return id
  }

  public static var supportedList: String {
    AgentID.allCases.map(\.rawValue).joined(separator: ", ")
  }
}

public enum InstallScope: String, Codable, Sendable {
  case project
  case user
}

public enum InstallMode: String, Codable, Sendable {
  case link
  case copy
  case edit
}

public struct RuntimeEnvironment: Sendable {
  public func resolvedPaths() throws -> KagomePaths {
    let paths = layout
    try paths.validate()
    return paths
  }

  var projectStateDirectory: URL {
    projectDirectory.appendingPathComponent(".agents/.facet", isDirectory: true)
  }

  package var layout: KagomePaths {
    KagomePaths(
      layoutFor: homeDirectory, environment: environment,
      projectStateDirectory: projectStateDirectory)
  }

  package var offline = false
  package var gitSourceOverride: (any GitSourceBackend)? = nil
  public var projectDirectory: URL
  public var homeDirectory: URL {
    didSet { if sourceAccess.usesUserSettings { reloadSourceAccessSettings() } }
  }
  public var environment: [String: String] {
    didSet { if sourceAccess.usesUserSettings { reloadSourceAccessSettings() } }
  }
  /// A trusted caller may select a shared local policy, independently of project declarations.
  public var organizationSourcePolicyURL: URL?
  public var userOrganizationPolicy: OrganizationPolicySelection?
  public var projectOrganizationPolicy: OrganizationPolicySelection?
  /// An explicit cache root supplied by the trusted host, typically for an isolated fixture.
  public var acquisitionCacheRoot: URL?
  /// Hosts the caller has selected for credentialed Git, matched case-insensitively.
  public var credentialedGitHosts: Set<String>
  /// Additional deployment or backup roots owned by the caller.
  public var protectedAcquisitionPaths: [URL]
  /// Trusted source access captured at construction or explicit reload.
  /// Use resolvedSourceAccess() to check whether a captured user profile is still valid.
  public var sourceAccess: SourceAccessConfiguration

  public init(
    projectDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
    homeDirectory: URL? = nil,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    organizationSourcePolicyURL: URL? = nil,
    userOrganizationPolicy: OrganizationPolicySelection? = nil,
    projectOrganizationPolicy: OrganizationPolicySelection? = nil,
    acquisitionCacheRoot: URL? = nil, credentialedGitHosts: Set<String> = [],
    protectedAcquisitionPaths: [URL] = [], sourceAccess: SourceAccessConfiguration? = nil
  ) {
    self.projectDirectory = projectDirectory.standardizedFileURL
    let resolvedHome =
      homeDirectory
      ?? environment["HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
      ?? FileManager.default.homeDirectoryForCurrentUser
    self.homeDirectory = resolvedHome.standardizedFileURL
    self.environment = environment
    self.acquisitionCacheRoot = acquisitionCacheRoot
    self.credentialedGitHosts = credentialedGitHosts
    self.protectedAcquisitionPaths = protectedAcquisitionPaths
    self.sourceAccess = sourceAccess ?? .init()
    self.userOrganizationPolicy =
      userOrganizationPolicy
      ?? environment["KAGOME_USER_ORGANIZATION_POLICY"].map(
        OrganizationPolicySelection.init(location:))
    self.projectOrganizationPolicy =
      projectOrganizationPolicy
      ?? environment["KAGOME_PROJECT_ORGANIZATION_POLICY"].map(
        OrganizationPolicySelection.init(location:))
    self.organizationSourcePolicyURL =
      organizationSourcePolicyURL
      ?? environment["KAGOME_ORGANIZATION_SOURCE_POLICY"].map {
        URL(fileURLWithPath: $0, relativeTo: resolvedHome)
      }
    if sourceAccess == nil { reloadSourceAccessSettings() }
  }
}

package enum AgentRegistry {
  package static var skillAgents: [AgentID] { AgentID.allCases.filter(\.supportsSkills) }

  package static func canonicalSkillsDirectory(
    scope: InstallScope, environment: RuntimeEnvironment
  ) -> URL {
    switch scope {
    case .project:
      return environment.projectDirectory.appendingPathComponent(".agents/skills")
    case .user:
      return environment.homeDirectory.appendingPathComponent(".agents/skills")
    }
  }

  package static func usesCanonicalSkillsDirectory(
    for agent: AgentID, scope: InstallScope, environment: RuntimeEnvironment
  ) -> Bool {
    switch scope {
    case .project:
      let canonical = canonicalSkillsDirectory(scope: scope, environment: environment)
        .standardizedFileURL.path
      return projectSkillsDirectory(for: agent, environment: environment).standardizedFileURL.path
        == canonical
    case .user:
      return false
    }
  }

  package static func installSkillsDirectory(
    for agent: AgentID, scope: InstallScope, environment: RuntimeEnvironment
  ) -> URL {
    if usesCanonicalSkillsDirectory(for: agent, scope: scope, environment: environment) {
      return canonicalSkillsDirectory(scope: scope, environment: environment)
    }
    return skillsDirectory(for: agent, scope: scope, environment: environment)
  }

  package static func skillRootKey(for agent: AgentID, scope: InstallScope) -> String {
    "skills-" + agent.rawValue
  }

  package static func skillRoot(
    _ key: String, scope: InstallScope, environment: RuntimeEnvironment
  ) -> (agent: AgentID, directory: URL)? {
    guard key.hasPrefix("skills-"), let agent = AgentID(rawValue: String(key.dropFirst(7))),
      agent.supportsSkills
    else { return nil }
    return (agent, installSkillsDirectory(for: agent, scope: scope, environment: environment))
  }

  package static func projectSkillsDirectory(for agent: AgentID, environment: RuntimeEnvironment)
    -> URL
  {
    switch agent {
    case .claudeCode:
      return environment.projectDirectory.appendingPathComponent(".claude/skills")
    case .codex, .cursor, .geminiCLI, .opencode, .antigravity:
      return environment.projectDirectory.appendingPathComponent(".agents/skills")
    }
  }

  package static func userSkillsDirectory(for agent: AgentID, environment: RuntimeEnvironment)
    -> URL
  {
    switch agent {
    case .claudeCode:
      let base = environment.environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
      return URL(
        fileURLWithPath: base ?? environment.homeDirectory.appendingPathComponent(".claude").path
      )
      .appendingPathComponent("skills")
    case .codex:
      let codexHome = environment.environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 }
      return URL(
        fileURLWithPath: codexHome
          ?? environment.homeDirectory.appendingPathComponent(".codex").path
      )
      .appendingPathComponent("skills")
    case .cursor:
      return environment.homeDirectory.appendingPathComponent(".cursor/skills")
    case .geminiCLI:
      return environment.homeDirectory.appendingPathComponent(".gemini/skills")
    case .opencode:
      let configHome =
        environment.environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        ?? environment.homeDirectory.appendingPathComponent(".config").path
      return URL(fileURLWithPath: configHome).appendingPathComponent("opencode/skills")
    case .antigravity:
      return environment.homeDirectory.appendingPathComponent(".gemini/config/skills")
    }
  }

  package static func nativeUserScanDirectories(
    for agent: AgentID, environment: RuntimeEnvironment
  ) -> [URL] {
    switch agent {
    case .codex, .cursor, .geminiCLI, .opencode, .antigravity:
      return [
        userSkillsDirectory(for: agent, environment: environment),
        environment.homeDirectory.appendingPathComponent(".agents/skills"),
      ]
    case .claudeCode:
      return [userSkillsDirectory(for: agent, environment: environment)]
    }
  }

  package static func projectScanDirectories(
    for agent: AgentID, environment: RuntimeEnvironment
  ) -> [URL] {
    guard agent.supportsSkills else { return [] }
    let primary = projectSkillsDirectory(for: agent, environment: environment)
    let additional: [URL]
    switch agent {
    case .geminiCLI:
      additional = [environment.projectDirectory.appendingPathComponent(".gemini/skills")]
    case .cursor:
      additional = [environment.projectDirectory.appendingPathComponent(".cursor/skills")]
    case .codex, .claudeCode, .opencode, .antigravity:
      additional = []
    }
    return uniqueDirectories([primary] + additional)
  }

  package static func skillsDirectory(
    for agent: AgentID, scope: InstallScope, environment: RuntimeEnvironment
  ) -> URL {
    switch scope {
    case .project:
      return projectSkillsDirectory(for: agent, environment: environment)
    case .user:
      return userSkillsDirectory(for: agent, environment: environment)
    }
  }

  private static func uniqueDirectories(_ directories: [URL]) -> [URL] {
    var seen = Set<String>()
    return directories.filter { seen.insert($0.standardizedFileURL.path).inserted }
  }

}

extension AgentRegistry {
  package struct ClientCommand: Sendable {
    package let name: String
    package let role: String

    func matches(resolvedExecutable: URL) -> Bool {
      name != "agent" || resolvedExecutable.pathComponents.contains("cursor-agent")
    }
  }

  package static func clientCommands(for agent: AgentID) -> [ClientCommand] {
    switch agent {
    case .codex: [.init(name: "codex", role: "agentCLI")]
    case .claudeCode: [.init(name: "claude", role: "agentCLI")]
    case .geminiCLI: [.init(name: "gemini", role: "agentCLI")]
    case .antigravity: [.init(name: "agy", role: "agentCLI")]
    case .opencode: [.init(name: "opencode", role: "agentCLI")]
    case .cursor:
      [
        .init(name: "cursor", role: "editorLauncher"),
        .init(name: "cursor-agent", role: "agentCLI"),
        .init(name: "agent", role: "agentCLI"),
      ]
    }
  }

  // Registered editor bundle identity; the agent CLI has independent metadata.
  package static func clientBundleIdentifier(for agent: AgentID) -> String? {
    agent == .cursor ? "com.todesktop.230313mzl4w4u92" : nil
  }

  package static func clientSkillLocations(
    for agent: AgentID, scope: InstallScope, environment: RuntimeEnvironment
  ) -> [(String, URL)] {
    guard agent.supportsSkills else { return [] }
    let scans =
      scope == .user
      ? nativeUserScanDirectories(for: agent, environment: environment)
      : projectScanDirectories(for: agent, environment: environment)
    return [
      ("skills.install", installSkillsDirectory(for: agent, scope: scope, environment: environment))
    ]
      + scans.enumerated().map { ("skills.scan.\($0.offset)", $0.element) }
  }
}

extension AgentRegistry {
  /// Only the bundled editor launcher carries this bundle metadata association.
  package static func clientBundle(for command: String, resolvedExecutable: URL) -> URL? {
    guard command == "cursor",
      resolvedExecutable.path.hasSuffix("/Contents/Resources/app/bin/cursor")
    else { return nil }
    var bundle = resolvedExecutable
    for _ in 0..<5 { bundle.deleteLastPathComponent() }
    return bundle
  }
}

extension RuntimeEnvironment {
  /// Checks the captured user settings generation without changing the selected configuration.
  public func resolvedSourceAccess() throws -> SourceAccessConfiguration {
    try sourceAccess.requireCurrentSettings()
    return sourceAccess
  }

  /// Select the current operator profile for subsequent operations.
  public mutating func reloadSourceAccessSettings() {
    sourceAccess = .loadUserSettings(layout: layout, environment: environment)
  }
}
