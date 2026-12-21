import AgentsCore
import Foundation
import NativeDocuments

struct ObservedHostPlugin {
  let id: String
  var name: String
  var installed: Bool?
  var explicit: Bool?
  var effective: Bool?
  var locations: [URL] = []
  var globalDisabled = false
  var projectBundle: URL?
  var manifestDisabled = false
  var conventionalUserBundle: URL?
  var discoveredUserBundle: URL?
  var ambiguousCache = false
  var hasCodexConfigEntry = false
  var claudeInstallationCount = 0
  var claudeInstalledVersion: String?
  var claudeInstalledRowVersion: String?
  var claudeInstalledGitCommitSha: String?
  var claudeDirectoryBundle: URL?
}

struct ClaudeMarketplaceRegistration {
  enum Kind { case directory, file, remote, unknown }

  let kind: Kind
  let origin: String?
}

struct HostPluginInventory {
  var plugins: [String: ObservedHostPlugin] = [:]
  /// A record with an unknown origin still reserves the host's marketplace name.
  var marketplaces: [String: [String?]] = [:]
  var declaredMarketplaces: [String: [String?]] = [:]
  var claudeMarketplaces: [String: ClaudeMarketplaceRegistration] = [:]
  var claudeDirectoryCatalogs: [String: HostMarketplace] = [:]
  var exclusions: [String] = []
  var inheritedExclusions: Set<String> = []
  var antigravityRegistration = AntigravityProjectRegistration()
}

private struct AntigravityDiscoveryEntry {
  let path: String
  let include: [String]
  let exclude: [String]

  static func read(_ value: NativeValue?) throws -> [Self] {
    try HostPluginDocuments.list(value).compactMap { entry in
      let fields = try HostPluginDocuments.fields(entry)
      guard let path = fields["path"]?.hostString, !path.isEmpty else { return nil }
      return try .init(
        path: path, include: HostPluginDocuments.strings(fields["include_only"]),
        exclude: HostPluginDocuments.strings(fields["exclude"]))
    }
  }

  func admits(_ id: String) -> Bool {
    (include.isEmpty || include.contains(id)) && !exclude.contains(id)
  }

  func url(relativeTo base: URL) -> URL {
    URL(fileURLWithPath: path.hasPrefix("/") ? path : base.path + "/" + path)
  }

  func points(to destination: URL, relativeTo base: URL) -> Bool {
    let url = url(relativeTo: base)
    guard !url.path.utf8.contains(0) else { return false }
    if let real = PathSafety.realPath(url.path) {
      return PathSafety.realPath(destination.path)?.utf8.elementsEqual(real.utf8) == true
    }
    return !url.pathComponents.contains("..")
      && url.standardizedFileURL.path.utf8.elementsEqual(destination.standardizedFileURL.path.utf8)
  }
}

struct AntigravityProjectRegistration {
  fileprivate var entries: [AntigravityDiscoveryEntry] = []
  fileprivate var inheritedCatalog = false
  fileprivate var admittedPaths: [Data: String] = [:]
}

struct HostPluginLocations: Sendable {
  let environment: RuntimeEnvironment
  var project: URL { environment.projectDirectory }

  func antigravityRegistration(
    for id: String, registration: AntigravityProjectRegistration, observed: URL?
  ) throws -> String? {
    let catalogPath = HostPluginConfigurationRoute.antigravityLocalPluginsPath
    let bundlePath = catalogPath + "/" + id
    let catalog = project.appendingPathComponent(catalogPath)
    let bundle = project.appendingPathComponent(bundlePath)
    if let observed, observed.lastPathComponent.utf8.elementsEqual(id.utf8),
      let physical = PathSafety.realPath(observed.path),
      PathSafety.realPath(bundle.path)?.utf8.elementsEqual(physical.utf8) == true
    {
      return nil
    }
    guard let projectRoot = PathSafety.realPath(project.path) else {
      throw CoreError.notFound(project.path)
    }
    let catalogEntries = registration.entries.filter { $0.points(to: catalog, relativeTo: project) }
    let bundleEntries = registration.entries.filter { $0.points(to: bundle, relativeTo: project) }
    if catalogEntries.contains(where: { $0.admits(id) })
      || bundleEntries.contains(where: { entry in
        let url = entry.url(relativeTo: project)
        let exposed =
          Self.admittedAntigravityURL(url, projectRoot: projectRoot) ?? url.standardizedFileURL
        return exposed.lastPathComponent.utf8.elementsEqual(id.utf8) && entry.admits(id)
      })
    {
      return nil
    }
    if registration.inheritedCatalog || !catalogEntries.isEmpty || !bundleEntries.isEmpty {
      return bundlePath
    }
    // A direct catalog entry can expose new siblings or shadow bundles discovered by inheritance.
    for candidate in try HostPluginDocuments.directory(catalog) {
      let name = candidate.lastPathComponent
      if !name.utf8.elementsEqual(id.utf8),
        let physical = PathSafety.realPath(candidate.path),
        PathSafety.isContained(physical, in: projectRoot),
        registration.admittedPaths[Data(name.utf8)]?.utf8.elementsEqual(physical.utf8) != true,
        Self.isDirectory(candidate)
      {
        return bundlePath
      }
    }
    return catalogPath
  }
  var codexUser: URL {
    AgentRegistry.userSkillsDirectory(for: .codex, environment: environment)
      .deletingLastPathComponent()
  }
  var claudeUser: URL {
    AgentRegistry.userSkillsDirectory(for: .claudeCode, environment: environment)
      .deletingLastPathComponent()
  }
  var antigravityUser: URL { environment.homeDirectory.appendingPathComponent(".gemini/config") }
  var antigravityProject: URL { project.appendingPathComponent(".agents/plugins.json") }

