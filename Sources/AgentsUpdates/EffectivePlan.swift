import AgentsCore
import AgentsManifest
import AgentsSkills
import Components
import Foundation

public enum DeclarationDestination: Sendable { case repository, localOverlay }

public struct ExplainReport: Sendable, Encodable {
  public struct Profile: Sendable, Encodable {
    public let name: String
    public let match: ProfileMatchResult
    public let disabled: Bool
  }
  public struct Component: Sendable, Encodable {
    public let kind: String
    public let name: String
    public let agents: [AgentID]
    public let provenance: [String]
    public let owners: [LayerOwner]
  }
  public let checkoutRoot: URL
  public let primaryRoot: URL?
  public let pure: Bool
  public let repositoryManifestPresent: Bool
  public let localOverlayPath: URL
  public var localOverlayStatus: String
  public var profiles: [Profile] = []
  public var components: [Component] = []
  public var conflicts: [String] = []
  public var warnings: [String] = []
}

final class EffectivePlan {
  let store: StateStore
  let repository: Declaration
  let resolver: GitWorktreeResolver?
  let personal: Declaration
  let effective: Declaration
  let external: [String: SourceDeclaration]
  let local: Declaration
  let localBytes: Data?
  let profiles: [ProfileDeclaration]
  let fingerprint: String
  let evidence: [TargetPrecondition]
  struct SharedTarget: Hashable {
    let kind: String
    let name: String
    let agent: AgentID
  }
  typealias SkillResolver = (Declaration) throws -> [String]
  private(set) var needsSkillResolution = false
  private(set) var shared = Set<SharedTarget>()
  var report: ExplainReport

  static var platform: DeclarationPlatform {
    #if os(macOS)
      .macOS
    #else
      .linux
    #endif
  }

