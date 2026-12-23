import AgentsCore
import AgentsManifest
import Foundation

extension SourceCatalog {
  /// Combines member recipes by container, preserving typed exclusions and byte-exact selectors.
  package func additions(
    _ ids: [ID], agents: [AgentID]?, condition: DeclarationCondition?, mode: InstallMode?
  ) throws -> Declaration {
    guard let selected = try selected(ids) else { return Declaration() }
    var result = Declaration(sources: [alias: source])
    var plugins: [(Data, ComponentDeclaration, [ComponentReferenceDeclaration]?)] = []
    for choice in selected {
      switch choice.unit {
      case .skill(let name):
        result.components.append(
          .skills(
            source: alias,
            .init(
              select: .names([name]), agents: agents, mode: mode, condition: condition)))
      case .instruction(let name):
        result.components.append(
          .instructions(
            .init(
              agents: agents, sections: [alias + ":" + name], condition: condition)))
      case .group(var use):
        var restriction = condition
        if let agents {
          restriction = restriction ?? .init()
          let existingAgents = restriction?.agents
          restriction?.agents =
            existingAgents.map { existing in agents.filter { existing.contains($0) } } ?? agents
        }
        use.condition = restriction
        result.uses.append(use)
      case .hostPlugin(let declaration), .componentsPlugin(let declaration):
        try addPlugin(declaration, member: nil)
      case .pluginMember(let declaration, let selector):
        try addPlugin(declaration, member: selector)
      case .importer:
        throw CoreError.invalidState("importer choices require adapter conversion")
      }
    }
    for (_, declaration, members) in plugins {
      if case .plugin(.host(var spec)) = declaration {
        spec.agents = agents ?? spec.agents
        spec.condition = condition
        result.components.append(.plugin(.host(spec)))
        continue
      }
      guard case .plugin(.components(var spec)) = declaration else { continue }
      let (path, source, defaults) = (spec.path, spec.source, spec.agents)
      var kinds: [DeclaredComponentKind]? = nil
      var exclusions: [ComponentReferenceDeclaration] = []
      if let members {
        let identities = try Set(members.map(Self.referenceIdentity))
        let recipes = choices.compactMap {
          choice -> (ComponentDeclaration, ComponentReferenceDeclaration)? in
          if case .pluginMember(let recipe, let selector) = choice.unit {
            return (recipe, selector)
          }
          return nil
        }
        kinds = []
        for (recipe, selector) in recipes {
          guard case .plugin(.components(let member)) = recipe,
            try containerIdentity(path: member.path, source: member.source, agents: member.agents)
              == containerIdentity(path: path, source: source, agents: defaults)
          else { continue }
          if try identities.contains(Self.referenceIdentity(selector)) {
            for kind in member.select ?? [] where !kinds!.contains(kind) { kinds!.append(kind) }
          }
        }
        for (recipe, selector) in recipes {
          guard case .plugin(.components(let member)) = recipe,
            try containerIdentity(path: member.path, source: member.source, agents: member.agents)
              == containerIdentity(path: path, source: source, agents: defaults),
            member.select?.contains(where: { kinds!.contains($0) }) == true,
            try !identities.contains(Self.referenceIdentity(selector))
          else { continue }
          exclusions.append(selector)
        }
      }
      spec.select = kinds
      spec.exclude = exclusions
      spec.agents = agents ?? defaults
      spec.condition = condition
      result.components.append(.plugin(.components(spec)))
    }
    return result

    func addPlugin(_ declaration: ComponentDeclaration, member: ComponentReferenceDeclaration?)
      throws
    {
      guard let resource = declaration.resources.first, let source = resource.source else { return }
      let key = try containerIdentity(
        path: resource.path, source: source, agents: declaration.agents)
      if let index = plugins.firstIndex(where: { $0.0 == key }) {
        func host(_ value: ComponentDeclaration) -> Bool {
          if case .plugin(.host) = value { return true }
          return false
        }
        guard host(plugins[index].1) == host(declaration)
        else { throw CoreError.invalidState("incompatible plugin strategies") }
        if let member, plugins[index].2 != nil {
          plugins[index].2!.append(member)
        } else {
          plugins[index].2 = nil
        }
      } else {
        plugins.append((key, declaration, member.map { [$0] }))
      }
    }
    func containerIdentity(path: String, source: String, agents: [AgentID]?) throws -> Data {
      try JSONEncoder().encode([source, path] + (agents ?? []).map(\.rawValue))
    }
  }

