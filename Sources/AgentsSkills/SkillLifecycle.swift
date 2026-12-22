import AgentsCore
import AgentsManifest
import Foundation

struct DiscoveredSource {
  var id: String
  var root: URL
  var skills: [Skill]
}

package final class SkillLifecycle {
  let store: StateStore
  let provider: WellKnownProvider
  let resolutions: SourceResolutionSession

  init(store: StateStore, provider: WellKnownProvider, resolutions: SourceResolutionSession) {
    self.resolutions = resolutions
    self.store = store
    self.provider = provider
  }

  func withDiscovery<Result>(
    _ source: SourceDeclaration, live: Bool, fullDepth: Bool, names: [String]? = nil,
    _ body: (DiscoveredSource) throws -> Result
  ) throws -> Result {
    let id = try source.identity(environment: store.environment)
    func discover(in root: URL, artifactNames: Set<String>? = nil) throws -> Result {
      let skills = try Discovery.discover(
        in: root, subpath: source.path,
        options: DiscoveryOptions(
          includeInternal: ["true", "1"].contains(
            store.environment.environment["INSTALL_INTERNAL_SKILLS"] ?? ""), fullDepth: fullDepth))
      var names = Set<String>()
      for skill in skills {
        let name = PathSafety.sanitizeName(skill.name)
        guard names.insert(name).inserted else {
          throw CoreError.invalidSkill("duplicate skill filesystem name: \(skill.name)")
        }
        if let artifactNames, !artifactNames.contains(name) {
          throw CoreError.invalidSkill("artifact name differs from SKILL.md name")
        }
      }
      return try body(DiscoveredSource(id: id, root: root, skills: skills))
    }

    if source.kind == .wellKnown {
      let remote = try provider.fetchAllSkills(from: source.location, names: names)
      return try FileSystem.withDisposableWorkspace(prefix: "agents-operation-") { workspace in
        let root = workspace.appendingPathComponent(UUID().uuidString)
        var artifacts = Set<String>()
        for skill in remote {
          guard artifacts.insert(skill.installName).inserted else {
            throw CoreError.invalidSkill("duplicate upstream skill: \(skill.installName)")
          }
          try skill.artifact.validate()
          try write(skill.files, to: root.appendingPathComponent(skill.installName))
        }
        return try discover(in: root, artifactNames: artifacts)
      }
    }
    if live {
      guard source.kind == .local, source.requirement == nil else {
        throw CoreError.invalidSource("live content requires an unpinned local source")
      }
      return try discover(in: source.localURL(environment: store.environment))
    }
    if try resolutions.isGitSource(source) {
      return try resolutions.withSnapshot(source) { _, snapshot in try discover(in: snapshot) }
    }
    return try discover(in: resolutions.localSnapshot(source).root)
  }

  func select(_ skills: [Skill], names: [String]) throws -> [Skill] {
    guard !names.isEmpty else { return skills }
    var selected: [Skill] = []
    for name in names {
      let matches = Discovery.filter(skills, names: [name])
      guard matches.count == 1, let match = matches.first else {
        throw CoreError.notFound("skill '\(name)' is missing or ambiguous upstream")
      }
      if !selected.contains(where: { $0.path == match.path }) { selected.append(match) }
    }
    return selected
  }

  package static func ownsSkill(
    _ deployment: LedgerDeployment, in ledger: ResolvedLedger,
    evidence: TargetPrecondition, store: StateStore, roots: [String: URL]
  ) throws -> Bool {
    guard let lowering = ledger.lowerings.first(where: { $0.deployments.contains(deployment.id) }),
      let id = lowering.resources.first, let resource = ledger.resources[id]
    else { return false }
    switch lowering.layout.object?["mode"]?.text {
    case "edit", "link":
      guard evidence.isSymbolicLink else { return false }
      return try PathSafety.matchesSymbolicLink(
        at: evidence.url, destination: ledger.resourceDestination(id, store: store, roots: roots))
    case "copy":
      let flags = Dictionary(
        uniqueKeysWithValues: resource.entries.filter { $0.kind == .file }.map {
          ($0.path, $0.executable)
        })
      return try evidence.matchesDirectory(hash: resource.hash, executableFlags: flags)
    default: return false
    }
  }

  package static func retiredStatus(
    _ deployment: LedgerDeployment, at url: URL, state: CheckoutState, store: StateStore,
    roots: [String: URL]
  ) throws -> String? {
    let capture = try TargetPrecondition(url)
    guard capture.exists else { return nil }
    guard !state.driftedOrphans.contains(where: { $0.path == url.path }),
      try ownsSkill(
        deployment, in: state.appliedLedger, evidence: capture, store: store, roots: roots)
    else { return "drifted-orphan" }
    guard capture.isSymbolicLink else { return "stale-managed-entry" }
    return FileManager.default.fileExists(atPath: url.path) ? "stale-link" : "stale-broken-link"
  }

  package static func installationTargets(_ ledger: ResolvedLedger, store: StateStore) throws
    -> [String: SkillInstallationTarget]
  {
    var targets: [String: SkillInstallationTarget] = [:]
    var resolver = SkillInstallationTargetResolver(store: store)
    for deployment in ledger.deployments where deployment.route == "agents/skill@1" {
      guard deployment.target.kind == .registered,
        let agent = deployment.recipients.first, deployment.recipients.count == 1,
        let root = deployment.target.root,
        AgentRegistry.skillRoot(root, scope: store.scope, environment: store.environment)?.agent
          == agent
      else { throw CoreError.invalidState("invalid skill installation recipient") }
      let name = deployment.target.path
      targets[root + "/" + name] = try resolver.target(for: agent, named: name, root: root)
    }
    return targets
  }

  private struct RequiredInstallations: Error {
    let targets: [String: SkillInstallationTarget]
  }

  /// Capture all managed slots before admitting physical reads; never recover during inventory.
  static func withInstallationReadLock<T>(
    store: StateStore, onPendingRecovery: (() throws -> T)? = nil,
    _ body: (ResolvedLedger) throws -> T
  ) throws -> T {
    var targets: [String: SkillInstallationTarget] = [:]
    while true {
      do {
        return try store.withReadLock(
          onPendingRecovery: onPendingRecovery, installations: Array(targets.values)
        ) {
          let ledger = try store.readLedger()
          var required = try installationTargets(ledger, store: store)
          if let applied = try store.readCheckoutState()?.appliedLedger {
            required.merge(
              try installationTargets(applied, store: store),
              uniquingKeysWith: { first, _ in first })
          }
          guard Set(required.keys).isSubset(of: Set(targets.keys)) else {
            throw RequiredInstallations(targets: required)
          }
          return try body(ledger)
        }
      } catch let required as RequiredInstallations {
        targets.merge(required.targets, uniquingKeysWith: { _, next in next })
      }
    }
  }

  package static func target(name: String, agent: AgentID, store: StateStore) -> URL {
    AgentRegistry.installSkillsDirectory(
      for: agent, scope: store.scope, environment: store.environment
    ).appendingPathComponent(name).standardizedFileURL
  }

  package static func holdsContent(atPath path: String) -> Bool {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
      return false
    }
    return attributes[.type] as? FileAttributeType != .typeSymbolicLink
      || FileManager.default.fileExists(atPath: path)
  }

  package static func physicalTarget(_ url: URL) -> URL {
    url.deletingLastPathComponent().resolvingSymlinksInPath()
      .appendingPathComponent(url.lastPathComponent).standardizedFileURL
  }

  private func write(_ files: [String: Data], to directory: URL) throws {
    try FileSystem.createDirectory(at: directory, durable: false)
    for (path, data) in files {
      let url = try PathSafety.resolvedChild(base: directory, subpath: path)
      try FileSystem.createDirectory(at: url.deletingLastPathComponent(), durable: false)
      try FileSystem.write(data, to: url, durable: false)
    }
  }

  package static func entries(_ directory: URL, followRoot: Bool = true) throws -> [String:
    SkillFileEntry]
  {
    func entry(_ url: URL) throws -> SkillFileEntry? {
      guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
        return nil
      }
      switch attributes[.type] as? FileAttributeType {
      case .typeSymbolicLink:
        return .symbolicLink(try FileManager.default.destinationOfSymbolicLink(atPath: url.path))
      case .typeDirectory: return .directory
      case .typeRegular:
        let mode = (attributes[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        return .file(try FileSystem.read(at: url), executable: mode & 0o111 != 0)
      default: throw CoreError.unsafePath("unsupported installed entry: \(url.path)")
      }
    }
    guard let root = try entry(directory) else { return [:] }
    var result = [".": root]
    if !followRoot, case .symbolicLink = root { return result }
    let resolved = directory.resolvingSymlinksInPath()
    guard (try? resolved.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
      let enumerator = FileManager.default.enumerator(
        at: resolved, includingPropertiesForKeys: [.isSymbolicLinkKey])
    else { return result }
    for case let file as URL in enumerator {
      let value = try entry(file)
      if case .symbolicLink = value { enumerator.skipDescendants() }
      result[PathSafety.relativePath(file.path, to: resolved.path)] = value
    }
    return result
  }
}
