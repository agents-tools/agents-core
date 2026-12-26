import Components
import Foundation
import KagomeCore
import KagomeInstructions
import KagomeManifest
import KagomeSkills

enum GraphLinkStage {
  struct Output {
    let scope: ScopeAdmission
    let intent: ExecutionIntent
    let selection: ResolvedSelection
    let organization: OrganizationInstallEvaluation
    let initialFindings: [OrganizationPolicyFinding]
    let content: Content
  }

  /// The linking session is borrowed only while lowering a fresh graph.
  enum Content {
    case locked(ResolvedLedger, GitAcquisitionCaptures)
    case linked(Compilation)
  }

  struct Compilation {
    let candidate: Declaration
    let change: DeclarationChange?
    let platform: DeclarationPlatform
    let linked: LinkedComponents
    let frozen: LedgerFreeze.Result
    let session: SourceResolutionSession
    let importInputs: [TargetPrecondition]
    let bundle: BundleInstallation?
    let bundleSources: BundleSourceInputs
    let retargetedInstructions: Set<String>
  }

  private struct InstructionSelection {
    let addition: InstructionAddition
    let paths: Set<String>
    let requested: Set<AgentID>
  }

  static func withGraph<T>(
    _ intent: ExecutionIntent, scope: ScopeAdmission,
    acquisitions: GitAcquisitionCaptures, instructionsOnly: Bool,
    _ body: (Output) throws -> T
  ) throws -> T {
    let store = scope.store
    let roots = scope.roots
    let baseline = scope.baseline
    let previous = scope.previous
    let declaration = scope.declaration
    let sourcePolicy = scope.sourcePolicy
    let organizationPolicy = scope.organizationPolicy
    let lockedIntent = scope.lockedIntent
    var importInputs = scope.importInputs
    var selection = ResolvedSelection(intent)
    let instructionReferences = try resolveSelection(
      &selection, intent: intent, ledger: previous, store: store, roots: roots, baseline: baseline)
    let restoring = intent.restoring
    let original = try restoring ? nil : store.declarationDocument(prepared: baseline)
    #if os(macOS)
      let platform = DeclarationPlatform.macOS
    #else
      let platform = DeclarationPlatform.linux
    #endif
    let (candidate, change, addedInstructions) = try prepareDeclaration(
      intent, scope: scope, original: original, selection: selection,
      instructionReferences: instructionReferences,
      platform: platform, acquisitions: acquisitions)
    let bundle = intent.bundleInstallation
    let retargetedInstructions: Set<String>
    if case .remove = intent.operation, selection.agents != nil,
      selection.kinds?.contains(.instructions) ?? true
    {
      retargetedInstructions = try Set(
        previous.occurrences.filter { $0.consumerEditable }.compactMap {
          guard let component = previous.components[$0.component], component.kind == "instructions",
            component.group == nil
          else { return nil }
          return try LedgerImpact.identity(component, ledger: previous, roots: roots)
        })
    } else {
      retargetedInstructions = []
    }
    let organization = try OrganizationInstallEvaluation(
      policy: organizationPolicy, store: store, declaration: candidate,
      bytes: change?.bytes ?? baseline.bytes(for: store.declarationURL))
    let initialFindings =
      organization.beforeAcquisition() + (bundle?.policyFindings ?? [])
    try organizationPolicy.admit(initialFindings)
    if restoring {
      let next: ResolvedLedger
      if intent.deployPendingMarketplace {
        guard let pending = previous.pendingDeployment else {
          throw CoreError.notFound("pending marketplace deployment")
        }
        try pending.requireDeclaration(baseline.bytes(for: store.declarationURL))
        next = lockedIntent
        selection.selectedIdentities = try MarketplaceGraphChange.deploymentIdentities(
          from: previous, to: next, roots: roots)
      } else {
        next = previous
      }
      try MarketplaceGraphChange.validateHosted(
        next.marketplaceGraph, objects: next.contentObjects, policy: sourcePolicy.effective,
        organizationPolicy: organizationPolicy)
      try sourcePolicy.effective.require(next, store: store, roots: roots)
      try organizationPolicy.admit(
        initialFindings
          + organization.closure(
            baseline.bytes(for: store.resolvedURL) == nil ? nil : next, roots: roots))
      return try body(
        Output(
          scope: scope, intent: intent, selection: selection, organization: organization,
          initialFindings: initialFindings, content: .locked(next, acquisitions)))
    }
    var document: DeclarationDocument
    if let change {
      document = try DeclarationDocument(
        bytes: Array(change.bytes), identity: DocumentIdentity(store.declarationURL.path),
        role: store.manifestRole)
    } else if let original {
      document = original
    } else {
      document = try DeclarationDocument(
        bytes: Array("version: 1\n".utf8), identity: DocumentIdentity(store.declarationURL.path),
        role: store.manifestRole)
    }
    let updating =
      (intent.operation == .update && intent.marketplace?.graphChange == nil)
      || (intent.discovery != nil && intent.discovery?.addition == nil)
    let removing = intent.operation == .remove
    if removing || (updating && !selection.names.isEmpty),
      selection.kinds?.contains(.skills) ?? true
    {
      var linkingDeclaration = candidate
      for index in linkingDeclaration.components.indices {
        guard case .skills(let alias, var skillSelection) = linkingDeclaration.components[index],
          case .all = skillSelection.select, let source = linkingDeclaration.sources[alias]
        else { continue }
        let identity = try source.identity(environment: store.environment)
        let existing = try previous.components.values.filter { component in
          guard component.kind == "skills", component.group == nil else { return false }
          return try previous.sourceIdentity(component.source, roots: roots) == identity
        }.map { PathSafety.sanitizeName($0.name) }.sorted()
        let selected = selection.names.filter { name in
          !previous.components.values.contains { $0.kind == "skills" && $0.name == name }
            || existing.contains(name)
        }
        skillSelection.select = .names(
          removing
            ? existing.filter { !(skillSelection.exclude ?? []).contains($0) }
            : Array(Set(existing + selected)).sorted())
        linkingDeclaration.components[index] = .skills(source: alias, skillSelection)
      }
      if removing {
        linkingDeclaration.components.removeAll {
          if case .skills(_, let selection) = $0, case .names(let names) = selection.select {
            return names.isEmpty
          }
          return false
        }
      }
      if let bytes = try store.planDeclaration(
        linkingDeclaration, replacing: declaration, prepared: baseline)?.bytes
      {
        document = try DeclarationDocument(
          bytes: Array(bytes), identity: DocumentIdentity(store.declarationURL.path),
          role: store.manifestRole)
      }
    }
    let impact = try LedgerImpact(
      ledger: previous, roots: roots,
      kinds: selection.kinds ?? Set(DeclaredComponentKind.allCases), names: Set(selection.names),
      updating: updating, selectedIdentities: selection.selectedIdentities,
      hostAgents: selection.hostAgents)
    let marketplace = intent.marketplace?.graphChange
    if let registration = try MarketplaceGraphChange.admitHostedRegistrations(
      marketplace?.graph, environment: store.environment)
    {
      importInputs.append(registration)
    }
    try MarketplaceGraphChange.validateHosted(
      marketplace.map(\.graph) ?? previous.marketplaceGraph,
      objects: marketplace?.hostedArchives ?? previous.contentObjects,
      policy: sourcePolicy.effective,
      organizationPolicy: organizationPolicy)
    try MarketplaceChanges.requirePolicy(
      sourcePolicy.effective, candidate: candidate, previous: previous,
      change: intent.marketplace?.packageChange,
      graph: intent.marketplace?.graphChange.map(\.graph) ?? previous.marketplaceGraph,
      store: store)
    let admitOrganization: @Sendable ([OrganizationPolicyFinding]) throws -> Void = {
      try organizationPolicy.admit(initialFindings + $0)
    }
    let frozenProducers: [String: URL]
    if case .graph(_, _, let retained) = intent.marketplace {
      frozenProducers = retained
    } else {
      frozenProducers = [:]
    }
    let staged = frozenProducers.merging(
      bundle?.stagedContainers ?? [:], uniquingKeysWith: { _, new in new })
    return try ComponentLinker.withLinkedComponents(
      document: document, store: store, platform: platform,
      preserving: impact.pins, directPins: impact.directPins, retaining: previous,
      sourcePolicy: sourcePolicy.effective, organization: organization.evaluator,
      admitOrganization: admitOrganization,
      stagedLocalSources: staged.mapValues { $0.appendingPathComponent(BundleSourceLocation.tree) },
      acquisitions: acquisitions, instructionsOnly: instructionsOnly,
      excludedHosts: intent.filter.excludedHosts
    ) { linked, session in
      let bundleSources = try BundleSourceInputs.capture(
        linked, session: session, store: store, staged: staged)
      if case .edit(let edit, _) = intent,
        case .automaticSkill(_, _, let source, let name) = edit.payload
      {
        guard
          linked.components.contains(where: { component in
            if case .skill(let skill, _, _) = component.payload {
              return skill.name == name && component.snapshot.source == source
            }
            return false
          })
        else {
          throw CoreError.invalidState(
            "automatic skill selection changed during discovery; retry the command")
        }
      }
      let locations = try sourceLocations(linked, declaration: candidate, store: store)
      for component in linked.components {
        if case .skill(let skill, .copy, _) = component.payload {
          try DeploymentConstruction.validateCopiedSkill(
            session.resource(snapshot: component.snapshot, path: skill.path))
        }
      }
      let frozen = try LedgerFreeze.freezeWithSources(
        linked, session: session, locations: .init(sources: locations), limits: .standard)
      try sourcePolicy.effective.require(frozen.ledger, store: store, roots: roots)
      if let added = addedInstructions {
        let addition = added.addition
        // A fresh scope can publish the requested group routes. An existing lock already
        // owns those routes, so re-adding them leaves their deployed files alone.
        let initialGroupPaths =
          try baseline.bytes(for: store.resolvedURL) == nil
          ? Set(addition.units.map { $0.record.path }) : []
        var selected = Set<String>()
        var unrequested = Set<String>()
        for item in frozen.ledger.components.values where item.kind == "instructions" {
          guard item.payload.object?["prompt"] == nil,
            let resource = item.resources.first.flatMap({ frozen.ledger.resources[$0] }),
            try frozen.ledger.sourceIdentity(item.source, roots: roots) == addition.source
          else { continue }
          if item.group == nil, added.paths.contains(resource.path) {
            selected.insert(try LedgerImpact.identity(item, ledger: frozen.ledger, roots: roots))
          } else if item.group != nil, initialGroupPaths.contains(resource.path),
            !item.recipients.isEmpty
          {
            let identity = try LedgerImpact.identity(item, ledger: frozen.ledger, roots: roots)
            if added.requested.isSuperset(of: item.recipients) {
              selected.insert(identity)
            } else {
              unrequested.insert(identity)
            }
          }
        }
        // Several conditioned occurrences can share an identity.
        selection.selectedIdentities = selected.subtracting(unrequested)
      }
      if let expected = intent.discovery?.fingerprint,
        expected != (try LedgerImpact.discoveryFingerprint(frozen.ledger, roots: roots))
      {
        throw CoreError.invalidState("discovered source content changed; refresh discovery")
      }
      let compilation = Compilation(
        candidate: candidate, change: change, platform: platform, linked: linked, frozen: frozen,
        session: session, importInputs: importInputs, bundle: bundle, bundleSources: bundleSources,
        retargetedInstructions: retargetedInstructions)
      return try body(
        Output(
          scope: scope, intent: intent, selection: selection, organization: organization,
          initialFindings: initialFindings, content: .linked(compilation)))
    }
  }

