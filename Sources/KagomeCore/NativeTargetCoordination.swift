import CPlatform
import Foundation

/// Closed physical routes; regional ownership and rendering belong to the native adapter.
enum FixedNativeTargetRoute: String, Codable, Sendable, CaseIterable {
  case claudeMCPProject = "claude.mcp.project"
  case claudeMCPLocal = "claude.mcp.local"
  case claudeMCPUser = "claude.mcp.user"
  case codexMCPProject = "codex.mcp.project"
  case codexMCPUser = "codex.mcp.user"
  case antigravityMCPProject = "antigravity.mcp.project"
  case antigravityMCPUser = "antigravity.mcp.user"
  case geminiMCPProject = "gemini.mcp.project"
  case geminiMCPUser = "gemini.mcp.user"
  case cursorMCPProject = "cursor.mcp.project"
  case cursorMCPUser = "cursor.mcp.user"
  case openCodeMCPProjectJSON = "opencode.mcp.project.json"
  case openCodeMCPProjectJSONC = "opencode.mcp.project.jsonc"
  case openCodeMCPUserJSON = "opencode.mcp.user.json"
  case openCodeMCPUserJSONC = "opencode.mcp.user.jsonc"

  case cursorSettingsProject = "cursor.settings.project"
  case claudeSettingsLocal = "claude.settings.local"
  case claudeSettingsProject = "claude.settings.project"
  case claudeSettingsUser = "claude.settings.user"
  case codexHooksProject = "codex.hooks.project"
  case codexHooksUser = "codex.hooks.user"
  case antigravityPluginsProject = "antigravity.plugins.project"
  case antigravityHooksProject = "antigravity.hooks.project"
  case antigravityHooksUser = "antigravity.hooks.user"
  case cursorHooksProject = "cursor.hooks.project"
  case cursorHooksUser = "cursor.hooks.user"
  case geminiIgnoreProject = "gemini.ignore.project"
  case cursorIgnoreProject = "cursor.ignore.project"

  var shared: Bool {
    switch self {
    case .claudeSettingsLocal, .claudeMCPLocal, .claudeMCPUser, .codexMCPUser, .geminiMCPUser,
      .cursorMCPUser,
      .openCodeMCPUserJSON, .openCodeMCPUserJSONC, .claudeSettingsUser, .codexHooksUser,
      .cursorHooksUser, .antigravityMCPUser, .antigravityHooksUser:
      true
    default: false
    }
  }
  static let projectRoot = "native-claude-project"
  static let globalRoot = "native-claude-global"
  static let metadataRoot = "native-claude-metadata"

  var root: String {
    switch self {
    case .claudeMCPProject: Self.projectRoot
    case .claudeMCPLocal, .claudeMCPUser: Self.globalRoot
    default:
      "native-"
        + rawValue.replacingOccurrences(of: ".mcp.", with: "-")
        .replacingOccurrences(of: ".", with: "-")
    }
  }
  var metadata: String { root == Self.globalRoot ? Self.metadataRoot : root + "-metadata" }
  var basename: String {
    switch self {
    case .claudeSettingsLocal: "settings.local.json"
    case .claudeSettingsProject, .claudeSettingsUser, .cursorSettingsProject: "settings.json"
    case .codexHooksProject, .codexHooksUser, .cursorHooksProject, .cursorHooksUser: "hooks.json"
    case .antigravityHooksProject, .antigravityHooksUser: "hooks.json"
    case .antigravityPluginsProject: "plugins.json"
    case .antigravityMCPProject, .antigravityMCPUser: "mcp_config.json"
    case .geminiIgnoreProject: ".geminiignore"
    case .cursorIgnoreProject: ".cursorignore"
    case .claudeMCPProject: ".mcp.json"
    case .claudeMCPLocal, .claudeMCPUser: ".claude.json"
    case .codexMCPProject, .codexMCPUser: "config.toml"
    case .geminiMCPProject, .geminiMCPUser: "settings.json"
    case .cursorMCPProject, .cursorMCPUser: "mcp.json"
    case .openCodeMCPProjectJSON, .openCodeMCPUserJSON: "opencode.json"
    case .openCodeMCPProjectJSONC, .openCodeMCPUserJSONC: "opencode.jsonc"
    }
  }
  static var sharedRoutes: [Self] {
    [
      .claudeSettingsLocal, .claudeMCPLocal, .codexMCPUser, .geminiMCPUser, .cursorMCPUser,
      .openCodeMCPUserJSON, .openCodeMCPUserJSONC, .claudeSettingsUser, .codexHooksUser,
      .cursorHooksUser, .antigravityMCPUser, .antigravityHooksUser,
    ]
  }
  static func targetRoute(_ path: String) -> Self? {
    let key = path.split(separator: "/").first.map(String.init)
    return allCases.first { $0.root == key }
  }
  static func sharedRoute(_ path: String) -> Self? {
    targetRoute(path).flatMap { $0.shared ? $0 : nil }
  }
  static func metadataRoute(_ path: String) -> Self? {
    let key = path.split(separator: "/").first.map(String.init)
    return sharedRoutes.first { $0.metadata == key }
  }

  func logicalDirectory(_ environment: RuntimeEnvironment, validateExistingOverride: Bool = true)
    throws -> URL
  {
    func home() throws -> URL { try Self.absoluteDirectory(environment.homeDirectory) }
    func override(_ key: String) throws -> URL? {
      guard let value = environment.environment[key], !value.isEmpty else { return nil }
      guard value.hasPrefix("/"), !value.contains("\0") else {
        throw CoreError.unsafePath("registered " + key + " must be an absolute directory")
      }
      return URL(fileURLWithPath: value).standardizedFileURL
    }
    switch self {
    case .claudeSettingsLocal:
      return try claudeLocalSettingsRoot(for: Self.absoluteDirectory(environment.projectDirectory))
        .appendingPathComponent(".claude")
    case .claudeSettingsProject:
      return try Self.absoluteDirectory(environment.projectDirectory).appendingPathComponent(
        ".claude")
    case .claudeSettingsUser:
      return try override("CLAUDE_CONFIG_DIR") ?? home().appendingPathComponent(".claude")
    case .codexHooksProject: return try Self.codexMCPProject.logicalDirectory(environment)
    case .codexHooksUser:
      return try Self.codexMCPUser.logicalDirectory(
        environment, validateExistingOverride: validateExistingOverride)
    case .cursorHooksProject, .cursorSettingsProject:
      return try Self.cursorMCPProject.logicalDirectory(environment)
    case .cursorHooksUser: return try Self.cursorMCPUser.logicalDirectory(environment)
    case .geminiIgnoreProject, .cursorIgnoreProject:
      return try Self.absoluteDirectory(environment.projectDirectory)
    case .claudeMCPProject:
      return try Self.absoluteDirectory(environment.projectDirectory)
    case .claudeMCPLocal, .claudeMCPUser:
      return try override("CLAUDE_CONFIG_DIR") ?? home()
    case .codexMCPProject:
      return try Self.absoluteDirectory(environment.projectDirectory).appendingPathComponent(
        ".codex")
    case .codexMCPUser:
      if let root = try override("CODEX_HOME") {
        if validateExistingOverride { _ = try DirectoryHandle(at: root.resolvingSymlinksInPath()) }
        return root
      }
      return try home().appendingPathComponent(".codex")
    case .antigravityMCPProject, .antigravityHooksProject, .antigravityPluginsProject:
      return try Self.absoluteDirectory(environment.projectDirectory).appendingPathComponent(
        ".agents")
    case .antigravityMCPUser, .antigravityHooksUser:
      return try home().appendingPathComponent(".gemini/config")
    case .geminiMCPProject:
      return try Self.absoluteDirectory(environment.projectDirectory).appendingPathComponent(
        ".gemini")
    case .geminiMCPUser:
      return try (override("GEMINI_CLI_HOME") ?? home()).appendingPathComponent(".gemini")
    case .cursorMCPProject:
      return try Self.absoluteDirectory(environment.projectDirectory).appendingPathComponent(
        ".cursor")
    case .cursorMCPUser:
      return try home().appendingPathComponent(".cursor")
    case .openCodeMCPProjectJSON, .openCodeMCPProjectJSONC:
      return try Self.absoluteDirectory(environment.projectDirectory)
    case .openCodeMCPUserJSON, .openCodeMCPUserJSONC:
      if environment.environment["OPENCODE_CONFIG_DIR"] == "" {
        throw CoreError.unsafePath(
          "empty OPENCODE_CONFIG_DIR does not establish a registered absolute root")
      }
      return try override("OPENCODE_CONFIG_DIR")
        ?? (override("XDG_CONFIG_HOME") ?? home().appendingPathComponent(".config"))
        .appendingPathComponent("opencode")
    }
  }
  static func absoluteDirectory(_ url: URL) throws -> URL {
    guard url.isFileURL, url.path.hasPrefix("/"), !url.path.contains("\0") else {
      throw CoreError.unsafePath("registered native root must be an absolute filesystem directory")
    }
    return url.standardizedFileURL
  }
  static func globalLogicalDirectory(_ environment: RuntimeEnvironment) throws -> URL {
    try Self.claudeMCPLocal.logicalDirectory(environment)
  }
  static func globalDirectory(_ environment: RuntimeEnvironment) throws -> URL {
    try globalLogicalDirectory(environment).resolvingSymlinksInPath()
  }
}

