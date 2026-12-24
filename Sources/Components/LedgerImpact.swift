import AgentsCore
import AgentsInstructions
import Foundation

extension LedgerComponent {
  fileprivate var isHostPlugin: Bool {
    kind == "plugin" && payload.object?["mode"]?.text == "host"
  }

  package func isHostPlugin(for agents: Set<AgentID>) -> Bool {
    isHostPlugin && !agents.isDisjoint(with: recipients)
  }

  func projectingHostRecipients(_ agents: [AgentID]) -> Self {
    var projected = self
    projected.recipients = agents
    projected.payload.object?["agents"] = .init(array: agents.map { .init($0.rawValue) })
    if !agents.contains(.claudeCode) { projected.payload.object?["claudeScope"] = nil }
    return projected
  }
}

/// Selection and protection are projections of the recorded graph, never of mutable producers.
package struct LedgerImpact {
  package static func identity(
    _ c: LedgerComponent, ledger: ResolvedLedger, roots: [String: URL]
  ) throws -> String {
    var coordinates = try [
      ledger.sourceIdentity(c.declaringSource, roots: roots),
      ledger.sourceIdentity(c.source, roots: roots), c.root, c.group ?? "", c.kind,
      c.kind == "skills" ? PathSafety.sanitizeName(c.name) : c.name,
    ]
    if c.kind == "instructions",
      let path = c.resources.first.flatMap({ ledger.resources[$0]?.path })
    {
      coordinates.append(path)
    }
    return try ResolvedLedgerCodec.digest(coordinates)
  }

  package static func discoveryFingerprint(_ ledger: ResolvedLedger, roots: [String: URL]) throws
    -> String
  {
    struct Component: Encodable {
      let identity: String
      let revision: String?
      let mcpRegistry: MCPRegistryEvidence?
      let payload: LedgerValue
      let conditions: [LedgerCondition]
      let recipients: [AgentID]
      let resources: [[String]]
    }
    let components = try ledger.components.values.map { c in
      Component(
        identity: try identity(c, ledger: ledger, roots: roots), revision: c.revision,
        mcpRegistry: c.mcpRegistry, payload: c.payload, conditions: c.conditions,
        recipients: c.recipients,
        resources: try c.resources.map { id in
          let resource = ledger.resources[id]!
          var evidence = [resource.path, resource.hash]
          if resource.kind == .liveEdit, let location = resource.location {
            evidence.append(try location.authoredPath(roots: roots))
            if let source = ledger.sources[resource.source]?.location {
              evidence.append(try source.authoredPath(roots: roots))
            }
          }
          return evidence
        })
    }.sorted {
      if $0.identity != $1.identity { return $0.identity < $1.identity }
      return try ResolvedLedgerCodec.digest($0) < ResolvedLedgerCodec.digest($1)
    }
    let sources = try ledger.sources.keys.map { id in
      [try ledger.sourceIdentity(id, roots: roots), ledger.sources[id]!.revision]
    }.sorted { $0.lexicographicallyPrecedes($1) }
    return try ResolvedLedgerCodec.digest([
      ResolvedLedgerCodec.digest(components), ResolvedLedgerCodec.digest(sources),
      ResolvedLedgerCodec.digest(ledger.groups.map(\.manifestHash)),
    ])
  }

  package let pins: [String: SourceRevision]
  package let directPins: [ComponentKey: SourceRevision]

  package init(
    ledger: ResolvedLedger, roots: [String: URL], kinds: Set<DeclaredComponentKind>,
    names: Set<String>, updating: Bool, selectedIdentities: Set<String>? = nil,
    hostAgents: Set<AgentID>? = nil
  ) throws {
    func explicitlySelected(_ c: LedgerComponent) -> Bool {
      // A shared revision stays pinned while any recipient is outside the update.
      if let hostAgents {
        return c.isHostPlugin(for: hostAgents) && hostAgents.isSuperset(of: c.recipients)
          && (names.isEmpty || names.contains(c.name))
      }
      if let selectedIdentities {
        return (try? Self.identity(c, ledger: ledger, roots: roots)).map(
          selectedIdentities.contains) == true
      }
      return kinds.contains(DeclaredComponentKind(rawValue: c.kind)!)
        && (names.isEmpty
          || names.contains(c.kind == "skills" ? PathSafety.sanitizeName(c.name) : c.name))
    }
    let parents = Set(
      ledger.occurrences.filter { occurrence in
        ledger.components[occurrence.component].map {
          $0.kind == "plugin" && explicitlySelected($0)
        } ?? false
      }.map(\.id))
    let members = try Set(
      Dictionary(grouping: ledger.occurrences, by: \.component).compactMap {
        id, occurrences -> String? in
        guard !occurrences.isEmpty,
          occurrences.allSatisfy({ $0.pluginMember.map { parents.contains($0.parent) } ?? false })
        else { return nil }
        return try Self.identity(ledger.components[id]!, ledger: ledger, roots: roots)
      })
    func selected(_ c: LedgerComponent) -> Bool {
      explicitlySelected(c)
        || ((try? Self.identity(c, ledger: ledger, roots: roots)).map(members.contains) ?? false)
    }
    var affected = Set<String>()
    if updating {
      for occurrence in ledger.occurrences {
        if let c = ledger.components[occurrence.component], selected(c) {
          affected.formUnion(occurrence.dependencies)
          affected.insert(c.source)
        }
      }
    }
    var pins: [String: SourceRevision] = [:]
    for group in ledger.groups where !affected.contains(group.source) {
      let source = ledger.sources[group.source]!
      let archive = try ledger.rootSource(group.source).archive
      if archive != nil || SourceCache.isObjectID(source.revision) {
        pins[try ledger.sourceIdentity(group.source, roots: roots)] = SourceRevision(
          revision: source.revision, version: source.version, archive: archive)
      }
    }
    var direct: [ComponentKey: SourceRevision] = [:]
    var ambiguous = Set<ComponentKey>()
    for c in ledger.components.values where !updating || !selected(c) {
      guard c.group == nil else { continue }
      let artifact = c.resources.compactMap { ledger.resources[$0]?.artifact?.digest }.first
      guard let revision = artifact ?? c.revision else { continue }
      let key = ComponentKey(
        source: try ledger.sourceIdentity(c.declaringSource, roots: roots), root: c.root,
        group: nil, kind: DeclaredComponentKind(rawValue: c.kind)!,
        name: c.kind == "skills" ? PathSafety.sanitizeName(c.name) : c.name)
      let archive = try ledger.rootSource(c.source).archive
      let pin = SourceRevision(revision: revision, version: c.version, archive: archive)
      if c.kind == "instructions",
        let path = c.resources.first.flatMap({ ledger.resources[$0]?.path })
      {
        let source = try ledger.sourceIdentity(c.source, roots: roots)
        for root in InstructionSnapshotReader.searchRoots(of: path, name: c.name) {
          let input = key.readingInstruction(from: source, root: root)
          if !ambiguous.contains(input) {
            if let existing = direct[input], existing != pin {
              direct[input] = nil
              ambiguous.insert(input)
            } else {
              direct[input] = pin
            }
          }
        }
      } else if c.kind == "plugin", c.payload.object?["mode"]?.text == "host" {
        for agent in c.recipients { direct[key.forHost(agent)] = pin }
      } else {
        direct[key] = pin
      }
    }
    self.pins = pins
    directPins = direct
  }

  package static func requireProtected(
    previous: ResolvedLedger, next: ResolvedLedger, kinds: Set<DeclaredComponentKind>,
    names: Set<String> = [], roots: [String: URL], selectedIdentities: Set<String>? = nil,
    hostAgents: Set<AgentID>? = nil, retargetedInstructions: Set<String> = []
  ) throws {
    struct Projection: Encodable {
      let component: LedgerComponent
      let sources: [[LedgerSource]]
      let resources: [LedgerResource]
    }
    func streams(_ ledger: ResolvedLedger) throws -> [String: [String]] {
      var result: [String: [String]] = [:]
      let selectedParents = try Set(
        ledger.occurrences.filter { occurrence in
          guard let component = ledger.components[occurrence.component], component.kind == "plugin"
          else { return false }
          if let hostAgents, !component.isHostPlugin(for: hostAgents) { return false }
          if let selectedIdentities {
            return try selectedIdentities.contains(
              identity(component, ledger: ledger, roots: roots))
          }
          return kinds.contains(.plugin) && (names.isEmpty || names.contains(component.name))
        }.map(\.id))
      for occurrence in ledger.occurrences {
        if let member = occurrence.pluginMember, selectedParents.contains(member.parent) {
          continue
        }
        guard var c = ledger.components[occurrence.component] else { continue }
        let retargeted =
          try c.kind == "instructions" && !c.chatGPT
          && retargetedInstructions.contains(identity(c, ledger: ledger, roots: roots))
        let selected: Bool?
        if let hostAgents {
          if c.isHostPlugin(for: hostAgents), names.isEmpty || names.contains(c.name) {
            let remaining = c.recipients.filter { !hostAgents.contains($0) }
            if remaining.isEmpty { continue }
            c = c.projectingHostRecipients(remaining)
          }
          selected = false
        } else {
          selected = try selectedIdentities.map {
            try $0.contains(identity(c, ledger: ledger, roots: roots))
          }
        }
        guard
          selected == false
            || (selected == nil
              && (!kinds.contains(DeclaredComponentKind(rawValue: c.kind)!)
                || (!names.isEmpty
                  && !names.contains(c.kind == "skills" ? PathSafety.sanitizeName(c.name) : c.name))))
        else { continue }
        let live = c.resources.contains { ledger.resources[$0]?.kind == .liveEdit }
        func sourceChain(_ id: String) throws -> [LedgerSource] {
          var result: [LedgerSource] = []
          var next: String? = id
          while let current = next, var source = ledger.sources[current] {
            next = source.container
            source.container = nil
            source.version = nil
            if source.kind == .local, !SourceCache.isObjectID(source.revision) {
              source.revision = "local"
            }
            if let transport = source.transport {
              source.transport = try SourceDeclaration(kind: source.kind, location: transport)
                .identity(environment: RuntimeEnvironment(environment: [:]))
            }
            if let location = source.location {
              source.location = .init(
                kind: .absolute,
                path: try live
                  ? location.authoredPath(roots: roots) : location.resolve(roots: roots).path)
            }
            result.append(source)
          }
          return result
        }
        let sources =
          try [sourceChain(c.source), sourceChain(c.declaringSource)]
          + c.resources.map { try sourceChain(ledger.resources[$0]!.source) }
        let resources = try c.resources.enumerated().map { index, id in
          var resource = ledger.resources[id]!
          resource.source = "resource:" + String(index)
          if resource.kind == .liveEdit {
            resource.hash = "live"
            if let location = resource.location {
              resource.location = .init(
                kind: .absolute, path: try location.authoredPath(roots: roots))
            }
          }
          return resource
        }
        if var payload = c.payload.object {
          if let agents = payload["agents"]?.array {
            payload["agents"] = .init(array: agents.sorted { ($0.text ?? "") < ($1.text ?? "") })
          }
          if var condition = payload["condition"]?.object {
            for key in ["agents", "scopes", "platforms"] {
              if let values = condition[key]?.array {
                condition[key] = .init(array: values.sorted { ($0.text ?? "") < ($1.text ?? "") })
              }
            }
            payload["condition"] = .init(object: condition)
          }
          if c.kind == "skills", payload["mode"]?.text == "edit" { payload["description"] = nil }
          c.payload = .init(object: payload)
        }
        for index in c.conditions.indices {
          c.conditions[index].agents?.sort { $0.rawValue < $1.rawValue }
          c.conditions[index].scopes?.sort { $0.rawValue < $1.rawValue }
          c.conditions[index].platforms?.sort()
        }
        if ["hook", "permissions"].contains(c.kind) {
          try c.conditions.sort {
            try ResolvedLedgerCodec.digest($0) < ResolvedLedgerCodec.digest($1)
          }
          c.conditions = c.conditions.reduce(into: []) { result, condition in
            if !result.contains(condition) { result.append(condition) }
          }
        }
        let retargetIdentity = retargeted ? try identity(c, ledger: ledger, roots: roots) : nil
        if retargeted { c.recipients = [] }
        if c.kind == "skills" { c.name = PathSafety.sanitizeName(c.name) }
        c.source = "input"
        c.declaringSource = "producer"
        c.resources = resources.map(\.hash)
        // Partial host sync can store one declaration in separate generations.
        // Protect each host's own inputs regardless of how its siblings are grouped.
        if c.isHostPlugin && !c.recipients.isEmpty {
          for agent in c.recipients {
            let destination = "plugin:" + agent.rawValue
            let digest = try ResolvedLedgerCodec.digest(
              Projection(
                component: c.projectingHostRecipients([agent]), sources: sources,
                resources: resources))
            if !result[destination, default: []].contains(digest) {
              result[destination, default: []].append(digest)
            }
          }
          continue
        }
        let digest = try ResolvedLedgerCodec.digest(
          Projection(component: c, sources: sources, resources: resources))
        let destinations: [String]
        if retargeted {
          destinations = ["retarget:" + retargetIdentity!]
        } else if c.kind == DeclaredComponentKind.instructions.rawValue {
          destinations =
            c.recipients.map(\.rawValue)
            + (c.chatGPT ? ["prompt:" + (c.payload.object?["prompt"]?.text ?? "")] : [])
            + (c.payload.object?["copyRecipients"]?.array ?? []).compactMap(\.text)
        } else if ["hook", "permissions", "ignore", "plugin"].contains(c.kind) {
          destinations = c.recipients.map { c.kind + ":" + $0.rawValue }
        } else {
          destinations = [c.kind + ":" + c.root + ":" + (c.group ?? "") + ":" + c.name]
        }
        for destination in destinations.isEmpty
          ? ["inactive:" + c.kind + ":" + c.name] : destinations
        {
          // Coalesced origins do not change effective content; instruction occurrences retain order.
          if c.kind == DeclaredComponentKind.instructions.rawValue
            || !result[destination, default: []].contains(digest)
          {
            result[destination, default: []].append(digest)
          }
        }
      }
      return result
    }
    let before = try streams(previous)
    let after = try streams(next)
    let changed = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }.sorted()
    guard changed.isEmpty else {
      throw CoreError.invalidState(
        "requiresCombinedUpdate: selected changes affect protected components: "
          + changed.joined(separator: ", "))
    }
  }

  package static func requireEditable(
    _ ledger: ResolvedLedger, kinds: Set<DeclaredComponentKind>, names: Set<String>,
    roots: [String: URL], selectedIdentities: Set<String>? = nil
  ) throws {
    for occurrence in ledger.occurrences where !occurrence.consumerEditable {
      let c = ledger.components[occurrence.component]!
      if let selectedIdentities,
        !selectedIdentities.contains(try identity(c, ledger: ledger, roots: roots))
      {
        continue
      }
      if kinds.contains(DeclaredComponentKind(rawValue: c.kind)!),
        names.contains(c.kind == "skills" ? PathSafety.sanitizeName(c.name) : c.name)
      {
        let producer = try ledger.sourceIdentity(occurrence.declaringSource, roots: roots)
        let groups = Dictionary(uniqueKeysWithValues: ledger.groups.map { ($0.id, $0) })
        var chain: [String] = []
        var parent = occurrence.reference
        while let reference = parent, let group = groups[reference] {
          chain.append(
            try ledger.sourceIdentity(group.source, roots: roots) + ":" + group.root + "#"
              + group.name)
          parent = group.parent
        }
        throw CoreError.invalidState(
          "notEditableHere: \(c.name) is owned by producer \(producer), via \(chain.reversed().joined(separator: " -> ")) (\(occurrence.manifestPath))"
        )
      }
    }
  }
}
