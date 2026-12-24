import AgentsCore
import AgentsManifest
import Components
import Foundation

struct HostPluginTarget: Sendable {
  let name: String
  let selector: HostPluginSelector?
  let enabled: Bool?
  let agent: AgentID
  let scope: InstallScope
  let claudeScope: ClaudePluginScope?
  let id: String?
  var bundle: URL?
  /// The borrowed snapshot verified this bundle and any matching directory marketplace.
  /// Only preflight may use this evidence before the transaction publishes the files.
  var pendingBundleDigest: Data?
  var antigravityUserBundlePath: String?
  let marketplaceName: String?
  var marketplaceSource: String?
  var gitMarketplaceOrigin: String?
  var originComponentIndex: Int?
  var issue: (HostPluginDrift, String)?
  var revision: String?
  var externalBundle = false
  var personal = false

  func checkVendorTarget(in store: StateStore) throws {
    guard personal, !fileOnly, agent == .codex || agent == .claudeCode else { return }
    let resolver = try GitWorktreeResolver(checkoutRoot: store.environment.projectDirectory)
    if agent == .claudeCode {
      try resolver.requireUntrackedPrimaryTarget(".claude/settings.local.json")
    } else {
      try resolver.requireUntrackedTarget(".codex/config.toml")
    }
  }
  var manifestDisabled = false
  var cursorSnapshot: TargetPrecondition?
  var cursorGit: CursorPluginGitSource?
  var unresolvedCursorBundle: URL?

  var fileOnly: Bool { HostPluginSpec.usesFileTransaction(agent: agent, scope: scope) }

  static func marketplaceManifest(for agent: AgentID) -> String {
    agent == .codex ? ".agents/plugins/marketplace.json" : ".claude-plugin/marketplace.json"
  }

  var ownershipScope: [String] {
    [agent.rawValue, claudeScope?.rawValue ?? scope.rawValue]
  }

  static let supportedAgents: Set<AgentID> = [
    .codex, .claudeCode, .cursor, .antigravity, .geminiCLI,
  ]

  static func load(
    scope: InstallScope, agents: [AgentID]?, environment: RuntimeEnvironment, pure: Bool = false
  ) throws -> [Self] {
    let store = StateStore(scope: scope, environment: environment)
    return try store.withReadLock {
      try effective(store: store, agents: agents, pure: pure)
    }
  }

  static func effective(store: StateStore, agents: [AgentID]?, pure: Bool) throws -> [Self] {
    let overlay = try EffectivePlan(store: store, repository: store.readDeclaration(), pure: pure)
    try overlay.requireValid()
    let ledger = try store.readLedger()
    let applied =
      try store.environment.offline && !overlay.personal.components.isEmpty
      ? store.readCheckoutState()?.appliedLedger : nil
    var targets = try load(
      declaration: overlay.effective, ledger: applied ?? ledger, store: store, agents: agents)
    for i in targets.indices {
      if let index = targets[i].originComponentIndex {
        targets[i].personal = index >= overlay.repository.components.count
      }
    }
    return targets
  }

  static func load(
    declaration: Declaration, scope: InstallScope, agents: [AgentID]?,
    environment: RuntimeEnvironment
  ) throws -> [Self] {
    let store = StateStore(scope: scope, environment: environment)
    return try store.withReadLock {
      try load(declaration: declaration, ledger: store.readLedger(), store: store, agents: agents)
    }
  }