/// A closed loader recipe. Named routes carry only validated native member names;
/// runtime directories remain owned by the recipe and explicit environment.
package struct NativeTargetRoute: RawRepresentable, Hashable, Codable, Sendable {
  package enum Member: String, Codable, Sendable, CaseIterable {
    case claudeCommand, claudeAgent, claudeSkillPlugin
    case codexAgent, geminiCommand, geminiAgent, geminiExtension
    case cursorCommand, cursorAgent, cursorLocalPlugin
    case antigravityLocalPlugin
  }
  package let rawValue: String
  private let fixed: FixedNativeTargetRoute?
  private let member: Member?
  private let memberScope: InstallScope?
  private let name: String?

  private init(_ fixed: FixedNativeTargetRoute) {
    self.fixed = fixed
    member = nil
    memberScope = nil
    name = nil
    rawValue = fixed.rawValue
  }
  package init?(rawValue: String) {
    if let fixed = FixedNativeTargetRoute(rawValue: rawValue) {
      self.init(fixed)
      return
    }
    let parts = rawValue.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
    guard parts.count == 3, let member = Member(rawValue: String(parts[0])),
      let scope = InstallScope(rawValue: String(parts[1])),
      let value = try? Self.named(member, scope: scope, name: String(parts[2]))
    else { return nil }
    self = value
  }
  /// `name` is the adapter's exact extension-free name, including command subdirectories.
  package static func named(_ member: Member, scope: InstallScope, name: String) throws -> Self {
    let parts = name.split(separator: "/", omittingEmptySubsequences: false)
    guard (member.rawValue + ":" + scope.rawValue + ":" + name).utf8.count <= 4096,
      !parts.isEmpty,
      parts.allSatisfy({
        !$0.isEmpty && $0 != "." && $0 != ".."
          && !$0.contains("\\") && !$0.contains("\0") && !$0.contains(":")
          && !$0.hasPrefix(".facet-")
      }),
      member == .claudeCommand || member == .geminiCommand || parts.count == 1,
      !(member == .cursorCommand && scope != .project),
      !(member == .antigravityLocalPlugin && (scope != .project || name.hasPrefix("."))),
      !([Member.cursorLocalPlugin, .geminiExtension].contains(member) && scope != .user)
    else { throw CoreError.unsafePath("unregistered native member or scope") }
    return Self(member: member, scope: scope, name: name)
  }
  /// Accepts the adapter-owned relative file path, never an absolute destination.
  package static func file(_ member: Member, scope: InstallScope, relativePath: String) throws
    -> Self
  {
    let suffix: String
    switch member {
    case .claudeCommand, .claudeAgent, .cursorCommand, .cursorAgent, .geminiAgent: suffix = ".md"
    case .codexAgent, .geminiCommand: suffix = ".toml"
    default: throw CoreError.unsafePath("native container requires its registered bundle name")
    }
    guard relativePath.hasSuffix(suffix) else {
      throw CoreError.unsafePath("native member has the wrong filename extension")
    }
    return try named(member, scope: scope, name: String(relativePath.dropLast(suffix.count)))
  }
  private init(member: Member, scope: InstallScope, name: String) {
    fixed = nil
    self.member = member
    memberScope = scope
    self.name = name
    rawValue = member.rawValue + ":" + scope.rawValue + ":" + name
  }
  package init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    guard let route = Self(rawValue: try container.decode(String.self)) else {
      throw CoreError.invalidState("unregistered native route")
    }
    self = route
  }
  package func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(rawValue)
  }
  package static let claudeMCPProject = Self(.claudeMCPProject)
  package static let claudeMCPLocal = Self(.claudeMCPLocal)
  package static let claudeMCPUser = Self(.claudeMCPUser)
  package static let codexMCPProject = Self(.codexMCPProject)
  package static let codexMCPUser = Self(.codexMCPUser)
  package static let antigravityMCPProject = Self(.antigravityMCPProject)
  package static let antigravityMCPUser = Self(.antigravityMCPUser)
  package static let antigravityPluginsProject = Self(.antigravityPluginsProject)
  package static let antigravityHooksProject = Self(.antigravityHooksProject)
  package static let antigravityHooksUser = Self(.antigravityHooksUser)
  package static let geminiMCPProject = Self(.geminiMCPProject)
  package static let geminiMCPUser = Self(.geminiMCPUser)
  package static let cursorMCPProject = Self(.cursorMCPProject)
  package static let cursorMCPUser = Self(.cursorMCPUser)
  package static let openCodeMCPProjectJSON = Self(.openCodeMCPProjectJSON)
  package static let openCodeMCPProjectJSONC = Self(.openCodeMCPProjectJSONC)
  package static let openCodeMCPUserJSON = Self(.openCodeMCPUserJSON)
  package static let openCodeMCPUserJSONC = Self(.openCodeMCPUserJSONC)
  package static let claudeSettingsLocal = Self(.claudeSettingsLocal)
  package static let claudeSettingsProject = Self(.claudeSettingsProject)
  package static let claudeSettingsUser = Self(.claudeSettingsUser)
  package static let codexHooksProject = Self(.codexHooksProject)
  package static let codexHooksUser = Self(.codexHooksUser)
  package static let cursorSettingsProject = Self(.cursorSettingsProject)
  package static let cursorHooksProject = Self(.cursorHooksProject)
  package static let cursorHooksUser = Self(.cursorHooksUser)
  package static let geminiIgnoreProject = Self(.geminiIgnoreProject)
  package static let cursorIgnoreProject = Self(.cursorIgnoreProject)
  package static var allCases: [Self] { FixedNativeTargetRoute.allCases.map(Self.init) }
  static var mcpRoutes: [Self] { allCases.filter { $0.rawValue.contains(".mcp.") } }
  static var sharedRoutes: [Self] {
    FixedNativeTargetRoute.sharedRoutes.filter { $0.rawValue.contains(".mcp.") }.map(Self.init)
  }
  static let projectRoot = FixedNativeTargetRoute.projectRoot
  static let globalRoot = FixedNativeTargetRoute.globalRoot
  static let metadataRoot = FixedNativeTargetRoute.metadataRoot
  package static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.rawValue.utf8.elementsEqual(rhs.rawValue.utf8)
  }
  package func hash(into hasher: inout Hasher) {
    for byte in rawValue.utf8 { hasher.combine(byte) }
  }
  package var shared: Bool { fixed?.shared ?? (memberScope == .user) }
  var isNamed: Bool { member != nil }
  package var isContainer: Bool {
    member.map {
      [.claudeSkillPlugin, .cursorLocalPlugin, .geminiExtension, .antigravityLocalPlugin].contains(
        $0)
    } ?? false
  }
  var isCursorLocalPlugin: Bool { member == .cursorLocalPlugin }
  var isAntigravityLocalPlugin: Bool { member == .antigravityLocalPlugin }
  static let antigravityLocalPluginsDirectory = "local-plugins"
  func permits(_ scope: InstallScope) -> Bool {
    if let memberScope { return memberScope == scope }
    if fixed == .claudeSettingsLocal { return scope == .project }
    if fixed == .antigravityMCPUser { return scope == .user }
    if rawValue.contains(".mcp.") { return shared || scope == .project }
    return shared ? scope == .user : scope == .project
  }
  /// Known readers are a lower bound; plugin/custom-root exclusivity needs reader evidence.
  package var knownReaders: Set<AgentID> {
    Self.knownReaders(rawValue: rawValue, fixed: fixed, member: member)
  }
  private static func knownReaders(
    rawValue: String, fixed: FixedNativeTargetRoute?, member: Member?
  ) -> Set<AgentID> {
    if fixed == .claudeSettingsProject || fixed == .claudeSettingsUser || member == .claudeAgent {
      return [.claudeCode, .cursor]
    }
    let prefix = rawValue.lowercased()
    if prefix.hasPrefix("antigravity") { return [.antigravity] }
    if prefix.hasPrefix("claude") { return [.claudeCode] }
    if prefix.hasPrefix("codex") { return [.codex] }
    if prefix.hasPrefix("gemini") { return [.geminiCLI] }
    if prefix.hasPrefix("cursor") { return [.cursor] }
    return [.opencode]
  }
  package var root: String {
    fixed?.root ?? "native-member-" + rawValue.utf8.map { String(format: "%02x", $0) }.joined()
  }
  var metadata: String { fixed?.metadata ?? root + "-metadata" }
  package var basename: String {
    if let fixed { return fixed.basename }
    let suffix: String
    switch member! {
    case .claudeCommand, .claudeAgent, .cursorCommand, .cursorAgent, .geminiAgent: suffix = ".md"
    case .codexAgent, .geminiCommand: suffix = ".toml"
    default: suffix = ""
    }
    return String(name!.split(separator: "/").last!) + suffix
  }
  private static func routeRoot(_ key: String) -> Self? {
    if let fixed = FixedNativeTargetRoute.allCases.first(where: { $0.root == key }) {
      return Self(fixed)
    }
    guard key.hasPrefix("native-member-") else { return nil }
    let hex = Array(key.dropFirst("native-member-".count).utf8)
    guard hex.count.isMultiple(of: 2), hex.count <= 8192 else { return nil }
    var bytes: [UInt8] = []
    for index in stride(from: 0, to: hex.count, by: 2) {
      guard let byte = UInt8(String(decoding: hex[index...index + 1], as: UTF8.self), radix: 16)
      else { return nil }
      bytes.append(byte)
    }
    guard let raw = String(bytes: bytes, encoding: .utf8), let route = Self(rawValue: raw),
      route.root == key
    else { return nil }
    return route
  }
  package static func targetRoute(_ path: String) -> Self? {
    routeRoot(String(path.split(separator: "/").first ?? ""))
  }
  static func sharedRoute(_ path: String) -> Self? {
    targetRoute(path).flatMap { $0.shared ? $0 : nil }
  }
  static func metadataRoute(_ path: String) -> Self? {
    let key = String(path.split(separator: "/").first ?? "")
    if key == metadataRoot { return .claudeMCPLocal }
    guard key.hasSuffix("-metadata"),
      let route = routeRoot(String(key.dropLast("-metadata".count))), route.shared
    else { return nil }
    return route
  }
  func rootAuthority(_ environment: RuntimeEnvironment, validateExistingOverride: Bool = true)
    throws -> NativeRootAuthority
  {
    switch fixed {
    case .claudeSettingsLocal:
      return .init(
        loader: try claudeLocalSettingsRoot(for: environment.projectDirectory),
        descendants: [".claude"])
    case .antigravityMCPProject, .antigravityHooksProject, .antigravityPluginsProject:
      return .init(loader: environment.projectDirectory, descendants: [".agents"])
    case .antigravityMCPUser, .antigravityHooksUser:
      return .init(loader: environment.homeDirectory, descendants: [".gemini", "config"])
    default: break
    }
    if let fixed {
      return NativeRootAuthority(
        loader: try fixed.logicalDirectory(
          environment, validateExistingOverride: validateExistingOverride), descendants: [])
    }
    let recipe = Self.memberRecipe(member!, scope: memberScope!)
    if isAntigravityLocalPlugin {
      return .init(
        loader: environment.projectDirectory,
        descendants: [".agents"] + recipe.container)
    }
    return NativeRootAuthority(
      loader: try recipe.base.logicalDirectory(
        environment, validateExistingOverride: validateExistingOverride),
      descendants: recipe.container + name!.split(separator: "/").dropLast().map(String.init))
  }

  private static func memberRecipe(_ member: Member, scope: InstallScope)
    -> (base: FixedNativeTargetRoute, container: [String])
  {
    let base: FixedNativeTargetRoute
    switch member {
    case .claudeCommand, .claudeAgent, .claudeSkillPlugin:
      base = scope == .project ? .claudeSettingsProject : .claudeSettingsUser
    case .codexAgent: base = scope == .project ? .codexMCPProject : .codexMCPUser
    case .geminiCommand, .geminiAgent, .geminiExtension:
      base = scope == .project ? .geminiMCPProject : .geminiMCPUser
    case .cursorCommand, .cursorAgent, .cursorLocalPlugin:
      base = scope == .project ? .cursorMCPProject : .cursorMCPUser
    case .antigravityLocalPlugin: base = .antigravityPluginsProject
    }
    let container: [String]
    switch member {
    case .claudeCommand, .geminiCommand, .cursorCommand: container = ["commands"]
    case .claudeAgent, .codexAgent, .geminiAgent, .cursorAgent: container = ["agents"]
    case .claudeSkillPlugin: container = ["skills"]
    case .cursorLocalPlugin: container = ["plugins", "local"]
    case .geminiExtension: container = ["extensions"]
    case .antigravityLocalPlugin: container = [antigravityLocalPluginsDirectory]
    }
    return (base, container)
  }

  package struct ClientLocation {
    package let identity: String
    package let agents: Set<AgentID>
    package let evidenceScope: String
    package let container: Bool
    package let location: Result<URL, any Error>
  }

  package static func clientLocations(scope: InstallScope, environment: RuntimeEnvironment)
    -> [ClientLocation]
  {
    let fixed = FixedNativeTargetRoute.allCases.filter {
      if $0 == .claudeSettingsLocal { return scope == .project }
      return scope == .user ? $0.shared : !$0.shared || $0 == .claudeMCPLocal
    }.map { route in
      return ClientLocation(
        identity: route.rawValue, agents: Self(route).knownReaders,
        evidenceScope: route == .claudeMCPLocal || route == .claudeSettingsLocal
          ? "local" : scope.rawValue, container: false,
        location: Result {
          try route.logicalDirectory(environment, validateExistingOverride: false)
            .appendingPathComponent(route.basename)
        })
    }
    let members = Member.allCases.filter {
      !($0 == .cursorCommand && scope != .project)
        && !($0 == .antigravityLocalPlugin && scope != .project)
        && !([Member.cursorLocalPlugin, .geminiExtension].contains($0) && scope != .user)
    }.map { member in
      let recipe = memberRecipe(member, scope: scope)
      return ClientLocation(
        identity: member.rawValue + "." + scope.rawValue,
        agents: knownReaders(rawValue: member.rawValue, fixed: nil, member: member),
        evidenceScope: scope.rawValue, container: true,
        location: Result {
          try recipe.container.reduce(
            recipe.base.logicalDirectory(environment, validateExistingOverride: false)
          ) { $0.appendingPathComponent($1) }
        })
    }
    return fixed + members
  }
  package func logicalDirectory(_ environment: RuntimeEnvironment) throws -> URL {
    try rootAuthority(environment).logicalDirectory
  }
  func physicalDirectory(_ environment: RuntimeEnvironment) throws -> URL {
    try rootAuthority(environment).physicalDirectory()
  }

  /// Detect closed user slots without creating a root or granting publication authority.
  static func userRoute(at destination: URL, environment: RuntimeEnvironment) throws -> Self? {
    var lookup = UserRouteLookup(environment: environment)
    return try lookup.route(at: destination)
  }

  /// Reused within one observation pass. Lock admission starts a fresh lookup in each phase.
  struct UserRouteLookup {
    let environment: RuntimeEnvironment
    private var identities: [Data: FileObjectIdentity?] = [:]
    private var memberContainers: [Member: URL] = [:]

    init(environment: RuntimeEnvironment) { self.environment = environment }

    private mutating func identity(at url: URL) throws -> FileObjectIdentity? {
      let key = Data(url.path.utf8)
      if let known = identities[key] { return known }
      let identity = try (try? DirectoryHandle(at: url))?.objectIdentity
      identities[key] = .some(identity)
      return identity
    }

    private mutating func matches(_ route: NativeTargetRoute, target: URL, parent: URL) throws
      -> Bool
    {
      guard route.basename.utf8.elementsEqual(target.lastPathComponent.utf8) else { return false }
      let authority = try route.rootAuthority(environment, validateExistingOverride: false)
      let planned = try authority.plannedPhysicalDirectory
      if planned.path.utf8.elementsEqual(parent.path.utf8) {
        _ = try authority.physicalDirectory()
        return true
      }
      if planned.resolvingSymlinksInPath().path.utf8.elementsEqual(parent.path.utf8) {
        _ = try authority.physicalDirectory()
        return true
      }
      // Unselected, disjoint roots do not impose access requirements on this target.
      // Confirm any descriptor-equivalent match against the live alias.
      guard let candidate = try? DirectoryHandle(at: planned),
        let actual = try? DirectoryHandle(at: parent),
        try candidate.objectIdentity == actual.objectIdentity
      else { return false }
      _ = try authority.physicalDirectory()
      return true
    }
    mutating func route(at destination: URL) throws -> NativeTargetRoute? {
      let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath()
      let leaf = destination.lastPathComponent
      let target = parent.appendingPathComponent(leaf)
      for route in NativeTargetRoute.allCases
      where route.shared && route.permits(.user) && route.basename.utf8.elementsEqual(leaf.utf8) {
        if try matches(route, target: target, parent: parent) { return route }
      }
      for member in Member.allCases {
        guard let probe = try? NativeTargetRoute.named(member, scope: .user, name: "probe")
        else { continue }
        let suffix = String(probe.basename.dropFirst("probe".count))
        guard leaf.hasSuffix(suffix) else { continue }
        let container: URL
        if let known = memberContainers[member] {
          container = known
        } else {
          let authority = try probe.rootAuthority(environment, validateExistingOverride: false)
          container = try authority.plannedPhysicalDirectory
          memberContainers[member] = container
        }
        var ancestor = parent
        var relativeParts = [leaf]
        let containerIdentity = try? identity(at: container)
        while ancestor.path != "/" {
          if let containerIdentity, try identity(at: ancestor) == containerIdentity { break }
          relativeParts.insert(ancestor.lastPathComponent, at: 0)
          ancestor.deleteLastPathComponent()
        }
        let relative: String
        if ancestor.path != "/" {
          // Descriptor-equivalent container aliases retain the entire validated nested name.
          relative = relativeParts.joined(separator: "/")
        } else {
          let prefix = container.path + "/"
          let bytes = Array(target.path.utf8)
          guard bytes.starts(with: prefix.utf8) else { continue }
          relative = String(decoding: bytes.dropFirst(prefix.utf8.count), as: UTF8.self)
        }
        let candidate =
          probe.isContainer
          ? try? NativeTargetRoute.named(member, scope: .user, name: relative)
          : try? NativeTargetRoute.file(member, scope: .user, relativePath: relative)
        if let candidate, try matches(candidate, target: target, parent: parent) {
          return candidate
        }
      }
      return nil
    }
  }
  static func globalLogicalDirectory(_ environment: RuntimeEnvironment) throws -> URL {
    try claudeMCPLocal.logicalDirectory(environment)
  }
  static func globalDirectory(_ environment: RuntimeEnvironment) throws -> URL {
    try globalLogicalDirectory(environment).resolvingSymlinksInPath()
  }
}