  func codexConfig(_ scope: InstallScope) -> URL {
    (scope == .user ? codexUser : project.appendingPathComponent(".codex"))
      .appendingPathComponent("config.toml")
  }

  func claudeSettings(_ scope: ClaudePluginScope) -> URL {
    switch scope {
    case .user: claudeUser.appendingPathComponent("settings.json")
    case .project: project.appendingPathComponent(".claude/settings.json")
    case .local: project.appendingPathComponent(".claude/settings.local.json")
    }
  }

  func validateClaudeAuthority(_ selection: ClaudePluginScope, scope: InstallScope) throws {
    guard scope == .user ? selection == .user : selection != .user else {
      throw CoreError.unsupported("Claude Code plugin scope exceeds declaration authority.")
    }
    guard scope == .project else { return }
    let file = claudeSettings(selection)
    let root = project.resolvingSymlinksInPath()
    let parent = file.deletingLastPathComponent()
    let resolved = parent.resolvingSymlinksInPath().appendingPathComponent(file.lastPathComponent)
    let userSettings = claudeSettings(.user).resolvingSymlinksInPath()
    guard PathSafety.isContained(resolved, in: root),
      !resolved.path.utf8.elementsEqual(userSettings.path.utf8),
      (try? FileManager.default.destinationOfSymbolicLink(atPath: file.path)) == nil,
      (try? FileManager.default.destinationOfSymbolicLink(atPath: parent.path)) == nil
        || PathSafety.realPath(parent.path) != nil
    else {
      throw CoreError.unsupported("Claude Code settings resolve outside project authority.")
    }
  }

  func inventory(
    agent: AgentID, scope: InstallScope, claudeScope: ClaudePluginScope? = nil,
    verifyMarketplace: Bool = false
  ) throws -> HostPluginInventory {
    switch agent {
    case .codex: return try codex(scope, verifyMarketplace: verifyMarketplace)
    case .claudeCode:
      return try claude(
        claudeScope ?? (scope == .user ? .user : .project), scope: scope,
        verifyMarketplace: verifyMarketplace)
    case .cursor: return try cursorInventory(scope)
    case .antigravity: return try antigravity(scope)
    default: return .init()
    }
  }

