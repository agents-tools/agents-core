import Foundation

extension ResolvedLedger {
  package func validate() throws {
    guard version == 2 else { throw CoreError.invalidState("unsupported ledger version") }
    try pendingDeployment?.validate(in: self)
    var packageNames = Set<String>()
    var packageAliases = Set<String>()
    for pin in marketplacePackages ?? [] {
      try pin.validate()
      guard packageNames.insert(pin.dependency.name).inserted,
        pin.sourceAliases.allSatisfy({ packageAliases.insert($0).inserted }),
        pin.componentRecords.allSatisfy({ components[$0] != nil })
      else { throw MarketplaceError.contributionMismatch(pin.dependency.name) }
    }
    if let marketplaceGraph {
      guard marketplaceGraph.roots.allSatisfy({ packageNames.insert($0.intent.name).inserted })
      else {
        throw MarketplaceError.invalidPackage("duplicate package root")
      }
      try marketplaceGraph.validate(
        components: components, resources: resources, objects: contentObjects,
        aliases: &packageAliases)
    }
    for (id, source) in sources {
      guard !id.isEmpty, !source.revision.isEmpty else {
        throw CoreError.invalidState("invalid ledger source")
      }
      if let container = source.container {
        guard sources[container] != nil, container != id else {
          throw CoreError.invalidState("dangling source container")
        }
      }
      try source.location?.validate()
      if let name = source.bundlePackageName {
        guard source.bundleSources != nil, !name.isEmpty, name.utf8.count <= 128,
          name.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0)
              || (97...122).contains($0) || [43, 45, 46, 95].contains($0)
          })
        else { throw CoreError.invalidState("invalid frozen bundle package identity") }
      }
      if let producers = source.bundleSources {
        guard source.kind == .local, source.container == nil, source.location != nil,
          !producers.isEmpty, Set(producers).count == producers.count,
          try ResolvedLedgerCodec.digest(source) == id
        else { throw CoreError.invalidState("invalid frozen bundle source evidence") }
        for producer in producers { try producer.validate() }
      }
      if let archive = source.archive {
        guard source.kind == .git, source.location == nil, source.container == nil,
          let transport = source.transport, source.revision == archive.treeDigest,
          try ResolvedLedgerCodec.digest(source) == id
        else { throw SourceAccessError.invalidArchive }
        _ = try SourceRepository(transport)
        try archive.validate()
        if let version = source.version {
          guard case .tag(let tag) = archive.ref, SemanticVersion(tag)?.description == version
          else {
            throw SourceAccessError.invalidArchive
          }
        }
      } else if source.kind == .git {
        guard let transport = source.transport, !transport.isEmpty,
          SourceCache.isObjectID(source.revision)
        else {
          throw CoreError.invalidState("Git ledger source needs exact transport and commit")
        }
      }
      var visited: Set<String> = [id]
      var current = source.container
      while let next = current {
        guard visited.insert(next).inserted else { throw CoreError.invalidState("source cycle") }
        current = sources[next]?.container
      }
    }
    for use in sourceUses {
      try requireSource(use.source)
      try ledgerPath(use.root)
      try use.requirement?.validate()
      let source = try rootSource(use.source)
      if let archive = source.archive,
        !archive.admits(use.requirement, version: source.version),
        use.organizationRequirements == nil
      {
        throw SourceAccessError.archiveChanged
      }
      if let overrides = use.organizationRequirements {
        guard let source = sources[use.source], source.kind != .wellKnown,
          SourceCache.isObjectID(source.revision) || source.archive != nil,
          let version = source.version, !overrides.isEmpty,
          overrides.count <= LedgerLimits.standard.entries
        else { throw CoreError.invalidState("invalid source organization version override") }
        for constraint in overrides {
          try constraint.validateMarketplaceVersion()
          guard constraint.admitsMarketplaceVersion(version) else {
            throw CoreError.invalidState("source version differs from its organization override")
          }
        }
      }
    }
    for (digest, bytes) in contentObjects {
      try StateValidation.digest(digest)
      guard "sha256:" + FileHash.sha256Hex(data: bytes) == digest else {
        throw CoreError.invalidState("content object digest mismatch")
      }
    }
    for (id, resource) in resources {
      guard !id.isEmpty else { throw CoreError.invalidState("empty resource ID") }
      try requireSource(resource.source)
      try ledgerPath(resource.path)
      try StateValidation.digest(resource.hash)
      try resource.location?.validate()
      if resource.kind == .liveEdit {
        guard resource.location != nil, resource.artifact == nil, resource.entries.isEmpty,
          resource.support.isEmpty
        else {
          throw CoreError.invalidState("invalid live edit resource")
        }
      } else {
        guard resource.location == nil || resource.kind == .artifact, !resource.entries.isEmpty
        else {
          throw CoreError.invalidState("incomplete locked resource")
        }
      }
      let authority = try rootSource(resource.source)
      if resource.kind == .git {
        guard authority.kind != .wellKnown, authority.archive == nil,
          SourceCache.isObjectID(authority.revision)
        else {
          throw CoreError.invalidState("resource requires exact Git commit")
        }
      } else if authority.archive != nil || resource.kind == .archive {
        guard authority.archive != nil, resource.kind == .archive, resource.location == nil,
          (resource.entries + resource.support).allSatisfy({ $0.object == nil })
        else { throw SourceAccessError.invalidArchive }
      }
      if resource.kind == .artifact {
        guard let artifact = resource.artifact else {
          throw CoreError.invalidState("artifact resource needs immutable coordinates")
        }
        try artifact.validate()
        if let location = resource.location {
          guard try location == SourceCache.artifactContentLocation(digest: artifact.digest),
            resource.path == ".", resource.support.isEmpty,
            resource.entries.contains(where: { $0.path == "." && $0.kind == .directory })
          else { throw CoreError.invalidState("invalid retained artifact content location") }
        }
      } else if resource.artifact != nil {
        throw CoreError.invalidState("unexpected resource artifact")
      }
      guard Set(resource.entries.map(\.path)).count == resource.entries.count,
        Set(resource.support.map(\.path)).count == resource.support.count
      else {
        throw CoreError.invalidState("duplicate resource path")
      }
      var entries: [String: LedgerEntry] = [:]
      var treeEntries = resource.support
      treeEntries += resource.entries.map { original in
        var entry = original
        entry.path =
          original.path == "."
          ? resource.path
          : resource.path == "." ? original.path : resource.path + "/" + original.path
        return entry
      }
      for entry in treeEntries {
        try ledgerPath(entry.path)
        guard entries[entry.path] == nil || entries[entry.path] == entry else {
          throw CoreError.invalidState("conflicting resource path")
        }
        entries[entry.path] = entry
        switch entry.kind {
        case .file:
          guard let byteCount = entry.byteCount, byteCount >= 0 else {
            throw CoreError.invalidState("file requires byte count")
          }
          guard entry.link == nil else { throw CoreError.invalidState("file has link target") }
          if let object = entry.object {
            guard contentObjects[object]?.count == byteCount else {
              throw CoreError.invalidState("dangling content object")
            }
          } else if resource.kind == .embedded || resource.kind == .artifact {
            throw CoreError.invalidState("embedded file lacks content")
          }
        case .directory:
          guard entry.object == nil, entry.link == nil, entry.byteCount == nil, !entry.executable
          else {
            throw CoreError.invalidState("invalid directory entry")
          }
        case .symlink:
          guard let link = entry.link, entry.object == nil, entry.byteCount == nil,
            !entry.executable,
            !link.hasPrefix("/"), !link.contains("\0"), !link.contains("\\")
          else {
            throw CoreError.invalidState("invalid resource link")
          }
        }
      }
      if resource.kind != .liveEdit, !resource.entries.contains(where: { $0.path == "." }) {
        throw CoreError.invalidState("missing resource root entry")
      }
      _ = try LedgerResources.validatedEntries(resource)
      if let root = resource.entries.first(where: { $0.path == "." }), root.kind != .directory,
        resource.entries.count != 1
      {
        throw CoreError.invalidState("file resource has descendants")
      }
    }
    for component in components.values {
      try requireSource(component.declaringSource)
      try requireSource(component.source)
      try ledgerPath(component.root)
      try component.containerRoot.map(ledgerPath)
      guard DeclaredComponentKind(rawValue: component.kind) != nil, !component.name.isEmpty else {
        throw CoreError.invalidState("invalid component identity")
      }
      try component.payload.validate()
      if let registry = component.mcpRegistry {
        guard component.kind == "mcpServer", component.version == registry.version
        else { throw CoreError.invalidState("invalid frozen MCP registry evidence") }
        try registry.validate(matching: MCPTransportDeclaration(ledgerPayload: component.payload))
      }
      if let append = component.payload.object?["localAppend"] {
        let location = try LedgerLocation(ledgerValue: append)
        guard component.kind == "instructions",
          component.payload.object?["prompt"]?.kind == .string,
          location.kind == .registered, ["project", "home"].contains(location.root)
        else { throw CoreError.invalidState("invalid local prompt append") }
      }
      try requireResources(component.resources)
      for condition in component.conditions { try validate(condition) }
    }
    let groupIDs = Set(groups.map(\.id))
    let occurrenceIDs = Set(occurrences.map(\.id))
    guard groupIDs.count == groups.count, occurrenceIDs.count == occurrences.count,
      groupIDs.isDisjoint(with: occurrenceIDs)
    else {
      throw CoreError.invalidState("duplicate ledger occurrence")
    }
    var children: [Int: [Int]] = [:]
    for group in groups {
      if let parent = group.parent { children[parent, default: []].append(group.id) }
    }
    for occurrence in occurrences {
      if let parent = occurrence.reference { children[parent, default: []].append(occurrence.id) }
    }
    for group in groups {
      try requireSource(group.source)
      try ledgerPath(group.root)
      try group.requirement?.validate()
      try StateValidation.digest(group.manifestHash)
      guard group.id >= 0, group.parent.map({ groupIDs.contains($0) && $0 < group.id }) ?? true,
        Set(group.children).count == group.children.count,
        group.children.allSatisfy({ groupIDs.contains($0) || occurrenceIDs.contains($0) })
      else {
        throw CoreError.invalidState("invalid group closure")
      }
      guard group.children == (children[group.id] ?? []).sorted() else {
        throw CoreError.invalidState("incomplete group child closure")
      }
    }
    for occurrence in occurrences {
      try requireSource(occurrence.declaringSource)
      try ledgerPath(occurrence.manifestPath)
      guard occurrence.id >= 0, components[occurrence.component] != nil,
        occurrence.reference.map({ groupIDs.contains($0) && $0 < occurrence.id }) ?? true
      else {
        throw CoreError.invalidState("dangling component occurrence")
      }
      for dependency in occurrence.dependencies { try requireSource(dependency) }
      try validate(occurrence.condition)
    }
    try validatePluginRelations()
    let deploymentIDs = Set(deployments.map(\.id))
    guard deploymentIDs.count == deployments.count else {
      throw CoreError.invalidState("duplicate deployment")
    }
    var ruleLeaves = Set<String>()
    for deployment in deployments {
      let producers = lowerings.filter { $0.deployments.contains(deployment.id) }
      guard !producers.isEmpty,
        producers.allSatisfy({
          Set(deployment.owners).isSubset(of: Set($0.inputs)) && $0.format == deployment.route
        })
      else { throw CoreError.invalidState("deployment has incomplete lowering ownership") }
      try deployment.target.validate()
      let ruleRoot = deployment.target.root.flatMap {
        InstructionLocations.Rule(root: $0, scope: .project)
          ?? InstructionLocations.Rule(root: $0, scope: .user)
      }
      if let rule = InstructionLocations.Rule(rawValue: deployment.route) {
        guard deployment.target.kind == .registered, ruleRoot == rule,
          rule.isLeaf(deployment.target.path),
          ruleLeaves.insert(deployment.route + ":" + deployment.target.path).inserted,
          deployment.recipients == [rule.agent], deployment.ownership == .generated,
          deployment.owners.count == 1, let owner = components[deployment.owners[0]],
          owner.kind == "instructions", owner.recipients.contains(rule.agent),
          producers.count == 1, producers[0].deployments == [deployment.id],
          producers[0].inputs == deployment.owners,
          producers[0].resources
            == (rule == .antigravity ? owner.resources : Array(owner.resources.prefix(1))),
          let unit = owner.resources.first.flatMap({ resources[$0] }), unit.source == owner.source,
          producers[0].resources.allSatisfy({
            resources[$0]?.entries.first?.kind == .file && resources[$0]?.support.isEmpty == true
          })
        else { throw CoreError.invalidState("invalid \(rule.agent.displayName) rule deployment") }
      } else if ruleRoot != nil
        || (deployment.recipients.contains(.antigravity)
          && InstructionLocations.isInstructionFormat(deployment.route))
      {
        throw CoreError.invalidState("instruction rules require their registered format")
      }
      guard deployment.target.kind != .authoringRelative else {
        throw CoreError.invalidState("authoring coordinates cannot be deployment targets")
      }
      try StateValidation.digest(deployment.expectedHash)
      guard !deployment.id.isEmpty, !deployment.route.isEmpty, !deployment.owners.isEmpty,
        deployment.owners.allSatisfy({ components[$0] != nil }),
        deployment.ownership != .importBlock || deployment.importReference != nil
      else {
        throw CoreError.invalidState("invalid deployment ownership")
      }
    }
    try validateNativeAuthorities()
    guard Set(lowerings.map(\.id)).count == lowerings.count else {
      throw CoreError.invalidState("duplicate lowering")
    }
    for lowering in lowerings {
      guard !lowering.id.isEmpty, !lowering.format.isEmpty,
        DeclarationPlatform(rawValue: lowering.platform) != nil,
        lowering.inputs.allSatisfy({ components[$0] != nil }),
        lowering.deployments.allSatisfy({ deploymentIDs.contains($0) }),
        Set(lowering.artifacts.map(\.name)).count == lowering.artifacts.count
      else {
        throw CoreError.invalidState("invalid locked lowering references")
      }
      try lowering.layout.validate()
      try requireResources(lowering.resources)
      if lowering.format == LockedLowering.instructionCopyFormat {
        guard let recipient = lowering.instructionCopyRecipient,
          lowering.deployments.isEmpty, !lowering.inputs.isEmpty,
          lowering.layout.object?["name"]?.text == lowering.id,
          lowering.layout.object?["sectionCount"]?.integer == lowering.inputs.count,
          lowering.inputs.count == lowering.resources.count,
          zip(lowering.inputs, lowering.resources).allSatisfy({ id, resource in
            guard let input = components[id] else { return false }
            return input.kind == "instructions" && input.resources.first == resource
              && input.payload.object?["copyRecipients"]?.array?.contains(.init(recipient.rawValue))
                == true
          })
        else { throw CoreError.invalidState("invalid instruction copy product") }
      }
      for artifact in lowering.artifacts { try StateValidation.digest(artifact.hash) }
    }
  }

  private func validatePluginRelations() throws {
    let index = Dictionary(uniqueKeysWithValues: occurrences.map { ($0.id, $0) })
    var children: [Int: [Int]] = [:]
    var selectors: [Int: Set<Data>] = [:]
    var memberOccurrences: [String: [LedgerOccurrence]] = [:]
    func exact(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
    func input(_ value: LedgerInputProvenance) throws {
      guard !value.format.isEmpty, !value.adapterVersion.isEmpty,
        !value.format.contains("\0"), !value.adapterVersion.contains("\0")
      else {
        throw CoreError.invalidState("invalid native input provenance")
      }
    }
    func narrower<T: Hashable>(_ child: [T]?, _ parent: [T]?) -> Bool {
      guard let parent else { return true }
      guard let child else { return false }
      return Set(child).isSubset(of: Set(parent))
    }
    for occurrence in occurrences {
      if let provenance = occurrence.input { try input(provenance) }
      guard let member = occurrence.pluginMember else {
        guard components[occurrence.component]?.containerRoot == nil else {
          throw CoreError.invalidState("container occurrence lacks plugin member relation")
        }
        continue
      }
      guard !member.name.isEmpty, !member.name.contains("\0"),
        member.parent >= 0, member.parent < occurrence.id,
        let parent = index[member.parent], let expansion = parent.pluginExpansion,
        let component = components[occurrence.component],
        let container = component.containerRoot,
        exact(component.kind, member.kind), exact(component.name, member.name),
        exact(component.root, expansion.root), exact(container, expansion.containerRoot),
        component.declaringSource == expansion.source,
        occurrence.declaringSource == component.declaringSource,
        occurrence.dependencies.contains(expansion.source),
        occurrence.dependencies.contains(component.source),
        expansion.containerRoot == "."
          || occurrence.manifestPath.utf8.starts(with: (expansion.containerRoot + "/").utf8),
        component.resources.allSatisfy({ resource in
          resources[resource].map { occurrence.dependencies.contains($0.source) } ?? false
        }),
        !occurrence.consumerEditable, occurrence.input != nil,
        Set(occurrence.recipients).isSubset(of: Set(parent.recipients)),
        narrower(occurrence.condition.agents, parent.condition.agents),
        narrower(occurrence.condition.scopes, parent.condition.scopes),
        narrower(occurrence.condition.platforms, parent.condition.platforms)
      else { throw CoreError.invalidState("invalid plugin member relation") }
      let selector = Data((member.kind + "\0" + member.name).utf8)
      guard selectors[member.parent, default: []].insert(selector).inserted else {
        throw CoreError.invalidState("duplicate plugin member selector")
      }
      children[member.parent, default: []].append(occurrence.id)
      memberOccurrences[occurrence.component, default: []].append(occurrence)
    }
    for occurrence in occurrences {
      guard let expansion = occurrence.pluginExpansion else { continue }
      guard let component = components[occurrence.component], component.kind == "plugin",
        component.payload.object?["mode"]?.text == "components",
        exact(expansion.source, component.source),
        occurrence.dependencies.contains(expansion.source),
        expansion.children == (children[occurrence.id] ?? []).sorted()
      else { throw CoreError.invalidState("invalid plugin expansion closure") }
      try requireSource(expansion.source)
      try ledgerPath(expansion.root)
      try ledgerPath(expansion.containerRoot)
      try ledgerPath(expansion.document)
      guard
        expansion.containerRoot == "."
          || expansion.document.utf8.starts(with: (expansion.containerRoot + "/").utf8)
      else {
        throw CoreError.invalidState("plugin document outside container")
      }
      try input(expansion.input)
    }
    let related = Set(occurrences.filter { $0.pluginMember != nil }.map(\.component))
    for (id, component) in components where component.containerRoot != nil {
      guard related.contains(id), let contributions = memberOccurrences[id],
        Set(contributions.flatMap(\.recipients)) == Set(component.recipients),
        try Set(component.conditions.map { try ResolvedLedgerCodec.bytes($0) })
          == Set(contributions.map { try ResolvedLedgerCodec.bytes($0.condition) })
      else {
        throw CoreError.invalidState("container component lacks plugin occurrence")
      }
    }
  }

  private func validateNativeAuthorities() throws {
    let deployments = Dictionary(uniqueKeysWithValues: deployments.map { (Data($0.id.utf8), $0) })
    var targets = Set<Data>()
    for authority in nativeAuthorities ?? [] {
      try authority.target.validate()
      guard authority.version == 1, NativeTargetRoute(rawValue: authority.targetRoute) != nil,
        ["json", "jsonc", "jsonc-trailing-commas", "toml"].contains(authority.documentFormat),
        authority.target.kind != .authoringRelative, !authority.regions.isEmpty,
        try targets.insert(ResolvedLedgerCodec.bytes(authority.target)).inserted
      else { throw CoreError.invalidState("invalid native authority target") }

      func owners(_ ids: [String]) throws -> Set<Data> {
        let exact = ids.map { Data($0.utf8) }
        guard !ids.isEmpty, Set(exact).count == ids.count,
          exact.allSatisfy({ id in
            guard let deployment = deployments[id] else { return false }
            return deployment.ownership == .ownedValues
              && deployment.target.kind == authority.target.kind
              && deployment.target.root.map { Data($0.utf8) }
                == authority.target.root.map { Data($0.utf8) }
              && Data(deployment.target.path.utf8) == Data(authority.target.path.utf8)
          })
        else { throw CoreError.invalidState("invalid native authority ownership") }
        return Set(exact)
      }

      var arrays: [[NativeAddressStep]: LedgerNativeArrayEvidence] = [:]
      var kinds: [[NativeAddressStep]: String] = [:]
      func address(_ path: [LedgerNativePathStep]) throws -> [NativeAddressStep] {
        var prefix: [NativeAddressStep] = []
        for step in path {
          let kind = step.containerKind
          if case .position(let index, let evidence) = step {
            guard index >= 0 else { throw CoreError.invalidState("negative native ordinal") }
            switch evidence {
            case .semantic(let format, let digest):
              guard format == "native-array@1" else {
                throw CoreError.invalidState("unsupported native array evidence")
              }
              try StateValidation.digest(digest)
            case .privateArray: break
            }
            guard arrays[prefix] == nil || arrays[prefix] == evidence else {
              throw CoreError.invalidState("conflicting native array evidence")
            }
            arrays[prefix] = evidence
          }
          guard kinds[prefix] == nil || kinds[prefix] == kind else {
            throw CoreError.invalidState("conflicting native container kind")
          }
          kinds[prefix] = kind
          prefix.append(NativeAddressStep(step))
        }
        return prefix
      }

      var regions = Set<[NativeAddressStep]>()
      var descendants: [[NativeAddressStep]: Set<Data>] = [:]
      for region in authority.regions {
        let owners = try owners(region.deployments)
        let path = try address(region.path)
        guard regions.insert(path).inserted else {
          throw CoreError.invalidState("duplicate native region")
        }
        for count in 0..<path.count {
          descendants[Array(path.prefix(count)), default: []].formUnion(owners)
        }
      }
      var containers = Set<[NativeAddressStep]>()
      for container in authority.createdContainers {
        let owners = try owners(container.deployments)
        let path = try address(container.path)
        guard !path.isEmpty, ["object", "array"].contains(container.kind),
          kinds[path] == container.kind, containers.insert(path).inserted,
          owners.isSubset(of: descendants[path] ?? [])
        else { throw CoreError.invalidState("orphan or invalid native created container") }
      }
    }
  }

  private func requireSource(_ id: String) throws {
    guard sources[id] != nil else { throw CoreError.invalidState("dangling ledger source") }
  }

  private func requireResources(_ ids: [String]) throws {
    guard ids.allSatisfy({ resources[$0] != nil }) else {
      throw CoreError.invalidState("dangling ledger resource")
    }
  }

  private func validate(_ condition: LedgerCondition) throws {
    guard condition.platforms?.allSatisfy({ DeclarationPlatform(rawValue: $0) != nil }) ?? true
    else {
      throw CoreError.invalidState("unknown ledger platform")
    }
  }
}

