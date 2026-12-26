import Foundation
import KagomeCore

/// A lowering is the smallest independently renderable contribution. Selection is by
/// logical owner and reader, never by the generation-local lowering or occurrence number.
package enum CheckoutReconciler {
  package static func identity(
    _ deployment: LedgerDeployment, in ledger: ResolvedLedger,
    roots: [String: URL]
  ) throws -> String {
    let owners = try deployment.owners.map {
      try LedgerImpact.identity(ledger.components[$0]!, ledger: ledger, roots: roots)
    }
    return try ResolvedLedgerCodec.digest(
      [deployment.route, deployment.target.root ?? "", deployment.target.path]
        + deployment.recipients.map(\.rawValue).sorted() + owners.sorted())
  }

  /// Explicit project cleanup owns the registration and copy edits, including disabled settings.
  package static func releasingProjectPlugins(
    _ ledger: ResolvedLedger, names: Set<String>, agents: Set<AgentID>
  ) throws -> ResolvedLedger {
    let retained = ledger.lowerings.filter { lowering in
      guard let surface = lowering.layout.object?["surface"]?.text,
        let agent = NativeClientSurface(rawValue: surface)?.agent, agents.contains(agent)
      else { return true }
      return !lowering.inputs.contains { id in
        guard let component = ledger.components[id] else { return false }
        return component.group == nil && component.isHostPlugin(for: [agent])
          && names.contains(component.name)
      }
    }
    return try slice(ledger, lowerings: Set(retained.map(\.id)))
  }

  /// Keep the smallest self-contained input graph for the retained outputs. Package
  /// provenance and plugin expansions are linked units, including their producer records.
  package static func slice(
    _ ledger: ResolvedLedger, lowerings: Set<String>, includeMarketplace: Bool = true,
    projectHostRecipients: Bool = false
  ) throws -> ResolvedLedger {
    var result = ledger
    result.pendingDeployment = nil
    result.lowerings.removeAll { !lowerings.contains($0.id) }
    let deployments = Set(result.lowerings.flatMap(\.deployments))
    result.deployments.removeAll { !deployments.contains($0.id) }
    var owners = Set(result.lowerings.flatMap(\.inputs))
    var resources = Set(result.lowerings.flatMap(\.resources))
    let packages = (ledger.marketplacePackages ?? []).filter {
      includeMarketplace && !owners.isDisjoint(with: $0.componentRecords)
    }
    result.marketplacePackages = packages.isEmpty ? nil : packages
    owners.formUnion(packages.flatMap(\.componentRecords))
    if includeMarketplace, let graph = ledger.marketplaceGraph,
      !owners.isDisjoint(with: graph.nodes.flatMap(\.componentRecords))
    {
      owners.formUnion(graph.nodes.flatMap(\.componentRecords))
      resources.formUnion(graph.nodes.flatMap(\.members).compactMap(\.producerResource))
    } else {
      result.marketplaceGraph = nil
    }
    let occurrences = Dictionary(uniqueKeysWithValues: ledger.occurrences.map { ($0.id, $0) })
    let groups = Dictionary(uniqueKeysWithValues: ledger.groups.map { ($0.id, $0) })
    var groupIDs = Set<Int>()
    var sources = Set<String>()
    for occurrence in ledger.occurrences.reversed() where owners.contains(occurrence.component) {
      if let parent = occurrence.pluginMember?.parent, let record = occurrences[parent] {
        owners.insert(record.component)
      }
    }
    result.occurrences = ledger.occurrences.filter { owners.contains($0.component) }
    for i in result.occurrences.indices {
      let occurrence = result.occurrences[i]
      sources.insert(occurrence.declaringSource)
      sources.formUnion(occurrence.dependencies)
      if let expansion = occurrence.pluginExpansion {
        result.occurrences[i].pluginExpansion?.children = expansion.children.filter {
          occurrences[$0].map { owners.contains($0.component) } ?? false
        }
      }
      var parent = occurrence.reference
      while let id = parent, groupIDs.insert(id).inserted { parent = groups[id]?.parent }
    }
    let ids = groupIDs.union(result.occurrences.map(\.id))
    result.groups = ledger.groups.filter { groupIDs.contains($0.id) }.map {
      var group = $0
      group.children.removeAll { !ids.contains($0) }
      sources.insert(group.source)
      return group
    }
    result.components = ledger.components.filter { owners.contains($0.key) }
    if projectHostRecipients {
      // Keep the IDs embedded in sealed artifacts, but restrict each retained owner
      // and its occurrences to the host lowerings actually present in this slice.
      var hosts = [String: Set<AgentID>]()
      for lowering in result.lowerings {
        guard let surface = lowering.layout.object?["surface"]?.text,
          let agent = NativeClientSurface(rawValue: surface)?.agent
        else { continue }
        for id in lowering.inputs where result.components[id]?.isHostPlugin(for: [agent]) == true {
          hosts[id, default: []].insert(agent)
        }
      }
      for (id, agents) in hosts {
        guard let component = result.components[id] else { continue }
        result.components[id] = component.projectingHostRecipients(
          component.recipients.filter(agents.contains))
      }
      for index in result.occurrences.indices {
        if let agents = hosts[result.occurrences[index].component] {
          result.occurrences[index].recipients.removeAll { !agents.contains($0) }
        }
      }
    }
    for component in result.components.values {
      sources.formUnion([component.source, component.declaringSource])
      resources.formUnion(component.resources)
    }
    result.resources = ledger.resources.filter { resources.contains($0.key) }
    sources.formUnion(result.resources.values.map(\.source))
    for id in sources {
      var parent = ledger.sources[id]?.container
      while let key = parent, sources.insert(key).inserted {
        parent = ledger.sources[key]?.container
      }
    }
    result.sources = ledger.sources.filter { sources.contains($0.key) }
    result.sourceUses.removeAll { !sources.contains($0.source) }
    let authorities = (ledger.nativeAuthorities ?? []).compactMap {
      record -> LedgerNativeAuthority? in
      var record = record
      record.regions = record.regions.compactMap {
        let ids = $0.deployments.filter(deployments.contains)
        return ids.isEmpty ? nil : .init(deployments: ids, path: $0.path)
      }
      record.createdContainers = record.createdContainers.compactMap {
        let ids = $0.deployments.filter(deployments.contains)
        return ids.isEmpty ? nil : .init(deployments: ids, path: $0.path, kind: $0.kind)
      }
      return record.regions.isEmpty ? nil : record
    }
    result.nativeAuthorities = authorities.isEmpty ? nil : authorities
    try result.retainReachableContentObjects()
    try result.validate()
    return result
  }

  package static func merge(
    _ retained: ResolvedLedger, into candidate: ResolvedLedger,
    priorArtifacts: [String: ReplayedArtifact], currentArtifacts: [String: ReplayedArtifact] = [:]
  ) throws -> (ResolvedLedger, [ReplayedArtifact]) {
    guard !retained.lowerings.isEmpty else { return (candidate, []) }
    var result = candidate
    var retained = retained
    var artifacts = [ReplayedArtifact]()
    // Sealed native values include occurrence IDs. When their inputs are unavailable,
    // reserve the original namespace and rebase the replayable generation instead.
    if retained.lowerings.contains(where: { lowering in
      !lowering.format.hasSuffix("-mcp")
        && lowering.artifacts.contains {
          $0.kind == .ownedValues && priorArtifacts[$0.name] == nil
        }
    }) {
      result = try rebased(candidate, avoiding: retained, outputs: currentArtifacts).0
    } else {
      (retained, artifacts) = try rebased(retained, avoiding: candidate, outputs: priorArtifacts)
    }
    result.sources.merge(retained.sources, uniquingKeysWith: { first, _ in first })
    result.sourceUses += retained.sourceUses.filter { !result.sourceUses.contains($0) }
    result.components.merge(retained.components, uniquingKeysWith: { first, _ in first })
    result.resources.merge(retained.resources, uniquingKeysWith: { first, _ in first })
    result.contentObjects.merge(retained.contentObjects, uniquingKeysWith: { first, _ in first })
    if let graph = retained.marketplaceGraph {
      guard result.marketplaceGraph == nil || result.marketplaceGraph == graph else {
        throw CoreError.invalidState("cannot split marketplace graph across generations")
      }
      result.marketplaceGraph = graph
    }
    for pin in retained.marketplacePackages ?? []
    where !(result.marketplacePackages ?? []).contains(pin) {
      result.marketplacePackages = (result.marketplacePackages ?? []) + [pin]
    }
    result.groups += retained.groups
    result.occurrences += retained.occurrences
    result.lowerings += retained.lowerings
    result.deployments += retained.deployments
    var authorities = result.nativeAuthorities ?? []
    for authority in retained.nativeAuthorities ?? [] {
      if let index = authorities.firstIndex(where: { $0.target == authority.target }) {
        var combined = authorities[index]
        let surviving = LedgerNativeOwnedRegion.retaining(
          authority.regions, alongside: combined.regions)
        combined.regions += surviving
        for var container in authority.createdContainers {
          let descendants = Set(
            surviving.filter {
              $0.path.count > container.path.count && $0.path.starts(with: container.path)
            }.flatMap(\.deployments))
          container.deployments.removeAll { !descendants.contains($0) }
          guard !container.deployments.isEmpty else { continue }
          if let i = combined.createdContainers.firstIndex(where: { $0.path == container.path }) {
            combined.createdContainers[i].deployments = Array(
              Set(combined.createdContainers[i].deployments + container.deployments)
            ).sorted()
          } else {
            combined.createdContainers.append(container)
          }
        }
        authorities[index] = combined
      } else {
        authorities.append(authority)
      }
    }
    result.nativeAuthorities = authorities.isEmpty ? nil : authorities
    try result.validate()
    return (result, artifacts)
  }

  private static func rebased(
    _ retained: ResolvedLedger, avoiding candidate: ResolvedLedger,
    outputs: [String: ReplayedArtifact]
  ) throws -> (ResolvedLedger, [ReplayedArtifact]) {
    var result = retained
    var artifacts = [ReplayedArtifact]()
    let taken = Set(candidate.groups.map(\.id) + candidate.occurrences.map(\.id))
    let prior = Set(retained.groups.map(\.id) + retained.occurrences.map(\.id))
    var ids = [Int: Int]()
    if !prior.isDisjoint(with: taken) {
      var next = 0
      for id in prior.sorted() {
        while taken.contains(next) { next += 1 }
        ids[id] = next
        next += 1
      }
    }
    func number(_ id: Int) -> Int { ids[id] ?? id }
    result.groups = retained.groups.map { original in
      var group = original
      group.id = number(group.id)
      group.parent = group.parent.map(number)
      group.children = group.children.map(number)
      return group
    }
    result.occurrences = retained.occurrences.map { original in
      var occurrence = original
      occurrence.id = number(occurrence.id)
      occurrence.reference = occurrence.reference.map(number)
      if let member = occurrence.pluginMember {
        occurrence.pluginMember?.parent = number(member.parent)
      }
      if let expansion = occurrence.pluginExpansion {
        occurrence.pluginExpansion?.children = expansion.children.map(number)
      }
      return occurrence
    }
    var names = Set(candidate.lowerings.map(\.id) + candidate.deployments.map(\.id))
    var deployments = [String: String]()
    var hashes = [String: String]()
    result.lowerings = try retained.lowerings.map { input in
      var lowering = input
      let original = lowering.id
      var id = original
      while names.contains(id)
        || lowering.deployments.contains(where: {
          names.contains(id + $0.dropFirst(original.count))
        })
      {
        id = "retained-" + id
      }
      names.insert(id)
      func rename(_ name: String) -> String {
        name.hasPrefix(original) ? id + name.dropFirst(original.count) : name
      }
      func rebase(_ value: LedgerValue) -> LedgerValue {
        var value = value
        if let occurrences = value.object?["occurrences"]?.array {
          value.object?["occurrences"] = .init(
            array: occurrences.compactMap { $0.integer.map { .init(integer: number($0)) } })
        }
        if let members = value.object?["members"]?.array {
          value.object?["members"] = .init(array: members.map(rebase))
        }
        if let layout = value.object?["layout"] { value.object?["layout"] = rebase(layout) }
        for field in ["id", "artifact"] {
          if let name = value.object?[field]?.text { value.object?[field] = .init(rename(name)) }
        }
        return value
      }
      lowering.id = id
      lowering.layout = rebase(lowering.layout)
      if lowering.layout.object?["name"]?.text == original && !lowering.format.hasSuffix("-mcp") {
        lowering.layout.object?["name"] = .init(id)
      }
      lowering.deployments = lowering.deployments.map {
        let mapped = rename($0)
        deployments[$0] = mapped
        names.insert(mapped)
        return mapped
      }
      for index in lowering.artifacts.indices {
        let digest = lowering.artifacts[index]
        let name = rename(digest.name)
        lowering.artifacts[index].name = name
        if lowering.format.hasSuffix("-mcp") {
          lowering.artifacts[index].hash = try ResolvedLedgerCodec.digest(lowering.layout)
        } else if var artifact = outputs[digest.name] {
          artifact.name = name
          if let value = artifact.values {
            let remapped = rebase(value)
            artifact.values = remapped
            lowering.artifacts[index].hash = try ResolvedLedgerCodec.digest(remapped)
            for deployment in lowering.deployments {
              hashes[deployment] = lowering.artifacts[index].hash
            }
          }
          artifacts.append(artifact)
        } else if digest.kind == .ownedValues && lowering.layout != input.layout {
          throw CoreError.invalidState("cannot rebase sealed native values without their output")
        }
      }
      return lowering
    }
    result.deployments = retained.deployments.map { original in
      var deployment = original
      deployment.id = deployments[deployment.id] ?? deployment.id
      if let hash = hashes[deployment.id] { deployment.expectedHash = hash }
      return deployment
    }
    result.nativeAuthorities = retained.nativeAuthorities?.map { original in
      var authority = original
      for i in authority.regions.indices {
        authority.regions[i].deployments = authority.regions[i].deployments.compactMap {
          deployments[$0]
        }
      }
      for i in authority.createdContainers.indices {
        authority.createdContainers[i].deployments = authority.createdContainers[i].deployments
          .compactMap { deployments[$0] }
      }
      return authority
    }
    return (result, artifacts)
  }
}

