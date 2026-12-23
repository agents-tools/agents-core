import AgentsCore
import AgentsInstructions
import Foundation

struct RuleReconciler: ResourceReconciler {
  let plan: ReconcileCoordinator
  let previous: ResolvedLedger
  let lockMissing: Bool

  func reconcile(_ unit: (InstructionLocations.Rule, FileDeployment)) throws {
    let (rule, file) = unit
    plan.fingerprints.append(try file.capture.displayEvidence(includeContent: true))
    guard let rendering = file.rendering else {
      try retire(file, rule: true)
      return
    }
    let deployment = file.deployment
    let url = file.url
    guard let bytes = rendering.artifact.bytes else {
      throw CoreError.invalidState("missing rendered \(rule.agent.displayName) rule")
    }
    let evidence = try prepareRule(
      rule, deployment: deployment, at: url, bytes: bytes,
      previouslyManaged: !lockMissing && !file.old.isEmpty)
    if rule == .antigravity {
      try prepareMemexMigration(deployment, lowering: rendering.lowering, ruleEvidence: evidence)
    }
  }

  private func prepareRule(
    _ rule: InstructionLocations.Rule, deployment: LedgerDeployment, at url: URL, bytes: Data,
    previouslyManaged: Bool
  ) throws -> TargetPrecondition {
    let current = try TargetPrecondition.readingFile(url)
    let evidence = try current.evidence.capturingPublicationAccess()
    let agent = rule.agent.displayName
    guard plan.targets[url.path]?.sameGeneration(as: evidence) == true else {
      throw CoreError.invalidState("\(agent) rule changed during preparation: " + url.path)
    }
    let foreign =
      current.bytes.map {
        $0 != bytes
          && (!previouslyManaged
            || !InstructionCompatibility.ownsRule(
              rule, $0, leaf: url.lastPathComponent, scope: store.scope))
      } ?? false
    if foreign {
      let conflict = "Unmanaged content at \(agent) rule destination: " + url.path
      switch rule {
      case .antigravity: plan.antigravityConflicts.append(conflict)
      case .cursor: plan.cursorConflicts.append(conflict)
      }
    } else if current.bytes != bytes {
      plan.writes[url.path] = .data(bytes)
    }
    plan.changes.append(
      .init(
        deployment: deployment, url: url, before: current.bytes, after: bytes,
        changed: current.bytes != bytes, native: false, instructionForeign: foreign))
    return evidence
  }

  private func prepareMemexMigration(
    _ deployment: LedgerDeployment, lowering: LockedLowering, ruleEvidence: TargetPrecondition
  ) throws {
    guard store.scope == .user,
      let unitID = lowering.resources.first, let unit = ledger.resources[unitID],
      let leaf = AntigravityRuleV1.legacyLeaf(path: unit.path), let file = plan.resources[unitID]
    else { return }
    let legacy = try InstructionLocations.Rule.antigravity.file(leaf, store: store, legacy: true)
    plan.instructionDecisionLocations.append(legacy)
    let installed = try TargetPrecondition.readingFile(legacy)
    let legacyEvidence = try installed.evidence.capturingPublicationAccess()
    plan.fingerprints.append(try ruleEvidence.generationEvidence())
    plan.fingerprints.append(try legacyEvidence.displayEvidence(includeContent: true))
    plan.fingerprints.append(try legacyEvidence.generationEvidence())
    if plan.targets.updateValue(legacyEvidence, forKey: legacy.path) != nil, installed.bytes != nil
    {
      plan.antigravityConflicts.append(
        "Multiple selected rules claim the same Memex file: " + legacy.path)
      return
    }
    guard let installedBytes = installed.bytes else { return }
    guard let revision = ledger.sources[unit.source]?.revision, SourceCache.isObjectID(revision),
      try AntigravityRuleV1.legacyBytes(
        unit: FileSystem.read(at: file), path: unit.path, revision: revision) == installedBytes
    else {
      plan.antigravityConflicts.append(
        "Memex rule differs from the selected source path, revision or bytes: " + legacy.path)
      return
    }
    plan.deletes.insert(legacy.path)
    plan.changes.append(
      .init(
        deployment: deployment, url: legacy, before: installedBytes, after: nil,
        changed: true, native: false, instructionForeign: false))
  }

  static func inspect(
    _ rule: InstructionLocations.Rule, deployment: LedgerDeployment, store: StateStore
  ) -> (String, String?) {
    let agent = rule.agent.displayName
    do {
      guard deployment.target.root == rule.root(in: store.scope) else {
        return ("unverified", "\(agent) rule belongs to another scope")
      }
      let url = try rule.file(deployment.target.path, store: store)
      guard let bytes = try TargetPrecondition.readingFile(url).bytes else {
        return ("missing", "managed \(agent) rule is missing")
      }
      return Instructions.hash(bytes) == deployment.expectedHash
        ? ("current", nil) : ("drifted", "managed \(agent) rule differs from its lock")
    } catch {
      return ("unverified", "\(agent) rule could not be inspected at its registered path")
    }
  }
}
