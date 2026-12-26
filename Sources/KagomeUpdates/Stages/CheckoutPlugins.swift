import Components
import Foundation
import KagomeCore
import NativeDocuments

extension LedgerComponent {
  var hostTargetID: String {
    if let id = payload.object?["pluginId"]?.text { return id }
    guard let path = payload.object?["path"]?.text, path != "." else { return name }
    return (path as NSString).lastPathComponent
  }
}

extension CheckoutOwnership {
  static func selected(_ agent: AgentID, id: String, graph: ReconcilePlanStage.Deployment) -> Bool {
    let selection = graph.selection
    guard selection.kinds?.contains(.plugin) ?? true, selection.agents?.contains(agent) ?? true
    else { return false }
    if let targets = graph.intent.filter.hostTargets {
      if graph.intent.filter.excludedHosts.contains(where: { $0.agent == agent }) {
        return graph.next.components.values.contains {
          $0.isHostPlugin(for: [agent]) && $0.hostTargetID == id
            && targets.contains(.init($0.name, agent))
        }
      }
      if !HostPluginSpec.usesFileTransaction(agent: agent, scope: graph.scope.store.scope) {
        return false
      }
    }
    let ids = graph.intent.filter.hostTargetIDs
    if !ids.isEmpty { return ids.contains(id) }
    if selection.names.isEmpty { return true }
    return [graph.next, graph.scope.deployed].contains { ledger in
      ledger.components.values.contains { component in
        component.isHostPlugin(for: [agent]) && selection.names.contains(component.name)
          && component.hostTargetID == id
      }
    }
  }

  private func check(_ path: String, owners: Set<LayerOwner>) throws {
    guard owners == [.personal] else { return }
    if path == ".claude/settings.local.json" {
      try graph.scope.overlay.resolver?.requireUntrackedPrimaryTarget(path)
    } else {
      try graph.scope.overlay.resolver?.requireUntrackedTarget(path)
    }
  }