/// Array evidence is checked separately so contradictory descriptions cannot create distinct slots.
private enum NativeAddressStep: Hashable {
  case key(Data)
  case stableID(Data, Data)
  case position(Int)

  init(_ step: LedgerNativePathStep) {
    switch step {
    case .key(let key): self = .key(Data(key.utf8))
    case .stableID(let key, let value): self = .stableID(Data(key.utf8), Data(value.utf8))
    case .position(let index, _): self = .position(index)
    }
  }
}

extension LedgerNativePathStep {
  fileprivate var containerKind: String {
    switch self {
    case .key: "object"
    case .stableID, .position: "array"
    }
  }
}

extension LedgerNativeOwnedRegion {
  /// An ordinal is meaningful only in the array generation that established it.
  package static func retaining(
    _ prior: [Self], alongside current: [Self]
  ) -> [Self] {
    guard !prior.isEmpty, !current.isEmpty else { return prior }
    var arrays: [[NativeAddressStep]: LedgerNativeArrayEvidence] = [:]
    var kinds: [[NativeAddressStep]: String] = [:]
    var occupied = Set<[NativeAddressStep]>()
    for region in current {
      var path: [NativeAddressStep] = []
      for step in region.path {
        kinds[path] = step.containerKind
        if case .position(_, let evidence) = step { arrays[path] = evidence }
        path.append(NativeAddressStep(step))
      }
      occupied.insert(path)
    }
    return prior.filter { region in
      var path: [NativeAddressStep] = []
      for step in region.path {
        if let kind = kinds[path], kind != step.containerKind { return false }
        if case .position(_, let evidence) = step, let fresh = arrays[path], fresh != evidence {
          return false
        }
        path.append(NativeAddressStep(step))
      }
      return occupied.insert(path).inserted
    }
  }
}

extension ResolvedLedger {
  package mutating func retainReachableContentObjects() throws {
    func ownObjects(_ ledger: Self) -> Set<String> {
      var result = Set(
        ledger.resources.values.flatMap { ($0.entries + $0.support).compactMap(\.object) })
      result.formUnion(
        (ledger.marketplaceGraph?.nodes ?? []).filter { $0.hostedEvidence != nil }.map(
          \.archiveDigest))
      return result
    }
    var reachable = ownObjects(self)
    if let pendingDeployment {
      reachable.formUnion(ownObjects(try pendingDeployment.desired(in: self)))
    }
    contentObjects = contentObjects.filter { reachable.contains($0.key) }
  }
}