  private func codex(_ scope: InstallScope, verifyMarketplace: Bool) throws -> HostPluginInventory {
    let user = try HostPluginDocuments.read(codexConfig(.user), format: .toml)
    // The install command runs from the project even when its requested settings scope is user.
    let local =
      scope == .project || verifyMarketplace
      ? try HostPluginDocuments.read(codexConfig(.project), format: .toml) : nil
    let globalEntries = try HostPluginDocuments.fields(user?.hostValue(["plugins"]))
    let localEntries = try HostPluginDocuments.fields(
      scope == .project ? local?.hostValue(["plugins"]) : nil)
    var result = HostPluginInventory()
    for document in [user, local] {
      let registrations = try HostPluginDocuments.fields(document?.hostValue(["marketplaces"]))
      for (name, value) in registrations {
        let fields = try HostPluginDocuments.fields(value)
        let type = fields["source_type"]?.hostString
        let origin = fields["source"]?.hostString
        result.marketplaces[name, default: []].append(
          (type == "local" || type == "git") && fields["ref_name"] == nil ? origin : nil)
      }
    }
    var cache: [String: (bundle: URL, ambiguous: Bool)] = [:]
    let cacheRoot = codexUser.appendingPathComponent("plugins/cache")
    for marketplace in try HostPluginDocuments.directory(cacheRoot)
    where Self.isDirectory(marketplace) {
      for plugin in try HostPluginDocuments.directory(marketplace) where Self.isDirectory(plugin) {
        let versions = try HostPluginDocuments.directory(plugin).sorted {
          $0.lastPathComponent.compare($1.lastPathComponent, options: [.numeric, .literal])
            == .orderedDescending
        }
        let id = plugin.lastPathComponent + "@" + marketplace.lastPathComponent
        for bundle in versions
        where Self.isDirectory(bundle) && (try? isCodexBundle(bundle)) == true {
          if let first = cache[id] {
            cache[id] = (first.bundle, true)
            break
          }
          cache[id] = (bundle, false)
        }
      }
    }
    let catalogPath = ".agents/plugins/marketplace.json"
    let personal = try HostMarketplace.read(at: environment.homeDirectory, manifest: catalogPath)
    let workspace =
      scope == .project || verifyMarketplace
      ? try HostMarketplace.read(at: project, manifest: catalogPath) : nil
    for catalog in [personal, workspace].compactMap({ $0 }) {
      result.marketplaces[catalog.name, default: []].append(catalog.root.path)
    }
    var catalogBundles: [String: URL] = [:]
    if scope == .project {
      for id in localEntries.keys {
        if let bundle = try workspace?.localBundle(for: id) { catalogBundles[id] = bundle }
      }
    }
    for id in Set(cache.keys).union(globalEntries.keys).union(localEntries.keys).sorted() {
      let global = try HostPluginDocuments.fields(globalEntries[id])
      let project = try HostPluginDocuments.fields(localEntries[id])
      let globalToggle = try HostPluginDocuments.boolean(global["enabled"])
      let projectToggle = try HostPluginDocuments.boolean(project["enabled"])
      let bundle = catalogBundles[id] ?? cache[id]?.bundle
      let configured = globalEntries[id] != nil || localEntries[id] != nil
      let installed: Bool? = bundle == nil ? (configured ? nil : false) : (configured ? true : nil)
      result.plugins[id] = .init(
        id: id, name: String(id.split(separator: "@").first ?? Substring(id)),
        installed: installed, explicit: scope == .user ? globalToggle : projectToggle,
        effective: installed == true ? (projectToggle ?? globalToggle ?? true) : nil,
        locations: bundle.map { [$0] } ?? [], ambiguousCache: cache[id]?.ambiguous == true,
        hasCodexConfigEntry: (scope == .user ? globalEntries[id] : localEntries[id]) != nil)
    }
    return result
  }

  enum CodexRemovalCache {
    case absent, present, unverifiable
  }

  /// A vendor uninstall requires proof for every entry under this plugin's cache key.
  func codexRemovalCache(for id: String) -> CodexRemovalCache {
    let parts = id.split(separator: "@", omittingEmptySubsequences: false).map(String.init)
    guard parts.count == 2, parts.allSatisfy(HostPluginDocuments.safeID) else {
      return .unverifiable
    }
    func exactDirectory(_ name: String, in parent: DirectoryHandle) throws -> DirectoryHandle? {
      guard let directory = try parent.directory(name) else { return nil }
      guard try parent.names().contains(where: { $0.utf8.elementsEqual(name.utf8) }) else {
        throw CoreError.unsafePath("Codex cache directory aliases a differently spelled entry.")
      }
      return directory
    }

    do {
      guard
        let cache = try DirectoryHandle.readDirectoryIfPresent(
          at: codexUser.resolvingSymlinksInPath()
        )?.directory("plugins")?.directory("cache"),
        let marketplace = try exactDirectory(parts[1], in: cache),
        let plugin = try exactDirectory(parts[0], in: marketplace)
      else { return .absent }
      let versions = try plugin.names()
      for version in versions {
        guard let bundle = try plugin.directory(version) else { return .unverifiable }
        let metadata = try bundle.directory(".codex-plugin")?.readRegularFileIfPresent(
          "plugin.json", maximumBytes: HostPluginDocuments.maximumBytes)
        guard
          let bytes = try metadata
            ?? bundle.readRegularFileIfPresent(
              "plugin.json", maximumBytes: HostPluginDocuments.maximumBytes)
        else { return .unverifiable }
        let manifest = try HostPluginDocuments.parse(bytes, format: .json)
        _ = try HostPluginDocuments.fields(manifest.hostValue([]))
      }
      return versions.isEmpty ? .absent : .present
    } catch {
      return .unverifiable
    }
  }

