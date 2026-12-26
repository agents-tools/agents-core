import Foundation
import KagomeCore
import KagomeInstructions
import KagomeManifest
import KagomeSkills

final class Expansion {
  let linking: Linking
  let choices: [String: SourceRevision]
  let emit: Bool
  var constraints: [String: [SourceConstraint]] = [:]
  var components: [LinkedComponent] = []
  var references: [LinkedReference] = []
  var active: [GroupIdentity] = []
  var nextOccurrence = 0
  var referenceParent: Int?
  struct PluginFrame {
    let parent: Int
    let selector: ComponentReferenceDeclaration
    let root: String
    let containerRoot: String
    let origin: ImportLocation
    let input: LedgerInputProvenance
    let recipients: Set<AgentID>
  }
  var pluginFrame: PluginFrame?
  var pluginDepth = 0
  var pluginChildren: [Int: [Int]] = [:]
  private struct IndexRequest: Hashable {
    let source: String
    let names: [String]?
    let exclude: [String]
  }
  private var indexes: [IndexRequest: [SnapshotIndexSkill]] = [:]
  var values: ManifestExpansionBudget

  init(linking: Linking, choices: [String: SourceRevision], emit: Bool) {
    self.linking = linking
    self.choices = choices
    self.emit = emit
    values = linking.budget.expansionBudget()
  }

  func expandRoot(_ root: LinkingDocument) throws {
    try expand(
      root.declaration.components, records: root.document.declaration.components,
      in: root, group: nil, pointer: "/components",
      condition: DeclarationCondition(), chain: [], dependencies: [], parent: nil)
    for (index, use) in root.declaration.uses.enumerated() {
      try expand(
        use, in: root, pointer: "/uses/\(index)", condition: DeclarationCondition(),
        chain: [], dependencies: [], parent: nil)
    }
    for (id, requirements) in constraints {
      if let selected = choices[id] {
        if let archive = selected.archive {
          guard
            requirements.allSatisfy({
              archive.admits($0.requirement, version: selected.version)
            })
          else { throw RequirementSearch(constraints: requirements) }
          continue
        }
        let candidates = try linking.candidates(
          for: linking.addresses[id]!.source!, requirements: requirements)
        try linking.budget.step(candidates.count)
        guard candidates.contains(where: { $0.revision == selected.revision }) else {
          throw RequirementSearch(constraints: requirements)
        }
      }
    }
  }

  private struct Use {
    let declaration: GroupUseDeclaration
    let document: LinkingDocument
    let pointer: String
    let condition: DeclarationCondition
    let chain: [SourceSpan]
    let dependencies: [SourceSnapshotID]
    let parent: Int?
  }

  private enum Walk {
    case enter(Use)
    case leave
  }

  private func expand(
    _ use: GroupUseDeclaration, in context: LinkingDocument, pointer: String,
    condition: DeclarationCondition, chain: [SourceSpan], dependencies: [SourceSnapshotID],
    parent: Int?
  ) throws {
    var pending: [Walk] = [
      .enter(
        Use(
          declaration: use, document: context, pointer: pointer,
          condition: condition, chain: chain, dependencies: dependencies, parent: parent))
    ]
    while let step = pending.popLast() {
      switch step {
      case .leave:
        try linking.budget.step()
        active.removeLast()
      case .enter(let use): try enter(use, pending: &pending)
      }
    }
  }

