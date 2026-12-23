import AgentsCore
import AgentsSkills
import Foundation

struct SkillReconciler: ResourceReconciler {
  let plan: ReconcileCoordinator
  let previous: ResolvedLedger
  let retainedArtifactEvidence: [String: TargetPrecondition]
  let verifyPriorSkillLinks: Bool
  let lockMissing: Bool

  func pruneLegacy(_ legacy: [SkillLinkAudit.Finding]) throws {
    for link in legacy where link.isPrunable {
      let path = link.url.path
      guard let target = plan.skillTargets[path], target.url == link.url,
        link.evidence.isSymbolicLink
      else {
        throw CoreError.invalidState("legacy skill installation was not admitted")
      }
      plan.targets[path] = try link.evidence.capturingPublicationAccess()
      plan.fingerprints.append(try link.evidence.displayEvidence(includeContent: true))
      plan.deletes.insert(path)
      plan.skillDeletePaths.insert(path)
      plan.legacyPruned.append(path)
    }
  }

  func reconcile(_ file: FileDeployment) throws {
    let url = file.url
    let path = url.path
    let capture = file.capture
    let old = file.old
    let deployment = file.deployment
    if verifyPriorSkillLinks, capture.exists,
      let prior = old.first(where: { $0.route == "agents/skill@1" }),
      let lowering = previous.lowerings.first(where: { $0.deployments.contains(prior.id) }),
      lowering.layout.object?["mode"]?.text == InstallMode.link.rawValue,
      let resource = lowering.resources.first,
      try !PathSafety.matchesSymbolicLink(
        at: url, destination: plan.resourceDestination(resource, in: previous))
    {
      plan.unownedSkills.append("recorded marketplace skill link changed at \(path)")
      return
    }
    plan.fingerprints.append(try capture.displayEvidence(includeContent: true))
    guard let rendering = file.rendering else {
      if capture.exists {
        guard
          try old.allSatisfy({ item in
            try SkillLifecycle.ownsSkill(
              item, in: previous, evidence: capture, store: store, roots: roots)
          })
        else {
          for item in old { plan.orphan(item, path: path, previous: previous) }
          return
        }
        plan.deletes.insert(path)
        plan.skillDeletePaths.insert(path)
      }
      plan.changes.append(
        .init(
          deployment: deployment, url: url, before: nil, after: nil,
          changed: capture.exists, native: false, retired: true))
      return
    }
    let archive = rendering.archive
    let artifact = rendering.artifact
    if let prior = old.first,
      previous.components[prior.owners[0]]?.payload.object?["mode"]?.text != "edit",
      let resolved = PathSafety.realPath(url.path), resolved != url.path,
      try !prior.owners.contains(where: { owner in
        try (previous.components[owner]?.resources ?? []).contains { id in
          guard previous.resources[id]?.kind == .git else { return false }
          let destination = try plan.resourceDestination(id, in: previous)
          return PathSafety.realPath(destination.path)?.utf8.elementsEqual(resolved.utf8)
            == true
        }
      })
    {
      plan.resourceEvidence.append(try TargetPrecondition(URL(fileURLWithPath: resolved)))
    }
    if old.isEmpty || lockMissing, FileManager.default.fileExists(atPath: path) {
      plan.unownedSkills.append(
        "skill '\(ledger.components[deployment.owners[0]]!.name)' in \(store.scope.rawValue) scope has unmanaged content at \(path); move or remove it first"
      )
    }
    let mode = rendering.lowering.layout.object?["mode"]?.text ?? "copy"
    let source: FileTransaction.Source
    var liveDirectory: URL?
    if let id = rendering.lowering.resources.first, let resource = ledger.resources[id],
      resource.kind == .liveEdit
    {
      let edit = try LedgerResources.liveEditSource(resource, ledger: ledger, roots: roots)
      source = .link(edit.authored)
      liveDirectory = edit.directory
    } else if mode == InstallMode.link.rawValue {
      source = .link(try plan.resourceDestination(rendering.lowering.resources[0]))
    } else if let tree = artifact.tree {
      try DeploymentConstruction.validateCopiedSkill(tree)
      source = .copy(tree)
    } else {
      throw CoreError.invalidState("skill artifact has no content")
    }
    let changed: Bool
    switch source {
    case .link(let destination):
      changed = !PathSafety.matchesSymbolicLink(at: url, destination: destination)
      if archive, let tree = artifact.tree {
        let hash = try FileHash.folderHash(tree)
        let flags = try FileHash.executableFlags(tree)
        if (try? ArchiveDeploymentAccess(at: destination)) == nil
          || (try? FileHash.folderHash(destination)) != hash
          || (try? FileHash.executableFlags(destination)) != flags
        {
          plan.needsRetainedArtifactPublication = true
        }
      }
      if let destinationEvidence = retainedArtifactEvidence[destination.path] {
        if !destinationEvidence.exists { plan.needsRetainedArtifactPublication = true }
        plan.fingerprints.append(try destinationEvidence.displayEvidence(includeContent: false))
      }
    case .copy(let tree):
      let hash = try FileHash.folderHash(tree)
      let flags = try FileHash.executableFlags(tree)
      changed = try !capture.matchesDirectory(hash: "sha256:" + hash, executableFlags: flags)
    default: changed = true
    }
    if let tree = artifact.tree, let id = rendering.lowering.resources.first,
      let resource = ledger.resources[id]
    {
      plan.skillContent[path] = (resource.hash, try FileHash.executableFlags(tree))
    }
    if changed {
      plan.writes[path] = liveDirectory.map(FileTransaction.Source.link) ?? source
      plan.skillWritePaths.insert(path)
    }
    plan.changes.append(
      .init(
        deployment: deployment, url: url, before: nil, after: nil,
        changed: changed, native: false,
        afterLink: { if case .link(let url) = source { url } else { nil } }()))
  }

