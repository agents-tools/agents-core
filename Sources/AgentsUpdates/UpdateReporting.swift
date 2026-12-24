import AgentsCore
import AgentsInstructions
import AgentsSkills
import Components
import Foundation

/// Public domain reports expose owned content. Shared native documents never enter these diffs.
enum UpdateReporting {
  static func skills(
    previous: ResolvedLedger, next: ResolvedLedger, resources: [String: URL],
    changes: [AggregatedChange], store: StateStore, roots: [String: URL], lockMissing: Bool,
    included: Bool,
    selectedIdentities: Set<String>? = nil, names: Set<String> = []
  ) throws -> [UpdateResult] {
    guard included else { return [] }
    struct Item {
      let name: String
      var record: LockedSkill
      let resource: String
      var paths: [String: String]
    }
    func items(_ ledger: ResolvedLedger) throws -> [String: Item] {
      var result: [String: Item] = [:]
      var locations: [String: [String: String]] = [:]
      for deployment in ledger.deployments where deployment.route == "agents/skill" {
        let target = try deployment.target.resolve(roots: roots)
        let path = target.path
        for owner in deployment.owners {
          for agent in deployment.recipients {
            locations[owner, default: [:]][agent.rawValue] = path
          }
        }
      }
      for id in ledger.components.keys.sorted() {
        let component = ledger.components[id]!
        guard component.kind == "skills", !component.recipients.isEmpty else { continue }
        if let selectedIdentities,
          !selectedIdentities.contains(
            try LedgerImpact.identity(component, ledger: ledger, roots: roots))
        {
          continue
        }
        guard names.isEmpty || names.contains(PathSafety.sanitizeName(component.name)) else {
          continue
        }
        guard let resourceID = component.resources.first,
          let resource = ledger.resources[resourceID]
        else {
          continue
        }
        let source = try ledger.sourceIdentity(component.source, roots: roots)
        let producer = try ledger.sourceIdentity(
          component.declaringSource, roots: roots)
        let identity = try ResolvedLedgerCodec.digest(
          LedgerValue(object: [
            "producer": LedgerValue(producer), "source": .init(source),
            "root": .init(component.root),
            "group": component.group.map { .init($0) } ?? .init(),
            "name": .init(PathSafety.sanitizeName(component.name)),
            "path": .init(resource.path),
            "conditions": .init(try ResolvedLedgerCodec.digest(component.conditions)),
          ]))
        let mode =
          component.payload.object?["mode"]?.text.flatMap(InstallMode.init(rawValue:)) ?? .copy
        var record =
          result[identity]?.record
          ?? LockedSkill(
            source: source, revision: component.revision,
            version: component.version, artifact: resource.artifact, path: resource.path,
            hash: mode == .edit ? nil : resource.hash, installs: [:])
        for agent in component.recipients { record.installs[agent.rawValue] = mode }
        let paths = (result[identity]?.paths ?? [:]).merging(locations[id] ?? [:]) { first, _ in
          first
        }
        result[identity] = Item(
          name: PathSafety.sanitizeName(component.name), record: record, resource: resourceID,
          paths: paths)
      }
      return result
    }
    let before = try items(previous)
    let after = try items(next)
    return try Set(before.keys).union(after.keys).sorted().map { identity in
      let old = before[identity]?.record
      let new = after[identity]?.record
      let name = after[identity]?.name ?? before[identity]!.name
      let membership = Set((old?.installs ?? [:]).keys).union((new?.installs ?? [:]).keys).sorted()
        .flatMap { raw -> [SkillMembershipChange] in
          guard let agent = AgentID(rawValue: raw) else { return [] }
          let fallback = SkillLifecycle.target(name: name, agent: agent, store: store).path
          let prior = before[identity]?.paths[raw]
          let next = after[identity]?.paths[raw]
          let beforeState =
            old?.installs[raw].map { SkillMembership.installed(mode: $0) } ?? .absent
          let afterState = new?.installs[raw].map { SkillMembership.installed(mode: $0) } ?? .absent
          if let prior, let next, prior != next,
            InstructionLocations.physical(URL(fileURLWithPath: prior)).path
              != InstructionLocations.physical(URL(fileURLWithPath: next)).path
          {
            return [
              SkillMembershipChange(agent: agent, path: prior, before: beforeState, after: .absent),
              SkillMembershipChange(agent: agent, path: next, before: .absent, after: afterState),
            ]
          }
          return [
            SkillMembershipChange(
              agent: agent, path: next ?? prior ?? fallback, before: beforeState, after: afterState)
          ]
        }
      let installed = (new?.installs ?? [:]).keys.sorted().compactMap { raw -> InstallResult? in
        guard let agent = AgentID(rawValue: raw), let mode = new?.installs[raw] else { return nil }
        return InstallResult(
          skill: name, agent: agent, scope: store.scope, mode: mode,
          path: after[identity]?.paths[raw]
            ?? SkillLifecycle.target(name: name, agent: agent, store: store).path)
      }
      let content = after[identity].flatMap { resources[$0.resource] }
      var diffs: [SkillFileChange] = []
      let physicalMembers = Dictionary(grouping: membership) {
        InstructionLocations.physical(URL(fileURLWithPath: $0.path)).path
      }
      let physical = changes.contains {
        $0.deployment.route == "agents/skill" && physicalMembers[$0.url.path] != nil && $0.changed
      }
      for target in physicalMembers.keys.sorted() where old != new || physical {
        let members = physicalMembers[target]!
        let retained = members.contains { $0.after != .absent }
        let oldFiles = try entries(URL(fileURLWithPath: target))
        var newFiles = try retained ? content.map(entries) ?? [:] : [:]
        if !retained, changes.contains(where: { $0.url.path == target && !$0.changed }) {
          newFiles = oldFiles
        }
        if let change = changes.first(where: { $0.url.path == target }),
          let destination = change.afterLink
        {
          newFiles["."] = .symbolicLink(
            FileTransaction.linkDestination(
              destination, parent: URL(fileURLWithPath: target).deletingLastPathComponent(),
              store: store))
        }
        for path in Set(oldFiles.keys).union(newFiles.keys).sorted()
        where oldFiles[path] != newFiles[path] {
          diffs.append(
            SkillFileChange(
              path: path == "."
                ? target : URL(fileURLWithPath: target).appendingPathComponent(path).path,
              before: oldFiles[path], after: newFiles[path]))
        }
      }
      return UpdateResult(
        skill: name, sourceIdentity: new?.source ?? old?.source ?? "",
        changed: old != new || physical,
        oldRevision: old?.revision, newRevision: new?.revision, oldVersion: old?.version,
        newVersion: new?.version,
        oldHash: old?.hash, newHash: new?.hash, lockMissing: lockMissing, membership: membership,
        changes: diffs, installed: installed)
    }.sorted {
      ($0.skill, $0.sourceIdentity, $0.membership.first?.path ?? "") < (
        $1.skill, $1.sourceIdentity, $1.membership.first?.path ?? ""
      )
    }
  }