  init(
    store: StateStore, repository: Declaration, pure: Bool, diagnostics: Bool = false,
    proposed: Declaration? = nil, locked: ResolvedLedger? = nil, resolveSkills: SkillResolver? = nil
  ) throws {
    self.store = store
    self.repository = repository
    let env = store.environment
    let project = env.projectDirectory
    let active = store.scope == .project && !pure
    let git =
      (active || diagnostics) && store.scope == .project
      && (try? FileManager.default.attributesOfItem(
        atPath: project.appendingPathComponent(".git").path)) != nil
    let tree = try git ? GitWorktreeResolver(checkoutRoot: project) : nil
    resolver = tree
    let primary = tree?.primaryRoot ?? project
    let root = tree?.checkoutRoot ?? project
    // Resolve the existing root before appending a possibly absent state directory.
    // Foundation can otherwise change the spelling of /private/var once the lock creates it.
    let path = primary.resolvingSymlinksInPath().appendingPathComponent(".agent/agents.local.yaml")
    var report = ExplainReport(
      checkoutRoot: root, primaryRoot: primary.path == root.path ? nil : primary,
      pure: pure,
      repositoryManifestPresent: FileManager.default.fileExists(atPath: store.declarationURL.path),
      localOverlayPath: path, localOverlayStatus: active ? "absent" : "ignored")
    var user = Declaration()
    var overlay = Declaration()
    var inputs = [TargetPrecondition]()
    var bytes: Data?
    var aliases = repository.sources
    var candidates: [(String, Declaration)] = []
    var digests: [String] = [pure ? "pure" : "effective", root.path, primary.path]
    if active {
      let userStore = StateStore(scope: .user, environment: env)
      let input = try TargetPrecondition.readingFile(
        userStore.declarationURL, maximumFileBytes: 2 * 1024 * 1024)
      inputs.append(input.evidence)
      if let data = input.bytes {
        let doc = try DeclarationDocument(
          bytes: Array(data), identity: .init(userStore.declarationURL.path), role: .user)
        var declaring = env
        declaring.projectDirectory = userStore.directory
        user = try ManifestProjection.declaration(of: doc, environment: declaring)
        digests.append(doc.digest)
      }
      if let tree {
        bytes = try tree.localDeclarationBytes()
        digests += tree.remotes.flatMap { [$0.name, $0.identity] }
      } else if try TargetPrecondition.readingFile(path).bytes != nil {
        throw CoreError.unsafePath("A personal overlay requires a verified Git checkout.")
      }
      inputs.append(try TargetPrecondition(path))
      if bytes != nil || proposed != nil || !user.profiles.isEmpty || diagnostics {
        aliases = try user.visibleSources(externalSources: aliases, environment: env)
      }
      if let bytes {
        let doc = try DeclarationDocument(
          bytes: Array(bytes), identity: .init(path.path), role: .localOverlay,
          externalSources: aliases)
        var declaring = env
        declaring.projectDirectory = primary
        overlay = try ManifestProjection.declaration(of: doc, environment: declaring)
        digests.append(doc.digest)
        report.localOverlayStatus = "active"
      }
      if let proposed { overlay = proposed }
      for profile in user.profiles {
        let match =
          try tree.map {
            try ProfileMatcher.match(profile, in: $0, homeDirectory: env.homeDirectory)
          } ?? ProfileMatchResult(clauses: [])
        let disabled =
          overlay.disableProfiles.contains("*") || overlay.disableProfiles.contains(profile.name)
        report.profiles.append(.init(name: profile.name, match: match, disabled: disabled))
        if match.matched && !disabled {
          candidates.append(
            ("profile:" + profile.name, try profile.declaration(inheriting: user, environment: env))
          )
        }
      }
      if diagnostics, let tree {
        for name in [".agent/cache/", ".agent/.agents.lock", ".agent/agents.local.yaml"]
        where try !tree.ignored(name) {
          report.warnings.append("Git does not ignore " + name)
        }
      }
    }
    external = aliases
    local = overlay
    localBytes = bytes
    evidence = inputs
    var combined = repository
    var personal = Declaration()
    var personalWinners = [Entry]()
    if !overlay.components.isEmpty || !overlay.sourceDeclarations.isEmpty {
      candidates.append(("local", overlay))
    }
    if !candidates.isEmpty || diagnostics {
      var sources = aliases
      for (_, declaration) in candidates {
        sources = try declaration.visibleSources(externalSources: sources, environment: env)
      }
      var winners = [Entry]()
      let repo = try Self.entries(
        repository, layer: "repo", store: store, sources: sources, locked: locked)
      winners += repo
      needsSkillResolution = repo.contains(where: \.unresolved)
      // Visit highest priority first. A local resolution suppresses both sides
      // of a profile disagreement before that disagreement can be reported.
      for (layer, declaration) in candidates.reversed() {
        for entry in try Self.entries(
          declaration, layer: layer, store: store, sources: sources, resolveSkills: resolveSkills)
        {
          if entry.unresolved { needsSkillResolution = true }
          let matches = winners.indices.filter { !winners[$0].keys.isDisjoint(with: entry.keys) }
          if matches.isEmpty {
            winners.append(entry)
            continue
          }
          for index in matches {
            let other = winners[index]
            if try entry.compatible(with: other, sources: sources, env: env) {
              winners[index].layers.insert(layer)
              winners[index].agents.formUnion(entry.agents)
            } else if other.layers.contains("repo") && layer != "local" {
              winners[index].notes.insert("deferredToRepo")
              winners[index].notes.insert(layer)
            } else if other.layers.contains("local") && layer != "local" {
              winners[index].notes.insert("overriddenByLocal")
              winners[index].notes.insert(layer)
            } else {
              report.conflicts.append(
                "Conflicting " + entry.name + " for "
                  + entry.agents.map(\.rawValue).sorted().joined(separator: ", ") + " in "
                  + (other.layers.union([layer])).sorted().joined(separator: " and "))
            }
          }
        }
      }
      for winner in winners {
        let agents = winner.agents.sorted { $0.rawValue < $1.rawValue }
        report.components.append(
          .init(
            kind: winner.component.kind.rawValue, name: winner.name, agents: agents,
            provenance: winner.layers.union(winner.notes).sorted(),
            owners: [
              winner.layers.contains("repo") ? LayerOwner.repository : nil,
              winner.layers.subtracting(["repo"]).isEmpty ? nil : .personal,
            ].compactMap { $0 }))
        if !winner.repoAgents.isEmpty && winner.layers.count > 1 {
          let names: [String]
          if case .instructions(let selection) = winner.component {
            names =
              selection.sectionReferences.map(\.name)
              + selection.prompts.flatMap { $0.prompt.sectionReferences.map(\.name) }
          } else {
            names = [winner.name]
          }
          for name in names {
            for agent in agents {
              shared.insert(.init(kind: winner.component.kind.rawValue, name: name, agent: agent))
            }
          }
        }
        let additional = winner.agents.subtracting(winner.repoAgents)
        if !additional.isEmpty {
          if let index = try personalWinners.firstIndex(where: {
            try $0.compatible(with: winner, sources: sources, env: env)
          }) {
            personalWinners[index].agents.formUnion(additional)
          } else {
            var personal = winner
            personal.agents = additional
            personalWinners.append(personal)
          }
        }
      }
      for entry in personalWinners {
        let agents = entry.agents.sorted { $0.rawValue < $1.rawValue }
        personal.components.append(entry.component.replacingAgents(agents))
      }
      personal.sources = sources
      combined.components += personal.components
      combined.sources = sources
    }
    profiles = user.profiles
    self.personal = personal
    effective = combined
    if diagnostics, let tree {
      for entry in personalWinners where !entry.unresolved {
        for agent in entry.agents {
          var files: [String] = []
          if case .plugin(.host(let plugin)) = entry.component {
            switch agent {
            case .codex: files = [".codex/config.toml"]
            case .claudeCode:
              do {
                try tree.requireUntrackedPrimaryTarget(".claude/settings.local.json")
              } catch CoreError.unsafePath(let reason) { report.conflicts.append(reason) }
            case .cursor: files = [".cursor/settings.json"]
            case .antigravity:
              files = [".agents/plugins.json"]
              if case .bundle(let alias, let path) = plugin.selector, alias != "." {
                let id = path == "." ? entry.name : (path as NSString).lastPathComponent
                files.append(".agents/local-plugins/" + id)
              }
            default: break
            }
          } else if entry.component.kind == .skills {
            let target = SkillLifecycle.target(
              name: PathSafety.sanitizeName(entry.name), agent: agent, store: store)
            if let file = try tree.relativeTarget(target) { files = [file] }
          } else if entry.component.kind == .instructions,
            let url = InstructionLocations.file(for: agent, scope: store.scope, environment: env)
          {
            if let file = try tree.relativeTarget(url) { files = [file] }
          }
          for file in files where try tree.isTracked(file) {
            report.conflicts.append("Personal overlay cannot write a Git-tracked target: " + file)
          }
        }
      }
    }
    self.report = report
    fingerprint = try ResolvedLedgerCodec.digest(
      digests + [ResolvedLedgerCodec.digest(report.profiles)])
  }