  private func enter(_ reference: Use, pending: inout [Walk]) throws {
    let use = reference.declaration
    let context = reference.document
    let pointer = reference.pointer
    var condition = reference.condition
    var chain = reference.chain
    var dependencies = reference.dependencies
    let parent = reference.parent
    try linking.budget.step(chain.count + 1)
    try linking.budget.enterReference(active: active.count)
    let location = try linking.position(at: pointer, in: context)
    chain += (location.map { [$0.span] + $0.origins } ?? [])
    let address = try linking.address(use.source, in: context, chain: chain)
    var target = context
    var constraint: SourceConstraint?
    if use.source != nil, use.source != "." {
      guard address.source?.kind != .wellKnown else {
        throw LinkError.invalid("skill indexes do not define an immutable export package", chain)
      }
      if linking.organization.active, let source = address.source {
        let external = active.map(\.snapshot.source).filter {
          $0 != "local:"
            + (linking.store.scope == .project
              ? linking.store.environment.projectDirectory.path
              : linking.store.configDirectory.path)
        }
        var path: [String] = []
        for identity in external + [address.id] where path.last != identity {
          path.append(identity)
        }
        try linking.admitOrganization(
          linking.organization.depth(
            path.count,
            path: Array(path.dropLast()) + [
              OrganizationPolicyIdentity(
                try .declared(source, in: linking.store.environment), root: address.root
              ).description
            ]))
      }
      let initial = try linking.view(address, pin: choices[address.id])
      if let source = address.source, !linking.nonGit.contains(address.id) {
        let entry = SourceConstraint(
          source: address.id, root: address.root,
          requirement: source.requirement, referenceChain: chain)
        constraints[address.id, default: []].append(entry)
        constraint = entry
      }
      guard let view = initial else { return }
      target = try linking.producer(view, chain: chain)
      guard target.declaration.exports.contains(use.name) else {
        throw LinkError.missing("explicit export '\(use.name)'", chain)
      }
    }
    guard let index = target.declaration.groups.firstIndex(where: { $0.name == use.name }) else {
      throw LinkError.missing("group '\(use.name)'", chain)
    }
    let group = target.declaration.groups[index]
    let key = GroupIdentity(
      snapshot: target.view.snapshot, root: target.view.discoveryPath, name: group.name)
    guard !active.contains(key) else {
      throw LinkError.cycle((active + [key]).map(\.name), chain)
    }
    active.append(key)
    pending.append(.leave)
    let occurrence = nextOccurrence
    nextOccurrence += 1
    dependencies += [target.view.snapshot]
    condition = condition.intersecting(use.condition ?? DeclarationCondition())
      .intersecting(group.condition ?? DeclarationCondition())
    if emit {
      references.append(
        LinkedReference(
          occurrence: occurrence, parent: parent,
          group: group.name, snapshot: target.view.snapshot, root: target.view.discoveryPath,
          constraint: constraint, referenceChain: chain,
          manifestHash: target.document.digest))
    }
    try expand(
      group.components,
      records: target.document.declaration.groups[index]["components"]!.elements!.map {
        $0.record!
      },
      in: target, group: group.name,
      pointer: "/groups/\(index)/components", condition: condition, chain: chain,
      dependencies: dependencies, parent: occurrence)
    for (useIndex, nested) in group.uses.enumerated().reversed() {
      pending.append(
        .enter(
          Use(
            declaration: nested, document: target,
            pointer: "/groups/\(index)/uses/\(useIndex)", condition: condition, chain: chain,
            dependencies: dependencies, parent: occurrence)))
    }
  }

  private func expand(
    _ declarations: [ComponentDeclaration], records: [DeclarationRecord],
    in context: LinkingDocument, group: String?,
    pointer: String, condition: DeclarationCondition, chain: [SourceSpan],
    dependencies: [SourceSnapshotID], parent: Int?
  ) throws {
    let previousParent = referenceParent
    referenceParent = parent
    defer { referenceParent = previousParent }
    for (index, component) in declarations.enumerated() {
      try linking.budget.step(chain.count + 1)
      let pointer = pointer + "/\(index)"
      let position = try linking.position(at: pointer, in: context)
      do {
        try values.consume(
          records[index], origins: chain,
          locations: linking.componentLocations(at: pointer, in: context),
          spending: linking.budget.step)
      } catch is ManifestExpansionBudget.Failure {
        throw LinkError.budget("expanded manifest values")
      }
      guard includes(component) else { continue }
      if case .plugin(.host(let spec)) = component,
        spec.agents.allSatisfy({ linking.excludedHosts.contains(.init(spec.name, $0)) })
      {
        continue
      }
      for resource in component.resources {
        // Offline inspection resolves each bundle at emission so one miss is local to its hosts.
        if linking.inspectingHostPlugins && linking.store.environment.offline { continue }
        if try inspectLiveBundle(resource.source, component: component, context: context) {
          continue
        }
        try constrainResource(
          resource, in: context, chain: chain + (position.map { [$0.span] + $0.origins } ?? []))
      }
      guard emit else { continue }
      let effective = condition.intersecting(component.condition ?? DeclarationCondition())
      try emitComponent(
        component, in: context, group: group, condition: effective,
        chain: chain, position: position, dependencies: dependencies, pointer: pointer)
    }
  }

  func inspectLiveBundle(
    _ alias: String?, component: ComponentDeclaration, context: LinkingDocument
  ) throws -> Bool {
    guard linking.inspectingHostPlugins else { return false }
    guard let alias, alias != ".", let source = context.declaration.sources[alias] else {
      return true
    }
    guard source.kind == .local else { return false }
    if linking.store.scope == .user, case .plugin(.host(let spec)) = component,
      spec.agents.contains(.cursor), try linking.session.isGitSource(source)
    {
      return false
    }
    return true
  }