  private func isCodexBundle(_ url: URL) throws -> Bool {
    // Cache contents can be valid host bundles without a portable manifest.
    for manifest in [".codex-plugin/plugin.json", "plugin.json"] {
      if try HostPluginDocuments.read(url.appendingPathComponent(manifest)) != nil { return true }
    }
    return false
  }

  private static let claudeMarketplaceManifest = ".claude-plugin/marketplace.json"

  private func claude(
    _ selection: ClaudePluginScope, scope: InstallScope, verifyMarketplace: Bool
  ) throws -> HostPluginInventory {
    let registry = try HostPluginDocuments.read(
      claudeUser.appendingPathComponent("plugins/installed_plugins.json"))
    let entries = try HostPluginDocuments.fields(registry?.hostValue(["plugins"]))
    let levels: [ClaudePluginScope] = [.user, .project, .local]
    let scopes = scope == .user && selection == .user ? [.user] : levels
    var result = HostPluginInventory()
    var settings: [ClaudePluginScope: [String: NativeValue]] = [:]
    for level in verifyMarketplace ? levels : scopes {
      let document = try HostPluginDocuments.read(
        claudeSettings(level), format: .jsonc(trailingCommas: true))
      if scopes.contains(level) {
        settings[level] = try HostPluginDocuments.fields(document?.hostValue(["enabledPlugins"]))
      }
      if verifyMarketplace {
        let declared = try HostPluginDocuments.fields(
          document?.hostValue(["extraKnownMarketplaces"]))
        for (name, value) in declared {
          try result.declaredMarketplaces[name, default: []].append(
            claudeMarketplace(value).origin)
        }
      }
    }
    let market = try HostPluginDocuments.read(
      claudeUser.appendingPathComponent("plugins/known_marketplaces.json"))
    let registrations = try HostPluginDocuments.fields(market?.hostValue([]))
    for (name, value) in registrations {
      let registration = try claudeMarketplace(value)
      result.claudeMarketplaces[name] = registration
      result.marketplaces[name, default: []].append(registration.origin)
    }
    let physicalProject = PathSafety.realPath(project.path)
    var catalogEntries: [String: [String: NativeValue]] = [:]
    var readDirectoryCatalogs = Set<String>()
    func marketplace(for id: String) -> String? {
      let parts = id.split(separator: "@", omittingEmptySubsequences: false)
      guard parts.count == 2, HostPluginDocuments.safeID(String(parts[1])) else { return nil }
      return String(parts[1])
    }
    func marketplaceDefault(for id: String) throws -> Bool? {
      guard let name = marketplace(for: id) else { return nil }
      if catalogEntries[name] == nil {
        catalogEntries[name] = try claudeCatalogEntries(
          name: name, registration: registrations[name])
      }
      let pluginName = String(id.dropLast(name.count + 1))
      return try HostPluginDocuments.boolean(catalogEntries[name]?[pluginName])
    }
    let ids = settings.values.reduce(into: Set(entries.keys)) { $0.formUnion($1.keys) }
    for id in ids.sorted() {
      let installations = try HostPluginDocuments.list(entries[id]).map {
        try HostPluginDocuments.fields($0)
      }.compactMap {
        entry -> (scope: ClaudePluginScope, path: URL?, version: String?, gitCommitSha: String?)? in
        guard let name = entry["scope"]?.hostString, let level = ClaudePluginScope(rawValue: name),
          scopes.contains(level)
        else { return nil }
        if level != .user {
          guard let root = entry["projectPath"]?.hostString, root.hasPrefix("/"),
            !root.utf8.contains(0), let physical = PathSafety.realPath(root),
            physicalProject?.utf8.elementsEqual(physical.utf8) == true
          else { return nil }
        }
        let url = entry["installPath"]?.hostString.flatMap { path -> URL? in
          guard path.hasPrefix("/"), !path.utf8.contains(0),
            PathSafety.realPath(path) != nil
          else { return nil }
          let url = URL(fileURLWithPath: path)
          return Self.isDirectory(url) ? url : nil
        }
        return (
          level, url, entry["version"]?.pluginVersion, entry["gitCommitSha"]?.hostString
        )
      }
      let selected = installations.filter { $0.scope == selection }
      let locations = scopes.reversed().flatMap { level in
        installations.filter { $0.scope == level }.compactMap(\.path).sorted { $0.path < $1.path }
      }
      var liveBundle: URL?
      if let name = marketplace(for: id),
        let registration = result.claudeMarketplaces[name], registration.kind == .directory,
        let origin = registration.origin
      {
        if readDirectoryCatalogs.insert(name).inserted {
          let catalog = try HostMarketplace.read(
            at: URL(fileURLWithPath: origin), manifest: Self.claudeMarketplaceManifest)
          if catalog?.name == name { result.claudeDirectoryCatalogs[name] = catalog }
        }
        if let directory = try result.claudeDirectoryCatalogs[name]?.localBundle(for: id),
          Self.isDirectory(directory)
        {
          liveBundle = directory
        }
      }
      let explicit = try HostPluginDocuments.boolean(settings[selection]?[id])
      let configured = try scopes.reversed().lazy.compactMap {
        try HostPluginDocuments.boolean(settings[$0]?[id])
      }.first
      let installed = selected.contains { $0.path != nil }
      let manifest = try (liveBundle ?? locations.first).flatMap {
        try Self.claudeManifest(at: $0)
      }
      let name =
        try manifest?.hostValue(["name"])?.hostString
        ?? String(id.split(separator: "@").first ?? Substring(id))
      let effective: Bool? =
        try locations.isEmpty
        ? nil
        : configured ?? marketplaceDefault(for: id)
          ?? HostPluginDocuments.boolean(manifest?.hostValue(["defaultEnabled"])) ?? true
      let selectedRow = selected.count == 1 ? selected.first : nil
      let selectedVersion =
        selectedRow?.version
        ?? selectedRow?.path.flatMap { path in
          try? Self.claudeManifest(at: path)?.hostValue(["version"])?.pluginVersion
        }
      result.plugins[id] = .init(
        id: id, name: name, installed: installed, explicit: explicit, effective: effective,
        locations: locations, claudeInstallationCount: selected.count,
        claudeInstalledVersion: selectedVersion, claudeInstalledRowVersion: selectedRow?.version,
        claudeInstalledGitCommitSha: HostPluginDocuments.claudeCommit(selectedRow?.gitCommitSha),
        claudeDirectoryBundle: liveBundle)
    }
    return result
  }

