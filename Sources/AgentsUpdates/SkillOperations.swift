import AgentsCore
import AgentsManifest
import AgentsSkills
import Components
import Foundation

extension SkillOperations {
  public static func add(_ options: AddOptions, localOverlay: Bool = false) throws -> AddOutcome {
    try GitAcquisitionCaptures.withCaptures {
      try add(
        options, checkpoint: { _ in }, acquisitions: $0,
        destination: localOverlay ? .localOverlay : .repository)
    }
  }

  package static func add(_ supplied: AddOptions, checkpoint: @escaping (String) throws -> Void)
    throws -> AddOutcome
  {
    try GitAcquisitionCaptures.withCaptures {
      try add(supplied, checkpoint: checkpoint, acquisitions: $0)
    }
  }

  private static func add(
    _ supplied: AddOptions, checkpoint: @escaping (String) throws -> Void,
    acquisitions: GitAcquisitionCaptures, destination: DeclarationDestination = .repository
  ) throws -> AddOutcome {
    var options = supplied
    let argument = try SourceArgument(options.source)
    if let name = argument.name {
      guard !options.all else {
        throw CoreError.invalidSource("a named skill cannot be combined with all")
      }
      if !options.skillNames.contains(name) { options.skillNames.append(name) }
    }
    let store = StateStore(scope: options.scope, environment: options.environment)
    let local = try destination == .localOverlay ? LocalDeclarationEdit(store) : nil
    let organization = try OrganizationPolicySnapshot(store: store)
    let automatic = options.skillNames.isEmpty && !options.all
    let (declaration, digest, ledger, source, id, available, alias) = try store.withReadLock {
      let declaration = try local.map { try $0.visible($0.plan.local) } ?? store.readDeclaration()
      let digest = try store.declarationDocument(prepared: nil)?.digest ?? "absent"
      let selection = try argument.selection(
        in: declaration, requirement: options.sourceRequirement, path: options.path,
        environment: options.environment)
      var source = selection.applied(to: selection.source)
      let sourceID = try source.identity(environment: options.environment)
      let existing = try argument.existingAlias(
        in: declaration, sourceID: sourceID, path: source.path, environment: options.environment)
      let name = options.alias ?? existing ?? declaration.derivedAlias(for: source.location)
      let prior = declaration.sources[name]
      let matchesPrior =
        try prior.map { try $0.identity(environment: options.environment) == sourceID }
        ?? true
      if let prior, matchesPrior {
        source = try selection.inheriting(from: prior)
      }
      if OrganizationPolicySnapshot.configured(store) {
        try organization.requireSource(
          source, reference: options.alias ?? "skill source", in: store)
      }
      func discover() throws -> (id: String, skills: [Skill]) {
        try SkillOperations.inspect(
          options, source: source, acquisitions: acquisitions.freshAdmission())
      }
      let discovered = try (options.listOnly || automatic) ? discover() : nil
      if !options.listOnly && (discovered == nil || discovered?.skills.count == 1) {
        guard matchesPrior else {
          throw CoreError.invalidSource("source alias already refers to another source")
        }
        if let prior {
          source.path = try declaration.sourcePathForAddition(
            source.path, replacing: prior, alias: name, allowsRootChange: argument.location == name)
        }
      }
      let (id, available) = try discovered ?? discover()
      try organization.validate()
      return (declaration, digest, try store.readLedger(), source, id, available, name)
    }
    if options.listOnly || (automatic && available.count > 1) {
      return AddOutcome(source: source, sourceID: id, availableSkills: available, installed: [])
    }
    guard !available.isEmpty else {
      throw CoreError.notFound("no skills found in " + source.location)
    }
    var next = declaration
    let names = available.map { PathSafety.sanitizeName($0.name) }
    let recipients = options.agents ?? declaration.defaultAgents
    for deployment in ledger.deployments.sorted(by: { $0.id < $1.id })
    where deployment.route == "agents/skill@1" {
      let target = InstructionLocations.physical(
        try deployment.target.resolve(roots: store.ledgerRoots))
      guard let owner = deployment.owners.first.flatMap({ ledger.components[$0] }),
        names.contains(PathSafety.sanitizeName(owner.name))
      else { continue }
      let ownerID = try ledger.sourceIdentity(owner.source, roots: store.ledgerRoots)
      guard ownerID != id else { continue }
      let paths = names.flatMap { name in
        recipients.map { agent in
          (
            agent,
            InstructionLocations.physical(
              SkillLifecycle.target(name: name, agent: agent, store: store))
          )
        }
      }
      guard paths.contains(where: { $0.1 == target }) else { continue }
      let ownerAlias =
        try declaration.sources.keys.sorted().first {
          try declaration.sources[$0]!.identity(environment: options.environment) == ownerID
        } ?? owner.group ?? ownerID
      let destinations = paths.map { "\($0.0.rawValue) at \($0.1.path)" }.joined(separator: ", ")
      throw CoreError.invalidSkill(
        "skill '\(PathSafety.sanitizeName(owner.name))' in \(options.scope.rawValue) scope is owned by '\(ownerAlias)' (\(ownerID)); '\(alias)' (\(id)) requests the same installation: \(destinations)"
      )
    }
    next.sources[alias] = source
    var updated = false
    for index in next.components.indices {
      guard case .skills(let selectedAlias, var selection) = next.components[index],
        selectedAlias == alias
      else { continue }
      guard !updated else {
        throw CoreError.invalidState(
          "skill selection is ambiguous; edit the specific YAML occurrence")
      }
      updated = true
      if options.all {
        selection.select = .all
      } else if case .names(let old) = selection.select {
        selection.select = .names(Array(Set(old + names)).sorted())
      }
      selection.exclude = selection.exclude?.filter { !names.contains($0) }
      var overrides = selection.overrides ?? [:]
      for name in names {
        overrides[name] = SkillOverride(
          agents: options.agents ?? overrides[name]?.agents ?? selection.agents, mode: options.mode)
      }
      selection.overrides = overrides
      next.components[index] = .skills(source: alias, selection)
    }
    if !updated {
      next.components.append(
        .skills(
          source: alias,
          SkillDeclaration(
            select: options.all ? .all : .names(names), agents: options.agents, mode: options.mode))
      )
    }
    if let local {
      next.sourceDeclarations.removeAll {
        local.plan.external[$0.name] != nil && local.plan.local.sources[$0.name] == nil
      }
      if let binding = local.plan.external[alias],
        !binding.equivalent(to: source, environment: options.environment)
      {
        throw CoreError.invalidSource("Cannot replace an inherited source alias.")
      }
      try local.publish(next)
      let result = try UpdateOperations.withDomainUpdate(
        .restore(.init(kinds: [.skills], names: names)), scope: .project,
        environment: options.environment
      ) { try $0.apply() }
      var outcome = AddOutcome(
        source: source, sourceID: id, availableSkills: available, installed: result.installedSkills)
      outcome.editedPath = local.url
      return outcome
    }
    let filter = ExecutionFilter(kinds: [.skills], names: names)
    let request: ExecutionIntent =
      automatic
      ? .edit(
        .init(
          payload: .automaticSkill(next, digest: digest, source: id, name: available[0].name),
          filter: filter))
      : .edit(.declaration(next, expectedDeclarationDigest: digest, filter: filter))
    return try UpdateOperations.withDomainUpdate(
      request, scope: options.scope, environment: options.environment, checkpoint: checkpoint,
      acquisitions: acquisitions
    ) { prepared in
      let result = try prepared.apply()
      return AddOutcome(
        source: source, sourceID: id, availableSkills: available, installed: result.installedSkills)
    }
  }