  private func includes(_ component: ComponentDeclaration) -> Bool {
    if linking.inspectingHostPlugins {
      if case .plugin(.host) = component { return true }
      return false
    }
    guard linking.instructionsOnly else { return true }
    // Supported native container profiles do not convert rules or context files to instructions.
    return component.kind == .instructions
  }

  func emitComponent(
    _ component: ComponentDeclaration, in context: LinkingDocument,
    group: String?, condition effective: DeclarationCondition, chain: [SourceSpan],
    position: SourceMapEntry?, dependencies: [SourceSnapshotID], pointer: String = ""
  ) throws {
    guard includes(component) else { return }
    do {
      switch component {
      case .skills(let alias, let selection):
        try skills(
          selection, alias: alias, context: context, group: group,
          condition: effective, chain: chain, position: position, dependencies: dependencies)
      case .instructions(let selection):
        for (index, section) in selection.sectionReferences.enumerated() {
          try instruction(
            section, prompt: nil, selection: selection, context: context, group: group,
            condition: effective, chain: chain,
            position: linking.position(at: pointer + "/sections/\(index)", in: context)
              ?? position,
            dependencies: dependencies)
        }
        for prompt in selection.prompts {
          let promptCondition = effective.intersecting(
            prompt.prompt.condition ?? DeclarationCondition())
          for section in prompt.prompt.sectionReferences {
            try instruction(
              section, prompt: prompt.name, selection: selection, context: context,
              group: group, condition: promptCondition, chain: chain, position: position,
              dependencies: dependencies, append: prompt.prompt.append)
          }
        }
      case .plugin:
        try plugin(
          component, context: context, group: group, condition: effective,
          chain: chain, position: position, dependencies: dependencies)
      default:
        if linking.organization.active,
          case .mcpServer(let name, let transport, _, _, _, let registry) = component
        {
          // Bundle producers carry a separate qualified package identity in the frozen graph.
          let stagedBundle = linking.session.bundleSources[context.view.snapshot] != nil
          if !stagedBundle {
            let origin: SourceOrigin
            if !context.producer {
              origin = .inline
            } else if let descriptor = linking.addresses[context.view.snapshot.source]?.source {
              origin = try .declared(descriptor, in: linking.store.environment)
            } else {
              origin = .missing
            }
            let identity =
              registry?.organizationPolicyIdentity
              ?? OrganizationPolicyIdentity(origin, suffix: name, root: context.view.discoveryPath)
            var findings = linking.organization.mcp(
              identity, transport: transport.organizationPolicyName, selfDefined: registry == nil,
              transitive: context.producer, path: [name])
            for origin in registry?.origins ?? [] {
              findings += linking.organization.source(origin, path: [name])
            }
            try linking.admitOrganization(findings)
          }
        }
        if let registry = component.mcpRegistry {
          for origin in registry.origins {
            try linking.session.sourcePolicy.require(origin, reference: registry.server)
          }
        }
        let resources = try component.resources.map {
          try resource($0, context: context, chain: chain)
        }
        try append(
          key: key(component.name!, kind: component.kind, context: context, group: group),
          snapshot: context.view.snapshot, pin: context.view.pin,
          payload: .declaration(try resolvedNativeResources(component, context: context)),
          context: context,
          group: group, condition: effective,
          recipients: effective.recipients(
            requested: component.agents ?? context.declaration.defaultAgents,
            scope: linking.store.scope, platform: linking.platform), chatGPT: false,
          resources: resources, chain: chain, position: position,
          dependencies: dependencies + resources.map(\.snapshot))
      }
    } catch let error as LinkError {
      throw error
    } catch let error as OrganizationPolicyFailure {
      throw error
    } catch let error as SourcePolicyFailure {
      throw SourcePolicyFailure(
        violations: error.violations,
        context: error.context + chain + (position.map { [$0.span] + $0.origins } ?? []))
    } catch var error as GitError {
      for span in chain + (position.map { [$0.span] + $0.origins } ?? [])
      where !error.context.contains(span) {
        error.context.append(span)
      }
      throw error
    } catch {
      throw LinkError.invalid(
        String(describing: error), chain + (position.map { [$0.span] + $0.origins } ?? []))
    }
  }

  func key(
    _ name: String, kind: DeclaredComponentKind, context: LinkingDocument, group: String?
  ) -> ComponentKey {
    ComponentKey(
      source: context.view.snapshot.source, root: pluginFrame?.root ?? context.view.discoveryPath,
      group: group, kind: kind, name: name, containerRoot: pluginFrame?.containerRoot)
  }