  func requireValid() throws {
    guard report.conflicts.isEmpty else {
      throw CoreError.invalidState(report.conflicts.sorted().joined(separator: "\n"))
    }
  }

  func validate() throws {
    guard store.scope == .project && !report.pure else { return }
    for input in evidence { try input.validate() }
    guard let resolver else { return }
    let fresh = try GitWorktreeResolver(checkoutRoot: store.environment.projectDirectory)
    guard fresh.primaryRoot == resolver.primaryRoot, fresh.checkoutRoot == resolver.checkoutRoot,
      fresh.remotes == resolver.remotes, try fresh.localDeclarationBytes() == localBytes,
      try zip(profiles, report.profiles).allSatisfy({
        try ProfileMatcher.match($0.0, in: fresh, homeDirectory: store.environment.homeDirectory)
          == $0.1.match
      })
    else {
      throw CoreError.invalidState("Personal overlay or worktree inputs changed. Refresh the plan.")
    }
  }

  private struct Entry {
    var layers: Set<String>
    var notes: Set<String> = []
    var agents: Set<AgentID>
    let repoAgents: Set<AgentID>
    let keys: Set<String>
    let name: String
    let component: ComponentDeclaration
    let unresolved: Bool

    func compatible(
      with other: Entry, sources: [String: SourceDeclaration], env: RuntimeEnvironment
    ) throws -> Bool {
      func normalized(_ c: ComponentDeclaration) throws -> ComponentDeclaration {
        let value = c.replacingAgents([])
        switch value {
        case .skills(let alias, let selection):
          return .skills(source: try sources[alias]?.identity(environment: env) ?? alias, selection)
        case .plugin(.host(var spec)):
          if case .bundle(let alias, let path) = spec.selector {
            spec.selector = .bundle(
              source: try sources[alias]?.identity(environment: env) ?? alias, path: path)
          }
          return .plugin(.host(spec))
        default: return value
        }
      }
      return try normalized(component) == normalized(other.component)
    }
  }