  func reconcilePlugins(_ plan: ReconcileCoordinator, state: inout CheckoutState) throws {
    guard graph.scope.store.scope == .project else { return }
    let old = graph.scope.state
    let store = graph.scope.store
    let locations = HostPluginLocations(environment: store.environment)
    var receipts = [CheckoutBundleReceipt]()
    let applied = state.appliedLedger
    for (id, var receipt) in plan.currentBundles.sorted(by: { $0.key < $1.key }) {
      guard let lowering = applied.lowerings.first(where: { $0.id == id }),
        let deployment = applied.deployments.first(where: { lowering.deployments.contains($0.id) })
      else { throw CoreError.invalidState("Missing bundle registration.") }
      receipt.owners = state.deploymentOwners[deployment.id] ?? [.repository]
      if graph.intent.options.pure,
        let prior = old?.bundles.first(where: { $0.destinationPath == receipt.destinationPath })
      {
        receipt.owners.formUnion(prior.owners.intersection([.personal]))
      }
      receipts.append(receipt)
    }
    // Git and archive resources already carry pins without embedded file bytes.
    let embedded = applied.lowerings.filter { lowering in
      plan.currentBundles[lowering.id] != nil
        && lowering.resources.contains { applied.resources[$0]?.kind == .embedded }
    }
    if !embedded.isEmpty {
      state.appliedLedger = try CheckoutReconciler.slice(
        applied, lowerings: Set(applied.lowerings.map(\.id)).subtracting(embedded.map(\.id)))
      let ids = Set(state.appliedLedger.deployments.map(\.id))
      state.deploymentOwners = state.deploymentOwners.filter { ids.contains($0.key) }
    }
    for receipt in old?.bundles ?? []
    where !receipts.contains(where: { $0.destinationPath == receipt.destinationPath }) {
      let name = (receipt.destinationPath as NSString).lastPathComponent
      if graph.intent.hostRemovals.contains(where: {
        $0.target.agent == .antigravity && $0.target.id == name
      }) {
        continue
      }
      guard Self.selected(.antigravity, id: name, graph: graph),
        graph.selection.shouldPrune(graph.intent),
        !(graph.intent.options.pure && receipt.owners.contains(.personal)),
        !(graph.intent.restoring && !graph.scope.hasLock && receipt.owners.contains(.repository))
      else {
        receipts.append(receipt)
        continue
      }
      try check(receipt.registrationPath, owners: receipt.owners)
      try check(".agents/plugins.json", owners: receipt.owners)
      if try !plan.retireBundle(receipt) {
        receipts.append(receipt)
        var record = DriftedOrphanRecord(
          path: receipt.destinationPath, kind: .wholeFile, component: "plugin", name: name,
          reason: "Installed bundle differs from its receipt.")
        record.owners = receipt.owners
        state.driftedOrphans.append(record)
      }
      try plan.editSettings(locations.antigravityProject) { bytes in
        guard let bytes else { return nil }
        let doc = try HostPluginDocuments.parse(bytes, format: .json)
        var edits: [NativeRegionEdit] = []
        let values: [(String, NativeValue)] =
          [("entries", .object(["path": .string(receipt.registrationPath)]))]
          + (receipt.excluded ? [("exclude", .string(name))] : [])
        for (field, value) in values {
          let key = NativeRegion(keys: [field])
          guard let array = try doc.read(key), case .array(let items) = array.value else {
            continue
          }
          let indices = items.indices.filter { items[$0] == value }
          guard indices.count == 1, let i = indices.first else { continue }
          let region = NativeRegion(key.steps + [.occurrence(array.occurrences[i])])
          if let entry = try doc.read(region) {
            edits.append(.remove(region: region, expected: .owned(entry)))
          }
        }
        return try edits.isEmpty ? nil : doc.prepare(edits).bytes
      }
    }
    state.bundles = receipts.sorted { $0.destinationPath < $1.destinationPath }
    guard graph.intent.operation == .restore || graph.intent.operation == .update else { return }
    for agent in [AgentID.codex, .claudeCode] {
      var wanted = [String: (Bool, Set<LayerOwner>)]()
      if agent == .codex && graph.intent.operation == .restore {
        for component in (graph.repositoryDesired ?? graph.next).components.values
        where component.isHostPlugin(for: [agent]) {
          if let id = component.payload.object?["pluginId"]?.text,
            let enabled = component.payload.object?["enabled"]?.boolean
          {
            wanted[id] = (enabled, [.repository])
          }
        }
      }
      for component in graph.scope.overlay.personal.components {
        guard case .plugin(.host(let spec)) = component, spec.agents.contains(agent),
          case .marketplace(let id, _) = spec.selector
        else { continue }
        wanted[id] = (spec.enabled, [.personal])
      }
      let prior = state.vendorPlugins.filter { $0.agent == agent }
      guard !wanted.isEmpty || !prior.isEmpty else { continue }
      let route: NativeTargetRoute = agent == .codex ? .codexMCPProject : .claudeSettingsLocal
      guard graph.scope.admitted.contains(route) else { throw RequiredRoutes(routes: [route]) }
      let file =
        agent == .codex ? locations.codexConfig(.project) : try locations.claudeSettings(.local)
      let inventory =
        try wanted.isEmpty
        ? nil : locations.inventory(agent: agent, scope: .project, claudeScope: .local)
      let ids = Set(wanted.keys).union(prior.map(\.id)).sorted()
      for id in ids {
        guard Self.selected(agent, id: id, graph: graph) else { continue }
        let previous = prior.first { $0.id == id }
        if graph.intent.options.pure && previous?.owners.contains(.personal) == true { continue }
        let next = wanted[id]
        if next == nil && (!graph.selection.shouldPrune(graph.intent) || previous == nil) {
          continue
        }
        if next != nil {
          guard let observed = inventory?.plugins[id], !observed.locations.isEmpty,
            !observed.ambiguousCache
          else { continue }
        }
        let owners = next?.1 ?? previous!.owners
        try check(
          agent == .codex ? ".codex/config.toml" : ".claude/settings.local.json", owners: owners)
        if agent == .codex {
          try HostPluginConfigurationRoute.codex.checkAdmittedReceipt(
            store: store, forMutation: true)
        } else {
          try locations.validateClaudeAuthority(.local, scope: .project)
          if next == nil, !hasExclusiveClaudeLocalOwnership(of: locations.project) {
            state.vendorPlugins.removeAll { $0.agent == agent && $0.id == id }
            continue
          }
        }
        try plan.editSettings(file) { bytes in
          let doc = try HostPluginDocuments.parse(
            bytes ?? (agent == .codex ? Data() : Data("{}".utf8)),
            format: agent == .codex ? .toml : .json)
          let key = NativeRegion(
            keys: agent == .codex ? ["plugins", id, "enabled"] : ["enabledPlugins", id])
          let observation = try doc.read(key)
          let before = try HostPluginDocuments.boolean(observation?.value)
          state.vendorPlugins.removeAll { $0.agent == agent && $0.id == id }
          if next == nil, before != previous?.enabled { return nil }
          if let next, owners.contains(.personal) {
            state.vendorPlugins.append(
              .init(
                agent: agent, id: id, enabled: next.0,
                previous: previous == nil ? before : previous?.previous, owners: owners))
          }
          let desired = next?.0 ?? previous?.previous
          guard desired != before else { return nil }
          if let desired {
            return try doc.prepare([
              .put(
                region: key, expected: observation.map(NativeExpectedRegion.owned) ?? .absent,
                value: .boolean(desired))
            ]).bytes
          }
          guard let observation else { return nil }
          if agent == .codex, let entry = try doc.read(.init(keys: ["plugins", id])),
            try HostPluginDocuments.fields(entry.value).keys.map({ $0 }) == ["enabled"]
          {
            let removal = try HostPluginDocuments.codexRemoval(doc, id: id, entry: entry)
            return try doc.prepare([
              .remove(region: .init(keys: removal.key), expected: .owned(removal.entry))
            ]).bytes
          }
          return try doc.prepare([.remove(region: key, expected: .owned(observation))]).bytes
        }
      }
    }
    state.vendorPlugins.sort { ($0.agent.rawValue, $0.id) < ($1.agent.rawValue, $1.id) }
  }
}