  func selectedView(_ address: SourceAddress, key: ComponentKey?, live: Bool = false) throws
    -> SourceSnapshot
  {
    if let contained = address.contained {
      if live, let root = contained.liveRoot {
        let view = try linking.session.liveSnapshot(
          SourceDeclaration(
            kind: .local, location: root.path,
            path: contained.discoveryPath))
        try linking.budget.snapshot(view.snapshot)
        return view
      }
      return contained
    }
    let source = address.source!
    if live {
      let view = try linking.session.liveSnapshot(source)
      try linking.budget.snapshot(view.snapshot)
      return view
    }
    if let key, let preserved = linking.directPins[key],
      let view = try linking.view(address, pin: preserved)
    {
      return view
    }
    if let view = try linking.view(address) { return view }
    let pin: SourceRevision
    do {
      guard
        let candidate = try linking.candidates(
          for: source,
          requirements: [
            .init(
              source: address.id, root: address.root,
              requirement: source.requirement, referenceChain: [])
          ]
        ).first
      else {
        throw LinkError.incompatible([
          SourceConstraint(
            source: address.id, root: address.root,
            requirement: source.requirement, referenceChain: [])
        ])
      }
      pin = candidate
    }
    return try linking.view(address, pin: pin)!
  }

  private func canonicalSkillName(_ value: String) -> String {
    pluginFrame == nil ? PathSafety.sanitizeName(value) : value
  }