  static func claudeManifest(at bundle: URL) throws -> NativeDocument? {
    guard let root = PathSafety.realPath(bundle.path),
      let path = PathSafety.realPath(
        bundle.appendingPathComponent(".claude-plugin/plugin.json").path),
      PathSafety.isContained(path, in: root)
    else { return nil }
    return try HostPluginDocuments.read(URL(fileURLWithPath: path))
  }

  private func claudeMarketplace(_ record: NativeValue) throws -> ClaudeMarketplaceRegistration {
    let fields = try HostPluginDocuments.fields(record)
    let source = try HostPluginDocuments.fields(fields["source"])
    switch source["source"]?.hostString {
    case "directory":
      return .init(
        kind: .directory,
        origin: source["path"]?.hostString.flatMap {
          $0.hasPrefix("/") && !$0.utf8.contains(0) ? $0 : nil
        })
    case "file":
      guard let path = source["path"]?.hostString, path.hasPrefix("/"), !path.utf8.contains(0)
      else { return .init(kind: .file, origin: nil) }
      let file = URL(fileURLWithPath: path)
      guard file.lastPathComponent == "marketplace.json",
        file.deletingLastPathComponent().lastPathComponent == ".claude-plugin"
      else { return .init(kind: .file, origin: nil) }
      return .init(
        kind: .file, origin: file.deletingLastPathComponent().deletingLastPathComponent().path)
    case "git", "github":
      // The declaration's repository selector denotes the default catalog.
      if let path = source["path"] {
        guard let path = path.hostString, !path.contains("\\"),
          (try? PathSafety.sanitizeSubpath(path)) == Self.claudeMarketplaceManifest
        else { return .init(kind: .remote, origin: nil) }
      }
      let locator = source["source"]?.hostString == "github" ? "repo" : "url"
      return .init(kind: .remote, origin: source["ref"] == nil ? source[locator]?.hostString : nil)
    case "url":
      return .init(kind: .remote, origin: source["ref"] == nil ? source["url"]?.hostString : nil)
    default: return .init(kind: .unknown, origin: nil)
    }
  }