  private static func entries(
    _ declaration: Declaration, layer: String, store: StateStore,
    sources: [String: SourceDeclaration], locked: ResolvedLedger? = nil,
    resolveSkills: SkillResolver? = nil
  ) throws
    -> [Entry]
  {
    var entries: [Entry] = []
    func add(_ value: ComponentDeclaration, _ name: String, unresolved: Bool = false) {
      let agents = value.selectedAgents ?? declaration.defaultAgents
      let active =
        value.condition?.recipients(requested: agents, scope: store.scope, platform: platform)
        ?? Set(agents)
      for agent in agents where active.contains(agent) {
        var component = value.replacingAgents([agent])
        var namespace = agent.rawValue
        var physical: String?
        switch component {
        case .plugin(.host(var plugin)):
          if agent != .claudeCode {
            plugin.claudeScope = nil
          } else {
            namespace += "/" + (plugin.claudeScope ?? .project).rawValue
          }
          component = .plugin(.host(plugin))
          switch plugin.selector {
          case .marketplace(let id, _): physical = namespace + "/" + id.lowercased()
          case .bundle(_, let path):
            physical =
              namespace + "/"
              + (path == "." ? name : (path as NSString).lastPathComponent).lowercased()
          }
        case .skills:
          physical = SkillLifecycle.target(
            name: PathSafety.sanitizeName(name), agent: agent, store: store
          ).standardizedFileURL.path.lowercased()
        case .instructions:
          physical = InstructionLocations.file(
            for: agent, scope: store.scope, environment: store.environment
          ).map {
            InstructionLocations.physical($0).path.lowercased()
          }
        default: break
        }
        let logical = [namespace, value.kind.rawValue, name.lowercased()].joined(separator: "/")
        entries.append(
          .init(
            layers: [layer], agents: [agent], repoAgents: layer == "repo" ? [agent] : [],
            keys: unresolved ? [] : Set([logical, physical].compactMap { $0 }),
            name: name, component: component, unresolved: unresolved))
      }
    }
    for value in declaration.components {
      guard case .skills(let alias, let selection) = value else {
        add(value, value.name ?? "instructions")
        continue
      }
      let names: [String]
      switch selection.select {
      case .names(let selected): names = selected
      case .all:
        let source = alias == "." ? SourceDeclaration(kind: .local, location: ".") : sources[alias]
        guard let source else { throw CoreError.invalidSource(alias) }
        let identity = try source.identity(environment: store.environment)
        if let locked {
          let roots = store.ledgerRoots(recordedIn: locked)
          names = try locked.components.values.filter {
            try $0.kind == "skills" && locked.sourceIdentity($0.source, roots: roots) == identity
          }.map(\.name)
        } else if source.kind == .local {
          let path = [source.path, selection.path].compactMap { $0 }.joined(separator: "/")
          names = try SkillSnapshotReader.localNames(
            at: source.localURL(environment: store.environment),
            subpath: path.isEmpty ? nil : path)
        } else if let resolveSkills {
          var query = Declaration()
          query.agents = declaration.agents
          query.sources = [alias: source]
          query.components = [value]
          names = try resolveSkills(query)
        } else {
          // Read-only planning cannot acquire remote members. They have no
          // target keys until a source session resolves their concrete names.
          add(value, "*", unresolved: true)
          continue
        }
      }
      let excluded = Set((selection.exclude ?? []).map(PathSafety.sanitizeName))
      for name in Set(names.map(PathSafety.sanitizeName)).subtracting(excluded).sorted() {
        var single = selection
        let override = selection.overrides?.first { PathSafety.sanitizeName($0.key) == name }?.value
        single.select = .names([name])
        single.exclude = nil
        single.agents = override?.agents ?? selection.agents
        single.mode = override?.mode ?? selection.mode ?? .link
        single.overrides = nil
        add(.skills(source: alias, single), name)
      }
    }
    return entries
  }
}

extension UpdateOperations {
  public static func explain(
    scope: InstallScope = .project, pure: Bool = false, environment: RuntimeEnvironment = .init()
  ) throws -> ExplainReport {
    let store = ScopeAdmission.store(scope: scope, environment: environment)
    return try store.withReadLock {
      let repository = try store.readDeclaration()
      do {
        return try EffectivePlan(
          store: store, repository: repository, pure: pure, diagnostics: true
        ).report
      } catch {
        return ExplainReport(
          checkoutRoot: environment.projectDirectory, primaryRoot: nil, pure: pure,
          repositoryManifestPresent: FileManager.default.fileExists(
            atPath: store.declarationURL.path), localOverlayPath: store.localDeclarationURL,
          localOverlayStatus: "invalid", conflicts: [String(describing: error)])
      }
    }
  }
}