/// The configured loader boundary may be an admitted alias. Every descendant is no-follow.
struct NativeRootAuthority: Sendable {
  let loader: URL
  let descendants: [String]
  var logicalDirectory: URL { descendants.reduce(loader) { $0.appendingPathComponent($1) } }
  /// Transaction keys use the registered URL spelling. Standardize the existing
  /// directory before adding missing components so creating them cannot change the key.
  private var transactionLoader: URL {
    get throws {
      guard let (prefix, suffix) = PathSafety.resolvedPrefix(loader.path) else {
        throw CoreError.unsafePath("cannot resolve registered loader boundary")
      }
      return suffix.reduce(URL(fileURLWithPath: prefix, isDirectory: true).standardizedFileURL) {
        $0.appendingPathComponent($1)
      }
    }
  }

  var plannedPhysicalDirectory: URL {
    get throws {
      try descendants.reduce(transactionLoader) {
        $0.appendingPathComponent($1)
      }
    }
  }
  func physicalDirectory() throws -> URL { try openPhysicalDirectory().url }

  func openPhysicalDirectory() throws -> (url: URL, handle: DirectoryHandle?) {
    var url = try transactionLoader
    var handle = try DirectoryAccessEvidence.captureOpening(at: url).handle
    for part in descendants {
      url.appendPathComponent(part, isDirectory: true)
      if let parent = handle, try parent.info(part) != nil {
        handle = try parent.child(part)
      } else {
        handle = nil
      }
    }
    return (url, handle)
  }