  private func claudeCatalogEntries(name: String, registration: NativeValue?)
    throws -> [String: NativeValue]
  {
    let fields = try HostPluginDocuments.fields(registration)
    let source = try HostPluginDocuments.fields(fields["source"])
    let type = source["source"]?.hostString
    let file: URL
    if type == "file", let path = source["path"]?.hostString, path.hasPrefix("/") {
      file = URL(fileURLWithPath: path)
    } else {
      let installed = fields["installLocation"]?.hostString
      let location = type == "directory" ? source["path"]?.hostString : installed
      if let location, !location.hasPrefix("/") { return [:] }
      let root =
        location.map { URL(fileURLWithPath: $0) }
        ?? claudeUser.appendingPathComponent("plugins/marketplaces").appendingPathComponent(name)
      if type == "url", !Self.isDirectory(root), installed != nil {
        file = root
      } else {
        let path =
          (type == "git" || type == "github") ? source["path"]?.hostString : nil
        file = try PathSafety.resolvedChild(
          base: root, subpath: path ?? Self.claudeMarketplaceManifest)
      }
    }
    guard let catalog = try HostPluginDocuments.read(file),
      try catalog.hostValue(["name"])?.hostString == name
    else { return [:] }
    var defaults: [String: NativeValue] = [:]
    for entry in try HostPluginDocuments.list(catalog.hostValue(["plugins"])) {
      let plugin = try HostPluginDocuments.fields(entry)
      if let id = plugin["name"]?.hostString, let value = plugin["defaultEnabled"] {
        defaults[id] = value
      }
    }
    return defaults
  }

  private func antigravity(_ scope: InstallScope) throws -> HostPluginInventory {
    let config = try HostPluginDocuments.read(antigravityUser.appendingPathComponent("config.json"))
    let settings = try HostPluginDocuments.fields(config?.hostValue(["plugins"]))
    let conventional = try antigravityBundles(at: antigravityUser.appendingPathComponent("plugins"))
    var personalTraversal = AntigravityDiscoveryTraversal(projectRoot: nil)
    let personal = try antigravityEntries(
      in: antigravityUser.appendingPathComponent("plugins.json"),
      base: antigravityUser, depth: 0, traversal: &personalTraversal)
    let user = personal.bundles.merging(conventional) { discovered, _ in discovered }
    var project: [String: AntigravityBundle] = [:]
    var exclusions: [String] = []
    var inheritedExclusions = personal.exclusions
    var registration = AntigravityProjectRegistration()
    if scope == .project, let projectRoot = PathSafety.realPath(self.project.path) {
      let discoveries = try antigravityProjectDiscoveries(root: projectRoot)
      project = discoveries.bundles
      exclusions = discoveries.ownExclusions
      inheritedExclusions.formUnion(discoveries.inheritedExclusions)
      registration = discoveries.registration
    }
    var result = HostPluginInventory(
      exclusions: exclusions, inheritedExclusions: inheritedExclusions,
      antigravityRegistration: registration)
    for id in Set(user.keys).union(project.keys).union(settings.keys).sorted() {
      let global = user[id]
      let local = project[id]
      let entry = try HostPluginDocuments.fields(settings[id])
      let toggle = try HostPluginDocuments.boolean(entry["enabled"])
      let excluded = exclusions.contains(id) || inheritedExclusions.contains(id)
      let globalDisabled = global?.disabled == true || toggle == false
      let bundle = local ?? global
      let disabled = bundle?.disabled == true
      result.plugins[id] = .init(
        id: id, name: bundle?.name ?? id, installed: bundle != nil,
        explicit: scope == .user ? toggle : (excluded ? false : nil),
        effective: bundle == nil ? nil : !excluded && !disabled && !globalDisabled,
        locations: bundle.map { [$0.url] } ?? [],
        globalDisabled: globalDisabled,
        projectBundle: local?.url,
        manifestDisabled: disabled,
        conventionalUserBundle: conventional[id]?.url,
        discoveredUserBundle: personal.bundles[id]?.url)
    }
    return result
  }