  private func skills(
    _ selection: SkillDeclaration, alias: String,
    context: LinkingDocument, group: String?, condition: DeclarationCondition,
    chain: [SourceSpan], position: SourceMapEntry?, dependencies: [SourceSnapshotID]
  ) throws {
    let location = chain + (position.map { [$0.span] + $0.origins } ?? [])
    var address = try linking.address(alias, in: context, chain: location)
    if alias == ".", !context.producer {
      let source = SourceDeclaration(kind: .local, location: context.view.root.path)
      address = SourceAddress(
        id: context.view.snapshot.source, source: source, contained: nil,
        root: context.view.discoveryPath)
    }
    if let source = address.source, source.kind == .wellKnown {
      guard selection.path == nil else {
        throw LinkError.invalid("skill paths require a filesystem source", location)
      }
      try indexSkills(
        selection, address: address, source: source, context: context, group: group,
        condition: condition, chain: chain, position: position, dependencies: dependencies)
      return
    }
    if let path = selection.path {
      let path = try PathSafety.sanitizeSubpath(path)
      let root = try PathSafety.sanitizeSubpath(address.root + "/" + path)
      let contained = try address.contained.map {
        try SourceSnapshot(
          snapshot: $0.snapshot, pin: $0.pin, root: $0.root, discoveryPath: root,
          localEnvironment: $0.localEnvironment, liveRoot: $0.liveRoot,
          packageIdentity: $0.packageIdentity)
      }
      var source = address.source
      source?.path = root
      address = SourceAddress(id: address.id, source: source, contained: contained, root: root)
    }
    let requestedNames: [String]?
    switch selection.select {
    case .all: requestedNames = nil
    case .names(let names): requestedNames = names.map(canonicalSkillName)
    }
    let excluded = Set((selection.exclude ?? []).map(canonicalSkillName))
    let pluginMember = pluginFrame != nil
    let selectsAll = requestedNames == nil
    func selectsMembers(_ wanted: Set<String>?) -> SkillMemberSelection {
      { name, directory in
        if pluginMember {
          let candidate = name ?? directory
          return wanted?.contains(where: { $0.utf8.elementsEqual(candidate.utf8) })
            ?? !excluded.contains(candidate)
        }
        let leaf = PathSafety.sanitizeName(directory)
        let canonical = name.map(PathSafety.sanitizeName)
        if selectsAll, excluded.contains(canonical ?? leaf) { return false }
        if let wanted {
          return wanted.contains(leaf) || canonical.map(wanted.contains) == true
        }
        return true
      }
    }
    var overrides: [String: SkillOverride] = [:]
    for (name, override) in selection.overrides ?? [:] {
      let canonical = canonicalSkillName(name)
      guard overrides[canonical] == nil else {
        throw LinkError.invalid("duplicate canonical skill override: \(canonical)", location)
      }
      overrides[canonical] = override
    }
    func selectedMode(_ name: String) -> InstallMode {
      overrides[name]?.mode ?? selection.mode ?? .link
    }
    struct MemberView: Hashable {
      let snapshot: SourceSnapshotID
      let live: Bool
    }
    var discovered: [MemberView: [SnapshotSkill]] = [:]
    var alternateNames: Set<String> = []
    let names: [String]
    if let requestedNames {
      names = requestedNames
    } else {
      let live = selection.mode == .edit
      let primary = try selectedView(address, key: nil, live: live)
      let members = try SkillSnapshotReader.read(
        primary, live: live, selecting: selectsMembers(nil))
      discovered[MemberView(snapshot: primary.snapshot, live: live)] = members
      let primaryNames = Set(members.map { canonicalSkillName($0.name) })
      alternateNames = Set(overrides.keys.filter { (selectedMode($0) == .edit) != live })
        .subtracting(primaryNames)
      names = primaryNames.union(alternateNames).sorted()
    }
    // Each direct member can retain its own pin. Validate only the names assigned to each view.
    let requests = try names.filter { !excluded.contains($0) }.map { name in
      let requestedKey = key(name, kind: .skills, context: context, group: group)
      let mode = selectedMode(name)
      let view = try selectedView(address, key: requestedKey, live: mode == .edit)
      if mode == .edit, view.liveRoot == nil, !alternateNames.contains(name) {
        throw LinkError.invalid("edit requires an actual local skill with no requirement", location)
      }
      return (
        name: name, mode: mode, view: view,
        memberView: MemberView(snapshot: view.snapshot, live: mode == .edit)
      )
    }
    let namesByView = Dictionary(grouping: requests, by: \.memberView).mapValues {
      Set($0.map(\.name))
    }
    for (name, mode, view, memberView) in requests {
      let members: [SnapshotSkill]
      if let cached = discovered[memberView] {
        members = cached
      } else {
        members = try SkillSnapshotReader.read(
          view, live: memberView.live, selecting: selectsMembers(namesByView[memberView]!))
        discovered[memberView] = members
      }
      if alternateNames.contains(name)
        && !members.contains(where: { canonicalSkillName($0.name) == name })
      {
        continue
      }
      if mode == .edit, view.liveRoot == nil {
        throw LinkError.invalid("edit requires an actual local skill with no requirement", location)
      }
      let matches = members.filter {
        if pluginMember { return $0.name.utf8.elementsEqual(name.utf8) }
        return canonicalSkillName($0.name) == name
          || PathSafety.sanitizeName(URL(fileURLWithPath: $0.path).lastPathComponent) == name
      }
      if matches.isEmpty, requestedNames == nil { continue }
      guard matches.count == 1, let skill = matches.first else {
        throw LinkError.missing("skill '\(name)'", location)
      }
      let componentKey = key(
        canonicalSkillName(skill.name), kind: .skills, context: context, group: group)
      let effective = condition.intersecting(skill.condition)
      let resource = LinkedResource(
        snapshot: view.snapshot, path: skill.path,
        hash: skill.hash, executableFlags: skill.executableFlags)
      try append(
        key: componentKey, snapshot: view.snapshot, pin: view.pin,
        payload: .skill(skill, mode: mode, native: selection.native), context: context,
        group: group,
        condition: effective,
        recipients: effective.recipients(
          requested: overrides[name]?.agents ?? selection.agents
            ?? (pluginFrame?.input.format == "native/agentPluginV1"
              ? pluginFrame?.recipients.sorted { $0.rawValue < $1.rawValue } : nil)
              ?? context.declaration.defaultAgents,
          scope: linking.store.scope, platform: linking.platform), chatGPT: false,
        resources: [resource], chain: chain, position: position,
        dependencies: dependencies + [view.snapshot])
    }
  }