  private static func prepareDeclaration(
    _ intent: ExecutionIntent, scope: ScopeAdmission, original: DeclarationDocument?,
    selection: ResolvedSelection, instructionReferences: Set<String>?,
    platform: DeclarationPlatform, acquisitions: GitAcquisitionCaptures
  ) throws -> (Declaration, DeclarationChange?, InstructionSelection?) {
    let store = scope.store
    let roots = scope.roots
    let baseline = scope.baseline
    let previous = scope.previous
    let declaration = scope.declaration
    let sourcePolicy = scope.sourcePolicy
    let organizationPolicy = scope.organizationPolicy
    func requireDigest(_ expected: String?) throws {
      if let expected, expected != (original?.digest ?? "absent") {
        throw CoreError.invalidState("declaration changed during discovery; retry the command")
      }
    }
    var candidate = declaration
    var exactBytes: [UInt8]?
    var addedInstructions: InstructionSelection?
    switch intent {
    case .restore: return (declaration, nil, nil)
    case .update: break
    case .marketplace(let marketplace, _):
      if case .deployPending = marketplace.action { return (declaration, nil, nil) }
      if case .package(let change) = marketplace.action {
        switch change.input {
        case .existing: break
        case .declaration(let value, let digest):
          try requireDigest(digest)
          candidate = value
        case .discovery(let discovery):
          try requireDigest(discovery.declarationDigest)
          candidate = discovery.declaration
        case .bundle(let installation):
          candidate = try installation.adding(to: declaration, store: store)
        }
      }
    case .edit(let edit, _):
      switch edit.payload {
      case .edits(let edits, let digest):
        try requireDigest(digest)
        guard let original else { throw CoreError.notFound("declaration document") }
        exactBytes = try original.preparing(edits).bytes
      case .yaml(let bytes, let digest):
        try requireDigest(digest)
        exactBytes = bytes
      case .automaticSkill(let value, let digest, _, _):
        try requireDigest(digest)
        candidate = value
      case .declaration(let value, let digest):
        try requireDigest(digest)
        candidate = value
      case .discovery(let discovery):
        try requireDigest(discovery.declarationDigest)
        candidate = discovery.declaration
      case .bundle(let installation):
        candidate = try installation.adding(to: declaration, store: store)
      case .instructions(let value, let digest, let addition):
        try requireDigest(digest)
        candidate = value
        let hasUses = !candidate.uses.isEmpty
        let groups =
          try hasUses
          ? instructionGroups(
            addition, candidate: candidate, original: declaration, document: original,
            store: store, baseline: baseline, previous: previous, roots: roots, platform: platform,
            sourcePolicy: sourcePolicy, organizationPolicy: organizationPolicy,
            acquisitions: acquisitions) : []
        let selection = InstructionOperations.addLocalRecipients(
          addition, scope: store.scope, platform: platform, groups: groups, to: &candidate)
        if hasUses {
          addedInstructions = .init(
            addition: addition, paths: selection.paths, requested: selection.requested)
          if selection.paths.isEmpty, let alias = addition.alias, declaration.sources[alias] == nil
          {
            candidate.sources[alias] = nil
          }
        }
      }
    case .remove:
      try LedgerImpact.requireEditable(
        previous, kinds: selection.kinds ?? Set(DeclaredComponentKind.allCases),
        names: Set(selection.names), roots: roots,
        selectedIdentities: selection.selectedIdentities)
      candidate = try removing(
        selection, from: declaration, ledger: previous, store: store, roots: roots,
        selectedInstructionReferences: instructionReferences)
    }
    if let bytes = exactBytes {
      candidate = try ManifestProjection.declaration(
        of: DeclarationDocument(
          bytes: bytes, identity: DocumentIdentity(store.declarationURL.path),
          role: store.manifestRole),
        environment: store.environment)
    }
    candidate = try MarketplaceChanges.candidate(
      candidate, original: declaration, previous: scope.lockedIntent,
      marketplace: intent.marketplace, store: store)
    let change: DeclarationChange?
    if let bytes = exactBytes {
      change = bytes == original?.bytes ? nil : DeclarationChange(bytes: Data(bytes))
    } else if case .update = intent {
      change = nil
    } else {
      change = try store.planDeclaration(candidate, replacing: declaration, prepared: baseline)
    }
    return (candidate, change, addedInstructions)
  }