  /// Shared coordination requires access evidence through the final descendant.
  func captureOpening() throws -> (
    url: URL, ancestry: DirectoryAccessEvidence, handle: DirectoryHandle?
  ) {
    let url = try plannedPhysicalDirectory
    let opening = try DirectoryAccessEvidence.captureOpening(at: url)
    return (url, opening.ancestry, opening.handle)
  }
}

/// Pathname authorization is checked separately. Neither route nor caller participates here.
struct SharedResourceIdentity: Codable, Hashable, Comparable {
  let parent: FileObjectIdentity
  let basename: String

  var orderingKey: String {
    "\(parent.device):\(parent.inode):\(parent.kind):\(basename.utf8.count):\(basename)"
  }
  var directoryName: String { FileHash.sha256Hex(data: Data(orderingKey.utf8)) }
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.parent == rhs.parent && lhs.basename.utf8.elementsEqual(rhs.basename.utf8)
  }
  func hash(into hasher: inout Hasher) {
    hasher.combine(parent)
    hasher.combine(Data(basename.utf8))
  }
  static func < (lhs: Self, rhs: Self) -> Bool {
    lhs.orderingKey.utf8.lexicographicallyPrecedes(rhs.orderingKey.utf8)
  }

  func validate() throws {
    guard parent.isDirectory,
      !basename.isEmpty, basename != ".", basename != "..",
      !basename.contains("/"), !basename.contains("\\"), !basename.contains("\0")
    else {
      throw CoreError.invalidState("unregistered shared transaction resource")
    }
  }
}

struct SharedReservation: Codable, Equatable {
  let version: Int
  let resource: SharedResourceIdentity
  let scope: String
  let owner: String
  let journal: UUID
}

/// An opened, verified physical coordination domain. Its lock inode is never removed.
final class SharedResource {
  private struct ParentValidationKey: Hashable {
    let loader: Data
    let descendants: [Data]
    let parent: Data
    let identity: FileObjectIdentity
  }

  static let metadataName = ".facet-native"
  let identity: SharedResourceIdentity
  let route: NativeTargetRoute
  let parent: DirectoryHandle
  let metadata: DirectoryHandle?
  let ancestry: DirectoryAccessEvidence
  private let baseAccess: FileAccessEvidence?
  private let metadataAccess: FileAccessEvidence?
  let authority: NativeRootAuthority
  private let parentValidationKey: ParentValidationKey
  private var lockDescriptor: Int32?
  private var lockAccess: FileAccessEvidence?

  var receiptPath: String { route.metadata + "/receipt" }

