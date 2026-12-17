import AgentsCore
import AgentsManifest
import Foundation

struct HostPluginTarget: Sendable {
  let name: String
  let selector: HostPluginSelector?
  let enabled: Bool?
  let agent: AgentID
  let scope: InstallScope
  let claudeScope: ClaudePluginScope?
  let id: String?
  let bundle: URL?
  let antigravityUserBundlePath: String?
  let marketplaceName: String?
  let marketplaceSource: String?
  var originComponentIndex: Int?
  var issue: (HostPluginDrift, String)?
  var manifestDisabled = false
  var cursorGit: CursorPluginGitSource?
  var unresolvedCursorBundle: URL?

  var ownershipScope: [String] {
    [agent.rawValue, claudeScope?.rawValue ?? scope.rawValue]
  }

  static let supportedAgents: Set<AgentID> = [.codex, .claudeCode, .cursor, .antigravity]

  static func load(
    scope: InstallScope, agents: [AgentID]?, environment: RuntimeEnvironment
  ) throws -> [Self] {
    let store = StateStore(scope: scope, environment: environment)
    return try load(
      declaration: store.loadDeclaration(), scope: scope, agents: agents, environment: environment,
      allowTemporaryStoredReads: true)
  }

  static func load(
    declaration: Declaration, scope: InstallScope, agents: [AgentID]?,
    environment: RuntimeEnvironment, allowTemporaryStoredReads: Bool,
    propagateRecoveryPending: Bool = false
  ) throws -> [Self] {
    let store = StateStore(scope: scope, environment: environment)
    let recipients = Set(agents ?? AgentID.allCases)
    let root = scope == .user ? store.directory : environment.projectDirectory
    #if os(macOS)
      let platform = DeclarationPlatform.macOS
    #else
      let platform = DeclarationPlatform.linux
    #endif
    struct Context {
      let root: URL
      let declaration: Declaration
      let groups: [String: ComponentGroupDeclaration]

      init(root: URL, declaration: Declaration) {
        self.root = root
        self.declaration = declaration
        groups = Dictionary(uniqueKeysWithValues: declaration.groups.map { ($0.name, $0) })
      }
    }
    var targets: [Self] = []
    var seenGroups = Set<[String]>()
    var producers: [[String]: Context] = [:]
    func permits(_ condition: DeclarationCondition?, agent: AgentID) -> Bool {
      (condition?.agents?.contains(agent) ?? true)
        && (condition?.scopes?.contains(scope) ?? true)
        && (condition?.platforms?.contains(platform) ?? true)
    }
    func add(
      _ components: [ComponentDeclaration], in context: Context, agents selected: Set<AgentID>,
      topLevel: Bool = false
    ) {
      for (index, component) in components.enumerated() {
        guard case .hostPlugin(let plugin) = component else { continue }
        for agent in plugin.agents where selected.contains(agent) {
          var target = resolve(
            plugin, agent: agent, scope: scope, root: context.root,
            sources: context.declaration.sources, environment: environment)
          target.originComponentIndex = topLevel ? index : nil
          targets.append(target)
        }
      }
    }
    func producer(_ alias: String, from context: Context) throws -> Context {
      guard let source = context.declaration.sources[alias], source.kind == .local,
        source.requirement == nil
      else { throw CoreError.unsupported("Host plugin exports require a readable local source.") }
      let declared = source.localURL(environment: environment)
      let origin = declared.resolvingSymlinksInPath()
      let root = try PathSafety.resolvedChild(base: origin, subpath: source.path ?? ".")
        .resolvingSymlinksInPath()
      let manifest = root.lastPathComponent == ".agent" ? "agents.yaml" : ".agent/agents.yaml"
      let file = root.appendingPathComponent(manifest)
      guard PathSafety.isContained(file.resolvingSymlinksInPath(), in: origin) else {
        throw CoreError.unsafePath("Host plugin export escapes its source.")
      }
      let stored = storedProducer(declared: declared, physical: origin, store: store)
      let producerKey = [root.path, stored?.source.path ?? ""]
      if let cached = producers[producerKey] { return cached }
      guard producers.count < 256 else {
        throw CoreError.unsupported("Host plugin export declaration is unavailable.")
      }
      let bytes: Data?
      if let stored {
        bytes = try stored.store.withReadLock {
          if !allowTemporaryStoredReads {
            return try BundleStoredSource.readManifest(
              source: stored.source, discoveryPath: source.path ?? ".", manifest: manifest,
              store: stored.store, maximumBytes: ManifestLimits.Input.bytes)
          }
          // Read the exact snapshot whose marker and tree passed stored-source admission.
          return try SourceResolutionSession.withTemporaryRead(store: stored.store) { session in
            let snapshot = try session.localSnapshot(
              .init(kind: .local, location: stored.source.path, path: source.path))
            let file = try snapshot.discoveryResource(manifest, recursive: false, optional: true)
            return try TargetPrecondition.readingFile(
              file, maximumFileBytes: ManifestLimits.Input.bytes
            ).bytes
          }
        }
      } else {
        bytes = try TargetPrecondition.readingFile(
          file, maximumFileBytes: ManifestLimits.Input.bytes
        )
        .bytes
      }
      guard let data = bytes else {
        throw CoreError.unsupported("Host plugin export declaration is unavailable.")
      }
      let document = try DeclarationDocument(bytes: Array(data), identity: .init(file.path))
      var producerEnvironment = environment
      producerEnvironment.projectDirectory = root
      let loaded = try ManifestProjection.declaration(
        of: document, environment: producerEnvironment)
      let result = Context(root: root, declaration: loaded)
      producers[producerKey] = result
      return result
    }
    func visit(
      _ use: GroupUseDeclaration, in context: Context, agents selected: Set<AgentID>, depth: Int
    ) throws {
      let active = selected.filter { permits(use.condition, agent: $0) }
      guard !active.isEmpty else { return }
      let owner: Context?
      if depth >= 64 {
        owner = nil
      } else if let alias = use.source, alias != "." {
        do {
          let exported = try producer(alias, from: context)
          owner = exported.declaration.exports.contains(use.name) ? exported : nil
        } catch let error as CoreError where propagateRecoveryPending && error.isRecoveryPending {
          throw error
        } catch {
          owner = nil
        }
      } else {
        owner = context
      }
      guard let owner else {
        // An active reference may name a remote, pinned, or unreadable producer.
        let label = (use.source.map { $0 + ":" } ?? "") + use.name
        for agent in AgentID.allCases
        where active.contains(agent) && supportedAgents.contains(agent) {
          targets.append(
            .init(
              name: label, selector: nil, enabled: nil, agent: agent, scope: scope,
              claudeScope: nil, id: nil, bundle: nil, antigravityUserBundlePath: nil,
              marketplaceName: nil,
              marketplaceSource: nil,
              issue: (
                .unsupported,
                "Host plugins could not be inspected in group '\(label)'. Use a readable local exported group or verify the installed bundle."
              )))
        }
        return
      }
      guard let group = owner.groups[use.name] else { return }
      let allowed = active.filter { agent in
        permits(group.condition, agent: agent)
          && seenGroups.insert([
            owner.root.resolvingSymlinksInPath().path, group.name, agent.rawValue,
          ])
          .inserted
      }
      guard !allowed.isEmpty else { return }
      add(group.components, in: owner, agents: allowed)
      for nested in group.uses { try visit(nested, in: owner, agents: allowed, depth: depth + 1) }
    }
    let context = Context(root: root, declaration: declaration)
    add(declaration.components, in: context, agents: recipients, topLevel: true)
    for use in declaration.uses { try visit(use, in: context, agents: recipients, depth: 0) }

    var byPlugin: [[String]: [Int]] = [:]
    for index in targets.indices {
      let target = targets[index]
      guard target.issue == nil, let id = target.id else { continue }
      if target.agent == .cursor, target.scope == .user, target.bundle == nil { continue }
      let key = target.ownershipScope + [id]
      byPlugin[key, default: []].append(index)
    }
    let project = PathSafety.realPath(environment.projectDirectory.path)
    for indexes in byPlugin.values where indexes.count > 1 {
      let candidates = indexes.map { targets[$0] }
      let conflict: String
      if Set(candidates.compactMap(\.enabled)).count > 1 {
        conflict = "Host plugin declarations specify conflicting enabled states."
      } else if candidates.first?.agent == .cursor {
        let bundles = candidates.compactMap { $0.bundle.flatMap { PathSafety.realPath($0.path) } }
        let git = Set(candidates.compactMap(\.cursorGit))
        guard Set(bundles.map { Data($0.utf8) }).count > 1 || git.count > 1 else { continue }
        conflict =
          "Cursor \(scope.rawValue) declarations specify different sources for the same plugin ID."
      } else if candidates.first?.agent == .antigravity {
        let bundles = candidates.compactMap { $0.bundle.flatMap { PathSafety.realPath($0.path) } }
        guard Set(bundles.map { Data($0.utf8) }).count > 1,
          scope == .user
            || project.map({ root in
              bundles.contains { !PathSafety.isContained($0, in: root) }
            }) == true
        else { continue }
        conflict =
          "Antigravity \(scope.rawValue) declarations specify different sources for the same plugin ID."
      } else {
        continue
      }
      for index in indexes {
        targets[index].issue = (.unsupported, conflict)
      }
    }
    for agent in [AgentID.antigravity, .cursor] {
      let destinations = targets.indices.compactMap { index -> (index: Int, url: URL)? in
        let target = targets[index]
        guard target.issue == nil, target.agent == agent,
          let url = target.localCopyDestination(store: store, project: project)
        else { return nil }
        return (index, url)
      }
      if destinations.count > 1, let parent = destinations.first?.url.deletingLastPathComponent() {
        if Self.localCopyNamesMayFold(in: parent) {
          let byName = Dictionary(grouping: destinations) { Self.foldedCopyName($0.url) }
          for aliases in byName.values
          where Set(aliases.map { Data($0.url.lastPathComponent.utf8) }).count > 1 {
            for entry in aliases {
              targets[entry.index].issue = (
                .unsupported,
                "\(agent.displayName) \(scope.rawValue) plugin IDs alias the same local copy destination."
              )
            }
          }
        }
      }
    }
    return targets
  }

