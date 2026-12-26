import Foundation

/// Journal paths are relative to scope-owned state or registered installation roots.
/// Physical roots come from the runtime environment, never from journal input.
struct TransactionPaths {
  let store: StateStore

  private var scopeRoots: [(String, URL)] {
    var roots = [
      ("deployment", store.deploymentDirectory), ("packages", store.packagesDirectory),
      ("cache", store.cacheDirectory), ("state", store.stateDirectory),
    ]
    if store.scope == .project { roots.append(("project-agents", store.projectAgentsDirectory)) }
    roots.append(("config", store.configDirectory))
    return roots
  }

  static func isMaterializedPin(_ path: String) -> Bool {
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 4, parts[0] == "deployment", parts[1] == "materialized",
      SourceCache.isObjectID(String(parts[3]))
    else { return false }
    let key = parts[2].utf8
    guard (66...125).contains(key.count), key.dropLast(64).last == 45 else { return false }
    let prefix = key.dropLast(65)
    return prefix.first != 45 && prefix.first != 46
      && prefix.allSatisfy {
        (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 || $0 == 95
      }
      && key.suffix(64).allSatisfy { (97...102).contains($0) || (48...57).contains($0) }
  }

  func pinParent(_ path: String) throws -> DirectoryHandle? {
    let coordinates = try components(path)
    guard Self.isMaterializedPin(path) else {
      throw CoreError.unsafePath("invalid materialized pin destination")
    }
    var parent = try store.openIfPresent(store.deploymentDirectory)
    for part in coordinates.descendants.dropLast() { parent = try parent?.directory(part) }
    return parent
  }

  func path(
    for destination: URL, skillInitialization: SkillInitializationTarget? = nil,
    installation: SkillInstallationTarget? = nil
  ) throws
    -> String
  {
    let destination = destination.standardizedFileURL
    if let installation,
      installation.scope.path.utf8.elementsEqual(store.stateDirectory.path.utf8),
      installation.url.path.utf8.elementsEqual(destination.standardizedFileURL.path.utf8)
    {
      try installation.validateAuthority()
      try requirePrivateSkillRoot(
        for: installation.agent, logical: installation.authority.logicalDirectory,
        physical: installation.url.deletingLastPathComponent())
      let canonical = installation.name.utf8.elementsEqual(
        PathSafety.sanitizeName(installation.name).utf8)
      let recorded =
        canonical
        ? false
        : try persistedInstallation(
          installation.name, agent: installation.agent, root: installation.ledgerRoot)
      guard canonical || recorded
      else { throw CoreError.unsafePath("installation recipient changed") }
      if let route = try coordinationRoute(for: installation.path) {
        _ = try TransactionLockContext.current(store).requiredResourceForRoute(route)
      }
      return installation.path
    }
    let base =
      store.scope == .project ? store.environment.projectDirectory : store.environment.homeDirectory
    let physicalBase = base.resolvingSymlinksInPath()
    let context = TransactionLockContext.current(store)
    let requested = context?.requestedRoutes ?? []
    let admitted = Set(requested).union(context?.admissions.map(\.route) ?? [])
    let nativeRoutes = Array(admitted.union(NativeTargetRoute.allCases)).sorted {
      if requested.contains($0) != requested.contains($1) { return requested.contains($0) }
      if $0.shared != $1.shared { return $0.shared }
      if admitted.contains($0) != admitted.contains($1) { return admitted.contains($0) }
      return $0.shared == $1.shared ? $0.rawValue < $1.rawValue : $0.shared
    }
    for route in nativeRoutes where route.shared || route.permits(store.scope) {
      guard destination.lastPathComponent.utf8.elementsEqual(route.basename.utf8) else { continue }
      let directory: URL
      if route.permits(store.scope) {
        directory = try route.physicalDirectory(store.environment)
      } else {
        // Check for aliases when the other scope is available, without requiring it to exist.
        guard let foreign = try? route.physicalDirectory(store.environment) else { continue }
        directory = foreign
      }
      let registered = directory.appendingPathComponent(route.basename)
      guard registered.path.utf8.elementsEqual(destination.path.utf8) else {
        continue
      }
      guard route.permits(store.scope) else {
        throw CoreError.unsafePath("native target belongs to another scope")
      }
      let target = try store.nativeTarget(for: route)
      if target.url.path.utf8.elementsEqual(destination.path.utf8) {
        if route.shared {
          guard let context = TransactionLockContext.current(store) else {
            throw CoreError.invalidState("shared target requires its held footprint")
          }
          _ = try context.targetDirectory(for: route)
        }
        if !route.shared { _ = try store.coordinationRoute(for: route) }
        return target.path
      }
    }
    try store.requireProjectNativeAuthority(at: destination)
    if let initialization = skillInitialization,
      initialization.scope.path.utf8.elementsEqual(store.stateDirectory.path.utf8),
      initialization.file.path.utf8.elementsEqual(destination.path.utf8)
    {
      let path = "skill-authoring/" + initialization.descendants.joined(separator: "/")
      _ = try components(path)
      return path
    }
    if store.scope == .project {
      let relative = PathSafety.relativePath(
        destination.path, to: physicalBase.path)
      if InstructionLocations.isProjectTarget(relative) {
        return "instructions-project/" + relative
      }
      if isAuthoringFile(relative.split(separator: "/").map(String.init)) {
        return "instructions-authoring/" + relative
      }
    } else {
      for agent in AgentID.allCases {
        if let file = InstructionLocations.file(
          for: agent, scope: .user, environment: store.environment),
          InstructionLocations.physical(file) == destination
        {
          return "instructions-" + agent.rawValue + "/" + file.lastPathComponent
        }
      }
    }
    let ruleName = destination.lastPathComponent
    for rule in InstructionLocations.Rule.allCases where rule.admits(ruleName, scope: store.scope) {
      let authority = rule.authority(store.environment, scope: store.scope)
      if try authority.plannedPhysicalDirectory.appendingPathComponent(ruleName).path.utf8
        .elementsEqual(destination.path.utf8)
      {
        _ = try authority.physicalDirectory()
        return rule.root(in: store.scope) + "/" + ruleName
      }
    }
    var matchingInstallation = false
    let keys = AgentRegistry.skillAgents.map(\.rawValue)
    for key in keys {
      guard let (agent, logical) = skillRoot(key) else { continue }
      let physical = logical.resolvingSymlinksInPath()
      let parent = destination.deletingLastPathComponent().standardizedFileURL
      if parent.path.utf8.elementsEqual(logical.standardizedFileURL.path.utf8)
        || parent.path.utf8.elementsEqual(physical.path.utf8)
      {
        try requirePrivateSkillRoot(for: agent, logical: logical, physical: physical)
        matchingInstallation = true
        guard
          try PathSafety.sanitizeName(destination.lastPathComponent)
            == destination.lastPathComponent
            || persistedInstallation(
              destination.lastPathComponent, agent: agent, root: "skills-" + key)
        else { continue }
        let path = key + "/" + destination.lastPathComponent
        _ = try components(path)
        return path
      }
    }
    if matchingInstallation {
      throw CoreError.unsafePath("unrecorded noncanonical installation target")
    }
    for (key, logical) in scopeRoots {
      for root in [logical, store.physical(logical)]
      where PathSafety.isLexicallyContained(destination, in: root) {
        let path = key + "/" + PathSafety.relativePath(destination.path, to: root.path)
        _ = try components(path)
        return path
      }
    }
    throw CoreError.unsafePath("transaction destination is outside managed paths")
  }

  func root(
    _ key: String, create: Bool = false,
    checkpoint: (DirectoryHandle.AncestryStep) throws -> Void = { _ in }
  ) throws -> DirectoryHandle {
    let context = TransactionLockContext.current(store)
    if key == "state", let held = try context?.durablyAdmittedScope() {
      if create {
        try FileSystem.requireAccess(
          R_OK | W_OK | X_OK, at: held.url, parent: held.descriptor, name: ".")
      }
      return held
    }
    let url = try rootURL(key)
    if let context, let root = context.projectRootDirectory,
      let observation = context.existingProjectRoot,
      let anchored = try observation.descendant(
        at: url, from: root, create: create, checkpoint: checkpoint)
    {
      return anchored
    }
    return try DirectoryHandle(at: url, create: create, checkpoint: checkpoint)
  }

  func rootURL(_ key: String) throws -> URL {
    let url: URL
    if let scopeRoot = scopeRoots.first(where: { $0.0 == key }) {
      url = store.physical(scopeRoot.1)
    } else if let route = NativeTargetRoute.targetRoute(key) {
      guard route.permits(store.scope) else {
        throw CoreError.unsafePath("project native targets require their project scope")
      }
      if route.shared {
        guard let context = TransactionLockContext.current(store) else {
          throw CoreError.invalidState("shared target requires its held footprint")
        }
        url = try context.targetDirectory(for: route)
      } else {
        url = try route.physicalDirectory(store.environment)
      }
    } else if let route = NativeTargetRoute.metadataRoute(key) {
      guard let context = TransactionLockContext.current(store),
        let metadata = try context.resource(for: route).metadata
      else {
        throw CoreError.invalidState("shared metadata directory is missing")
      }
      url = metadata.url
    } else if key == "skill-authoring", store.scope == .project {
      url = store.environment.projectDirectory.resolvingSymlinksInPath()
    } else if key == "instructions-project" || key == "instructions-authoring",
      store.scope == .project
    {
      url = store.environment.projectDirectory.resolvingSymlinksInPath()
    } else if let rule = InstructionLocations.Rule(root: key, scope: store.scope) {
      url = try rule.authority(store.environment, scope: store.scope).physicalDirectory()
    } else if key.hasPrefix("instructions-"), store.scope == .user,
      let agent = AgentID(rawValue: String(key.dropFirst("instructions-".count))),
      let file = InstructionLocations.file(for: agent, scope: .user, environment: store.environment)
    {
      url = file.deletingLastPathComponent().resolvingSymlinksInPath()
    } else if let (agent, directory) = skillRoot(key) {
      // Configured agent containers are trusted inputs. Resolve that boundary once;
      // journal descendants are opened without following links and roots are identity-bound.
      url = try NativeRootAuthority(
        loader: directory, descendants: []
      ).physicalDirectory()
      try requirePrivateSkillRoot(for: agent, logical: directory, physical: url)
    } else {
      throw CoreError.invalidState("unknown transaction root")
    }
    return url
  }

  func nativeRootAuthorities(_ keys: Set<String>) throws -> [String: NativeRootAuthority] {
    var result: [String: NativeRootAuthority] = [:]
    for key in keys {
      if let route = NativeTargetRoute.targetRoute(key), !route.shared {
        result[key] = try route.rootAuthority(store.environment)
      } else if let rule = InstructionLocations.Rule(root: key, scope: store.scope) {
        result[key] = rule.authority(store.environment, scope: store.scope)
      } else if let (_, directory) = skillRoot(key) {
        result[key] = NativeRootAuthority(
          loader: directory, descendants: [])
      }
    }
    return result
  }

  private func skillRoot(_ journalKey: String) -> (agent: AgentID, directory: URL)? {
    AgentRegistry.skillRoot(
      "skills-" + journalKey, scope: store.scope, environment: store.environment)
  }

  private func requirePrivateSkillRoot(for agent: AgentID, logical: URL, physical: URL) throws {
    guard store.scope == .user else { return }
    func aliases(_ directory: URL) -> Bool {
      PathSafety.isLexicallyContained(logical, in: directory)
        || PathSafety.isContained(physical, in: directory)
    }
    let shared = AgentRegistry.canonicalSkillsDirectory(
      scope: .user, environment: store.environment)
    if aliases(shared) {
      throw CoreError.unsafePath("user skill installation aliases the shared skills directory")
    }
    for other in AgentRegistry.skillAgents where other != agent {
      if aliases(AgentRegistry.userSkillsDirectory(for: other, environment: store.environment)) {
        throw CoreError.unsafePath(
          "user skill installation aliases another host's skills directory")
      }
    }
  }

  /// Only committed exact recipients authorize legacy spellings at the queue boundary.
  /// Recovery instead consumes the journal's already-admitted single-component path.
  fileprivate func persistedInstallation(_ name: String, agent: AgentID, root: String) throws
    -> Bool
  {
    guard agent.supportsSkills, !name.isEmpty, name != ".", name != "..", !name.contains("/"),
      !name.contains("\\"), !name.contains("\0")
    else { return false }
    for ledger in try [store.readLedger(), store.readCheckoutState()?.appliedLedger].compactMap({
      $0
    }) {
      if ledger.deployments.contains(where: {
        $0.target.kind == .registered && $0.target.root == root
          && $0.target.path.utf8.elementsEqual(name.utf8) && $0.recipients.contains(agent)
          && $0.route == "agents/skill"
      }) {
        return true
      }
    }
    return false
  }

  /// A top-level file in the project's own instructions container, `.agents/instructions/<name>.md`.
  private func isAuthoringFile(_ components: [String]) -> Bool {
    guard components.count == 3, components[0] == ".agents",
      components[1] == "instructions", components[2].hasSuffix(".md")
    else { return false }
    return Declaration.isInstructionName(String(components[2].dropLast(3)))
  }

  func components(_ path: String) throws -> (root: String, descendants: [String]) {
    let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard parts.count >= 2,
      parts.allSatisfy({
        !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") && !$0.contains("\0")
      }),
      let key = parts.first
    else { throw CoreError.invalidState("invalid scope-relative transaction path") }
    let descendants = Array(parts.dropFirst())
    if scopeRoots.contains(where: { $0.0 == key }) {
      let name = descendants[0]
      let metadata = [StateStore.sourcePolicyFileName, StateStore.marketplaceDirectoryFileName]
      let allowed: Bool
      switch key {
      case "config":
        allowed =
          descendants.count == 1
          && ([StateStore.declarationFileName, StateStore.resolvedFileName].contains(name)
            || (store.scope == .project
              ? name == StateStore.localDeclarationFileName : metadata.contains(name)))
      case "project-agents": allowed = descendants.count == 1 && metadata.contains(name)
      case "state":
        allowed =
          descendants.count == 1
          && (["installed.json", MaterializationReceipts.fileName].contains(name)
            || (store.scope == .user && name == HostPluginConfigurationRoute.cursorReceiptsFileName))
      case "deployment":
        allowed =
          (name == "materialized" && (2...3).contains(descendants.count))
          || (["artifacts", "artifact-content"].contains(name) && descendants.count == 2)
      case "packages": allowed = descendants.count == 1 && BundleSourceLocation.isKey(name)
      default: allowed = false
      }
      guard allowed else { throw CoreError.unsafePath("unmanaged scope transaction path") }
    } else if let route = NativeTargetRoute.targetRoute(key) {
      guard route.permits(store.scope), descendants == [route.basename] else {
        throw CoreError.unsafePath("unregistered native target")
      }
    } else if NativeTargetRoute.metadataRoute(key) != nil {
      guard descendants == ["receipt"] else {
        throw CoreError.unsafePath("unregistered shared transaction metadata")
      }
    } else if key == "skill-authoring", store.scope == .project {
      guard (1...3).contains(descendants.count), !descendants.starts(with: [".agents", ".facet"]),
        descendants.last == "SKILL.md"
      else { throw CoreError.unsafePath("invalid local skill authoring path") }
    } else if key == "instructions-project", store.scope == .project {
      guard InstructionLocations.isProjectTarget(descendants.joined(separator: "/")) else {
        throw CoreError.unsafePath("unmanaged project instruction path")
      }
    } else if key == "instructions-authoring", store.scope == .project {
      guard isAuthoringFile(descendants) else {
        throw CoreError.unsafePath("invalid instruction authoring path")
      }
    } else if let rule = InstructionLocations.Rule(root: key, scope: store.scope) {
      guard descendants.count == 1, rule.admits(descendants[0], scope: store.scope)
      else { throw CoreError.unsafePath("unregistered \(rule.agent.displayName) rule") }
    } else if key.hasPrefix("instructions-"), store.scope == .user,
      let agent = AgentID(rawValue: String(key.dropFirst("instructions-".count))),
      let file = InstructionLocations.file(for: agent, scope: .user, environment: store.environment)
    {
      guard descendants == [file.lastPathComponent] else {
        throw CoreError.unsafePath("unmanaged user instruction path")
      }
    } else {
      guard skillRoot(key) != nil, descendants.count == 1
      else { throw CoreError.unsafePath("unmanaged installation transaction path") }
    }
    return (key, descendants)
  }

  /// With `create`, each descendant's parent is synced. Checkpoints mark only descendants
  /// this call creates; depth counts levels above the returned parent, as for roots.
  func parent(
    for path: String, roots: [String: DirectoryHandle], create: Bool = false,
    checkpoint: (DirectoryHandle.AncestryStep) throws -> Void = { _ in }
  ) throws -> DirectoryHandle {
    let components = try components(path)
    guard var directory = roots[components.root] else {
      throw CoreError.invalidState("missing transaction root")
    }
    let ancestry = components.descendants.dropLast()
    for (index, name) in ancestry.enumerated() {
      directory =
        try create
        ? directory.admitChild(name, depth: ancestry.count - index - 1, checkpoint: checkpoint)
        : directory.child(name)
    }
    return directory
  }
}

/// Exact closed installation authority; coordination does not change its payload intention.
package struct SkillInstallationTarget: Sendable {
  package let url: URL
  package let footprint: Set<NativeTargetRoute>
  let path: String
  let scope: URL
  let agent: AgentID
  package let ledgerRoot: String
  let name: String
  let authority: NativeRootAuthority
  let parentIdentity: FileObjectIdentity?

  /// Coalesces identical parent checks without sharing a successful check across phases.
  static func distinctAuthorities(_ targets: [Self]) -> [Self] {
    struct Key: Hashable {
      let loader: Data
      let descendants: [Data]
      let parent: Data
      let identity: FileObjectIdentity?
    }
    var seen: Set<Key> = []
    return targets.filter { target in
      seen.insert(
        Key(
          loader: Data(target.authority.loader.path.utf8),
          descendants: target.authority.descendants.map { Data($0.utf8) },
          parent: Data(target.url.deletingLastPathComponent().path.utf8),
          identity: target.parentIdentity)
      ).inserted
    }
  }

  func validateAuthority() throws {
    let current = try authority.openPhysicalDirectory()
    guard current.url.path.utf8.elementsEqual(url.deletingLastPathComponent().path.utf8),
      try parentIdentity.map({ try current.handle?.objectIdentity == $0 }) ?? true
    else { throw CoreError.invalidState("installation authority changed") }
  }
}

extension StateStore {
  package func skillInstallationTarget(
    for agent: AgentID, named name: String, root: String? = nil
  ) throws
    -> SkillInstallationTarget
  {
    var resolver = SkillInstallationTargetResolver(store: self)
    return try resolver.target(for: agent, named: name, root: root)
  }
}

/// Resolves a set of skills against one fresh observation of each installed root.
package struct SkillInstallationTargetResolver {
  private struct Parent {
    let url: URL
    let authority: NativeRootAuthority
    let identity: FileObjectIdentity?
  }

  private let paths: TransactionPaths
  private var parents: [String: Parent] = [:]
  private var routes: NativeTargetRoute.UserRouteLookup

  package init(store: StateStore) {
    paths = TransactionPaths(store: store)
    routes = .init(environment: store.environment)
  }

  private mutating func parent(root: String, directory: URL) throws -> Parent {
    if let known = parents[root] { return known }
    let authority = NativeRootAuthority(loader: directory, descendants: [])
    let opening = try authority.openPhysicalDirectory()
    let parent = Parent(
      url: opening.url, authority: authority, identity: try opening.handle?.objectIdentity)
    parents[root] = parent
    return parent
  }

  package mutating func target(for agent: AgentID, named name: String, root: String? = nil) throws
    -> SkillInstallationTarget
  {
    let root = root ?? AgentRegistry.skillRootKey(for: agent, scope: paths.store.scope)
    guard
      let registered = AgentRegistry.skillRoot(
        root, scope: paths.store.scope, environment: paths.store.environment),
      registered.agent == agent
    else { throw CoreError.unsafePath("invalid installation root") }
    let canonical = name.utf8.elementsEqual(PathSafety.sanitizeName(name).utf8)
    let recorded =
      canonical ? false : try paths.persistedInstallation(name, agent: agent, root: root)
    guard agent.supportsSkills, !name.isEmpty, name != ".", name != "..", !name.contains("/"),
      !name.contains("\\"), !name.contains("\0"),
      canonical || recorded
    else { throw CoreError.unsafePath("unrecorded installation target") }
    let parent = try parent(root: root, directory: registered.directory)
    let url = parent.url.appendingPathComponent(name)
    let path = String(root.dropFirst(7)) + "/" + name
    let route = try paths.installationCoordinationRoute(for: agent, route: routes.route(at: url))
    return SkillInstallationTarget(
      url: url, footprint: Set(route.map { [$0] } ?? []), path: path,
      scope: paths.store.stateDirectory,
      agent: agent, ledgerRoot: root, name: name, authority: parent.authority,
      parentIdentity: parent.identity)
  }
}

extension TransactionPaths {
  func coordinationRoute(for path: String) throws -> NativeTargetRoute? {
    if let metadata = NativeTargetRoute.metadataRoute(path) { return metadata }
    if let route = NativeTargetRoute.targetRoute(path) {
      return try store.coordinationRoute(for: route)
    }
    let parts = path.split(separator: "/").map(String.init)
    guard parts.count == 2, let (agent, _) = skillRoot(parts[0]) else { return nil }
    _ = try components(path)
    let target = try rootURL(parts[0]).appendingPathComponent(parts[1])
    return try installationCoordinationRoute(
      for: agent, route: NativeTargetRoute.userRoute(at: target, environment: store.environment))
  }

  fileprivate func installationCoordinationRoute(for agent: AgentID, route: NativeTargetRoute?)
    throws
    -> NativeTargetRoute?
  {
    guard let route else { return nil }
    guard route.isContainer, route.knownReaders.contains(agent) else {
      throw CoreError.unsafePath("installation aliases incompatible native readers")
    }
    return route
  }
}