  private static func isDirectory(_ url: URL) -> Bool {
    var directory: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory)
      && directory.boolValue
  }

  private typealias AntigravityBundle = (name: String, url: URL, disabled: Bool)

  private static func admittedAntigravityURL(_ url: URL, projectRoot: String?) -> URL? {
    guard let projectRoot else { return url }
    guard !url.path.utf8.contains(0), let real = PathSafety.realPath(url.path) else { return nil }
    guard PathSafety.isContained(real, in: projectRoot) else { return nil }
    let standard = url.standardizedFileURL
    // Keep an admitted alias for its directory ID, unless normalization changes its referent.
    return standard.path.utf8.elementsEqual(url.path.utf8)
      || PathSafety.realPath(standard.path)?.utf8.elementsEqual(real.utf8) == true
      ? standard : URL(fileURLWithPath: real)
  }

  func antigravityInProjectRegistration(
    bundle: URL, source: URL, id: String, projectRoot: String
  ) -> String {
    source.lastPathComponent == id && !PathSafety.isContained(bundle, in: project)
      ? PathSafety.relativePath(source.path, to: projectRoot)
      : PathSafety.relativePath(bundle.path, to: project.path)
  }

  func matchesAntigravityProjectRegistration(
    path: String, id: String, destination: URL
  ) -> Bool {
    guard let root = PathSafety.realPath(project.path),
      let admitted = Self.admittedAntigravityURL(
        URL(fileURLWithPath: project.path + "/" + path), projectRoot: root)
    else { return false }
    return admitted.lastPathComponent.utf8.elementsEqual(id.utf8)
      && HostPluginExecutor.samePhysicalPath(admitted, destination)
  }

  private func antigravityBundles(at root: URL, projectRoot: String? = nil) throws
    -> [String: AntigravityBundle]
  {
    guard let root = Self.admittedAntigravityURL(root, projectRoot: projectRoot) else { return [:] }
    var result: [String: AntigravityBundle] = [:]
    for candidate in try HostPluginDocuments.directory(root) {
      guard let url = Self.admittedAntigravityURL(candidate, projectRoot: projectRoot),
        Self.isDirectory(url)
      else { continue }
      result[url.lastPathComponent] = try antigravityBundle(at: url, projectRoot: projectRoot)
    }
    return result
  }

  private func antigravityBundle(at root: URL, projectRoot: String?) throws -> AntigravityBundle? {
    guard let manifest = try Self.antigravityManifest(at: root, boundary: projectRoot)
    else { return nil }
    let name = try manifest.hostValue(["name"])?.hostString ?? root.lastPathComponent
    let disabled = try HostPluginDocuments.boolean(manifest.hostValue(["disabled"])) ?? false
    return (name, root, disabled)
  }

  static func antigravityManifestBoundary(bundle: String, project: URL) -> String {
    guard let root = PathSafety.realPath(project.path) else { return bundle }
    return PathSafety.isContained(bundle, in: root) ? root : bundle
  }

  static func antigravityManifest(at root: URL, boundary: String? = nil) throws -> NativeDocument? {
    for path in [".antigravity-plugin/plugin.json", "plugin.json"] {
      let path = root.appendingPathComponent(path)
      let file: URL
      if let boundary {
        guard let physical = PathSafety.realPath(path.path),
          PathSafety.isContained(physical, in: boundary)
        else { continue }
        file = URL(fileURLWithPath: physical)
      } else {
        file = path
      }
      if let manifest = try HostPluginDocuments.read(file) {
        return manifest
      }
    }
    return nil
  }

  private struct AntigravityDiscoveries {
    var bundles: [String: AntigravityBundle] = [:]
    var ownExclusions: [String] = []
    var inheritedExclusions: Set<String> = []
    var registration = AntigravityProjectRegistration()
    var declaresLocalCatalog = false
    var exclusions: Set<String> { inheritedExclusions.union(ownExclusions) }
  }

  private struct AntigravityDiscoveryTraversal {
    let projectRoot: String?
    var active = Set<Data>()
    var read: [[Data]: AntigravityDiscoveries] = [:]
  }

  private func antigravityEntries(
    in file: URL, base: URL, depth: Int, traversal: inout AntigravityDiscoveryTraversal,
    document: NativeDocument? = nil
  ) throws -> AntigravityDiscoveries {
    let projectRoot = traversal.projectRoot
    guard let file = Self.admittedAntigravityURL(file, projectRoot: projectRoot) else {
      return .init()
    }
    guard depth < 16 else {
      throw CoreError.invalidState("plugin discovery inheritance is too deep")
    }
    let filePath =
      (projectRoot == nil ? nil : PathSafety.realPath(file.path))
      ?? file.resolvingSymlinksInPath().path
    let identity = Data(filePath.utf8)
    let key = [identity, Data(base.path.utf8)]
    if let cached = traversal.read[key] { return cached }
    guard traversal.active.insert(identity).inserted else { return .init() }
    defer { traversal.active.remove(identity) }
    let readable = projectRoot == nil ? file : URL(fileURLWithPath: filePath)
    guard let manifest = try document ?? HostPluginDocuments.read(readable) else {
      traversal.read[key] = .init()
      return .init()
    }
    let entries = try AntigravityDiscoveryEntry.read(manifest.hostValue(["entries"]))
    let inherits = try AntigravityDiscoveryEntry.read(manifest.hostValue(["inherits"]))
    let catalog = project.appendingPathComponent(
      HostPluginConfigurationRoute.antigravityLocalPluginsPath)
    var result = AntigravityDiscoveries(
      ownExclusions: try HostPluginDocuments.strings(manifest.hostValue(["exclude"])),
      registration: .init(entries: entries),
      declaresLocalCatalog: projectRoot != nil
        && entries.contains { $0.points(to: catalog, relativeTo: base) })
    for (discovery, inherited) in [(entries, false), (inherits, true)] {
      for entry in discovery {
        let url = entry.url(relativeTo: base)
        // Check project paths in kernel order, before lexical normalization can hide a symlink.
        let resolved = projectRoot == nil ? url.standardizedFileURL : url
        guard let source = Self.admittedAntigravityURL(resolved, projectRoot: projectRoot)
        else { continue }
        let candidates: [String: AntigravityBundle]
        if inherited {
          let parent = source.deletingLastPathComponent()
          let root =
            parent.lastPathComponent == ".agents" ? parent.deletingLastPathComponent() : parent
          let inherited = try antigravityEntries(
            in: source, base: root, depth: depth + 1, traversal: &traversal)
          candidates = inherited.bundles
          result.inheritedExclusions.formUnion(inherited.exclusions)
          if inherited.declaresLocalCatalog {
            result.declaresLocalCatalog = true
            result.registration.inheritedCatalog = true
          }
        } else if let bundle = try antigravityBundle(at: source, projectRoot: projectRoot) {
          candidates = [source.lastPathComponent: bundle]
        } else {
          candidates = try antigravityBundles(at: source, projectRoot: projectRoot)
        }
        for (id, bundle) in candidates
        where result.bundles[id] == nil && entry.admits(id) {
          result.bundles[id] = bundle
        }
      }
    }
    traversal.read[key] = result
    return result
  }

  func antigravityRegistration(for id: String, document: NativeDocument) throws -> String? {
    guard let root = PathSafety.realPath(project.path) else {
      throw CoreError.notFound(project.path)
    }
    let discovery = try antigravityProjectDiscoveries(root: root, document: document)
    return try antigravityRegistration(
      for: id, registration: discovery.registration, observed: discovery.bundles[id]?.url)
  }

  private func antigravityProjectDiscoveries(root: String, document: NativeDocument? = nil) throws
    -> AntigravityDiscoveries
  {
    var traversal = AntigravityDiscoveryTraversal(projectRoot: root)
    var discovery = try antigravityEntries(
      in: antigravityProject, base: project, depth: 0, traversal: &traversal, document: document)
    var bundles = try antigravityBundles(
      at: project.appendingPathComponent(".agents/plugins"), projectRoot: root)
    bundles.merge(discovery.bundles) { first, _ in first }
    discovery.bundles = bundles
    discovery.registration.admittedPaths = Dictionary(
      uniqueKeysWithValues:
        bundles.compactMap { id, bundle in
          PathSafety.realPath(bundle.url.path).map { (Data(id.utf8), $0) }
        })
    return discovery
  }
}

