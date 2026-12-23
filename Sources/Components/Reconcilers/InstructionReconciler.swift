import AgentsCore
import AgentsInstructions
import Foundation

struct InstructionReconciler: ResourceReconciler {
  let plan: ReconcileCoordinator
  let previous: ResolvedLedger

  func reconcile(_ file: FileDeployment) throws {
    let url = file.url
    let path = url.path
    let deployment = file.deployment
    let old = file.old
    let sharedImport =
      deployment.ownership == .importBlock || old.contains { $0.ownership == .importBlock }
    plan.fingerprints.append(try file.capture.displayEvidence(includeContent: !sharedImport))
    guard let rendering = file.rendering else {
      try retire(file, rule: false)
      return
    }
    let before = try TargetPrecondition.readingFile(url).bytes
    if sharedImport {
      let observed = try InstructionTargets.ownedImportBytes(before)
      plan.fingerprints.append(try ResolvedLedgerCodec.digest([path: observed]))
    }
    var after = rendering.artifact.bytes
    if deployment.route == "agents/instructions@1", let after {
      try InstructionTargets(store: store).validateRenderedLinks(after, at: url)
    }
    if deployment.ownership == .importBlock {
      guard let path = ClaudeInstructionPath(rawValue: deployment.target.path) else {
        throw CoreError.invalidState("invalid locked import location")
      }
      after =
        before == nil && !old.isEmpty
        ? nil : try InstructionTargets.importBlock(in: before ?? Data(), at: path).bytes
    } else if let before, before != after, !Instructions.isOwned(before), !plan.replace {
      plan.unownedInstructions.append(InstructionLocations.key(for: url, store: store))
    }
    if before != after {
      if let after { plan.writes[path] = .data(after) } else { plan.deletes.insert(path) }
    }
    plan.changes.append(
      .init(
        deployment: deployment, url: url, before: before, after: after,
        changed: before != after, native: false))
  }

  static func inspect(_ deployment: LedgerDeployment, at url: URL) throws -> (String, String?) {
    let bytes = try FileSystem.read(at: url)
    let hash =
      deployment.ownership == .importBlock
      ? try InstructionTargets.ownedImportBytes(bytes).map {
        "sha256:" + FileHash.sha256Hex(data: $0)
      }
      : "sha256:" + FileHash.sha256Hex(data: bytes)
    return hash == deployment.expectedHash
      ? ("current", nil) : ("drifted", "managed instructions changed")
  }
}

extension ResourceReconciler {
  /// Rules and generated instructions use the same locked byte hash for retirement.
  func retire(_ file: FileDeployment, rule: Bool) throws {
    let deployment = file.deployment
    let url = file.url
    let path = url.path
    let capture = file.capture
    if capture.isDirectory || capture.isSymbolicLink {
      plan.orphan(deployment, path: path, previous: previous)
      return
    }
    let before = try TargetPrecondition.readingFile(url).bytes
    let after: Data?
    do {
      after = try InstructionCompatibility.obsolete(deployment, before: before)
      if let before, before == after {
        if deployment.ownership == .importBlock,
          try InstructionTargets.ownedImportBytes(before) == nil
        {
          return
        }
        plan.orphan(deployment, path: path, previous: previous)
        plan.changes.append(
          .init(
            deployment: deployment, url: url, before: before, after: before,
            changed: false, native: false, retired: true))
        return
      }
    } catch {
      plan.orphan(deployment, path: path, previous: previous)
      return
    }
    if before != after {
      if let after { plan.writes[path] = .data(after) } else { plan.deletes.insert(path) }
    }
    plan.changes.append(
      .init(
        deployment: deployment, url: url, before: before, after: after,
        changed: before != after, native: false, retired: true,
        instructionForeign: rule ? false : nil))
  }
}