  private static func instructionGroups(
    _ addition: InstructionAddition, candidate: Declaration, original: Declaration,
    document originalDocument: DeclarationDocument?, store: StateStore, baseline: StatePrecondition,
    previous: ResolvedLedger, roots: [String: URL], platform: DeclarationPlatform,
    sourcePolicy: SourcePolicySnapshot, organizationPolicy: OrganizationPolicySnapshot,
    acquisitions: GitAcquisitionCaptures
  ) throws -> [LinkedComponent] {
    let change = try store.planDeclaration(candidate, replacing: original, prepared: baseline)
    let document: DeclarationDocument
    if let change {
      document = try DeclarationDocument(
        bytes: Array(change.bytes), identity: DocumentIdentity(store.declarationURL.path),
        role: store.manifestRole)
    } else if let originalDocument {
      document = originalDocument
    } else {
      throw CoreError.missingDeclaration(store.declarationURL.path)
    }
    let impact = try LedgerImpact(
      ledger: previous, roots: roots, kinds: [.instructions], names: [], updating: false)
    let organization = try OrganizationInstallEvaluation(
      policy: organizationPolicy, store: store, declaration: candidate, bytes: Data(document.bytes))
    let initial = organization.beforeAcquisition()
    try organizationPolicy.admit(initial)
    let admitOrganization: @Sendable ([OrganizationPolicyFinding]) throws -> Void = {
      try organizationPolicy.admit(initial + $0)
    }
    return try ComponentLinker.withLinkedComponents(
      document: document, store: store, platform: platform,
      preserving: impact.pins, directPins: impact.directPins, retaining: previous,
      sourcePolicy: sourcePolicy.effective, organization: organization.evaluator,
      admitOrganization: admitOrganization,
      acquisitions: acquisitions
    ) { linked, _ in
      linked.components.filter { component in
        guard component.key.group != nil, component.snapshot.source == addition.source,
          case .instruction(_, prompt: nil, _) = component.payload
        else { return false }
        return true
      }
    }
  }