struct HostMarketplace {
  let root: URL
  let name: String
  let paths: [String: URL]
  let versions: [String: String]

  static func read(at root: URL, manifest: String) throws -> Self? {
    let file = try PathSafety.resolvedChild(base: root, subpath: manifest)
    guard let document = try HostPluginDocuments.read(file) else { return nil }
    guard let name = try document.hostValue(["name"])?.hostString,
      HostPluginDocuments.safeID(name), !name.contains("@")
    else { throw CoreError.invalidState("marketplace has no valid name") }
    let pluginRoot = try document.hostValue(["metadata", "pluginRoot"])?.hostString
    let base = try PathSafety.resolvedChild(base: root, subpath: pluginRoot ?? ".")
    var paths: [String: URL] = [:]
    var versions: [String: String] = [:]
    for entry in try HostPluginDocuments.list(document.hostValue(["plugins"])) {
      let fields = try HostPluginDocuments.fields(entry)
      guard let plugin = fields["name"]?.hostString, HostPluginDocuments.safeID(plugin),
        !plugin.contains("@")
      else { continue }
      let path: String?
      switch fields["source"] {
      case .string(let relative):
        path = relative
      case .object(let source) where source["source"]?.hostString == "local":
        path = source["path"]?.hostString
      default:
        path = nil
      }
      guard let path, !path.isEmpty, !path.contains("://") else { continue }
      let directory = try PathSafety.resolvedChild(base: base, subpath: path)
      let id = plugin + "@" + name
      guard paths.updateValue(directory, forKey: id) == nil else {
        throw CoreError.invalidState("marketplace contains duplicate plugin IDs")
      }
      versions[id] = fields["version"]?.pluginVersion
    }
    return .init(root: root, name: name, paths: paths, versions: versions)
  }

  func localBundle(for id: String) throws -> URL? {
    guard let path = paths[id], let rootPath = PathSafety.realPath(root.path),
      let real = PathSafety.realPath(path.path),
      PathSafety.isContained(real, in: rootPath)
    else { return nil }
    return path
  }
}