extension CheckoutReconciler {
  static func key(_ lowering: LockedLowering, in ledger: ResolvedLedger, roots: [String: URL])
    throws -> String
  {
    let identities = try lowering.inputs.map {
      try LedgerImpact.identity(ledger.components[$0]!, ledger: ledger, roots: roots)
    }
    let surface = lowering.layout.object?["surface"]?.text
    let deployments = ledger.deployments.filter { lowering.deployments.contains($0.id) }
    let readers = surface.map { [$0] } ?? deployments.flatMap(\.recipients).map(\.rawValue).sorted()
    return try ResolvedLedgerCodec.digest([lowering.format] + identities + readers)
  }

  /// Native deployment coordinates are bound during aggregation. Unselected portable
  /// contributions inherit their pin's coordinates, even if they have never run here.
  package static func portable(
    _ wanted: ResolvedLedger, pin: ResolvedLedger,
    applied: ResolvedLedger, roots: [String: URL]
  ) throws -> ResolvedLedger {
    var result = wanted
    result.nativeAuthorities = nil
    var locations = [String: (LockedLowering, [LedgerDeployment])]()
    for graph in [pin, applied] {
      for lowering in graph.lowerings where lowering.layout.object?["surface"] != nil {
        let key = try key(lowering, in: graph, roots: roots)
        let entries = graph.deployments.filter { lowering.deployments.contains($0.id) }
        if !entries.isEmpty { locations[key] = (lowering, entries) }
      }
    }
    for i in result.lowerings.indices {
      let lowering = result.lowerings[i]
      guard lowering.layout.object?["surface"] != nil, lowering.deployments.isEmpty,
        let (source, entries) = locations[try key(lowering, in: result, roots: roots)]
      else { continue }
      for var entry in entries {
        entry.id = lowering.id + entry.id.dropFirst(source.id.count)
        entry.owners = try entry.owners.map { owner in
          guard let offset = source.inputs.firstIndex(of: owner),
            lowering.inputs.indices.contains(offset)
          else {
            throw CoreError.invalidState("shared native ownership changed during partial update")
          }
          return lowering.inputs[offset]
        }
        if !lowering.format.hasSuffix("-mcp"), let hash = lowering.artifacts.first?.hash {
          entry.expectedHash = hash
        }
        result.deployments.append(entry)
        result.lowerings[i].deployments.append(entry.id)
      }
    }
    try result.validate()
    return result
  }