  static func sourceLocations(
    _ linked: LinkedComponents, declaration: Declaration, store: StateStore
  ) throws -> [String: LedgerLocation] {
    var locations: [String: LedgerLocation] = [:]
    let packageRoot =
      store.scope == .project ? store.environment.projectDirectory : store.configDirectory
    for evidence in linked.sourceSnapshots + linked.declaringSnapshots
    where evidence.container == nil && evidence.snapshot.source.hasPrefix("local:") {
      let path = String(evidence.snapshot.source.dropFirst(6))
      if path == packageRoot.path {
        locations[evidence.snapshot.source] = .init(
          kind: .registered, root: store.scope == .project ? "project" : "config", path: ".")
      } else if let authored = try declaration.sources.values.first(where: {
        try $0.identity(environment: store.environment) == evidence.snapshot.source
      }),
        !authored.location.hasPrefix("/")
      {
        if authored.location == "~" || authored.location.hasPrefix("~/") {
          locations[evidence.snapshot.source] = .init(
            kind: .authoringRelative, root: "home",
            path: authored.location == "~" ? "." : String(authored.location.dropFirst(2)))
        } else if authored.environment?.projectDirectory.path
          == store.environment.projectDirectory.path || authored.environment == nil
        {
          locations[evidence.snapshot.source] = .init(
            kind: .authoringRelative, root: "project", path: authored.location)
        } else {
          locations[evidence.snapshot.source] = .init(kind: .absolute, path: path)
        }
      } else {
        locations[evidence.snapshot.source] = .init(kind: .absolute, path: path)
      }
    }
    return locations
  }