  init(
    store: StateStore, route: NativeTargetRoute = .claudeMCPLocal, create: Bool,
    existingRoot: ExistingProjectRoot? = nil, projectRoot: DirectoryHandle? = nil,
    onReadLocation: ((URL) -> Void)? = nil
  ) throws {
    guard route.shared else { throw CoreError.invalidState("project route has no shared resource") }
    self.route = NativeTargetRoute.targetRoute(route.root)!
    authority = try route.rootAuthority(store.environment)
    let url = try authority.plannedPhysicalDirectory
    if let existingRoot, let projectRoot,
      url.path.utf8.elementsEqual(projectRoot.url.path.utf8)
        || url.path.utf8.starts(with: (projectRoot.url.path + "/").utf8)
    {
      let opening = try DirectoryAccessEvidence.captureOpening(at: url)
      guard let anchored = try existingRoot.descendant(at: url, from: projectRoot, create: create)
      else { throw CoreError.invalidState("shared target escaped the admitted project root") }
      parent = anchored
      ancestry =
        try opening.handle == nil ? DirectoryAccessEvidence.capture(at: url) : opening.ancestry
    } else {
      try existingRoot?.validate()
      if create {
        let opening = try DirectoryAccessEvidence.captureCreating(at: url)
        parent = opening.handle
        ancestry = opening.ancestry
      } else {
        let opening = try DirectoryAccessEvidence.captureOpening(at: url)
        guard let handle = opening.handle else {
          throw CoreError.unsafePath("unsafe directory: \(url.path)")
        }
        parent = handle
        ancestry = opening.ancestry
      }
    }
    let parentIdentity = try parent.objectIdentity
    guard ancestry.directories.last?.identity == parentIdentity else {
      throw CoreError.invalidState("shared target parent identity changed")
    }
    identity = SharedResourceIdentity(parent: parentIdentity, basename: route.basename)
    parentValidationKey = ParentValidationKey(
      loader: Data(authority.loader.path.utf8),
      descendants: authority.descendants.map { Data($0.utf8) },
      parent: Data(parent.url.path.utf8), identity: identity.parent)
    // Record the intended private domain before opening it: missing entries or invalid access
    // can stop admission before a SharedResource exists.
    let baseURL = parent.url.appendingPathComponent(Self.metadataName)
    let metadataURL = baseURL.appendingPathComponent(identity.directoryName)
    onReadLocation?(baseURL)
    onReadLocation?(metadataURL)
    onReadLocation?(metadataURL.appendingPathComponent("lock"))
    func child(_ parent: DirectoryHandle, _ name: String) throws
      -> (DirectoryHandle, FileAccessEvidence)?
    {
      let handle: DirectoryHandle
      if create {
        handle = try parent.openOrCreatePrivateDirectory(name)
      } else if try parent.info(name) != nil {
        handle = try parent.child(name)
      } else {
        return nil
      }
      let access = try FileAccessEvidence.read(descriptor: handle.descriptor)
      try access.requirePrivate()
      try access.requireNonReplaceableDirectory(
        descriptor: handle.descriptor, protectingOwner: geteuid())
      guard try parent.info(name).map(FileObjectIdentity.init) == access.evidence.identity else {
        throw CoreError.invalidState("shared coordination directory changed")
      }
      return (handle, access.evidence)
    }
    if let (base, access) = try child(parent, Self.metadataName) {
      baseAccess = access
      let leaf = try child(base, identity.directoryName)
      metadata = leaf?.0
      metadataAccess = leaf?.1
    } else {
      baseAccess = nil
      metadata = nil
      metadataAccess = nil
    }

  }

  func bindLock(_ descriptor: Int32) throws {
    guard descriptor >= 0 else { return }
    lockDescriptor = descriptor
    lockAccess = try FileAccessEvidence.requirePrivate(descriptor: descriptor)
    try validate()
  }

  func validate() throws {
    try validateLock()
    try validateParent()
    try validateMetadataWithValidatedParent()
  }

  /// Each pass revalidates the root and every domain's lock and metadata.
  static func validateAll(_ resources: [SharedResource]) throws {
    var parents: [ParentValidationKey: DirectoryAccessEvidence] = [:]
    for resource in resources {
      try resource.validateLock()
      if let ancestry = parents[resource.parentValidationKey] {
        guard ancestry == resource.ancestry else {
          throw CoreError.invalidState("filesystem access ancestry changed during preparation")
        }
      } else {
        try resource.validateParent()
        parents[resource.parentValidationKey] = resource.ancestry
      }
      try resource.validateMetadataWithValidatedParent()
    }
  }

  private func validateLock() throws {
    if let descriptor = lockDescriptor, let access = lockAccess {
      guard let metadata,
        try metadata.info("lock").map(FileObjectIdentity.init) == access.identity
      else {
        throw CoreError.invalidState("held shared coordination lock identity changed")
      }
      try access.validate(descriptor: descriptor)
    }
  }

  private func validateParent() throws {
    let current = try authority.captureOpening()
    if current.url.path.utf8.elementsEqual(parent.url.path.utf8) {
      guard current.ancestry == ancestry else {
        throw CoreError.invalidState("filesystem access ancestry changed during preparation")
      }
    } else {
      // An equivalent loader spelling does not replace the original pathname's evidence.
      try ancestry.validate(at: parent.url)
    }
    guard current.handle != nil, current.ancestry.directories.last?.identity == identity.parent
    else { throw CoreError.invalidState("shared target parent identity changed") }
  }

  private func validateMetadataWithValidatedParent() throws {
    guard let metadata, let baseAccess, let metadataAccess else { return }
    let base = try parent.child(Self.metadataName)
    let name = metadata.url.lastPathComponent
    let current = try base.child(name)
    let observedBase = try FileAccessEvidence.read(descriptor: base.descriptor)
    let observedLeaf = try FileAccessEvidence.read(descriptor: current.descriptor)
    try observedBase.requireNonReplaceableDirectory(
      descriptor: base.descriptor, protectingOwner: observedLeaf.evidence.owner)
    try observedLeaf.requireNonReplaceableDirectory(
      descriptor: current.descriptor, protectingOwner: geteuid())
    guard observedBase.evidence == baseAccess, observedLeaf.evidence == metadataAccess,
      try parent.info(Self.metadataName).map(FileObjectIdentity.init) == baseAccess.identity,
      try base.info(name).map(FileObjectIdentity.init) == metadataAccess.identity
    else {
      throw CoreError.invalidState("filesystem access ancestry changed during preparation")
    }
    try observedLeaf.requirePrivate()
  }

  func reservation() throws -> SharedReservation? {
    try validate()
    guard let metadata, try metadata.info("reservation") != nil else { return nil }
    let access = try metadata.requirePrivateAccess("reservation")
    let value: SharedReservation
    do {
      value = try StateStore.decode(
        metadata.read("reservation", maximumBytes: 16_384), as: SharedReservation.self)
    } catch let exhaustion as OpenFileLimitError {
      throw exhaustion
    } catch { throw CoreError.invalidState("invalid shared reservation; owner action required") }
    guard value.version == 1, value.resource == identity, !value.scope.isEmpty,
      !value.owner.isEmpty
    else { throw CoreError.invalidState("invalid shared reservation ownership") }
    _ = try metadata.requirePrivateAccess("reservation", matching: access)
    return value
  }

  static func temporaryName(_ journal: UUID) -> String { "reservation-\(journal.uuidString).new" }

  func inspect(journal: TransactionJournal?, scope: String) throws {
    try validate()
    guard let metadata else { return }
    let own = journal.map { Self.temporaryName($0.id) }
    for name in try metadata.names() where name.hasPrefix("reservation-") {
      guard name == own, journal?.footprint.contains(identity) == true else {
        throw CoreError.invalidState(
          "pending shared reservation construction; owner action required")
      }
      // A durable intent owns the exact slot even when its bytes are incomplete.
      _ = try metadata.requirePrivateAccess(name)
    }
    if let reservation = try reservation() {
      guard reservation.scope == scope, reservation.journal == journal?.id,
        journal?.footprint.contains(identity) == true
      else {
        throw CoreError.recoveryPending(
          "Shared target requires recovery by \(reservation.owner), journal \(reservation.journal.uuidString)"
        )
      }
    } else if journal?.reservationsReady == true, journal?.finalized == false,
      journal?.footprint.contains(identity) == true
    {
      throw CoreError.invalidState("ready shared transaction is missing its reservation")
    }
  }

  func reserve(_ journal: TransactionJournal, owner: String, checkpoint: (String) throws -> Void)
    throws
  {
    guard let metadata, journal.footprint.contains(identity), !journal.reservationsReady else {
      throw CoreError.invalidState("missing durable shared reservation intent")
    }
    try inspect(journal: journal, scope: journal.scope)
    guard try reservation() == nil else { return }
    let name = Self.temporaryName(journal.id)
    guard try metadata.info(name) == nil else {
      throw CoreError.invalidState("unfinished shared reservation needs recovery")
    }
    let file = try metadata.createPrivateFile(name)
    try checkpoint("reservation.created")
    let record = SharedReservation(
      version: 1, resource: identity, scope: journal.scope, owner: owner, journal: journal.id)
    let bytes = try StateStore.encode(record)
    let middle = bytes.count / 2
    try file.write(bytes.prefix(middle))
    try checkpoint("reservation.halfWritten")
    try file.write(bytes.suffix(from: middle))
    try checkpoint("reservation.written")
    try metadata.move(name, to: metadata, named: "reservation", mode: .exclusive) {
      try checkpoint("reservation.published")
    }
    try checkpoint("reservation.synced")
  }

  func validateFinalized(_ journal: TransactionJournal) throws {
    try validate()
    guard let metadata else { throw CoreError.invalidState("shared metadata is missing") }
    let name = Self.temporaryName(journal.id)
    if try metadata.info(name) != nil { _ = try metadata.requirePrivateAccess(name) }
    if let record = try reservation(), record.journal == journal.id,
      record.scope != journal.scope
    {
      throw CoreError.invalidState("finalized reservation owner changed")
    }
  }

