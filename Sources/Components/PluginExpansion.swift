import AgentsCore
import Foundation
import NativeDocuments

/// Borrowed producer coordinates for host inventory, valid inside the linker's read session.
package struct HostPluginContext: Sendable, Equatable {
  package let root: URL
  package let sources: [String: SourceDeclaration]
  package let snapshotRoot: URL?
  package let gitOrigin: String?
  package var cacheMiss: String?
}

extension Expansion {
  func plugin(
    _ declaration: ComponentDeclaration, context: LinkingDocument, group: String?,
    condition: DeclarationCondition, chain: [SourceSpan], position: SourceMapEntry?,
    dependencies: [SourceSnapshotID]
  ) throws {
    try linking.budget.enterReference(active: active.count + pluginDepth)
    let recipients = condition.recipients(
      requested: declaration.agents ?? context.declaration.defaultAgents,
      scope: linking.store.scope, platform: linking.platform)
    let componentKey = key(declaration.name!, kind: .plugin, context: context, group: group)
    if case .plugin(.host(var spec)) = declaration {
      // An unsupported host must not force acquisition or validation of its bundle.
      spec.agents.removeAll { linking.excludedHosts.contains(.init(spec.name, $0)) }
      guard !spec.agents.isEmpty else { return }
      let recipients = recipients.intersection(spec.agents)
      let declaration = ComponentDeclaration.plugin(.host(spec))
      var view = context.view
      var resources: [LinkedResource] = []
      var miss: String?
      if case .bundle(let alias, let path) = spec.selector {
        let live =
          alias == "." && !context.producer && linking.store.scope == .project
          && recipients.isSubset(of: [.antigravity])
        let localInspection =
          try inspectLiveBundle(alias, component: declaration, context: context)
          && context.view.pin == nil
        if !live && !localInspection {
          let address = try linking.address(alias, in: context, chain: chain)
          do {
            let pinKey = spec.agents.map(componentKey.forHost).first {
              linking.directPins[$0] != nil
            }
            if linking.inspectingHostPlugins, linking.store.environment.offline,
              address.source?.kind == .git
            {
              view = try selectedView(address, key: nil)
            } else if pinKey == nil,
              let selected = try linking.view(address, pin: choices[address.id])
            {
              view = selected
            } else {
              view = try selectedView(address, key: pinKey)
            }
            resources = [try resource(path, in: view, chain: chain, bundle: true)]
          } catch let error as OfflineCacheMiss where linking.inspectingHostPlugins {
            miss = error.description
          }
        }
      }
      if view.pin != nil, miss == nil, !resources.isEmpty {
        // A vendor installs from a directory marketplace. Retain its manifest alongside
        // the selected bundle so the exact registration can also be replayed offline.
        for (agent, manifest) in [
          (AgentID.claudeCode, ".claude-plugin/marketplace.json"),
          (.codex, ".agents/plugins/marketplace.json"),
        ]
        where recipients.contains(agent) {
          do {
            let file = try view.resource(manifest, recursive: false, optional: true)
            if !linking.inspectingHostPlugins, view.pin?.archive == nil,
              FileManager.default.fileExists(atPath: file.path), resources.first?.path != "."
            {
              resources.append(try resource(manifest, in: view, chain: chain))
            }
          } catch let error as OfflineCacheMiss where linking.inspectingHostPlugins {
            miss = error.description
          }
        }
      }
      try append(
        key: componentKey, snapshot: view.snapshot, pin: view.pin,
        payload: .declaration(declaration), context: context, group: group,
        condition: condition, recipients: recipients, chatGPT: false,
        resources: resources, chain: chain, position: position,
        dependencies: dependencies + resources.map(\.snapshot))
      if !linking.inspectingHostPlugins, case .bundle(_, let path) = spec.selector {
        let bundle = try PathSafety.resolvedChild(
          base: view.directory(requiringContents: false), subpath: path)
        for agent in recipients
        where HostPluginSpec.usesFileTransaction(agent: agent, scope: linking.store.scope) {
          if agent == .cursor && linking.store.scope == .project { continue }
          let names = PluginManifestSelection.hostManifests(for: agent)
          guard
            let manifest = names.map({ bundle.appendingPathComponent($0) }).first(where: {
              FileManager.default.fileExists(atPath: $0.path)
            }), let real = PathSafety.realPath(manifest.path),
            let root = PathSafety.realPath(view.root.path),
            PathSafety.isContained(real, in: root),
            let data = try TargetPrecondition.readingFile(
              URL(fileURLWithPath: real), maximumFileBytes: LedgerLimits.standard.resourceBytes
            ).bytes,
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
          else {
            throw LinkError.invalid("Missing or invalid \(agent.rawValue) plugin manifest", chain)
          }
          if agent == .antigravity {
            if spec.enabled && object["disabled"] as? Bool == true {
              throw LinkError.invalid("Antigravity manifest disables this plugin", chain)
            }
          } else if let id = object["name"] as? String {
            components[components.count - 1].hostBundleIDs[agent] = id
          }
        }
      }
      if linking.inspectingHostPlugins {
        let root = (context.view.liveRoot ?? context.view.root).appendingPathComponent(
          context.view.discoveryPath
        ).standardizedFileURL
        let origin = linking.session.sourceEvidence(for: [view.snapshot]).first?.source?.url
        components[components.count - 1].hostContext = .init(
          root: root, sources: context.declaration.sources,
          snapshotRoot: view.pin == nil ? nil : view.root, gitOrigin: origin, cacheMiss: miss)
      }
      return
    }
    guard case .plugin(.components(var spec)) = declaration else { return }
    let (path, alias, select, exclude) = (spec.path, spec.source, spec.select, spec.exclude)
    let address = try linking.address(alias, in: context, chain: chain)
    let view: SourceSnapshot
    if linking.directPins[componentKey] == nil,
      let selected = try linking.view(address, pin: choices[address.id])
    {
      view = selected
    } else {
      view = try selectedView(address, key: componentKey)
    }
    let container = try view.relativePath(
      PathSafety.resolvedChild(base: view.directory(requiringContents: false), subpath: path))
    let entries = try PluginManifestSelection.entries(in: view, container: container)
    guard entries.count == 1, let (profile, document) = entries.first else {
      throw LinkError.invalid("plugin requires one supported native container manifest", chain)
    }
    _ = try view.resource(container, recursive: true)
    let proposal = try SourceImport.preview(
      .init(profile: profile, root: view.root, document: document), forPluginExpansion: true)
    if let failure = proposal.diagnostics.first(where: {
      $0.severity == .blocking
    }) {
      throw LinkError.invalid(
        "native plugin \(failure.code.rawValue) at \(failure.location.document)\(failure.location.pointer)",
        chain)
    }
    var effective = declaration
    if profile == .geminiExtensionV1, let metadata = proposal.packageMetadata {
      guard let version = metadata.version, let versionLocation = metadata.versionLocation,
        proposal.profile == profile,
        [metadata.nameLocation, versionLocation].allSatisfy({
          $0.document.utf8.elementsEqual(document.utf8)
            && $0.span?.document.rawValue.utf8.elementsEqual(document.utf8) == true
        })
      else {
        throw LinkError.invalid("native package metadata has different producer coordinates", chain)
      }
      if spec.native[AgentID.geminiCLI.rawValue]?["version"] == nil {
        spec.native[AgentID.geminiCLI.rawValue, default: [:]]["version"] = .string(version)
        effective = .plugin(.components(spec))
      }
    }
    // G's aliases are read coordinates in the already selected immutable producer tree.
    var aliases: [String: SourceSnapshot] = [:]
    for source in proposal.sources {
      try linking.budget.step()
      guard source.declaration?.kind == .local, let path = source.producerPath else {
        throw LinkError.invalid("native member has no contained producer coordinates", chain)
      }
      aliases[source.alias] = try SourceSnapshot(
        snapshot: view.snapshot, pin: view.pin, root: view.root, discoveryPath: path,
        packageIdentity: view.packageIdentity)
    }
    let namespace = pluginFrame?.root ?? view.discoveryPath
    let input = LedgerInputProvenance(
      format: "native/" + profile.rawValue, adapterVersion: "1")
    let parentIndex = components.count
    let parent = nextOccurrence
    try append(
      key: componentKey, snapshot: view.snapshot, pin: view.pin,
      payload: .declaration(effective), context: context, group: group,
      condition: condition, recipients: recipients, chatGPT: false, resources: [],
      chain: chain, position: position, dependencies: dependencies + [view.snapshot])
    let actualRecipients = components[parentIndex].origins[0].recipients
    components[parentIndex].origins[0].pluginExpansion = LinkedPluginExpansion(
      snapshot: view.snapshot, root: namespace, containerRoot: container,
      document: document, input: input, children: [])
    let previous = pluginFrame
    pluginDepth += 1
    defer {
      pluginFrame = previous
      pluginDepth -= 1
    }
    let childView = try SourceSnapshot(
      snapshot: view.snapshot, pin: view.pin, root: view.root,
      discoveryPath: container, packageIdentity: view.packageIdentity)
    var childContext = LinkingDocument(
      declaration: context.declaration, document: context.document,
      view: childView, manifestPath: document, producer: true)
    childContext.importedSources = aliases
    var documents = Set<Data>()
    for path in [document] + proposal.components.map({ $0.origin.document })
      + proposal.resources.map({ $0.origin.document })
    where documents.insert(Data(path.utf8)).inserted {
      let bytes = try Data(contentsOf: view.resource(path))
      try linking.budget.manifest(view.snapshot, path: path, bytes: bytes.count)
    }
    let exclusions = try Set(
      exclude.map {
        try linking.budget.step()
        return try ResolvedLedgerCodec.bytes(LedgerPayload.reference($0))
      })
    var resourcesByDocument: [Data: [ImportResourceProposal]] = [:]
    for resource in proposal.resources {
      try linking.budget.step()
      resourcesByDocument[Data(resource.origin.document.utf8), default: []].append(resource)
    }
    var selectors = Set<Data>()
    for child in proposal.components {
      if child.declaration.kind == .skills {
        try linking.budget.step()
      } else {
        try spendNativeValue(LedgerPayload.component(child.declaration))
      }
      guard let coordinate = child.member,
        coordinate.containerRoot.utf8.elementsEqual(container.utf8)
      else {
        throw LinkError.invalid("native member lacks container coordinates", chain)
      }
      let selector = LedgerPayload.reference(coordinate.selector)
      let bytes = try ResolvedLedgerCodec.bytes(selector)
      guard selectors.insert(bytes).inserted else {
        throw LinkError.invalid("duplicate native member selector", chain)
      }
      guard select?.contains(child.declaration.kind) ?? true, !exclusions.contains(bytes)
      else { continue }
      pluginFrame = PluginFrame(
        parent: parent, selector: coordinate.selector,
        root: namespace, containerRoot: container, origin: child.origin,
        input: .init(
          format: "native/" + coordinate.profile.rawValue,
          adapterVersion: "1",
          pointer: child.origin.pointer), recipients: actualRecipients)
      let condition = condition.intersecting(child.declaration.condition ?? .init())
      let start = components.count
      try emitComponent(
        child.declaration, in: childContext, group: nil, condition: condition,
        chain: chain,
        position: child.origin.span.map {
          SourceMapEntry(pointer: child.origin.pointer, span: $0, origins: [], defaulted: false)
        }, dependencies: dependencies + [view.snapshot])
      // Literal prompt payloads retain their selected safe native input, never a raw bundle.
      if [.command, .subagent].contains(child.declaration.kind) {
        let selected = (resourcesByDocument[Data(child.origin.document.utf8)] ?? []).filter {
          ($0.kind == nil || $0.kind == child.declaration.kind) && !$0.requiresBindingRewrite
        }
        for entry in selected {
          guard let path = entry.path, let source = aliases[entry.sourceAlias] else {
            throw LinkError.invalid("native member resource lacks producer coordinates", chain)
          }
          let resource = try resource(path, in: source, chain: chain)
          for index in start..<components.count {
            if !components[index].resources.contains(resource) {
              components[index].resources.append(resource)
            }
          }
        }
      }
    }
    components[parentIndex].origins[0].pluginExpansion?.children = pluginChildren[parent] ?? []
  }