  func localCopyDestination(store: StateStore, project: String?) -> URL? {
    guard let id, let bundle, let source = PathSafety.realPath(bundle.path) else { return nil }
    switch (agent, scope) {
    case (.antigravity, .project):
      guard let project, !PathSafety.isContained(source, in: project) else { return nil }
      return try? HostPluginConfigurationRoute.plannedAntigravityBundleURL(id: id, store: store)
    case (.cursor, .user):
      return try? HostPluginConfigurationRoute.plannedCursorBundleURL(id: id, store: store)
    default:
      return nil
    }
  }

  static func localCopyNamesMayFold(in parent: URL) -> Bool {
    var existing = parent
    while PathSafety.realPath(existing.path) == nil, existing.path != "/" {
      existing.deleteLastPathComponent()
    }
    let caseSensitive = try? existing.resourceValues(forKeys: [
      .volumeSupportsCaseSensitiveNamesKey
    ]).volumeSupportsCaseSensitiveNames
    return caseSensitive != true
  }

  static func foldedCopyName(_ url: URL) -> String {
    url.lastPathComponent.folding(
      options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
  }

  private static func storedProducer(declared: URL, physical: URL, store: StateStore)
    -> (store: StateStore, source: URL)?
  {
    let other = StateStore(
      scope: store.scope == .user ? .project : .user, environment: store.environment)
    for candidate in [store, other] {
      if BundleSourceLocation.container(of: declared, in: candidate) != nil {
        return (candidate, declared)
      }
      let key = physical.deletingLastPathComponent().lastPathComponent
      guard physical.lastPathComponent == BundleSourceLocation.tree,
        BundleSourceLocation.isKey(key)
      else { continue }
      let canonical = candidate.directory.appendingPathComponent(BundleSourceLocation.directory)
        .appendingPathComponent(key).appendingPathComponent(BundleSourceLocation.tree)
      if canonical.resolvingSymlinksInPath().path == physical.path {
        return (candidate, canonical)
      }
    }
    return nil
  }

  private static func resolve(
    _ declaration: HostPluginDeclaration, agent: AgentID, scope: InstallScope, root: URL,
    sources: [String: SourceDeclaration], environment: RuntimeEnvironment
  ) -> Self {
    let claudeScope: ClaudePluginScope? =
      agent == .claudeCode ? declaration.claudeScope ?? (scope == .user ? .user : .project) : nil
    func target(
      id: String? = nil, bundle: URL? = nil, antigravityUserBundlePath: String? = nil,
      marketplaceName: String? = nil,
      marketplaceSource: String? = nil, issue: (HostPluginDrift, String)? = nil,
      manifestDisabled: Bool = false, cursorGit: CursorPluginGitSource? = nil
    ) -> Self {
      .init(
        name: declaration.name, selector: declaration.selector, enabled: declaration.enabled,
        agent: agent, scope: scope, claudeScope: claudeScope, id: id, bundle: bundle,
        antigravityUserBundlePath: antigravityUserBundlePath,
        marketplaceName: marketplaceName, marketplaceSource: marketplaceSource, issue: issue,
        manifestDisabled: manifestDisabled, cursorGit: cursorGit)
    }
    guard supportedAgents.contains(agent) else {
      return target(
        issue: (.unsupported, "agents does not manage \(agent.displayName) plugins in this scope."))
    }
    do {
      switch declaration.selector {
      case .marketplace(let id, let marketplace):
        let market = id.split(separator: "@", omittingEmptySubsequences: false)
        if agent == .cursor {
          if scope == .user { return target(id: id) }
          guard HostPluginLocations.cursorSettingsKey(for: id) != nil else {
            return target(
              id: id, issue: (.unsupported, "Cursor requires a plugin or plugin@marketplace ID."))
          }
          return target(id: id)
        }
        let catalog = market.count == 2 ? String(market[1]) : nil
        let source = marketplace.map { value in
          if value.hasPrefix("~/") {
            return environment.homeDirectory.appendingPathComponent(String(value.dropFirst(2))).path
          }
          let local = root.appendingPathComponent(value).standardizedFileURL
          if value.hasPrefix(".")
            || (!value.hasPrefix("/") && FileManager.default.fileExists(atPath: local.path))
          {
            return local.path
          }
          return value
        }
        if agent == .antigravity {
          guard source == nil else {
            return target(
              id: id, issue: (.unsupported, "Antigravity uses its host marketplace catalog."))
          }
          return target(id: String(market[0]))
        }
        guard market.count == 2, market.allSatisfy({ HostPluginDocuments.safeID(String($0)) })
        else {
          return target(id: id, issue: (.unsupported, "The host requires a plugin@marketplace ID."))
        }
        return target(id: id, marketplaceName: catalog, marketplaceSource: source)
      case .bundle(let alias, let path):
        let source = sources[alias]
        if agent == .cursor, scope == .project {
          guard alias != ".", let source, source.kind == .git else {
            return target(
              id: declaration.name, issue: (.unsupported, CursorPluginGitSource.projectLocal))
          }
          guard HostPluginDocuments.safeID(declaration.name), !declaration.name.contains("@") else {
            return target(issue: (.unsupported, "The Cursor plugin has an invalid ID."))
          }
          return target(
            id: declaration.name, cursorGit: try CursorPluginGitSource(source: source, path: path))
        }
        if alias != ".", source?.kind != .local || source?.requirement != nil {
          return target(
            issue: (.unverified, "Host plugin source has no locally readable checkout."))
        }
        let sourceRoot = source?.localURL(environment: environment) ?? root
        let discovery = try PathSafety.resolvedChild(base: sourceRoot, subpath: source?.path ?? ".")
        let bundle = try PathSafety.resolvedChild(base: discovery, subpath: path)
        guard let real = PathSafety.realPath(bundle.path),
          let admitted = PathSafety.realPath(sourceRoot.path),
          PathSafety.isContained(real, in: admitted)
        else {
          var unresolved = target(
            issue: (.unverified, "The contained plugin bundle could not be read."))
          if agent == .cursor, scope == .user { unresolved.unresolvedCursorBundle = bundle }
          return unresolved
        }
        if agent == .cursor {
          guard let manifest = try HostPluginLocations.cursorManifest(at: bundle) else {
            return target(
              issue: (.unsupported, "The bundle has no readable Cursor plugin manifest."))
          }
          if let name = try manifest.hostValue(["name"])?.hostString {
            guard HostPluginDocuments.safeID(name), !name.contains("@") else {
              return target(
                issue: (.unsupported, "The Cursor plugin manifest has an invalid name."))
            }
            return target(id: name, bundle: bundle)
          }
          for directory in discovery.path == sourceRoot.path
            ? [sourceRoot] : [discovery, sourceRoot]
          {
            for path in [".cursor-plugin/marketplace.json", ".claude-plugin/marketplace.json"] {
              guard let catalog = try HostMarketplace.read(at: directory, manifest: path) else {
                continue
              }
              let matches = try catalog.paths.keys.filter { id in
                guard let location = try catalog.localBundle(for: id) else { return false }
                return PathSafety.realPath(location.path)?.utf8.elementsEqual(real.utf8) == true
              }
              if matches.count == 1, let name = matches[0].split(separator: "@").first {
                return target(id: String(name), bundle: bundle)
              }
              if matches.count > 1 {
                return target(
                  issue: (.unsupported, "Multiple marketplace IDs refer to this plugin bundle."))
              }
              break
            }
          }
          return target(issue: (.unsupported, "No Cursor plugin ID identifies this bundle."))
        }
        if agent == .antigravity {
          let id = bundle.lastPathComponent
          guard HostPluginDocuments.safeID(id) else {
            return target(
              issue: (.unsupported, "The Antigravity plugin directory has an invalid name."))
          }
          let boundary =
            scope == .project
            ? HostPluginLocations.antigravityManifestBoundary(
              bundle: real, project: environment.projectDirectory)
            : real
          guard
            let manifest = try HostPluginLocations.antigravityManifest(
              at: bundle, boundary: boundary)
          else {
            return target(
              id: id,
              issue: (
                .unsupported,
                "The bundle has no readable Antigravity plugin manifest within its allowed root."
              ))
          }
          let disabled = try HostPluginDocuments.boolean(manifest.hostValue(["disabled"])) ?? false
          return target(
            id: id, bundle: bundle, antigravityUserBundlePath: scope == .user ? real : nil,
            manifestDisabled: disabled)
        }
        let manifest =
          agent == .codex
          ? ".agents/plugins/marketplace.json" : ".claude-plugin/marketplace.json"
        for directory in discovery.path == sourceRoot.path ? [sourceRoot] : [discovery, sourceRoot]
        {
          guard let catalog = try HostMarketplace.read(at: directory, manifest: manifest) else {
            continue
          }
          let matches = try catalog.paths.keys.sorted().filter { id in
            guard let location = try catalog.localBundle(for: id) else { return false }
            return PathSafety.realPath(location.path)?.utf8.elementsEqual(real.utf8) == true
          }
          if matches.count == 1 {
            return target(
              id: matches[0], bundle: bundle, marketplaceName: catalog.name,
              marketplaceSource: catalog.root.path)
          }
          if matches.count > 1 {
            return target(
              issue: (.unsupported, "Multiple marketplace IDs refer to this plugin bundle."))
          }
        }
        return target(
          issue: (.unsupported, "No host marketplace entry identifies this plugin bundle."))
      }
    } catch CoreError.unsupported(let reason) {
      return target(issue: (.unsupported, reason))
    } catch {
      return target(issue: (.unverified, "Host plugin source metadata could not be read."))
    }
  }
}