  private func indexSkills(
    _ selection: SkillDeclaration, address: SourceAddress, source: SourceDeclaration,
    context: LinkingDocument, group: String?, condition: DeclarationCondition,
    chain: [SourceSpan], position: SourceMapEntry?, dependencies: [SourceSnapshotID]
  ) throws {
    let requested: [String]?
    switch selection.select {
    case .all: requested = nil
    case .names(let names): requested = names.map(canonicalSkillName)
    }
    let excluded = Set((selection.exclude ?? []).map(canonicalSkillName))
    var overrides: [String: SkillOverride] = [:]
    for (name, override) in selection.overrides ?? [:] {
      let canonical = canonicalSkillName(name)
      guard overrides[canonical] == nil else {
        throw LinkError.invalid("duplicate canonical skill override: \(canonical)", chain)
      }
      overrides[canonical] = override
    }
    var retained: [String: LedgerResource] = [:]
    for candidate in linking.directPins.keys.sorted(by: { $0.name < $1.name }) {
      try linking.budget.step()
      guard candidate.kind == .skills, candidate.source == context.view.snapshot.source,
        candidate.root == context.view.discoveryPath, candidate.group == group,
        !excluded.contains(candidate.name), requested?.contains(candidate.name) ?? true
      else { continue }
      if requested == nil, try !linking.artifactBelongsToIndex(key: candidate, source: address.id) {
        continue
      }
      guard let resource = try linking.retainedArtifact(key: candidate, source: address.id) else {
        continue
      }
      retained[candidate.name] = resource
    }
    let freshNames = requested.map { $0.filter { retained[$0] == nil && !excluded.contains($0) } }
    let request = IndexRequest(
      source: address.id, names: freshNames?.sorted(),
      exclude: excluded.union(retained.keys).sorted())
    if indexes[request] == nil {
      if linking.store.environment.offline, freshNames != [],
        requested != nil || retained.isEmpty
      {
        throw OfflineCacheMiss(source: source)
      }
      indexes[request] =
        try freshNames == [] || linking.store.environment.offline
        ? []
        : SkillSnapshotReader.index(
          source, names: request.names, exclude: request.exclude,
          sourcePolicy: linking.session.sourcePolicy, sourceAccess: linking.session.sourceAccess,
          requireOrigin: linking.requireArtifactOrigin)
    }
    let available = indexes[request]!
    let names = requested ?? (available.map(\.name) + retained.keys).sorted()
    for name in names where !excluded.contains(name) {
      let location = chain + (position.map { [$0.span] + $0.origins } ?? [])
      let override = overrides[name]
      let mode = override?.mode ?? selection.mode ?? .link
      guard mode != .edit else {
        throw LinkError.invalid("edit requires an actual local skill with no requirement", location)
      }
      let view: SourceSnapshot
      let artifact: LockedArtifact
      if let resource = retained[name] {
        artifact = resource.artifact!
        try linking.session.sourcePolicy.require(artifact)
        try linking.admitOrganization(
          EffectiveSourcePolicy.artifactOrigins(artifact).flatMap {
            linking.organization.source($0, path: [name])
          })
        view = try linking.session.artifactSnapshot(
          source: address.id, resource: resource, objects: linking.retainedLedger!.contentObjects)
      } else {
        guard let current = available.first(where: { $0.name == name }) else {
          throw LinkError.missing("skill '\(name)'", location)
        }
        artifact = current.artifact
        view = try linking.session.fileSnapshot(
          source: address.id, revision: artifact.digest,
          files: current.files, executableFlags: current.executableFlags)
      }
      try linking.budget.snapshot(view.snapshot)
      guard let skill = try SkillSnapshotReader.read(view).first,
        canonicalSkillName(skill.name) == name
      else {
        throw LinkError.missing("skill '\(name)'", location)
      }
      let effective = condition.intersecting(skill.condition)
      try append(
        key: key(name, kind: .skills, context: context, group: group), snapshot: view.snapshot,
        pin: view.pin,
        payload: .skill(skill, mode: mode, native: selection.native), context: context,
        group: group,
        condition: effective,
        recipients: effective.recipients(
          requested: override?.agents ?? selection.agents ?? context.declaration.defaultAgents,
          scope: linking.store.scope, platform: linking.platform), chatGPT: false,
        resources: [
          LinkedResource(
            snapshot: view.snapshot, path: skill.path, hash: skill.hash,
            executableFlags: skill.executableFlags, artifact: artifact,
            artifactLocation: retained[name]?.location)
        ],
        chain: chain, position: position, dependencies: dependencies + [view.snapshot])
    }
  }