  static func instructions(
    before: LockedInstructions, after: LockedInstructions, changes: [AggregatedChange],
    ledger: ResolvedLedger, artifacts: [ReplayedArtifact],
    lockMissing: Bool, included: Bool, store: StateStore, stateChanged: Bool,
    conflicts: [String], includeUnmanagedForwardingContent: Bool = false
  ) throws -> InstructionUpdateReport {
    guard included else {
      return InstructionUpdateReport(
        sections: [], targets: [], changedPrompts: [], lockMissing: lockMissing, hasChanges: false)
    }
    func identity(_ section: LockedSection) -> [String] {
      [section.source, section.name, section.path]
    }
    let identities = Set((before.sections + after.sections).map(identity))
      .sorted { $0.lexicographicallyPrecedes($1) }
    let sectionChanges = identities.compactMap {
      id -> InstructionSectionChange? in
      let old = before.sections.first { identity($0) == id }
      let new = after.sections.first { identity($0) == id }
      return old == new ? nil : InstructionSectionChange(before: old, after: new)
    }
    let targets = try changes.filter { !$0.native && $0.deployment.route != "agents/skill" }.map {
      change in
      let key = InstructionLocations.key(for: change.url, store: store)
      let old = before.targets[key]
      let drift = try old.map { old -> InstructionDrift in
        guard let bytes = change.before else { return .missing }
        if old.import != nil {
          return try Instructions.detectDrift(in: bytes, lockedBlockHash: old.blockHash)
        }
        return ("sha256:" + FileHash.sha256Hex(data: bytes)) == old.blockHash ? .clean : .drifted
      }
      return InstructionTargetChange(
        target: key, url: change.url,
        before: try change.deployment.ownership == .importBlock
          ? InstructionTargets.ownedImportBytes(change.before) : change.before,
        after: try change.deployment.ownership == .importBlock
          ? InstructionTargets.ownedImportBytes(change.after) : change.after,
        beforeAgents: old?.agents,
        afterAgents: after.targets[key]?.agents ?? [],
        drift: drift,
        foreign: change.instructionForeign
          ?? (change.deployment.ownership != .importBlock
            && change.before.map { $0 != change.after && !Instructions.isOwned($0) } ?? false))
    }
    let prompts = Set(before.chatgpt.keys).union(after.chatgpt.keys).filter {
      let old = before.chatgpt[$0]
      let new = after.chatgpt[$0]
      return old?.append != new?.append
        || old?.sections.map { identity($0) + [$0.hash] }
          != new?.sections.map { identity($0) + [$0.hash] }
    }.sorted()
    let advisories =
      after.targets.values.contains(where: { $0.agents.contains(.antigravity) })
      ? [
        "Antigravity shares a 20,000-token budget across active global and always-on rules. "
          + "When exceeded, the largest rules may be loaded as file pointers."
      ] : []
    var outputs = try changes.flatMap { change -> [InstructionBuildOutput] in
      guard !change.native, InstructionLocations.isInstructionFormat(change.deployment.route)
      else { return [] }
      let bytes =
        includeUnmanagedForwardingContent || change.deployment.ownership != .importBlock
        ? change.after : try InstructionTargets.ownedImportBytes(change.after)
      guard let content = bytes else { return [] }
      let key = InstructionLocations.key(for: change.url, store: store)
      return (after.targets[key]?.agents ?? []).map { agent in
        InstructionBuildOutput(
          id: "local:" + agent.rawValue + ":" + key, recipient: .local(agent),
          displayName: key, fileURL: change.url, content: content)
      }
    }
    let copyProducts = ledger.lowerings.compactMap { lowering in
      lowering.instructionCopyRecipient.map { (lowering.id, $0) }
    }
    if !copyProducts.isEmpty {
      let rendered = Dictionary(uniqueKeysWithValues: artifacts.map { ($0.name, $0) })
      for (id, recipient) in copyProducts {
        guard let content = rendered[id]?.bytes else {
          throw CoreError.invalidState("missing rendered instruction copy product")
        }
        outputs.append(
          InstructionBuildOutput(
            id: id, recipient: recipient, displayName: recipient.displayName, fileURL: nil,
            content: content))
      }
    }
    return InstructionUpdateReport(
      sections: sectionChanges, targets: targets, changedPrompts: prompts,
      lockMissing: lockMissing,
      hasChanges: stateChanged || before != after || targets.contains(where: \.changed),
      outputs: outputs, advisories: advisories, conflicts: conflicts.sorted())
  }

  private static func entries(_ root: URL) throws -> [String: SkillFileEntry] {
    try SkillLifecycle.entries(root)
  }
}