  private static func resolveSelection(
    _ selection: inout ResolvedSelection, intent: ExecutionIntent, ledger: ResolvedLedger,
    store: StateStore,
    roots: [String: URL], baseline: StatePrecondition
  ) throws -> Set<String>? {
    let kinds = selection.kinds ?? Set(DeclaredComponentKind.allCases)
    func name(_ c: LedgerComponent) -> String {
      c.kind == "skills" ? PathSafety.sanitizeName(c.name) : c.name
    }
    if intent.selections.isEmpty {
      if case .remove = intent.operation, selection.kinds == [.instructions] {
        let declaration = try store.readDeclaration(prepared: baseline)
        let references = try selectedInstructionReferences(Set(selection.names), in: declaration)
        let sections = declaration.components.flatMap { component -> [SectionDeclaration] in
          guard case .instructions(let selection) = component else { return [] }
          return selection.sectionReferences
            + selection.prompts.flatMap { $0.prompt.sectionReferences }
        }
        var selected = Set<String>()
        for section in sections where references.contains(section.reference) {
          let source: String
          if let alias = section.source, alias != "." {
            guard let sourceDeclaration = declaration.sources[alias] else { continue }
            source = try sourceDeclaration.identity(environment: store.environment)
          } else {
            source = "local:" + store.environment.projectDirectory.resolvingSymlinksInPath().path
          }
          for component in ledger.components.values
          where component.kind == "instructions" && component.group == nil
            && component.name == section.name
          {
            if try ledger.sourceIdentity(component.source, roots: roots) == source {
              selected.insert(
                try LedgerImpact.identity(component, ledger: ledger, roots: roots))
            }
          }
        }
        selection.selectedIdentities = selected
        return references
      }
      for requested in selection.names {
        let matches = try ledger.components.values.filter {
          kinds.contains(DeclaredComponentKind(rawValue: $0.kind)!) && name($0) == requested
            && (selection.hostAgents.map($0.isHostPlugin(for:)) ?? true)
        }.map { try LedgerImpact.identity($0, ledger: ledger, roots: roots) }
        guard Set(matches).count <= 1 else {
          throw CoreError.invalidState(
            "component name is ambiguous; select a component from inspection: " + requested)
        }
      }
      return nil
    }
    let documentDigest =
      try baseline.bytes(for: store.declarationURL).map { "sha256:" + FileHash.sha256Hex(data: $0) }
      ?? "absent"
    let generation = try ResolvedLedgerCodec.digest([
      ResolvedLedgerCodec.digest(ledger), documentDigest,
    ])
    var selected = Set<String>()
    var names = Set<String>()
    var selectedKinds = Set<DeclaredComponentKind>()
    for selection in intent.selections {
      guard selection.generation == generation else {
        throw CoreError.invalidState("inspection changed; refresh component selection")
      }
      let entries = try ledger.components.filter {
        try LedgerImpact.identity($0.value, ledger: ledger, roots: roots)
          == selection.identity
      }
      guard let entry = entries.first,
        kinds.contains(DeclaredComponentKind(rawValue: entry.value.kind)!)
      else {
        throw CoreError.notFound("selected component")
      }
      if let occurrence = selection.occurrence {
        let occurrences = ledger.occurrences.filter { entries[$0.component] != nil }
        guard occurrences.contains(where: { $0.id == occurrence }) else {
          throw CoreError.notFound("selected occurrence")
        }
        guard occurrences.count == 1 else {
          throw CoreError.invalidState(
            "this component has multiple contributions; select the complete component or edit its declaration reference"
          )
        }
      }
      selected.insert(selection.identity)
      names.insert(name(entry.value))
      selectedKinds.insert(DeclaredComponentKind(rawValue: entry.value.kind)!)
    }
    selection.selectedIdentities = selected
    selection.names = names.sorted()
    selection.kinds = selectedKinds
    return nil
  }