  public static func updateInstalled(
    scope: InstallScope = .project, environment: RuntimeEnvironment = RuntimeEnvironment(),
    skillNames: [String] = [], apply: Bool = false,
    beforeApply: (([UpdateResult]) throws -> Void)? = nil
  ) throws -> [UpdateResult] {
    do {
      let request = ExecutionIntent.update(.init(kinds: [.skills], names: skillNames))
      if !apply {
        return try UpdateOperations.preview(request, scope: scope, environment: environment).skills
      }
      return try UpdateOperations.withDomainUpdate(request, scope: scope, environment: environment)
      {
        prepared in
        try beforeApply?(prepared.report.skills)
        let applied = try prepared.apply()
        return applied.report.skills.map { item in
          var item = item
          item.installed = applied.installedSkills.filter { $0.skill == item.skill }
          return item
        }
      }
    } catch let error as LinkError {
      if case .missing = error { throw CoreError.notFound(error.description) }
      throw error
    }
  }

  public static func installResolvedReport(
    scope: InstallScope = .project, environment: RuntimeEnvironment = RuntimeEnvironment()
  ) throws -> ResolvedInstallReport {
    try UpdateOperations.withDomainUpdate(
      ExecutionIntent.restore(.init(kinds: [.skills])), scope: scope, environment: environment
    ) {
      ResolvedInstallReport(installed: try $0.apply().installedSkills)
    }
  }

  @discardableResult
  public static func remove(
    skillNames: [String], scope: InstallScope = .project, agents: [AgentID]? = nil,
    environment: RuntimeEnvironment = RuntimeEnvironment(), localOverlay: Bool = false
  ) throws -> [String] {
    let names = skillNames.map(PathSafety.sanitizeName)
    if localOverlay {
      let store = StateStore(scope: scope, environment: environment)
      let edit = try LocalDeclarationEdit(store)
      let ledger = try store.withReadLock {
        try store.readCheckoutState()?.appliedLedger ?? ResolvedLedger()
      }
      let selection = ResolvedSelection(
        .remove(.init(kinds: [.skills], names: names, agents: agents)))
      var next = try GraphLinkStage.removing(
        selection, from: edit.visible(edit.plan.local), ledger: ledger, store: store,
        roots: store.ledgerRoots(recordedIn: ledger), selectedInstructionReferences: nil)
      next.sourceDeclarations = edit.plan.local.sourceDeclarations
      next.components.removeAll {
        if case .skills(_, let s) = $0, case .names(let n) = s.select { return n.isEmpty }
        return false
      }
      guard next != edit.plan.local else { throw CoreError.notFound("No matching local skill.") }
      try edit.publish(next)
      _ = try UpdateOperations.withDomainUpdate(
        .restore(.init(kinds: [.skills], names: names), options: .init(pruneObsolete: true)),
        scope: scope, environment: environment
      ) { try $0.apply() }
      return names.sorted()
    }
    return try UpdateOperations.withDomainUpdate(
      ExecutionIntent.remove(.init(kinds: [.skills], names: names, agents: agents)),
      scope: scope, environment: environment
    ) {
      guard Set(names).isSubset(of: Set($0.report.skills.map(\.skill))) else {
        throw CoreError.notFound("skill is not installed")
      }
      _ = try $0.apply()
      return names.sorted()
    }
  }
}