  static func inspect(
    _ deployment: LedgerDeployment, at url: URL, ledger: ResolvedLedger, store: StateStore,
    roots: [String: URL]
  ) throws -> (String, String?) {
    let lowering = ledger.lowerings.first { $0.deployments.contains(deployment.id) }
    let mode = lowering?.layout.object?["mode"]?.text
    if mode == InstallMode.edit.rawValue {
      guard let owner = deployment.owners.first.flatMap({ ledger.components[$0] }),
        let name = owner.payload.object?["name"]?.text,
        let resource = owner.resources.first.flatMap({ ledger.resources[$0] }),
        resource.kind == .liveEdit
      else { return ("drifted", "live skill is not linked to its recorded source") }
      let edit: (authored: URL, directory: URL)
      do {
        edit = try LedgerResources.liveEditSource(resource, ledger: ledger, roots: roots)
      } catch CoreError.unsafePath(let message) {
        return ("drifted", message)
      }
      guard PathSafety.matchesSymbolicLink(at: url, destination: edit.authored),
        PathSafety.realPath(url.path)?.utf8.elementsEqual(edit.directory.path.utf8) == true
      else {
        return ("drifted", "live skill is not linked to its recorded source")
      }
      do { try SkillOperations.validateLiveMetadata(at: edit.directory, name: name) } catch {
        return ("drifted", "live skill source metadata changed")
      }
      return ("current", nil)
    }
    let resources = deployment.owners.flatMap { ledger.components[$0]?.resources ?? [] }
    if mode == InstallMode.link.rawValue, let id = resources.first,
      let resource = ledger.resources[id], resource.kind == .artifact, resource.location != nil,
      try !PathSafety.matchesSymbolicLink(
        at: url,
        destination: ledger.resourceDestination(id, store: store, roots: roots))
    {
      return ("drifted", "managed skill is not linked to its retained artifact")
    }
    let expected = deployment.expectedHash
    let hash = "sha256:" + (try FileHash.folderHash(url))
    let flags = try FileHash.executableFlags(url)
    let expectedFlags = resources.first.flatMap { ledger.resources[$0] }.map {
      Dictionary(
        uniqueKeysWithValues: $0.entries.filter { $0.kind == .file }.map {
          ($0.path, $0.executable)
        })
    }
    return hash == expected && (expectedFlags == nil || expectedFlags == flags)
      ? ("current", nil) : ("drifted", "managed skill content or executable mode changed")
  }
}