  /// Finalized journals may encounter a newer owner's final reservation. Never remove it.
  func release(_ journal: TransactionJournal, checkpoint: (String) throws -> Void) throws {
    try validate()
    guard let metadata else { throw CoreError.invalidState("shared metadata is missing") }
    let name = Self.temporaryName(journal.id)
    if try metadata.info(name) != nil {
      let access = try metadata.requirePrivateAccess(name)
      try metadata.remove(name, identity: access.identity)
    }
    if let record = try reservation(), record.journal == journal.id {
      guard record.scope == journal.scope, record.resource == identity else {
        throw CoreError.invalidState("shared reservation owner changed")
      }
      let access = try metadata.requirePrivateAccess("reservation")
      try metadata.remove("reservation", identity: access.identity)
      try checkpoint("reservation.removed")
    } else if !journal.finalized, journal.reservationsReady {
      throw CoreError.invalidState("ready shared transaction lost its reservation")
    }
    try metadata.sync()
  }
}

/// Absence has no physical resource key. Only read admission may carry this evidence;
/// a writer must create and open the real parent before deriving its coordination domain.
struct AbsentSharedRoot {
  let route: NativeTargetRoute
  let authority: NativeRootAuthority
  let physical: URL
  let ancestry: DirectoryAccessEvidence

  init?(store: StateStore, route: NativeTargetRoute) throws {
    authority = try route.rootAuthority(store.environment)
    let opening = try authority.captureOpening()
    physical = opening.url
    ancestry = opening.ancestry
    guard opening.handle == nil else { return nil }
    self.route = route
  }

  func remainsAbsent() throws -> Bool {
    let current = try authority.captureOpening()
    guard current.url.path.utf8.elementsEqual(physical.path.utf8) else {
      throw CoreError.invalidState("registered native root changed during inspection")
    }
    guard current.ancestry.directories.starts(with: ancestry.directories) else {
      throw CoreError.invalidState("registered native ancestry changed during inspection")
    }
    return current.handle == nil
  }
}

/// Synchronous, thread-confined admission for scope and shared-resource locks.
final class TransactionLockContext {
  private static let threadKey = "sh.kagome.facet.transaction-lock-context"
  let scopeURL: URL
  let resources: [SharedResource]
  var createdAncestry: [(URL, DirectoryAccessEvidence)] = []
  let admissions: [SharedResource]
  private let resourcesByIdentity: [SharedResourceIdentity: SharedResource]
  private let admissionsByRoot: [String: SharedResource]
  let requestedRoutes: Set<NativeTargetRoute>
  let writable: Bool
  let requestedShared: Bool
  let absentRoots: [AbsentSharedRoot]
  let installations: [SkillInstallationTarget]
  private let installationAuthorities: [SkillInstallationTarget]
  var existingProjectRoot: ExistingProjectRoot?
  var projectRootDirectory: DirectoryHandle?
  private var scopeDirectory: DirectoryHandle?
  private var scopeIdentity: String?
  private var scopeDurablyAdmitted = false
  private var scopeDescriptor: Int32?
  private var scopeLockIdentity: FileObjectIdentity?
  private var codexCommandLocks: [Data: CodexHostCommandLock] = [:]

  /// The scope owns these leases through commit and recovery. Acquisition must never
  /// wait because host commands take the same lock before entering a scope read.
  func excludeCodexHostCommands(at target: URL, createParent: Bool = true) throws {
    let key = Data(target.path.utf8)
    guard codexCommandLocks[key] == nil else { return }
    try requireWriterScope()
    if createParent {
      codexCommandLocks[key] = try CodexHostCommandLock.acquire(for: target)
    } else if let lock = try CodexHostCommandLock.acquireIfParentExists(for: target) {
      codexCommandLocks[key] = lock
    }
  }

  init(
    store: StateStore, resources: [SharedResource], writable: Bool, requestedShared: Bool,
    absentRoots: [AbsentSharedRoot] = [], admissions: [SharedResource] = [],
    requestedRoutes: Set<NativeTargetRoute> = [], installations: [SkillInstallationTarget] = []
  ) {
    scopeURL = store.physicalDirectory
    self.resources = resources
    self.admissions = admissions.isEmpty ? resources : admissions
    resourcesByIdentity = Dictionary(
      resources.map { ($0.identity, $0) }, uniquingKeysWith: { first, _ in first })
    admissionsByRoot = Dictionary(
      self.admissions.map { ($0.route.root, $0) }, uniquingKeysWith: { first, _ in first })
    self.requestedRoutes = requestedRoutes
    self.writable = writable
    self.requestedShared = requestedShared
    self.absentRoots = absentRoots
    self.installations = installations
    installationAuthorities = SkillInstallationTarget.distinctAuthorities(installations)
  }

  static var currentForDisplay: TransactionLockContext? {
    Thread.current.threadDictionary[threadKey] as? TransactionLockContext
  }

  static var isHeld: Bool { Thread.current.threadDictionary[threadKey] != nil }

  static func current(_ store: StateStore) -> TransactionLockContext? {
    let context = Thread.current.threadDictionary[threadKey] as? TransactionLockContext
    return context?.scopeURL.path == store.physicalDirectory.path ? context : nil
  }

  func run<T>(_ body: () throws -> T) throws -> T {
    guard Thread.current.threadDictionary[Self.threadKey] == nil else {
      throw CoreError.invalidState("nested scope operations cannot acquire transaction locks")
    }
    Thread.current.threadDictionary[Self.threadKey] = self
    defer {
      codexCommandLocks.removeAll()
      Thread.current.threadDictionary.removeObject(forKey: Self.threadKey)
    }
    return try body()
  }

  static func validateHeldScope(_ identity: String, matching directory: DirectoryHandle) throws
    -> Bool
  {
    guard let context = currentForDisplay else { return false }
    try context.validateScope()
    guard let bound = context.scopeDirectory else { return false }
    guard context.scopeIdentity == identity else {
      throw CoreError.invalidState("transaction belongs to another held scope")
    }
    return try bound === directory || directory.identity == identity
  }

  func bindScope(_ directory: DirectoryHandle, descriptor: Int32, durablyAdmitted: Bool = false)
    throws
  {
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      try directory.info("scope.lock").map(FileObjectIdentity.init) == FileObjectIdentity(info)
    else { throw CoreError.invalidState("scope lock changed during admission") }
    scopeDirectory = directory
    scopeIdentity = try directory.identity
    scopeDescriptor = descriptor
    scopeLockIdentity = FileObjectIdentity(info)
    try validateScope()
    scopeDurablyAdmitted = writable && durablyAdmitted
  }

  func durablyAdmittedScope() throws -> DirectoryHandle? {
    guard scopeDurablyAdmitted else { return nil }
    try validateScope()
    return scopeDirectory
  }

  func validateScope() throws {
    for target in installationAuthorities { try target.validateAuthority() }
    let project = try existingProjectRoot?.openValidated()
    guard let directory = scopeDirectory else { return }
    let object = try directory.objectIdentity
    let current: FileObjectIdentity
    if let project {
      current = try project.child(".agents").child(".facet").objectIdentity
    } else {
      current = try DirectoryHandle(at: directory.url).objectIdentity
    }
    var info = stat()
    guard let descriptor = scopeDescriptor, let identity = scopeLockIdentity,
      fstat(descriptor, &info) == 0, FileObjectIdentity(info) == identity, current == object,
      try directory.info("scope.lock").map(FileObjectIdentity.init) == identity
    else { throw CoreError.invalidState("held transaction scope or lock identity changed") }
  }

  func requireWriterScope() throws {
    guard writable, scopeDirectory != nil else {
      throw CoreError.invalidState("shared commit requires a held scope writer descriptor")
    }
    try validateScope()
  }

  func requireHeldScope() throws {
    guard scopeDirectory != nil else {
      throw CoreError.invalidState("publication requires a held scope lock")
    }
    try validateScope()
  }

  func resource(_ identity: SharedResourceIdentity? = nil) throws -> SharedResource {
    try validateScope()
    let resource =
      if let identity {
        resourcesByIdentity[identity]
      } else {
        resources.count == 1 ? resources.first : nil
      }
    guard let resource else {
      throw CoreError.invalidState("shared target is outside the held request footprint")
    }
    try resource.validate()
    return resource
  }