  static func load(
    declaration: Declaration, ledger: ResolvedLedger, store: StateStore, agents: [AgentID]?
  ) throws -> [Self] {
    let scope = store.scope
    let environment = store.environment
    let recipients = Set(agents ?? AgentID.allCases)
    #if os(macOS)
      let platform = DeclarationPlatform.macOS
    #else
      let platform = DeclarationPlatform.linux
    #endif
    var targets = try linkedTargets()
    func linkedTargets() throws -> [Self] {
      let identity = DocumentIdentity(store.declarationURL.path)
      let policy = try SourcePolicySnapshot(store: store)
      let impact = try LedgerImpact(
        ledger: ledger, roots: store.ledgerRoots(recordedIn: ledger),
        kinds: [], names: [], updating: false)
      return try ComponentLinker.withLinkedComponents(
        declaration: declaration, identity: identity, role: store.manifestRole, store: store,
        platform: platform, preserving: impact.pins, directPins: impact.directPins,
        retaining: ledger, sourcePolicy: policy.effective, inspectingHostPlugins: true
      ) { graph, _ in
        var result: [Self] = []
        var indices = Array(declaration.components.indices)
        for component in graph.components {
          guard case .declaration(.plugin(.host(let spec))) = component.payload,
            let context = component.hostContext
          else { continue }
          let index =
            component.key.group == nil
            ? indices.first(where: { declaration.components[$0] == .plugin(.host(spec)) }) : nil
          if let index { indices.removeAll { $0 == index } }
          for agent in spec.agents
          where recipients.contains(agent) && component.recipients.contains(agent) {
            var sources = context.sources
            var root = context.root
            var selected = spec
            let local: SourceDeclaration? =
              if case .bundle(let alias, _) = spec.selector {
                context.sources[alias]
              } else { nil }
            let useSnapshot =
              context.snapshotRoot != nil
              && (agent == .cursor || local?.kind != .local || scope != .user)
            if useSnapshot, let snapshot = context.snapshotRoot,
              let resource = component.resources.first
            {
              root = snapshot
              if agent == .cursor && scope == .project, let url = context.gitOrigin,
                let pin = component.pin
              {
                sources["origin"] = .init(
                  kind: .git, location: url, requirement: .revision(pin.revision))
                selected.selector = .bundle(source: "origin", path: resource.path)
              } else {
                selected.selector = .bundle(source: ".", path: resource.path)
              }
            }
            var target = resolve(
              selected, agent: agent, scope: scope, root: root,
              sources: sources, environment: environment)
            if let miss = context.cacheMiss {
              target.issue = (.unsupported, miss)
            } else if let origin = context.gitOrigin, target.marketplaceName != nil,
              !environment.offline
            {
              target.marketplaceSource = origin
              target.bundle = nil
            }
            if useSnapshot, let resource = component.resources.first,
              let bundle = target.bundle
            {
              let cache = SourceCache(store: store).materializedURL(
                sourceID: resource.snapshot.source,
                revision: resource.snapshot.revision)
              if agent == .cursor, scope == .user, let local, local.kind == .local,
                local.requirement == nil
              {
                try PathSafety.validateCopyLinks(bundle)
                target.cursorSnapshot = try TargetPrecondition(bundle)
                target.bundle = try PathSafety.resolvedChild(
                  base: local.localURL(environment: environment), subpath: resource.path)
              } else {
                let destination = cache.appendingPathComponent(resource.path)
                target.bundle = destination
                if environment.offline, target.marketplaceName != nil {
                  target.marketplaceSource = cache.path
                  target.gitMarketplaceOrigin = context.gitOrigin
                }
                if environment.offline, !target.fileOnly, component.pin != nil {
                  let files = FileManager.default
                  let needsManifest =
                    target.marketplaceName != nil
                    && !files.fileExists(
                      atPath: cache.appendingPathComponent(marketplaceManifest(for: agent)).path)
                  if needsManifest || !files.fileExists(atPath: destination.path) {
                    do {
                      target.pendingBundleDigest = try HostPluginExecutor.declaredBundleDigest(
                        bundle)
                    } catch CoreError.unsupported(let reason) {
                      target.issue = (.unsupported, reason)
                    }
                  }
                }
              }
              if agent == .antigravity, scope == .user {
                target.antigravityUserBundlePath = target.bundle?.path
              }
            }
            if case .bundle(let alias, _) = spec.selector {
              target.externalBundle =
                alias != "." || context.snapshotRoot != nil
                || component.key.group != nil
                  && context.root.standardizedFileURL.path
                    != environment.projectDirectory.standardizedFileURL.path
            }
            if component.key.group != nil {
              let physical = context.root.resolvingSymlinksInPath()
              for scope in [InstallScope.user, .project] {
                let owner = StateStore(scope: scope, environment: environment)
                let key = physical.deletingLastPathComponent().lastPathComponent
                let stored = owner.directory.appendingPathComponent(BundleSourceLocation.directory)
                  .appendingPathComponent(key).appendingPathComponent(BundleSourceLocation.tree)
                if BundleSourceLocation.isKey(key),
                  stored.resolvingSymlinksInPath().path == physical.path,
                  (try? BundleStoredSource.read(
                    stored.deletingLastPathComponent(), expectedKey: key)) == nil
                {
                  target.issue = (
                    .unsupported, "Stored plugin producer failed integrity verification."
                  )
                }
              }
            }
            target.revision = useSnapshot ? component.pin?.revision : nil
            target.originComponentIndex = index
            result.append(target)
          }
        }
        return result
      }
    }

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
        guard target.issue == nil, target.agent == agent else { return nil }
        // Compare declared names before acquiring their individual user bundle routes.
        if agent == .cursor, let route = try? target.userBundleRoute(),
          let directory = try? route.logicalDirectory(environment)
        {
          return (index, directory.appendingPathComponent(route.basename))
        }
        guard let url = target.localCopyDestination(store: store, project: project) else {
          return nil
        }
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

  func fileRoutes() throws -> Set<NativeTargetRoute> {
    switch (agent, scope) {
    case (.cursor, .project): return [.cursorSettingsProject]
    case (.antigravity, .project):
      var routes: Set<NativeTargetRoute> = [.antigravityPluginsProject]
      if externalBundle, let id {
        routes.insert(try .named(.antigravityLocalPlugin, scope: scope, name: id))
      }
      return routes
    default:
      if bundle != nil, let route = try userBundleRoute() { return [route] }
      return []
    }
  }

  func userBundleRoute() throws -> NativeTargetRoute? {
    guard scope == .user, let id else { return nil }
    switch agent {
    case .cursor: return try .named(.cursorLocalPlugin, scope: scope, name: id)
    case .geminiCLI: return try .named(.geminiExtension, scope: scope, name: id)
    default: return nil
    }
  }

  func localCopyDestination(store: StateStore, project: String?) -> URL? {
    guard let id, let bundle, let source = PathSafety.realPath(bundle.path) else { return nil }
    switch (agent, scope) {
    case (.antigravity, .project):
      guard let project, externalBundle || !PathSafety.isContained(source, in: project) else {
        return nil
      }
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

  private static func resolve(
    _ declaration: HostPluginSpec, agent: AgentID, scope: InstallScope, root: URL,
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
        if agent == .antigravity && scope == .project {
          return target(
            id: id,
            issue: (
              .unsupported,
              "Antigravity project plugins require source + path. Use --scope user for pluginId."
            ))
        }
        if agent == .geminiCLI {
          return target(
            id: id, issue: (.unsupported, "Gemini CLI requires a user extension bundle."))
        }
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
        if agent == .geminiCLI {
          guard scope == .user,
            let manifest = try HostPluginDocuments.read(
              bundle.appendingPathComponent("gemini-extension.json")),
            let id = try manifest.hostValue(["name"])?.hostString, HostPluginDocuments.safeID(id)
          else {
            return target(issue: (.unsupported, "Gemini CLI requires a user extension bundle."))
          }
          return target(id: id, bundle: bundle)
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
        let manifest = marketplaceManifest(for: agent)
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