  private func spendNativeValue(_ value: LedgerValue) throws {
    var pending = [value]
    while let value = pending.popLast() {
      try linking.budget.step()
      pending += value.array ?? []
      pending += value.object.map { Array($0.values) } ?? []
    }
  }

  /// Native resource payloads use the same snapshot-relative coordinates as their frozen bytes.
  func resolvedNativeResources(_ declaration: ComponentDeclaration, context: LinkingDocument) throws
    -> ComponentDeclaration
  {
    guard pluginFrame != nil else { return declaration }
    func path(_ value: ResourceDeclaration) throws -> ResourceDeclaration {
      let address = try linking.address(value.source, in: context, chain: [])
      guard let view = address.contained else {
        throw LinkError.invalid("unselected native resource", [])
      }
      return try ResourceDeclaration(
        path: view.relativePath(
          PathSafety.resolvedChild(
            base: view.directory(requiringContents: false), subpath: value.path)))
    }
    func run(_ value: ExecutableDeclaration) throws -> ExecutableDeclaration {
      var value = value
      if value.executable.contains("/") {
        let relative = try path(.init(path: value.executable, source: value.executableSource)).path
        value.executable = relative.contains("/") ? relative : "./" + relative
        value.executableSource = nil
      }
      value.workingDirectory = try value.workingDirectory.map(path)
      return value
    }
    func prompt(_ value: PromptBody) throws -> PromptBody {
      if case .file(let resource) = value { return try .file(path(resource)) }
      return value
    }
    switch declaration {
    case .mcpServer(
      let name, .stdio(let invocation), let agents, let condition, let native, let registry):
      return try .mcpServer(
        name: name, transport: .stdio(run(invocation)), agents: agents,
        condition: condition, native: native, registry: registry)
    case .hook(
      let name, let event, let invocation, let matcher, let timeout, let agents, let condition,
      let native):
      return try .hook(
        name: name, event: event, run: run(invocation), matcher: matcher,
        timeoutSeconds: timeout, agents: agents, condition: condition, native: native)
    case .lspServer(
      let name, let invocation, let languages, let options, let agents, let condition, let native):
      return try .lspServer(
        name: name, run: run(invocation), languages: languages,
        initializationOptions: options, agents: agents, condition: condition, native: native)
    case .command(
      let name, let description, let body, let parameters, let agents, let condition, let native):
      return try .command(
        name: name, description: description, prompt: prompt(body),
        parameters: parameters, agents: agents, condition: condition, native: native)
    case .subagent(
      let name, let description, let body, let model, let tools, let agents, let condition,
      let native):
      return try .subagent(
        name: name, description: description, prompt: prompt(body), model: model,
        tools: tools, agents: agents, condition: condition, native: native)
    default: return declaration
    }
  }
}