  private func instruction(
    _ section: SectionDeclaration, prompt: String?, selection: InstructionsDeclaration,
    context: LinkingDocument, group: String?, condition: DeclarationCondition, chain: [SourceSpan],
    position: SourceMapEntry?, dependencies: [SourceSnapshotID], append appendPath: String? = nil
  ) throws {
    let location = chain + (position.map { [$0.span] + $0.origins } ?? [])
    let own = section.source == nil || section.source == "."
    guard context.producer || linking.store.scope != .user || !own else {
      throw LinkError.invalid("root user instructions require a named source", location)
    }
    if own, !context.producer, linking.session.sourcePolicy.isConfigured {
      try linking.session.sourcePolicy.require(.local(at: context.view.root))
    }
    let address = try linking.address(section.source, in: context, chain: location)
    let componentKey = key(section.name, kind: .instructions, context: context, group: group)
      .readingInstruction(from: address.id, root: address.root)
    let view = try selectedView(address, key: componentKey)
    let selected =
      try own
      ? InstructionSnapshotReader.read(view, own: section.name)
      : InstructionSnapshotReader.read(view).first(where: { $0.name == section.name })
    guard let unit = selected
    else {
      throw LinkError.missing("instruction '\(section.name)'", location)
    }
    let effective = condition.intersecting(section.condition ?? DeclarationCondition())
      .intersecting(unit.section.condition)
    let recipients =
      prompt == nil
      ? effective.recipients(
        requested: section.recipients?.compactMap(\.localAgent) ?? selection.agents
          ?? context.declaration.defaultAgents,
        scope: linking.store.scope, platform: linking.platform) : []
    let matchesScope = effective.matches(scope: linking.store.scope, platform: linking.platform)
    let copyRecipients =
      prompt == nil && matchesScope
      ? Set((section.recipients ?? []).filter { $0.localAgent == nil }) : []
    var resources = [
      LinkedResource(
        snapshot: view.snapshot, path: unit.path,
        hash: unit.section.hash, executableFlags: [:])
    ]
    if recipients.contains(.antigravity) {
      let leaf = try InstructionLocations.Rule.antigravity.generatedLeaf(
        source: view.snapshot.source, path: unit.path)
      _ = try AntigravityRule.render(
        unit.bytes, path: unit.path, leaf: leaf, scope: linking.store.scope
      ) { path in
        try linking.budget.step()
        let file = try view.resource(path, recursive: false, followsLinks: false)
        try InstructionSnapshotReader.requireNoLinks(file, in: view)
        guard let bytes = try TargetPrecondition.readingFile(file).bytes else {
          throw AntigravityRule.failure(leaf, "included file does not exist: \(path)")
        }
        resources.append(
          LinkedResource(
            snapshot: view.snapshot, path: path, hash: Instructions.hash(bytes),
            executableFlags: [:], antigravityInclude: true))
        return bytes
      }
    }
    var localAppend: LedgerLocation?
    if let appendPath {
      if context.producer {
        resources.append(
          try resource(ResourceDeclaration(path: appendPath), context: context, chain: location))
      } else {
        localAppend = LedgerLocation(
          kind: .registered, root: linking.store.scope == .user ? "home" : "project",
          path: try PathSafety.sanitizeSubpath(appendPath))
        try localAppend?.validate()
      }
    }
    try self.append(
      key: componentKey, snapshot: view.snapshot, pin: view.pin,
      payload: .instruction(unit, prompt: prompt, native: selection.native), context: context,
      group: group, condition: effective, recipients: recipients,
      chatGPT: prompt != nil && matchesScope,
      resources: resources, chain: chain, position: position,
      dependencies: dependencies + resources.map(\.snapshot), localAppend: localAppend,
      copyRecipients: copyRecipients)
  }

  private func constrainResource(
    _ resource: ResourceDeclaration, in context: LinkingDocument,
    chain: [SourceSpan]
  ) throws {
    if !context.producer, resource.source == nil || resource.source == ".",
      linking.session.sourcePolicy.isConfigured
    {
      try linking.session.sourcePolicy.require(.local(at: context.view.root))
    }
    let address = try linking.address(resource.source, in: context, chain: chain)
    guard let source = address.source else { return }
    guard source.kind != .wellKnown else {
      throw LinkError.invalid("skill indexes cannot supply package resources", chain)
    }
    _ = try linking.view(address, pin: choices[address.id])
    if !linking.nonGit.contains(address.id) {
      constraints[address.id, default: []].append(
        SourceConstraint(
          source: address.id,
          root: address.root, requirement: source.requirement, referenceChain: chain))
    }
  }

  func resource(
    _ resource: ResourceDeclaration, context: LinkingDocument, chain: [SourceSpan]
  ) throws -> LinkedResource {
    let address = try linking.address(resource.source, in: context, chain: chain)
    guard let view = try linking.view(address, pin: choices[address.id]) else {
      throw LinkError.invalid("resource source has no exact selection", chain)
    }
    return try self.resource(resource.path, in: view, chain: chain)
  }