  private static func referenceIdentity(_ value: ComponentReferenceDeclaration) throws -> Data {
    Data(try ResolvedLedgerCodec.bytes(LedgerPayload.reference(value)))
  }

  /// Runs the adapter inside an owned, freshly verified snapshot. No borrowed path is returned.
  package func conversion(
    keys: Set<String>, bindings: [String: RuntimeBinding], sources: [String: SourceDeclaration],
    content: [String: String], store: StateStore
  ) throws -> (Declaration, SourceImportProposal) {
    guard let imported = importDocument else {
      throw CoreError.invalidState("not an importer catalog")
    }
    let budget = LinkBudget()
    let policy = try SourcePolicySnapshot(store: store)
    return try SourceResolutionSession.withTemporaryRead(
      store: store, sourcePolicy: policy.effective
    ) { session in
      let view: SourceSnapshot
      if try source.requirement != nil || session.isGitSource(source) {
        guard
          let pin = try session.candidates(
            for: source, requirements: [source.requirement], spending: budget.step
          ).first
        else {
          throw CoreError.invalidSource("source has no matching revision")
        }
        view = try session.snapshot(source, at: pin)
      } else {
        view = try session.localSnapshot(source)
      }
      try budget.snapshot(view.snapshot)
      guard view.snapshot == snapshot, try FileHash.folderHash(view.directory()) == contentHash
      else {
        throw CoreError.invalidState("catalog source changed; refresh inspection")
      }
      let document = try view.relativePath(
        PathSafety.resolvedChild(base: view.directory(), subpath: imported.document))
      var input = SourceImportInput(
        profile: imported.profile, root: view.root, document: document,
        selection: keys, sourceDeclarations: sources, installedSkills: content)
      input.bindingReferences = bindings
      var proposal = try SourceImport.preview(input)
      guard proposal.diagnostics.isEmpty, proposal.bindings.isEmpty,
        !proposal.resources.contains(where: {
          $0.selected
            && ($0.requiresBindingRewrite
              || ($0.producerIntegrity != nil && $0.observedHash == nil))
        })
      else {
        throw CoreError.invalidState(
          "import has unresolved conversion, binding or preserved resource requirements")
      }
      var declaration = Declaration()
      for index in proposal.sources.indices {
        let imported = proposal.sources[index]
        guard var coordinate = imported.declaration else {
          throw CoreError.invalidSource("import lacks canonical source coordinates")
        }
        if coordinate.kind == .local {
          let local = coordinate.localURL(
            environment: .init(
              projectDirectory: view.root, homeDirectory: view.root, environment: [:]))
          let relative = try view.relativePath(local)
          coordinate = source
          coordinate.path = relative
          if let pin = view.pin { coordinate.requirement = .revision(pin.revision) }
          coordinate.environment = source.environment
        }
        declaration.sourceDeclarations.append(.init(name: imported.alias, source: coordinate))
        proposal.sources[index] = .init(
          alias: imported.alias, origin: imported.origin, declaration: coordinate,
          pin: imported.pin, requestedRef: imported.requestedRef, producerPath: nil,
          producerIdentity: imported.producerIdentity, registry: imported.registry,
          resolvedRef: imported.resolvedRef, resolvedURL: imported.resolvedURL,
          developmentOnly: imported.developmentOnly)
      }
      declaration.components = proposal.components.map(\.declaration)
      try policy.validate()
      return (declaration, proposal)
    }
  }
}
