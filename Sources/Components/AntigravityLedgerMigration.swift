import AgentsCore
import AgentsInstructions
import Foundation

/// Legacy representations are paired before selection checks and accepted only after rendering.
package struct AntigravityLedgerMigration {
  private let oldToNew: [String: String]
  private let oldResourcesToNew: [String: String]

  package init(previous: ResolvedLedger, next: ResolvedLedger) throws {
    var components: [String: String] = [:]
    var resources: [String: String] = [:]
    let candidates = Dictionary(grouping: next.components.keys) { next.components[$0]!.source }
    for (id, component) in previous.components
    where component.kind == "instructions" && component.recipients.contains(.antigravity) {
      for nextID in candidates[component.source, default: []].sorted() {
        guard id != nextID, let nextComponent = next.components[nextID],
          component.resources.count == nextComponent.resources.count
        else { continue }
        var comparable = nextComponent
        comparable.resources = component.resources
        guard comparable == component else { continue }
        var converted: [String: String] = [:]
        for (old, new) in zip(component.resources, nextComponent.resources) where old != new {
          guard var before = previous.resources[old], let after = next.resources[new],
            before.kind == .embedded, after.kind == .git,
            try SourceCache.isObjectID(previous.rootSource(before.source).revision)
          else {
            converted.removeAll()
            break
          }
          before.kind = .git
          for i in before.entries.indices { before.entries[i].object = nil }
          for i in before.support.indices { before.support[i].object = nil }
          guard before == after else {
            converted.removeAll()
            break
          }
          converted[old] = new
        }
        guard !converted.isEmpty else { continue }
        guard components[id] == nil,
          converted.allSatisfy({ resources[$0.key] == nil || resources[$0.key] == $0.value })
        else {
          throw CoreError.invalidState("requiresCombinedUpdate: ambiguous Antigravity inputs")
        }
        components[id] = nextID
        resources.merge(converted) { prior, _ in prior }
      }
    }
    oldToNew = components
    oldResourcesToNew = resources
  }

  package func projecting(_ previous: ResolvedLedger, as next: ResolvedLedger) -> ResolvedLedger {
    var result = previous
    for (old, new) in oldResourcesToNew { result.resources[old] = next.resources[new] }
    return result
  }

  package func prove(
    previous: ResolvedLedger, sealed: ResolvedLedger, inputs: ReplayedResources
  ) throws {
    guard !oldToNew.isEmpty else { return }
    func conflict(_ path: String) -> CoreError {
      .invalidState("requiresCombinedUpdate: locked Antigravity contribution differs at " + path)
    }
    for (old, new) in oldResourcesToNew {
      let before = previous.resources[old]!
      guard let file = inputs.files[new], let root = inputs.snapshotRoots[new] else {
        throw conflict(before.path)
      }
      let captured = try LedgerResources.capture(
        file, embed: true, limits: .standard, sourceRoot: root)
      guard captured.entries == before.entries, captured.support == before.support,
        captured.hash == before.hash,
        captured.objects.allSatisfy({ previous.contentObjects[$0.key] == $0.value })
      else { throw conflict(before.path) }
    }

    func isInstructionOutput(_ format: String) -> Bool {
      InstructionLocations.isInstructionFormat(format)
        || format == "agents/chatgpt@1" || format == LockedLowering.instructionCopyFormat
    }
    let newIDs = Set(oldToNew.values)
    let old = previous.lowerings.filter {
      isInstructionOutput($0.format) && $0.inputs.contains { oldToNew[$0] != nil }
    }
    let new = sealed.lowerings.filter {
      isInstructionOutput($0.format) && $0.inputs.contains(where: newIDs.contains)
    }
    guard Set(old.map(\.id)) == Set(new.map(\.id)) else { throw conflict("instruction outputs") }
    for rule in old {
      guard let result = new.first(where: { $0.id == rule.id }), result.format == rule.format,
        equivalentLayout(rule, result), result.deployments == rule.deployments,
        rule.inputs.compactMap({ oldToNew[$0] }) == result.inputs.filter(newIDs.contains)
      else { throw conflict(rule.id) }
      let sameInputs = rule.inputs.map { oldToNew[$0] ?? $0 } == result.inputs
      if rule.format == AntigravityRuleV1.format || sameInputs {
        guard rule.artifacts == result.artifacts,
          rule.resources.map({ oldResourcesToNew[$0] ?? $0 }) == result.resources
        else { throw conflict(rule.id) }
        for id in rule.deployments {
          guard var deployment = previous.deployments.first(where: { $0.id == id }) else {
            throw conflict(rule.id)
          }
          deployment.owners = deployment.owners.map { oldToNew[$0] ?? $0 }
          guard deployment == sealed.deployments.first(where: { $0.id == id }) else {
            throw conflict(rule.id)
          }
        }
      } else {
        let relevant = Set(
          rule.inputs.flatMap { id in
            oldToNew[id] == nil ? [] : (previous.components[id]?.resources ?? [])
          })
        let expected = rule.resources.filter(relevant.contains).map { oldResourcesToNew[$0] ?? $0 }
        let owned = Set(expected)
        guard expected == result.resources.filter(owned.contains) else { throw conflict(rule.id) }
      }
    }
  }

  private func equivalentLayout(_ before: LockedLowering, _ after: LockedLowering) -> Bool {
    if before.format != LockedLowering.instructionCopyFormat {
      return before.layout == after.layout
    }
    guard var old = before.layout.object, var new = after.layout.object,
      old.removeValue(forKey: "sectionCount")?.integer == before.inputs.count,
      new.removeValue(forKey: "sectionCount")?.integer == after.inputs.count
    else { return false }
    return old == new
  }

  package func onlyRepresentationChanged(
    previous: ResolvedLedger, sealed: ResolvedLedger, deployed: ResolvedLedger
  ) -> Bool {
    guard !oldToNew.isEmpty else { return false }
    var comparison = sealed
    let owners = Dictionary(uniqueKeysWithValues: oldToNew.map { ($0.value, $0.key) })
    let inputs = Dictionary(
      oldResourcesToNew.map { ($0.value, $0.key) },
      uniquingKeysWith: { prior, _ in prior })
    for (old, new) in oldToNew {
      comparison.components[new] = nil
      comparison.components[old] = previous.components[old]
    }
    for (old, new) in oldResourcesToNew {
      if !comparison.components.values.contains(where: { $0.resources.contains(new) }) {
        comparison.resources[new] = nil
      }
      let resource = previous.resources[old]!
      comparison.resources[old] = resource
      for object in (resource.entries + resource.support).compactMap(\.object) {
        comparison.contentObjects[object] = previous.contentObjects[object]
      }
    }
    for index in comparison.occurrences.indices {
      let id = comparison.occurrences[index].component
      comparison.occurrences[index].component = owners[id] ?? id
    }
    for index in comparison.lowerings.indices {
      comparison.lowerings[index].inputs = comparison.lowerings[index].inputs.map {
        owners[$0] ?? $0
      }
      comparison.lowerings[index].resources = comparison.lowerings[index].resources.map {
        inputs[$0] ?? $0
      }
    }
    for index in comparison.deployments.indices {
      comparison.deployments[index].owners = comparison.deployments[index].owners.map {
        owners[$0] ?? $0
      }
    }
    comparison.nativeAuthorities = nil
    // Private array deployments are recorded by aggregation after lowerings are sealed.
    let privateDeployments = Set(
      (deployed.nativeAuthorities ?? []).flatMap(\.regions).flatMap { region in
        region.path.contains {
          if case .position(_, .privateArray) = $0 { return true }
          return false
        } ? region.deployments : []
      })
    var baseline = previous
    baseline.nativeAuthorities = nil
    baseline.deployments.removeAll { privateDeployments.contains($0.id) }
    for index in baseline.lowerings.indices {
      baseline.lowerings[index].deployments.removeAll(where: privateDeployments.contains)
    }
    return comparison == baseline
  }
}