  func resource(
    _ resourcePath: String, in view: SourceSnapshot, chain: [SourceSpan], bundle: Bool = false
  ) throws
    -> LinkedResource
  {
    let root = try view.directory(requiringContents: false)
    let file = try PathSafety.resolvedChild(base: root, subpath: resourcePath)
    let path = try view.relativePath(file)
    let target = try view.resource(path, recursive: true)
    var directory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: target.path, isDirectory: &directory) else {
      throw LinkError.missing("resource '\(resourcePath)'", chain)
    }
    if directory.boolValue {
      let filter = try bundle ? BundleTreeFilter(at: target) : nil
      try view.validateResourceTree(target, filter: filter)
      return try LinkedResource(
        snapshot: view.snapshot, path: path,
        hash: "sha256:" + FileHash.folderHash(target, filter: filter),
        executableFlags: FileHash.executableFlags(target, filter: filter))
    }
    let info = try FileManager.default.attributesOfItem(atPath: target.path)
    return try LinkedResource(
      snapshot: view.snapshot, path: path,
      hash: "sha256:" + FileHash.sha256Hex(file: target),
      executableFlags: [path: ((info[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o111 != 0])
  }

  func append(
    key: ComponentKey, snapshot: SourceSnapshotID, pin: SourceRevision? = nil,
    payload: LinkedPayload, context: LinkingDocument,
    group: String?, condition: DeclarationCondition, recipients: Set<AgentID>, chatGPT: Bool,
    resources: [LinkedResource], chain: [SourceSpan], position: SourceMapEntry?,
    dependencies: [SourceSnapshotID], localAppend: LedgerLocation? = nil,
    copyRecipients: Set<InstructionRecipient> = []
  ) throws {
    try linking.budget.contribution(chain: chain.count + (position?.origins.count ?? 0))
    let occurrence = nextOccurrence
    nextOccurrence += 1
    let provenance = SourceProvenance(
      sourceIdentity: context.view.snapshot.source,
      revision: context.view.pin?.revision,
      artifactDigest: context.view.snapshot.revision.hasPrefix("sha256:")
        ? context.view.snapshot.revision : nil,
      relativePath: pluginFrame?.origin.document ?? context.manifestPath,
      format: pluginFrame?.input.format ?? "yaml",
      adapterVersion: pluginFrame?.input.adapterVersion ?? "1",
      group: group, referenceChain: chain, pointer: pluginFrame?.origin.pointer)
    let recipients = pluginFrame.map { recipients.intersection($0.recipients) } ?? recipients
    let origin = ContributionOrigin(
      occurrence: occurrence, provenance: provenance,
      declaration: position?.span, sourceOrigins: position?.origins ?? [],
      reference: referenceParent, condition: condition,
      recipients: recipients, dependencies: dependencies, consumerEditable: !context.producer,
      pluginMember: pluginFrame.map {
        LinkedPluginMember(parentOccurrence: $0.parent, selector: $0.selector)
      })
    if let frame = pluginFrame { pluginChildren[frame.parent, default: []].append(occurrence) }
    components.append(
      LinkedComponent(
        key: key, declaringSnapshot: context.view.snapshot, snapshot: snapshot, pin: pin,
        payload: payload,
        conditions: [condition], recipients: recipients, chatGPT: chatGPT, resources: resources,
        origins: [origin], localAppend: localAppend, copyRecipients: copyRecipients))
  }

  func result() throws -> LinkedComponents {
    var result: [LinkedComponent] = []
    var byKey: [ComponentKey: [Int]] = [:]
    for component in components {
      try linking.budget.step()
      if component.key.kind != .instructions {
        var identical: Int?
        for index in byKey[component.key] ?? [] {
          try linking.budget.step()
          let prior = result[index]
          let same =
            prior.payload.sameContent(as: component.payload)
            && prior.resources == component.resources
            && prior.snapshot == component.snapshot && prior.pin == component.pin
          if same,
            [.hook, .permissions].contains(component.key.kind)
              || (linking.inspectingHostPlugins && component.key.group != nil)
          {
            identical = index
          }
          if !same,
            !prior.recipients.isDisjoint(with: component.recipients)
              || (prior.chatGPT && component.chatGPT)
          {
            throw LinkError.conflict(component.key, prior.origins + component.origins)
          }
        }
        if let index = identical {
          result[index].origins += component.origins
          result[index].recipients.formUnion(component.recipients)
          for condition in component.conditions
          where !result[index].conditions.contains(condition) {
            result[index].conditions.append(condition)
          }
          continue
        }
      }
      byKey[component.key, default: []].append(result.count)
      result.append(component)
    }
    let snapshots = Set(
      result.flatMap { component in
        [component.snapshot] + component.resources.map(\.snapshot)
          + component.origins.flatMap(\.dependencies)
          + component.origins.compactMap { $0.pluginExpansion?.snapshot }
      } + references.map(\.snapshot))
    return LinkedComponents(
      components: result, references: references,
      constraints: constraints.keys.sorted().flatMap { constraints[$0]! },
      selections: choices.filter { constraints[$0.key] != nil },
      sourceSnapshots: linking.session.sourceEvidence(for: snapshots),
      sourceUses: linking.sourceUses,
      declaringSnapshots: linking.session.sourceEvidence(for: Set(result.map(\.declaringSnapshot))))
  }
}