  func resource(for route: NativeTargetRoute) throws -> SharedResource {
    guard let resource = admissionsByRoot[route.root] else {
      throw CoreError.invalidState("shared target is outside the held request footprint")
    }
    if resource !== resourcesByIdentity[resource.identity] { try resource.validate() }
    return try self.resource(resource.identity)
  }

  func absentRoot(for route: NativeTargetRoute) throws -> AbsentSharedRoot? {
    guard !writable, let absent = absentRoots.first(where: { $0.route.root == route.root }) else {
      return nil
    }
    guard try absent.remainsAbsent() else { throw CoordinationReadmission.required }
    return absent
  }

  func targetDirectory(for route: NativeTargetRoute) throws -> URL {
    if let absent = try absentRoot(for: route) { return absent.physical }
    return try resource(for: route).parent.url
  }

  func validate(_ journal: TransactionJournal, scope: DirectoryHandle) throws {
    try journal.validateCoordination()
    try validateScope()
    guard try scope.identity == journal.scope else {
      throw CoreError.invalidState("transaction scope identity changed")
    }
    for identity in journal.footprint {
      guard let resource = resourcesByIdentity[identity] else {
        throw CoreError.invalidState("shared target is outside the held request footprint")
      }
      try resource.validate()
      if !journal.finalized { try resource.inspect(journal: journal, scope: journal.scope) }
    }
  }
}

private enum SharedCoordinationFrame {
  case lock(FileLock.CoordinationDescriptor)
  case missingMetadata(SharedResource)
}

extension StateStore {
  func requireProjectNativeAuthority(at destination: URL) throws {
    if scope == .project,
      try NativeTargetRoute.userRoute(at: destination, environment: environment) != nil
    {
      throw CoreError.unsafePath("project target coincides with a registered shared user target")
    }
  }

  package func nativeTarget(for route: NativeTargetRoute) throws -> MaterializationTarget {
    guard route.permits(scope) else {
      throw CoreError.unsafePath("project native targets require their project scope")
    }
    if !route.shared, route.isNamed {
      let target = try route.physicalDirectory(environment).appendingPathComponent(route.basename)
      _ = try coordinationRoute(for: route)
      if route.isContainer {
        for shared in NativeTargetRoute.allCases where shared.shared && shared.permits(.user) {
          let parent = try shared.rootAuthority(environment, validateExistingOverride: false)
            .plannedPhysicalDirectory
          if parent.path.utf8.elementsEqual(target.path.utf8)
            || parent.path.utf8.starts(with: (target.path + "/").utf8)
          {
            throw CoreError.unsafePath("registered container encloses a shared native loader")
          }
        }
      }
    }
    var canonical = route
    let parent: URL
    let coordinated = try coordinationRoute(for: route)
    if let coordinated, let context = TransactionLockContext.current(self) {
      let held = try context.targetDirectory(for: coordinated)
      parent = route.shared ? held : try route.physicalDirectory(environment)
      if route.shared, try context.absentRoot(for: coordinated) == nil {
        canonical = try context.resource(for: coordinated).route
      }
    } else {
      parent = try route.physicalDirectory(environment)
    }
    if !route.shared, let context = TransactionLockContext.current(self) {
      for candidate in context.requestedRoutes.filter({ !$0.shared && $0.permits(scope) }).sorted(
        by: {
          $0.rawValue.utf8.lexicographicallyPrecedes($1.rawValue.utf8)
        }) where candidate.basename.utf8.elementsEqual(route.basename.utf8)
      {
        if try candidate.physicalDirectory(environment).path.utf8.elementsEqual(parent.path.utf8) {
          canonical = candidate
          break
        }
      }
    }
    return MaterializationTarget(
      url: parent.appendingPathComponent(route.basename),
      path: canonical.root + "/" + canonical.basename, scope: stateDirectory)
  }

  /// Acquire the union before the scope lock, rechecking optimistic reads on unwind.
  func withCoordination<T>(
    routes: Set<NativeTargetRoute>, installations: [SkillInstallationTarget] = [], writable: Bool,
    checkpoint: (String) throws -> Void = { _ in },
    existingRoot: ExistingProjectRoot? = nil, projectRoot: DirectoryHandle? = nil,
    onReadLocation: ((URL) -> Void)? = nil,
    _ body: () throws -> T
  ) throws -> T {
    func recordAncestry(_ url: URL) {
      guard let onReadLocation else { return }
      var ancestor = url.standardizedFileURL
      while true {
        onReadLocation(ancestor)
        guard ancestor.path != "/" else { return }
        ancestor.deleteLastPathComponent()
      }
    }
    try existingRoot?.validate()
    if TransactionLockContext.isHeld {
      throw CoreError.invalidState("nested scope lock acquisition")
    }
    guard routes.allSatisfy({ $0.permits(scope) }) else {
      throw CoreError.unsafePath("registered native request belongs to another scope")
    }
    for target in SkillInstallationTarget.distinctAuthorities(installations) {
      try target.validateAuthority()
    }
    try paths.validate()
    var installationResolver = SkillInstallationTargetResolver(store: self)
    for target in installations {
      let current = try installationResolver.target(
        for: target.agent, named: target.name, root: target.ledgerRoot)
      guard current.scope.path.utf8.elementsEqual(target.scope.path.utf8),
        current.url.path.utf8.elementsEqual(target.url.path.utf8),
        current.footprint == target.footprint
      else { throw CoreError.invalidState("installation authority changed before admission") }
    }
    let installationRoutes = installations.reduce(into: Set<NativeTargetRoute>()) {
      $0.formUnion($1.footprint)
    }
    for route in routes where !route.shared && route.isNamed { _ = try nativeTarget(for: route) }
    while true {
      let before = try pendingCoordinationJournal(diagnosing: !writable)
      var resources: [SharedResource] = []
      var createdAncestry: [(URL, DirectoryAccessEvidence)] = []
      if writable {
        let evidence = try DirectoryAccessEvidence.capture(at: physicalDirectory)
        if evidence.directories.count < physicalDirectory.pathComponents.count {
          createdAncestry.append((physicalDirectory, evidence))
        }
      }
      var absentRoots: [AbsentSharedRoot] = []
      let pending = before?.footprint ?? []
      var admissions: [SharedResource] = []
      let recoveryRoutes = Set(
        (before?.entries ?? []).compactMap { entry in
          entry.coordinationRoot.flatMap { NativeTargetRoute.sharedRoute($0) }
            ?? NativeTargetRoute.sharedRoute(entry.path)
            ?? NativeTargetRoute.metadataRoute(entry.path)
        })
      var requested = Set(try routes.compactMap { try coordinationRoute(for: $0) })
      requested.formUnion(installationRoutes)
      let requestedShared = !requested.isEmpty
      requested.formUnion(recoveryRoutes)
      let ordered = requested.sorted { left, right in
        let leftPending = recoveryRoutes.contains(left)
        let rightPending = recoveryRoutes.contains(right)
        return leftPending == rightPending ? left.rawValue < right.rawValue : leftPending
      }
      let physicalTargets = try ordered.map { route in
        if onReadLocation != nil {
          let authority = try route.rootAuthority(environment, validateExistingOverride: false)
          recordAncestry(authority.loader)
          recordAncestry(authority.logicalDirectory)
          recordAncestry(try authority.plannedPhysicalDirectory)
        }
        return try route.physicalDirectory(environment).appendingPathComponent(route.basename)
      }
      var checkedAncestors = Set<Data>()
      var routeLookup = NativeTargetRoute.UserRouteLookup(environment: environment)
      for parent in physicalTargets.map({ $0.deletingLastPathComponent() }) {
        var ancestor = parent
        while ancestor.path != "/", checkedAncestors.insert(Data(ancestor.path.utf8)).inserted {
          if let enclosing = try routeLookup.route(at: ancestor), enclosing.isContainer {
            throw CoreError.unsafePath("native coordination would be inside a registered container")
          }
          ancestor.deleteLastPathComponent()
        }
      }
      for (index, target) in physicalTargets.enumerated() {
        for (other, nested) in physicalTargets.enumerated() where index != other {
          let parent = nested.deletingLastPathComponent()
          if parent.path.utf8.elementsEqual(target.path.utf8)
            || parent.path.hasPrefix(target.path + "/")
          {
            throw CoreError.unsafePath("nested native coordination domains conflict")
          }
        }
      }
      for route in ordered {
        let recovering = recoveryRoutes.contains(route)
        if writable, !recovering, let absent = try AbsentSharedRoot(store: self, route: route) {
          createdAncestry.append((absent.physical, absent.ancestry))
        }
        if !writable, !recovering, let absent = try AbsentSharedRoot(store: self, route: route) {
          absentRoots.append(absent)
          continue
        }
        let resource: SharedResource
        do {
          resource = try SharedResource(
            store: self, route: route, create: writable && !recovering,
            existingRoot: existingRoot, projectRoot: projectRoot,
            onReadLocation: onReadLocation)
        } catch let exhaustion as OpenFileLimitError {
          throw exhaustion
        } catch {
          if recovering {
            throw CoreError.invalidState(
              "shared recovery requires the original registered runtime context and verifiable coordination metadata"
            )
          }
          throw error
        }
        if recovering {
          guard pending.contains(resource.identity), let metadata = resource.metadata,
            try metadata.info("lock") != nil
          else {
            throw CoreError.invalidState(
              "shared recovery requires the original runtime context and coordination lock")
          }
        }
        admissions.append(resource)
        if !resources.contains(where: { $0.identity == resource.identity }) {
          resources.append(resource)
        }
      }
      guard pending.allSatisfy({ identity in resources.contains { $0.identity == identity } })
      else {
        throw CoreError.invalidState("shared recovery footprint has no registered runtime resource")
      }
      let context = TransactionLockContext(
        store: self, resources: resources.sorted { $0.identity < $1.identity }, writable: writable,
        requestedShared: requestedShared, absentRoots: absentRoots,
        admissions: admissions, requestedRoutes: routes, installations: installations)
      context.createdAncestry = createdAncestry
      context.existingProjectRoot = existingRoot
      context.projectRootDirectory = projectRoot
      var frames: [SharedCoordinationFrame] = []
      frames.reserveCapacity(context.resources.count)
      var outcome = Result {
        for (index, resource) in context.resources.enumerated() {
          guard let metadata = resource.metadata else {
            frames.append(.missingMetadata(resource))
            continue
          }
          let url = metadata.url.appendingPathComponent("lock")
          if writable {
            try metadata.ensurePrivateFile("lock")
            _ = try metadata.requirePrivateAccess("lock")
          }
          let lock = try FileLock.acquireCoordinationDescriptor(
            at: url, writable: writable,
            checkpoint: { try checkpoint("shared.\(index).lock." + $0) })
          frames.append(.lock(lock))
          try resource.bindLock(lock.descriptor)
          try resource.validate()
        }
        let result = Result { try context.run { try body() } }
        for absent in absentRoots where try !absent.remainsAbsent() {
          throw CoordinationReadmission.required
        }
        return try result.get()
      }

      // An outer observation can override a success, failure or requested readmission.
      while let frame = frames.popLast() {
        do {
          switch frame {
          case .lock(let lock):
            try lock.finish()
          case .missingMetadata(let resource):
            let current = try SharedResource(
              store: self, route: resource.route, create: false, onReadLocation: onReadLocation)
            if current.metadata != nil { throw CoordinationReadmission.required }
          }
        } catch {
          outcome = .failure(error)
        }
      }
      // The scope-lock body checks that the preflight footprint still covers the journal.
      do {
        return try outcome.get()
      } catch CoordinationReadmission.required { continue }
    }
  }