enum PluginManifestSelection {
  static func hostManifests(for agent: AgentID) -> [String] {
    switch agent {
    case .cursor: [".cursor-plugin/plugin.json", ".claude-plugin/plugin.json", "plugin.json"]
    case .geminiCLI: ["gemini-extension.json"]
    case .antigravity: [".antigravity-plugin/plugin.json", "plugin.json"]
    default: []
    }
  }

  static func entries(
    in view: SourceSnapshot, container: String
  ) throws -> [(SourceImportProfile, String)] {
    func path(_ suffix: String) -> String { container == "." ? suffix : container + "/" + suffix }
    let limits = SourceImportLimits()
    let budget = try NativeImportBudget(limits)
    func document(_ relative: String, ignoringMalformed: Bool = false) throws -> NativeDocument? {
      guard let bytes = try ImportInput.optionalBytes(in: view, document: relative, limits: limits)
      else {
        return nil
      }
      try budget.document(bytes, path: relative)
      do {
        return try NativeDocument(bytes: bytes, format: .json, budget: budget.parser)
      } catch NativeDocumentError.invalidDocument where ignoringMalformed {
        return nil
      }
    }
    let claude = path(".claude-plugin/plugin.json")
    let portable = path("plugin.json")
    var entries: [(SourceImportProfile, String)] = []
    for (profile, suffix) in [
      (SourceImportProfile.claudePluginV1, ".claude-plugin/plugin.json"),
      (.cursorPluginV1, ".cursor-plugin/plugin.json"),
      (.geminiExtensionV1, "gemini-extension.json"),
    ] {
      let relative = path(suffix)
      if FileManager.default.fileExists(
        atPath: try view.resource(relative, recursive: false, optional: true).path)
      {
        entries.append((profile, relative))
      }
    }
    if let root = try document(portable, ignoringMalformed: true),
      try root.read(.init(keys: ["$schema"]))?.value == .string(AgentPluginManifest.schema)
    {
      if entries.contains(where: { $0.0 == .claudePluginV1 }) {
        let native = try document(claude)
        if let lhs = try native?.read(.init(keys: ["name"]))?.value,
          let rhs = try root.read(.init(keys: ["name"]))?.value, lhs != rhs
        {
          throw CoreError.invalidSource(
            "Claude and Agent Plugins manifests declare different names")
        }
      } else {
        entries.append((.agentPluginV1, portable))
      }
    }
    return entries
  }
}