  private static func selectedInstructionReferences(
    _ names: Set<String>, in declaration: Declaration
  ) throws -> Set<String> {
    let references = Set(
      declaration.components.flatMap { component -> [String] in
        guard case .instructions(let selection) = component else { return [] }
        return selection.sectionReferences.map(\.reference)
          + selection.prompts.flatMap { $0.prompt.sectionReferences.map(\.reference) }
      })
    var selected = Set<String>()
    for name in names {
      let exact = references.filter { $0 == name }
      let matches =
        exact.isEmpty
        ? references.filter { $0.split(separator: ":").last.map(String.init) == name } : exact
      guard matches.count == 1, let reference = matches.first else {
        throw CoreError.notFound("instruction name is missing or ambiguous: " + name)
      }
      selected.insert(reference)
    }
    return selected
  }

  static func removing(
    _ resolved: ResolvedSelection, from declaration: Declaration, ledger: ResolvedLedger,
    store: StateStore, roots: [String: URL], selectedInstructionReferences: Set<String>?
  ) throws -> Declaration {
    var result = declaration
    let names = Set(resolved.names)
    let kinds = resolved.kinds ?? Set(DeclaredComponentKind.allCases)
    var instructionReferences = Set<String>()
    if let selectedInstructionReferences {
      instructionReferences = selectedInstructionReferences
    } else if kinds.contains(.instructions), let identities = resolved.selectedIdentities {
      let sections = declaration.components.flatMap { component -> [SectionDeclaration] in
        guard case .instructions(let selection) = component else { return [] }
        return selection.sectionReferences
          + selection.prompts.flatMap { $0.prompt.sectionReferences }
      }
      for section in sections {
        let source: String
        if let alias = section.source, alias != "." {
          guard let declaration = declaration.sources[alias] else { continue }
          source = try declaration.identity(environment: store.environment)
        } else {
          source = "local:" + store.environment.projectDirectory.resolvingSymlinksInPath().path
        }
        if try ledger.components.values.contains(where: { c in
          try c.kind == "instructions" && c.name == section.name
            && ledger.sourceIdentity(c.source, roots: roots) == source
            && identities.contains(
              LedgerImpact.identity(c, ledger: ledger, roots: roots))
        }) {
          instructionReferences.insert(section.reference)
        }
      }
    } else if kinds.contains(.instructions) {
      instructionReferences = try Self.selectedInstructionReferences(names, in: declaration)
    }
    result.components = declaration.components.compactMap { component in
      switch component {
      case .skills(let alias, var selection) where kinds.contains(.skills):
        if let identities = resolved.selectedIdentities {
          let source = try? declaration.sources[alias]?.identity(environment: store.environment)
          let matches = ledger.components.values.contains { c in
            c.kind == "skills"
              && (try? ledger.sourceIdentity(c.source, roots: roots)) == source
              && (try? LedgerImpact.identity(c, ledger: ledger, roots: roots)).map(
                identities.contains) == true
          }
          if !matches { return component }
        }
        if case .all = selection.select {
          selection.exclude = Array(Set(selection.exclude ?? []).union(names)).sorted()
        } else if case .names(let selected) = selection.select {
          selection.select = .names(selected.filter { !names.contains($0) })
        }
        if resolved.agents == nil {
          selection.overrides = selection.overrides?.filter { !names.contains($0.key) }
        }
        if let agents = resolved.agents {
          selection = {
            var original = selection
            for name in names {
              let current = ledger.components.values.first {
                $0.kind == "skills" && PathSafety.sanitizeName($0.name) == name
                  && (try? ledger.sourceIdentity($0.source, roots: roots))
                    == (try? declaration.sources[alias]?.identity(environment: store.environment))
              }
              var overrides = original.overrides ?? [:]
              overrides[name] = SkillOverride(
                agents: current?.recipients.filter { !agents.contains($0) } ?? [],
                mode: original.overrides?[name]?.mode)
              original.overrides = overrides
            }
            return original
          }()
          if let prior = declaration.components.first(where: {
            if case .skills(let a, _) = $0 { a == alias } else { false }
          }), case .skills(_, let original) = prior {
            selection.select = original.select
            selection.exclude = original.exclude
          }
        }
        return .skills(source: alias, selection)
      case .instructions(var selection) where kinds.contains(.instructions):
        selection.sectionReferences.removeAll {
          instructionReferences.contains($0.reference)
        }
        for index in selection.prompts.indices {
          selection.prompts[index].prompt.sectionReferences.removeAll {
            instructionReferences.contains($0.reference)
          }
        }
        selection.prompts.removeAll { $0.prompt.sectionReferences.isEmpty }
        if let agents = resolved.agents { selection.agents = agents }
        return .instructions(selection)
      default:
        guard kinds.contains(component.kind), names.contains(component.name ?? "") else {
          return component
        }
        if let agents = resolved.agents {
          let recipients = (component.selectedAgents ?? declaration.defaultAgents).filter {
            !agents.contains($0)
          }
          return component.replacingAgents(recipients)
        }
        return nil
      }
    }
    return result
  }
}