  func pendingCoordinationJournal(diagnosing: Bool = false) throws -> TransactionJournal? {
    guard let directory = try openDirectoryIfPresent() else { return nil }
    let primary = try directory.info(TransactionJournal.fileName) != nil
    let name = primary ? TransactionJournal.fileName : TransactionJournal.incompleteFileName
    guard try directory.info(name) != nil else { return nil }
    do {
      guard let info = try directory.info(name), let limit = Int(exactly: info.st_size), limit >= 0
      else {
        throw CoreError.invalidState("cannot bound pending journal generation")
      }
      let bytes = try directory.read(name, matching: info, maximumBytes: limit)
      let journal = try FileTransaction.readJournal(bytes)
      try journal.validateCoordination()
      return journal
    } catch let exhaustion as OpenFileLimitError {
      throw exhaustion
    } catch {
      // A corrupt journal admits no data callback. The read boundary still takes the
      // scope lock and routes to its pending-recovery diagnostic without writes.
      if diagnosing { return nil }
      throw error
    }
  }

  func verifyCoordinationAdmission() throws {
    guard let context = TransactionLockContext.current(self) else {
      throw CoreError.invalidState("missing held scope coordination context")
    }
    let journal = try pendingCoordinationJournal(diagnosing: !context.writable)
    let held = context.resources.map(\.identity)
    if let journal, !journal.footprint.allSatisfy(held.contains) {
      throw CoordinationReadmission.required
    }
    if !context.requestedShared, journal?.footprint.isEmpty != false, !held.isEmpty {
      throw CoordinationReadmission.required
    }
    let directory = try openDirectoryIfPresent()
    if let journal, context.writable {
      guard let directory else { throw CoreError.invalidState("missing transaction scope") }
      try context.validate(journal, scope: directory)
    }
    try paths.validate()
    var installationResolver = SkillInstallationTargetResolver(store: self)
    for target in context.installations {
      let current = try installationResolver.target(
        for: target.agent, named: target.name, root: target.ledgerRoot)
      guard current.url.path.utf8.elementsEqual(target.url.path.utf8),
        current.footprint == target.footprint
      else { throw CoreError.invalidState("installation authority changed during admission") }
    }
    try SharedResource.validateAll(context.admissions)
    for resource in context.resources {
      if journal?.finalized != true && (context.writable || journal == nil) {
        try resource.inspect(journal: journal, scope: directory?.identity ?? "")
      }
    }
  }

}

enum CoordinationReadmission: Error { case required }

extension Optional where Wrapped == TransactionLockContext {
  func requiredResource(_ identity: SharedResourceIdentity? = nil) throws -> SharedResource {
    guard let context = self else {
      throw CoreError.invalidState("shared target requires a held request footprint")
    }
    return try context.resource(identity)
  }
}

/// Descriptor-derived physical file key. Absence deliberately has no fabricated key.
package struct NativeTargetIdentity: Hashable, Sendable {
  package let device: UInt64
  package let inode: UInt64
  package let kind: UInt32
  package let basename: String
  package static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.kind == rhs.kind
      && lhs.basename.utf8.elementsEqual(rhs.basename.utf8)
  }
  package func hash(into hasher: inout Hasher) {
    hasher.combine(device)
    hasher.combine(inode)
    hasher.combine(kind)
    for byte in basename.utf8 { hasher.combine(byte) }
  }
}

extension StateStore {
  package func nativeTargetIdentity(for route: NativeTargetRoute) throws -> NativeTargetIdentity? {
    let target = try nativeTarget(for: route)
    let parent = target.url.deletingLastPathComponent()
    let opening = try DirectoryAccessEvidence.captureOpening(at: parent)
    guard let descriptor = opening.handle else { return nil }
    let identity = try descriptor.objectIdentity
    return NativeTargetIdentity(
      device: identity.device, inode: identity.inode,
      kind: UInt32(identity.kind), basename: target.url.lastPathComponent)
  }
}

extension StateStore {
  func coordinationRoute(for route: NativeTargetRoute) throws -> NativeTargetRoute? {
    if route.shared { return route }
    let target = try route.physicalDirectory(environment).appendingPathComponent(route.basename)
    guard let shared = try NativeTargetRoute.userRoute(at: target, environment: environment)
    else { return nil }
    guard route.knownReaders == shared.knownReaders, route.isContainer == shared.isContainer else {
      throw CoreError.unsafePath("native alias has incompatible reader or object authority")
    }
    return shared
  }

  func materializationReceiptKey(for path: String) throws -> String {
    try materializationReceiptLocation(for: path).key
  }

  func materializationReceiptLocation(for path: String) throws -> (path: String, key: String) {
    if let route = try TransactionPaths(store: self).coordinationRoute(for: path) {
      let resource = try TransactionLockContext.current(self).requiredResourceForRoute(route)
      return (resource.receiptPath, resource.route.root + "/" + resource.identity.basename)
    }
    return ("state/" + MaterializationReceipts.fileName, path)
  }
}

extension Optional where Wrapped == TransactionLockContext {
  func requiredResourceForRoute(_ route: NativeTargetRoute) throws -> SharedResource {
    guard let context = self else {
      throw CoreError.invalidState("shared target requires its held footprint")
    }
    return try context.resource(for: route)
  }
}