  static func effective(
    _ wanted: ResolvedLedger, previous: ResolvedLedger, pin: ResolvedLedger,
    roots: [String: URL], priorArtifacts: [String: ReplayedArtifact], filtered: Bool, prune: Bool,
    agents: Set<AgentID>?, selected: (String, ResolvedLedger, [AgentID]) throws -> Bool
  ) throws -> (ResolvedLedger, [ReplayedArtifact]) {
    var next = wanted
    next.nativeAuthorities = nil
    next.pendingDeployment = nil
    if !filtered && prune { return (next, []) }
    func included(_ lowering: LockedLowering, _ graph: ResolvedLedger) throws -> Bool {
      let recipients =
        lowering.layout.object?["surface"]?.text.flatMap(NativeClientSurface.init(rawValue:)).map {
          [$0.agent]
        }
        ?? graph.deployments.filter { lowering.deployments.contains($0.id) }.flatMap(\.recipients)
      if let agents, !recipients.isEmpty && agents.isDisjoint(with: recipients) { return false }
      return try lowering.inputs.contains { try selected($0, graph, recipients) }
    }
    let touched = try Set(
      previous.lowerings.filter {
        try included($0, previous) && InstructionLocations.isInstructionFormat($0.format)
      }.map(\.id))
    let selectedNext = try next.lowerings.filter {
      try touched.contains($0.id) || included($0, next)
    }
    let touchedNext = Set(
      selectedNext.filter { InstructionLocations.isInstructionFormat($0.format) }.map(\.id))
    let selectedKeys = try Set(selectedNext.map { try key($0, in: next, roots: roots) })
    let pins = try Set(pin.lowerings.map { try key($0, in: pin, roots: roots) })
    let kept = try previous.lowerings.filter {
      let id = try key($0, in: previous, roots: roots)
      if selectedKeys.contains(id) || touchedNext.contains($0.id) { return false }
      if try !included($0, previous) { return true }
      return !prune && !pins.contains(id)
    }
    for old in previous.lowerings
    where InstructionLocations.isInstructionFormat(old.format)
      && (touched.contains(old.id) || touchedNext.contains(old.id))
    {
      let replacement = selectedNext.first { $0.id == old.id }
      let preserved = try old.inputs.filter { try !selected($0, previous, []) }
      let proposed = try (replacement?.inputs ?? []).filter { try !selected($0, next, []) }
      if preserved != proposed && old.inputs.count > 1 && !preserved.isEmpty {
        throw CoreError.invalidState("partial update would replace an inseparable shared output")
      }
      if let agents,
        let prior = previous.deployments.first(where: { old.deployments.contains($0.id) }),
        !Set(prior.recipients).isSubset(of: agents),
        next.deployments.first(where: { replacement?.deployments.contains($0.id) == true })?
          .expectedHash != prior.expectedHash
      {
        throw CoreError.invalidState(
          "partial update would change a shared instruction target for an unselected recipient")
      }
    }
    if kept.isEmpty && selectedNext.count == next.lowerings.count { return (next, []) }
    let selectedIDs = Set(selectedNext.map(\.id))
    let unselected = next.lowerings.filter { !selectedIDs.contains($0.id) }
    if kept.count == unselected.count
      && zip(kept, unselected).allSatisfy({ old, new in
        var comparable = old
        comparable.deployments = new.deployments
        return comparable == new
          && old.inputs.allSatisfy { previous.components[$0] == next.components[$0] }
          && old.resources.allSatisfy { previous.resources[$0] == next.resources[$0] }
      })
    {
      return (next, [])
    }
    let retained = try slice(previous, lowerings: Set(kept.map(\.id)))
    if selectedIDs.count != next.lowerings.count { next = try slice(next, lowerings: selectedIDs) }
    return try merge(retained, into: next, priorArtifacts: priorArtifacts)
  }
}