extension ComponentDeclaration {
  var selectedAgents: [AgentID]? {
    switch self {
    case .plugin(.host(let value)): value.agents
    case .plugin(.components(let value)): value.agents
    case .skills(_, let s): s.agents
    case .instructions(let s): s.agents
    case .mcpServer(_, _, let a, _, _, _), .hook(_, _, _, _, _, let a, _, _),
      .subagent(_, _, _, _, _, let a, _, _), .command(_, _, _, _, let a, _, _),
      .lspServer(_, _, _, _, let a, _, _), .permissions(_, _, let a, _, _),
      .ignore(_, _, _, let a, _, _):
      a
    }
  }

  func replacingAgents(_ agents: [AgentID]) -> ComponentDeclaration {
    switch self {
    case .skills(let source, var value):
      value.agents = agents
      return .skills(source: source, value)
    case .instructions(var value):
      value.agents = agents
      return .instructions(value)
    case .mcpServer(let n, let t, _, let c, let v, let registry):
      return .mcpServer(
        name: n, transport: t, agents: agents, condition: c, native: v, registry: registry)
    case .hook(let n, let e, let r, let m, let t, _, let c, let v):
      return .hook(
        name: n, event: e, run: r, matcher: m, timeoutSeconds: t, agents: agents, condition: c,
        native: v)
    case .subagent(let n, let d, let p, let m, let t, _, let c, let v):
      return .subagent(
        name: n, description: d, prompt: p, model: m, tools: t, agents: agents, condition: c,
        native: v)
    case .command(let n, let d, let p, let args, _, let c, let v):
      return .command(
        name: n, description: d, prompt: p, parameters: args, agents: agents, condition: c,
        native: v)
    case .lspServer(let n, let r, let l, let o, _, let c, let v):
      return .lspServer(
        name: n, run: r, languages: l, initializationOptions: o, agents: agents, condition: c,
        native: v)
    case .permissions(let n, let r, _, let c, let v):
      return .permissions(name: n, rules: r, agents: agents, condition: c, native: v)
    case .ignore(let n, let p, let u, _, let c, let v):
      return .ignore(name: n, patterns: p, purpose: u, agents: agents, condition: c, native: v)
    case .plugin(.host(var value)):
      value.agents = agents
      return .plugin(.host(value))
    case .plugin(.components(var value)):
      value.agents = agents
      return .plugin(.components(value))
    }
  }
}
