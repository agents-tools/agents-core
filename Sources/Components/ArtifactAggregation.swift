import AgentsCore
import AgentsInstructions
import AgentsSkills
import Foundation
import NativeDocuments

package struct AggregatedChange {
  package let deployment: LedgerDeployment
  package let url: URL
  package let before: Data?
  package let after: Data?
  package let changed: Bool
  package let native: Bool
  package var retired = false
  package var instructionForeign: Bool? = nil
  package var afterLink: URL? = nil
  package var accessChange: PrivateAccessChange? = nil
  package var effectiveReaders: [AgentID] = []
  package var privateMaterialization = false
  package var requiredBindings: [String] = []
  package var memberAccessChanges: [PrivateTreeAccessChange] = []
  package var symbolicBefore: LedgerValue? = nil
  package var symbolicAfter: LedgerValue? = nil
  package var configurationBefore: String? = nil
  package var configurationAfter: String? = nil
}

/// One prepared physical replacement owns all logical contributions at that destination.
package final class ArtifactAggregation: PreparedEvidence {
  package private(set) var ledger: ResolvedLedger
  package private(set) var changes: [AggregatedChange] = []
  package private(set) var fingerprints: [String] = []
  private var antigravityConflicts: [String] = []
  private var orphanIDs = Set<String>()
  private var priorArtifacts = [String: ReplayedArtifact]()
  private var appliedArtifacts = [String: ReplayedArtifact]()
  package private(set) var orphans = [DriftedOrphanRecord]()
  package private(set) var legacyPruned = [String]()
  private var cursorConflicts: [String] = []
  package var instructionConflicts: [String] { antigravityConflicts + cursorConflicts }
  package private(set) var instructionDecisionLocations: [URL] = []
  package private(set) var needsRetainedArtifactPublication = false
  package var hasDeferredLedgerEvidence: Bool { !nativePrivateWrites.isEmpty }
  private let store: StateStore
  private let roots: [String: URL]
  private let resources: [String: URL]
  private let snapshotRoots: [String: URL]
  private let replace: Bool
  private let cold: Bool
  private var untouched = Set<String>()
  private let selectedAgents: Set<AgentID>?
  private let selectedKinds: Set<DeclaredComponentKind>?
  private let selectedNames: Set<String>
  private let selectedIdentities: Set<String>?
  private let retargetedInstructions: Set<String>
  private var unownedInstructions: [String] = []
  private var unownedSkills: [String] = []
  private var targets: [String: TargetPrecondition] = [:]
  private var writes: [String: FileTransaction.Source] = [:]
  private var archiveDestinations: [String: ArchiveDeploymentAccess] = [:]
  private var deletes = Set<String>()
  private var capsules: [String: URL] = [:]
  private var skillTargets: [String: SkillInstallationTarget] = [:]
  private var skillWritePaths = Set<String>()
  private var skillDeletePaths = Set<String>()
  private var skillContent: [String: (String, [String: Bool])] = [:]
  private var privateWrites:
    [(PreparedPrivateMaterialization, Set<String>, (RuntimeBindingValues) throws -> Data)] = []
  private var nativePrivateWrites:
    [(
      PreparedPrivateMaterialization, Set<String>,
      (RuntimeBindingValues) throws -> PrivateMaterializationResult
    )] = []
  private var privateTrees: [(PreparedPrivateMaterialization, [PrivateTreeEntry])] = []
  private var resourceEvidence: [TargetPrecondition] = []
  private var physicalPaths: [NativeTargetIdentity: String] = [:]
  private var cursorPublications: [HostPluginConfigurationRoute.CursorPublication] = []
  private var staleCursorHostReceipts: Set<String> = []

  package init(
    ledger: ResolvedLedger, previous: ResolvedLedger, artifacts: [ReplayedArtifact],
    resources replayed: ReplayedResources, workspace: URL, store: StateStore, roots: [String: URL],
    replace: Bool,
    changingAccess: Bool,
    kinds: Set<DeclaredComponentKind>? = nil, names: Set<String> = [],
    selectedIdentities: Set<String>? = nil,
    installations: [SkillInstallationTarget] = [], retargetedInstructions: Set<String> = [],
    offlineBaseline: Bool = false, sourcePolicy: EffectiveSourcePolicy = .init(),
    verifyPriorSkillLinks: Bool = false, pinBaseline: ResolvedLedger? = nil, cold: Bool = false,
    prune: Bool = true,
    agents: Set<AgentID>? = nil, lockMissing: Bool = false, legacy: [SkillLinkAudit.Finding] = [],
    priorOrphans: [DriftedOrphanRecord] = []
  ) throws {
    self.ledger = ledger
    self.store = store
    self.roots = roots
    let resources = replayed.files
    self.resources = resources
    snapshotRoots = replayed.snapshotRoots
    self.replace = replace
    if ledger.sources.values.contains(where: { $0.archive != nil }) {
      try SourceCache(store: store).requireArchivePublicationAccess()
    }
    for target in installations { skillTargets[target.url.path] = target }
    self.cold = cold
    selectedAgents = agents
    selectedKinds = kinds
    selectedNames = names
    self.selectedIdentities = selectedIdentities
    self.retargetedInstructions = retargetedInstructions
    for (id, file) in resources where ledger.resources[id]?.kind != .liveEdit {
      if let resource = ledger.resources[id], resource.kind == .git,
        try file.standardizedFileURL == resourceDestination(id).standardizedFileURL
      {
        continue
      }
      resourceEvidence.append(try TargetPrecondition(file))
    }
    func selected(_ deployment: LedgerDeployment, in ledger: ResolvedLedger) throws -> Bool {
      if let agents, !deployment.recipients.isEmpty, agents.isDisjoint(with: deployment.recipients)
      {
        return false
      }
      return try deployment.owners.contains { try isSelected($0, in: ledger) }
    }
    var retainedArtifactEvidence: [String: TargetPrecondition] = [:]
    for (id, source) in resources where ledger.resources[id]?.kind != .liveEdit {
      let resource = ledger.resources[id]!
      let destination = try resourceDestination(id)
      if resource.kind == .artifact && resource.location != nil {
        if retainedArtifactEvidence[destination.path] == nil {
          let input = try TargetPrecondition(destination)
          retainedArtifactEvidence[destination.path] = input
          resourceEvidence.append(input)
        }
      } else if resource.kind != .archive, resource.kind != .git,
        FileManager.default.fileExists(atPath: destination.path)
      {
        resourceEvidence.append(try TargetPrecondition(destination))
      }
      if resource.kind == .embedded || (resource.kind == .artifact && resource.location == nil) {
        let capsule = workspace.appendingPathComponent(
          "capsule-" + FileHash.sha256Hex(data: Data(id.utf8)))
        try FileSystem.createDirectory(at: capsule)
        if resource.support.isEmpty {
          try FileManager.default.copyItem(
            at: source, to: capsule.appendingPathComponent("payload"))
        } else {
          guard let sourceRoot = snapshotRoots[id] else {
            throw CoreError.invalidState("missing retained resource snapshot root")
          }
          let captured = try LedgerResources.capture(
            source, embed: true, limits: .standard, sourceRoot: sourceRoot)
          guard captured.hash == resource.hash else {
            throw CoreError.invalidState("retention input changed")
          }
          var embedded = resource
          embedded.kind = .embedded
          embedded.entries = captured.entries
          embedded.support = captured.support
          try LedgerResources.materialize(embedded, objects: captured.objects, at: capsule)
        }
        capsules[id] = capsule
        resourceEvidence.append(try TargetPrecondition(capsule))
      }
    }
    func nativeOutput(_ lowering: LockedLowering) -> Bool {
      lowering.format.hasSuffix("-components@1") || lowering.format.hasSuffix("-generated-plugin@1")
    }
    let oldNative = previous.lowerings.filter(nativeOutput)
    let wantedKeys = try Set(
      ledger.lowerings.filter(nativeOutput).map {
        try CheckoutReconciler.key($0, in: ledger, roots: roots)
      })
    let retired = try oldNative.filter {
      try !wantedKeys.contains(CheckoutReconciler.key($0, in: previous, roots: roots))
    }
    if lockMissing && !previous.deployments.isEmpty {
      for deployment in previous.deployments
      where deployment.route != "agents/skill@1"
        && !InstructionLocations.isInstructionFormat(deployment.route)
      {
        let path = try installationURL(deployment)
        if try TargetPrecondition(path).exists {
          throw CoreError.invalidState("restore agents.resolved before reconciling installed files")
        }
      }
    }
    let candidate = ledger
    let deployedBaseline = previous
    try LedgerReplay.withPriorOutputs(
      previous, store: store, roots: roots, lowerings: Set(oldNative.map(\.id)),
      retired: Set(retired.map(\.id)),
      offline: offlineBaseline, sourcePolicy: sourcePolicy
    ) { oldArtifacts, missing in
      priorArtifacts = Dictionary(uniqueKeysWithValues: oldArtifacts.map { ($0.name, $0) })
      var previous = deployedBaseline
      if !missing.isEmpty {
        for lowering in previous.lowerings where missing.contains(lowering.id) {
          for deployment in previous.deployments where lowering.deployments.contains(deployment.id)
          {
            let path = try installationURL(deployment).path
            let capture = try TargetPrecondition(URL(fileURLWithPath: path))
            targets[path] = capture
            fingerprints.append(try capture.displayEvidence(includeContent: false))
            if capture.exists {
              orphan(
                deployment, path: path, previous: previous, reason: "prior source is unavailable")
            }
          }
        }
        previous = try CheckoutReconciler.slice(
          previous, lowerings: Set(previous.lowerings.map(\.id)).subtracting(missing))
      }
      let filtered = kinds != nil || !names.isEmpty || selectedIdentities != nil || agents != nil
      let (effective, retainedArtifacts) = try CheckoutReconciler.effective(
        candidate, previous: previous,
        pin: pinBaseline ?? previous, roots: roots, priorArtifacts: priorArtifacts,
        filtered: filtered,
        prune: prune, agents: agents, selected: { try isSelected($0, in: $1) })
      self.ledger = effective
      if !prune {
        let wanted = Set(candidate.lowerings.flatMap(\.inputs))
        let pinned = Set((pinBaseline ?? previous).lowerings.flatMap(\.inputs))
        untouched = Set(effective.lowerings.flatMap(\.inputs)).subtracting(wanted).subtracting(
          pinned)
      }
      let ledger = effective
      let rendered = Set(ledger.lowerings.flatMap(\.artifacts).map(\.name))
      var artifacts = Dictionary(
        uniqueKeysWithValues: artifacts.filter { rendered.contains($0.name) }.map { ($0.name, $0) })
      for artifact in retainedArtifacts { artifacts[artifact.name] = artifact }
      if !missing.isEmpty {
        appliedArtifacts = artifacts.filter { $0.value.values != nil }
      }
      for link in legacy where link.isPrunable {
        let path = link.url.path
        guard let target = skillTargets[path], target.url == link.url, link.evidence.isSymbolicLink
        else {
          throw CoreError.invalidState("legacy skill installation was not admitted")
        }
        targets[path] = try link.evidence.capturingPublicationAccess()
        fingerprints.append(try link.evidence.displayEvidence(includeContent: true))
        deletes.insert(path)
        skillDeletePaths.insert(path)
        legacyPruned.append(path)
      }
      for record in priorOrphans {
        if let d = try previous.deployments.first(where: { deployment in
          try installationURL(deployment).path == record.path
            && deployment.owners.contains {
              previous.components[$0]?.name == record.name
                && previous.components[$0]?.kind == record.component
            }
        }), try !selected(d, in: previous) {
          orphans.append(record)
        }
      }
      let affectedPaths = try Set(
        previous.deployments.filter { try selected($0, in: previous) }.map {
          try installationURL($0).path
        }
          + ledger.deployments.filter { try selected($0, in: ledger) }.map {
            try installationURL($0).path
          })
      let previousByPath = try Dictionary(
        grouping: previous.deployments.filter {
          try affectedPaths.contains(installationURL($0).path)
        }
      ) { try installationURL($0).path }
      var byPath = try Dictionary(
        grouping: ledger.deployments.filter { try affectedPaths.contains(installationURL($0).path) }
      ) { try installationURL($0).path }
      var native: [String: [(LockedLowering, NativeMCPContribution, MaterializationTarget)]] = [:]
      for lowering in ledger.lowerings
      where lowering.format.hasSuffix("-mcp@1") {
        let contribution = try MCPLayoutV1.contribution(lowering, ledger: ledger)
        let route = try DeploymentConstruction.physicalRoute(
          DeploymentConstruction.route(contribution), ledger: previous, store: store)
        let target = try store.nativeTarget(for: route)
        native[try physicalPath(route), default: []].append((lowering, contribution, target))
      }
      // Removed native regions still participate in the same physical aggregation.
      for lowering in previous.lowerings
      where lowering.format.hasSuffix("-mcp@1") {
        let c = try MCPLayoutV1.contribution(lowering, ledger: previous)
        let path = try physicalPath(
          DeploymentConstruction.physicalRoute(
            DeploymentConstruction.route(c), ledger: previous, store: store))
        if native[path] == nil { native[path] = [] }
      }
      let currentComponents = try componentOutputs(ledger, artifacts: artifacts, routing: previous)
      let oldComponents = try componentOutputs(
        previous,
        artifacts: priorArtifacts,
        routing: previous)
      let generatedPaths = try prepareGeneratedPlugins(
        previous: previous, next: generatedEntries(ledger, artifacts),
        old: generatedEntries(previous, priorArtifacts),
        workspace: workspace, changingAccess: changingAccess)
      guard
        generatedPaths.isDisjoint(
          with: Set(currentComponents.keys).union(oldComponents.keys).union(native.keys))
      else {
        throw CoreError.invalidState("generated native container overlaps another native target")
      }
      for path in generatedPaths {
        native[path] = []
        byPath.removeValue(forKey: path)
      }
      for path in Set(native.keys).union(currentComponents.keys).union(oldComponents.keys)
        .subtracting(generatedPaths).sorted()
      {
        let next = currentComponents[path] ?? []
        let old = oldComponents[path] ?? []
        let entries = next + old
        do {
          if let first = entries.first {
            switch first.output.content {
            case .file, .nativePlugin, .generatedLSPPlugin:
              guard native[path] == nil else {
                throw CoreError.invalidState("whole native object overlaps a shared document")
              }
              if try entries.contains(where: {
                try isSelected(
                  $0.contribution.component,
                  in: ledger.components[$0.contribution.component] == nil ? previous : ledger,
                  recipients: $0.contribution.recipients)
              }) {
                try prepareWholeNative(
                  path: path, next: next, old: old, previous: previous,
                  artifacts: artifacts, workspace: workspace, changingAccess: changingAccess)
              } else {
                for entry in next {
                  let privatePlan =
                    try store.materializationReceipt(for: entry.target) == nil
                    ? nil : store.preparePrivateMaterialization(entry.target)
                  try record(
                    entry, previous: previous, changed: false,
                    readers: Array(
                      Set(
                        entry.contribution.knownReaders
                          + DeploymentConstruction.route(
                            entry.output, request: entry.contribution.request
                          )
                          .knownReaders)
                    ).sorted { $0.rawValue < $1.rawValue },
                    privatePlan: privatePlan, ownership: .generated)
                }
              }
            case .ignore:
              guard native[path] == nil else {
                throw CoreError.invalidState("ignore block overlaps a structured document")
              }
              if try entries.contains(where: {
                try isSelected(
                  $0.contribution.component,
                  in: ledger.components[$0.contribution.component] == nil ? previous : ledger,
                  recipients: $0.contribution.recipients)
              }) {
                try prepareIgnore(path: path, next: next, old: old, previous: previous)
              } else {
                for entry in next {
                  try record(
                    entry, previous: previous, changed: false,
                    readers: entry.contribution.knownReaders)
                }
              }
            default:
              try prepareNative(
                path: path, contributions: native[path] ?? [], previous: previous,
                changingAccess: changingAccess, components: next, oldComponents: old)
            }
          } else {
            try prepareNative(
              path: path, contributions: native[path] ?? [], previous: previous,
              changingAccess: changingAccess)
          }
        } catch {
          guard next.isEmpty, (native[path] ?? []).isEmpty, writes[path] == nil,
            !deletes.contains(path),
            let retired = previousByPath[path], !retired.isEmpty
          else { throw error }
          let capture = try targets[path] ?? TargetPrecondition(URL(fileURLWithPath: path))
          guard capture.exists else { throw error }
          targets[path] = capture
          fingerprints.append(try capture.displayEvidence(includeContent: false))
          for deployment in retired { orphan(deployment, path: path, previous: previous) }
        }
        native[path] = native[path] ?? []
        byPath.removeValue(forKey: path)
      }
      try prepareFiles(
        byPath: byPath, previousByPath: previousByPath, native: Set(native.keys),
        candidate: candidate, previous: previous, artifacts: artifacts,
        retainedArtifactEvidence: retainedArtifactEvidence,
        verifyPriorSkillLinks: verifyPriorSkillLinks,
        lockMissing: lockMissing)
    }
    orphans = Array(Set(orphans)).sorted {
      ($0.path, $0.component, $0.name, $0.region ?? "") < (
        $1.path, $1.component, $1.name, $1.region ?? ""
      )
    }
    try validate()
  }

  private func prepareFiles(
    byPath: [String: [LedgerDeployment]], previousByPath: [String: [LedgerDeployment]],
    native: Set<String>, candidate: ResolvedLedger, previous: ResolvedLedger,
    artifacts: [String: ReplayedArtifact], retainedArtifactEvidence: [String: TargetPrecondition],
    verifyPriorSkillLinks: Bool, lockMissing: Bool
  ) throws {
    for path in Set(byPath.keys).union(previousByPath.keys).sorted() where !native.contains(path) {
      let url = URL(fileURLWithPath: path)
      let capture = try TargetPrecondition(url).capturingPublicationAccess()
      targets[path] = capture
      let old = previousByPath[path] ?? []
      let next = byPath[path] ?? []
      if !next.isEmpty,
        !candidate.deployments.contains(where: {
          (try? installationURL($0).path) == path
        })
      {
        continue
      }
      if verifyPriorSkillLinks, capture.exists,
        let prior = old.first(where: { $0.route == "agents/skill@1" }),
        let lowering = previous.lowerings.first(where: { $0.deployments.contains(prior.id) }),
        lowering.layout.object?["mode"]?.text == InstallMode.link.rawValue,
        let resource = lowering.resources.first,
        try !PathSafety.matchesSymbolicLink(
          at: url, destination: resourceDestination(resource, in: previous))
      {
        unownedSkills.append("recorded marketplace skill link changed at \(path)")
        continue
      }
      let sharedImport = (old + next).contains { $0.ownership == .importBlock }
      fingerprints.append(try capture.displayEvidence(includeContent: !sharedImport))
      if sharedImport && !next.isEmpty {
        let observed = try InstructionTargets.ownedImportBytes(
          TargetPrecondition.readingFile(url).bytes)
        fingerprints.append(try ResolvedLedgerCodec.digest([path: observed]))
      }
      if next.isEmpty {
        guard let deployment = old.first else { continue }
        if deployment.route == "agents/skill@1" {
          if capture.exists {
            guard
              try old.allSatisfy({ item in
                try SkillLifecycle.ownsSkill(
                  item, in: previous, evidence: capture, store: store, roots: roots)
              })
            else {
              for item in old { orphan(item, path: path, previous: previous) }
              continue
            }
            deletes.insert(path)
            skillDeletePaths.insert(path)
          }
          changes.append(
            .init(
              deployment: deployment, url: url, before: nil, after: nil,
              changed: capture.exists, native: false, retired: true))
        } else {
          if capture.isDirectory || capture.isSymbolicLink {
            orphan(deployment, path: path, previous: previous)
            continue
          }
          let before = try TargetPrecondition.readingFile(url).bytes
          let after: Data?
          do {
            after = try InstructionCompatibility.obsolete(deployment, before: before)
            if let before, before == after {
              if deployment.ownership == .importBlock,
                try InstructionTargets.ownedImportBytes(before) == nil
              {
                continue
              }
              orphan(deployment, path: path, previous: previous)
              changes.append(
                .init(
                  deployment: deployment, url: url, before: before, after: before,
                  changed: false, native: false, retired: true))
              continue
            }
          } catch {
            orphan(deployment, path: path, previous: previous)
            continue
          }
          if before != after {
            if let after { writes[path] = .data(after) } else { deletes.insert(path) }
          }
          changes.append(
            .init(
              deployment: deployment, url: url, before: before, after: after,
              changed: before != after, native: false, retired: true,
              instructionForeign: InstructionLocations.Rule(rawValue: deployment.route) == nil
                ? nil : false))
        }
        continue
      }
      let entries = try next.map {
        deployment -> (LedgerDeployment, ReplayedArtifact, LockedLowering) in
        guard
          let lowering = ledger.lowerings.first(where: { $0.deployments.contains(deployment.id) }),
          let name = lowering.artifacts.first?.name, let artifact = artifacts[name]
        else { throw CoreError.invalidState("deployment has no rendered artifact") }
        return (deployment, artifact, lowering)
      }
      let first = entries[0]
      guard
        try entries.allSatisfy({
          try $0.1.digest(limits: .standard).hash == first.1.digest(limits: .standard).hash
            && $0.1.kind == first.1.kind
            && $0.2.layout.object?["mode"] == first.2.layout.object?["mode"]
        })
      else {
        throw CoreError.invalidState("incompatible contributions share a physical target")
      }
      let deployment = first.0
      let artifact = first.1
      let archive = next.contains { output in
        ledger.lowerings.contains {
          $0.deployments.contains(output.id)
            && $0.resources.contains(where: { ledger.resources[$0]?.kind == .archive })
        }
      }
      if archive {
        let access = try ArchiveDeploymentAccess(at: url)
        archiveDestinations[path] = access
        if let members = try access.memberAccessFingerprint() { fingerprints.append(members) }
      }
      if deployment.route == "agents/skill@1" {
        if let prior = old.first,
          previous.components[prior.owners[0]]?.payload.object?["mode"]?.text != "edit",
          let resolved = PathSafety.realPath(url.path), resolved != url.path,
          try !prior.owners.contains(where: { owner in
            try (previous.components[owner]?.resources ?? []).contains { id in
              guard previous.resources[id]?.kind == .git else { return false }
              let destination = try resourceDestination(id, in: previous)
              return PathSafety.realPath(destination.path)?.utf8.elementsEqual(resolved.utf8)
                == true
            }
          })
        {
          resourceEvidence.append(try TargetPrecondition(URL(fileURLWithPath: resolved)))
        }
        if old.isEmpty || lockMissing, FileManager.default.fileExists(atPath: path) {
          unownedSkills.append(
            "skill '\(ledger.components[deployment.owners[0]]!.name)' in \(store.scope.rawValue) scope has unmanaged content at \(path); move or remove it first"
          )
        }
        let mode = first.2.layout.object?["mode"]?.text ?? "copy"
        let source: FileTransaction.Source
        var liveDirectory: URL?
        if let id = first.2.resources.first, let resource = ledger.resources[id],
          resource.kind == .liveEdit
        {
          let edit = try LedgerResources.liveEditSource(resource, ledger: ledger, roots: roots)
          source = .link(edit.authored)
          liveDirectory = edit.directory
        } else if mode == InstallMode.link.rawValue {
          source = .link(try resourceDestination(first.2.resources[0]))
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
              needsRetainedArtifactPublication = true
            }
          }
          if let destinationEvidence = retainedArtifactEvidence[destination.path] {
            if !destinationEvidence.exists { needsRetainedArtifactPublication = true }
            fingerprints.append(try destinationEvidence.displayEvidence(includeContent: false))
          }
        case .copy(let tree):
          let hash = try FileHash.folderHash(tree)
          let flags = try FileHash.executableFlags(tree)
          let type =
            try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
          changed =
            type != .typeDirectory || (try? FileHash.folderHash(url)) != hash
            || (try? FileHash.executableFlags(url)) != flags
        default: changed = true
        }
        if let tree = artifact.tree, let id = first.2.resources.first,
          let resource = ledger.resources[id]
        {
          skillContent[path] = (resource.hash, try FileHash.executableFlags(tree))
        }
        if changed {
          writes[path] = liveDirectory.map(FileTransaction.Source.link) ?? source
          skillWritePaths.insert(path)
        }
        changes.append(
          .init(
            deployment: deployment, url: url, before: nil, after: nil,
            changed: changed, native: false,
            afterLink: { if case .link(let url) = source { url } else { nil } }()))
      } else if let rule = InstructionLocations.Rule(rawValue: deployment.route) {
        guard let bytes = artifact.bytes else {
          throw CoreError.invalidState("missing rendered \(rule.agent.displayName) rule")
        }
        let evidence = try prepareRule(
          rule, deployment: deployment, at: url, bytes: bytes,
          previouslyManaged: !lockMissing && !old.isEmpty)
        if rule == .antigravity {
          try prepareMemexMigration(deployment, lowering: first.2, ruleEvidence: evidence)
        }
      } else {
        let before = try TargetPrecondition.readingFile(url).bytes
        var after = artifact.bytes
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
        } else if let before, before != after, !Instructions.isOwned(before), !replace {
          unownedInstructions.append(InstructionLocations.key(for: url, store: store))
        }
        if before != after {
          if let after { writes[path] = .data(after) } else { deletes.insert(path) }
        }
        changes.append(
          .init(
            deployment: deployment, url: url, before: before, after: after,
            changed: before != after, native: false))
      }
    }
  }

  private func orphan(
    _ deployment: LedgerDeployment, path: String, previous: ResolvedLedger,
    reason: String = "installed content differs from the applied version", region: String? = nil
  ) {
    orphanIDs.insert(deployment.id)
    for owner in deployment.owners {
      guard let component = previous.components[owner] else { continue }
      let kind: DriftedOrphanRecord.Kind =
        deployment.route == "agents/skill@1"
        ? .skill
        : deployment.ownership == .generated ? .wholeFile : .region
      orphans.append(
        .init(
          path: path, kind: kind, component: component.kind, name: component.name,
          reason: reason,
          region: kind == .region ? region ?? deployment.importReference ?? component.name : nil))
    }
  }

  package func checkoutState(previous: ResolvedLedger) throws -> CheckoutState {
    var applied = ledger
    if !orphanIDs.isEmpty {
      let retained = try CheckoutReconciler.slice(
        previous,
        lowerings: Set(
          previous.lowerings.filter {
            !orphanIDs.isDisjoint(with: $0.deployments)
          }.map(\.id)), includeMarketplace: false)
      applied = try CheckoutReconciler.merge(
        retained, into: applied, priorArtifacts: priorArtifacts, currentArtifacts: appliedArtifacts
      ).0
    }
    try applied.retainReachableContentObjects()
    let state = CheckoutState(appliedLedger: applied, driftedOrphans: orphans)
    try state.validate()
    return state
  }

  private func prepareRule(
    _ rule: InstructionLocations.Rule, deployment: LedgerDeployment, at url: URL, bytes: Data,
    previouslyManaged: Bool
  ) throws -> TargetPrecondition {
    let current = try TargetPrecondition.readingFile(url)
    let evidence = try current.evidence.capturingPublicationAccess()
    let agent = rule.agent.displayName
    guard targets[url.path]?.sameGeneration(as: evidence) == true else {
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
      case .antigravity: antigravityConflicts.append(conflict)
      case .cursor: cursorConflicts.append(conflict)
      }
    } else if current.bytes != bytes {
      writes[url.path] = .data(bytes)
    }
    changes.append(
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
      let leaf = AntigravityRuleV1.legacyLeaf(path: unit.path), let file = resources[unitID]
    else { return }
    let legacy = try InstructionLocations.Rule.antigravity.file(leaf, store: store, legacy: true)
    instructionDecisionLocations.append(legacy)
    let installed = try TargetPrecondition.readingFile(legacy)
    let legacyEvidence = try installed.evidence.capturingPublicationAccess()
    fingerprints.append(try ruleEvidence.generationEvidence())
    fingerprints.append(try legacyEvidence.displayEvidence(includeContent: true))
    fingerprints.append(try legacyEvidence.generationEvidence())
    if targets.updateValue(legacyEvidence, forKey: legacy.path) != nil, installed.bytes != nil {
      antigravityConflicts.append(
        "Multiple selected rules claim the same Memex file: " + legacy.path)
      return
    }
    guard let installedBytes = installed.bytes else { return }
    guard let revision = ledger.sources[unit.source]?.revision, SourceCache.isObjectID(revision),
      try AntigravityRuleV1.legacyBytes(
        unit: FileSystem.read(at: file), path: unit.path, revision: revision) == installedBytes
    else {
      antigravityConflicts.append(
        "Memex rule differs from the selected source path, revision or bytes: " + legacy.path)
      return
    }
    deletes.insert(legacy.path)
    changes.append(
      .init(
        deployment: deployment, url: legacy, before: installedBytes, after: nil,
        changed: true, native: false, instructionForeign: false))
  }

  private func resourceDestination(_ id: String, in selected: ResolvedLedger? = nil) throws -> URL {
    try (selected ?? ledger).resourceDestination(id, store: store, roots: roots)
  }

  private func installationURL(_ deployment: LedgerDeployment) throws -> URL {
    if let rule = InstructionLocations.Rule(rawValue: deployment.route) {
      guard deployment.target.root == rule.root(in: store.scope) else {
        throw CoreError.invalidState("\(rule.agent.displayName) rule belongs to another scope")
      }
      return try rule.file(deployment.target.path, store: store)
    }
    guard deployment.route == "agents/skill@1" else {
      return InstructionLocations.physical(try deployment.target.resolve(roots: roots))
    }
    guard let agent = deployment.recipients.first, let root = deployment.target.root else {
      throw CoreError.invalidState("missing skill recipient")
    }
    let target = try store.skillInstallationTarget(
      for: agent, named: deployment.target.path, root: root)
    guard let admitted = skillTargets[target.url.path] else {
      throw CoreError.invalidState("skill installation was not admitted")
    }
    return admitted.url
  }

  private func physicalPath(_ requested: NativeTargetRoute) throws -> String {
    let route = try DeploymentConstruction.physicalRoute(requested, ledger: ledger, store: store)
    let target = try store.nativeTarget(for: route)
    guard let identity = try store.nativeTargetIdentity(for: route) else { return target.url.path }
    if let path = physicalPaths[identity] {
      if path != target.url.path { resourceEvidence.append(try TargetPrecondition(target.url)) }
      return path
    }
    physicalPaths[identity] = target.url.path
    return target.url.path
  }

  private func isSelected(_ id: String, in selected: ResolvedLedger, recipients: [AgentID] = [])
    throws -> Bool
  {
    if let selectedAgents, !recipients.isEmpty && selectedAgents.isDisjoint(with: recipients) {
      return false
    }
    guard !untouched.contains(id), let c = selected.components[id] else { return false }
    if try retargetedInstructions.contains(
      LedgerImpact.identity(c, ledger: selected, roots: roots))
    {
      return true
    }
    if let selectedIdentities {
      return try selectedIdentities.contains(
        LedgerImpact.identity(c, ledger: selected, roots: roots))
    }
    return (selectedKinds?.contains(DeclaredComponentKind(rawValue: c.kind)!) ?? true)
      && (selectedNames.isEmpty
        || selectedNames.contains(c.kind == "skills" ? PathSafety.sanitizeName(c.name) : c.name))
  }

  private struct ComponentOutputEntry {
    let lowering: LockedLowering
    let contribution: NativeComponentContribution
    let output: NativeComponentOutput
    let target: MaterializationTarget
    let index: Int
    var id: String { lowering.id + ":" + String(index) }
  }

  private func componentOutputs(
    _ selected: ResolvedLedger, artifacts: [String: ReplayedArtifact], routing: ResolvedLedger
  ) throws -> [String: [ComponentOutputEntry]] {
    var result: [String: [ComponentOutputEntry]] = [:]
    for lowering in selected.lowerings where lowering.format.hasSuffix("-components@1") {
      let contribution = try NativeComponentLayoutsV1.contribution(
        lowering, ledger: selected,
        artifacts: try lowering.artifacts.map { digest in
          guard let artifact = artifacts[digest.name] else {
            throw CoreError.invalidState("missing sealed native output")
          }
          return artifact
        }, limits: .standard)
      for (index, output) in contribution.outputs.enumerated() {
        let route = try DeploymentConstruction.physicalRoute(
          DeploymentConstruction.route(output, request: contribution.request),
          ledger: selected.deployments.contains(where: { $0.route.hasPrefix("agents/opencode-") })
            ? selected : routing, store: store)
        let target = try store.nativeTarget(for: route)
        result[try physicalPath(route), default: []].append(
          .init(
            lowering: lowering, contribution: contribution,
            output: output, target: target, index: index))
      }
    }
    return result
  }

  private func location(_ target: MaterializationTarget) -> LedgerLocation {
    let parts = target.path.split(separator: "/", maxSplits: 1)
    return .init(kind: .registered, root: String(parts[0]), path: String(parts[1]))
  }

  private func record(
    _ entry: ComponentOutputEntry, previous: ResolvedLedger, changed: Bool,
    readers: [AgentID], privatePlan: PreparedPrivateMaterialization? = nil,
    bindings: [String] = [], ownership: LedgerDeployment.Ownership = .ownedValues
  ) throws {
    let identity = try LedgerImpact.identity(
      ledger.components[entry.contribution.component]!, ledger: ledger, roots: roots)
    let oldComponent = try previous.components.values.first {
      try LedgerImpact.identity($0, ledger: previous, roots: roots) == identity
    }
    let deployment = LedgerDeployment(
      id: entry.id, target: location(entry.target), route: entry.lowering.format,
      owners: [entry.contribution.component], recipients: entry.contribution.recipients,
      ownership: ownership, expectedHash: entry.lowering.artifacts[0].hash,
      created: previous.deployments.first {
        $0.route == entry.lowering.format
          && (try? $0.target.resolve(roots: roots).path) == entry.target.url.path
      }?.created ?? !FileManager.default.fileExists(atPath: entry.target.url.path))
    ledger.deployments.removeAll { $0.id == entry.id }
    ledger.deployments.append(deployment)
    if let i = ledger.lowerings.firstIndex(where: { $0.id == entry.lowering.id }) {
      if !ledger.lowerings[i].deployments.contains(entry.id) {
        ledger.lowerings[i].deployments.append(entry.id)
      }
    }
    changes.append(
      .init(
        deployment: deployment, url: entry.target.url, before: nil, after: nil,
        changed: changed, native: true, accessChange: privatePlan?.accessChange,
        effectiveReaders: readers,
        privateMaterialization: privatePlan != nil, requiredBindings: bindings,
        memberAccessChanges: privatePlan?.memberAccessChanges ?? [],
        symbolicBefore: oldComponent?.payload,
        symbolicAfter: ledger.components[entry.contribution.component]?.payload))
  }

  private func componentValue(
    _ value: NativeComponentValue, values: RuntimeBindingValues?,
    selected: ResolvedLedger
  ) throws -> NativeValue {
    try Self.componentValue(value, values: values, selected: selected, store: store, roots: roots)
  }

  private static func componentValue(
    _ value: NativeComponentValue, values: RuntimeBindingValues?,
    selected: ResolvedLedger, store: StateStore, roots: [String: URL], symbolicVariant: Int = 0
  ) throws -> NativeValue {
    var environment = store.environment
    var symbolic: [String: Data] = [:]
    if values == nil {
      // Preview converts the typed program without reading runtime values.
      for placement in value.bindings {
        switch placement.binding {
        case .secret(let name):
          symbolic[name] = Data(
            ("agents-symbolic-secret-" + String(symbolicVariant) + "-"
              + FileHash.sha256Hex(data: Data(name.utf8))).utf8)
        case .environment(let name):
          environment.environment[name] =
            "agents-symbolic-environment-" + String(symbolicVariant) + "-"
            + FileHash.sha256Hex(data: Data(name.utf8))
        case .literal: break
        }
      }
    }
    let paths = try selected.resources.keys.reduce(into: [String: String]()) {
      $0[$1] = try selected.resourceDestination($1, store: store, roots: roots).path
    }
    return try value.stagedValue(
      bindings: values ?? RuntimeBindingValues(symbolic), environment: environment,
      resourcePaths: paths,
      budget: NativeDocumentBudget(
        limits: .init(
          storage: LedgerLimits.standard.resourceBytes,
          work: LedgerLimits.standard.encodedBytes, nodes: LedgerLimits.standard.nodes,
          depth: LedgerLimits.standard.depth, uninterruptedBytes: LedgerLimits.standard.keyBytes)),
      codexCommandShell: .posix, cursorCommandShell: .posix)
  }

  private static func generatedManifestMatches(
    _ manifest: NativeComponentValue, observed: NativeValue?, selected: ResolvedLedger,
    privateGeneration: Bool, store: StateStore, roots: [String: URL]
  ) throws -> Bool {
    guard let observed else { return false }
    let first = try Self.componentValue(
      manifest, values: nil, selected: selected, store: store, roots: roots)
    guard privateGeneration, !manifest.bindings.isEmpty else { return observed == first }
    let second = try Self.componentValue(
      manifest, values: nil, selected: selected, store: store, roots: roots, symbolicVariant: 1)
    // F determines the native positions. Only leaves changed by its binding conversion vary.
    func matches(_ actual: NativeValue, _ a: NativeValue, _ b: NativeValue) -> Bool {
      if a == b { return actual == a }
      switch (actual, a, b) {
      case (.string, .string, .string): return true
      case (.object(let actual), .object(let a), .object(let b)):
        guard Set(actual.keys) == Set(a.keys), Set(a.keys) == Set(b.keys) else { return false }
        return a.allSatisfy { matches(actual[$0.key]!, $0.value, b[$0.key]!) }
      case (.array(let actual), .array(let a), .array(let b)):
        guard actual.count == a.count, a.count == b.count else { return false }
        return a.indices.allSatisfy { matches(actual[$0], a[$0], b[$0]) }
      default: return false
      }
    }
    return matches(observed, first, second)
  }

  private func generatedManifestBytes(
    _ manifest: NativeComponentValue, values: RuntimeBindingValues?
  ) throws -> Data {
    try Self.generatedManifestBytes(
      manifest, values: values, selected: ledger, store: store, roots: roots)
  }

  /// Renders a selected symbolic value with the native JSON serializer, without physical input.
  package static func configurationPreview(_ value: NativeValue) throws -> String {
    func document(_ bytes: Data) throws -> NativeDocument {
      try NativeDocument(
        bytes: bytes, format: .json,
        budget: NativeDocumentBudget(
          limits: .init(
            storage: LedgerLimits.standard.resourceBytes, work: LedgerLimits.standard.encodedBytes,
            nodes: LedgerLimits.standard.nodes, depth: LedgerLimits.standard.depth,
            uninterruptedBytes: LedgerLimits.standard.keyBytes)))
    }
    let region = NativeRegion(keys: ["selected"])
    let bytes = try document(Data("{}".utf8)).prepare([
      .put(region: region, expected: .absent, value: value)
    ]).bytes
    guard let range = try document(bytes).read(region)?.valueRange else {
      throw CoreError.invalidState("selected configuration has no rendered range")
    }
    return String(decoding: bytes.subdata(in: range), as: UTF8.self)
  }

  private static func generatedManifestBytes(
    _ manifest: NativeComponentValue, values: RuntimeBindingValues?,
    selected: ResolvedLedger, store: StateStore, roots: [String: URL]
  ) throws -> Data {
    guard
      case .object(let fields) = try componentValue(
        manifest, values: values, selected: selected, store: store, roots: roots)
    else { throw CoreError.invalidState("generated native manifest must be an object") }
    let document = try NativeDocument(
      bytes: Data("{}".utf8), format: .json,
      budget: NativeDocumentBudget(
        limits: .init(
          storage: LedgerLimits.standard.resourceBytes, work: LedgerLimits.standard.encodedBytes,
          nodes: LedgerLimits.standard.nodes, depth: LedgerLimits.standard.depth,
          uninterruptedBytes: LedgerLimits.standard.keyBytes)))
    return try document.prepare(
      fields.keys.sorted().map {
        .put(region: .init(keys: [$0]), expected: .absent, value: fields[$0]!)
      }
    ).bytes
  }

  private func prepareWholeNative(
    path: String, next: [ComponentOutputEntry], old: [ComponentOutputEntry],
    previous: ResolvedLedger, artifacts: [String: ReplayedArtifact], workspace: URL,
    changingAccess: Bool
  ) throws {
    guard let target = (next.first ?? old.first)?.target else { return }
    let capture = try TargetPrecondition(target.url).capturingPublicationAccess()
    var cursor: HostPluginConfigurationRoute.CursorPublication?
    var ownsCursor = false
    if (next.first ?? old.first)?.output.route == .cursorLocalPlugin {
      var source: URL?
      if let entry = next.first, case .nativePlugin(_, let id, _) = entry.output.content,
        let resource = ledger.resources[id], resource.kind == .embedded,
        let origin = ledger.sources[resource.source]?.location
      {
        source = try origin.appendingAuthoredPath(resource.path).resolve(roots: roots)
      }
      (cursor, ownsCursor) = try HostPluginConfigurationRoute.cursorPublication(
        for: target, source: source, capture: capture, retiring: next.isEmpty, store: store)
      if capture.exists, !ownsCursor, let entry = old.first,
        previous.components[entry.contribution.component]?.payload.object?["mode"]?.text == "host"
      {
        throw CoreError.unsupported(
          "Missing Cursor ownership receipt for '\(target.url.lastPathComponent)'.")
      }
    }
    targets[path] = capture
    fingerprints.append(try capture.displayEvidence(includeContent: false))
    var physicalReaders = Set((next + old).flatMap { $0.contribution.knownReaders })
    for entry in next + old {
      physicalReaders.formUnion(
        try DeploymentConstruction.route(entry.output, request: entry.contribution.request)
          .knownReaders)
    }
    let readers = physicalReaders.sorted { $0.rawValue < $1.rawValue }
    guard next.count <= 1, old.count <= 1 else {
      throw CoreError.invalidState("conflicting native whole-object owners")
    }
    let hasBindings: Bool = next.contains {
      if case .generatedLSPPlugin(_, _, let manifest) = $0.output.content {
        return !manifest.bindings.isEmpty
      }
      return false
    }
    let hadBindings: Bool = old.contains {
      if case .generatedLSPPlugin(_, _, let manifest) = $0.output.content {
        return !manifest.bindings.isEmpty
      }
      return false
    }
    let receipt = try store.materializationReceipt(for: target)
    let privatePlan =
      try hasBindings || hadBindings || receipt != nil
      ? store.preparePrivateMaterialization(
        target, changingAccess: changingAccess,
        requiringReceiptForExistingTarget: hadBindings) : nil
    if let privatePlan {
      struct MemberAccess: Encodable {
        let path: String
        let before: String
        let afterOwner: UInt32
        let afterMode: UInt32
      }
      fingerprints.append(
        try ResolvedLedgerCodec.digest(
          privatePlan.memberAccessChanges.map {
            let file = try PathSafety.resolvedChild(base: target.url, subpath: $0.path)
            return MemberAccess(
              path: $0.path,
              before: try TargetPrecondition(file).displayEvidence(includeContent: false),
              afterOwner: $0.owner, afterMode: $0.mode)
          }))
    }
    func bindingNames(_ entry: ComponentOutputEntry) -> Set<String> {
      guard case .generatedLSPPlugin(_, _, let manifest) = entry.output.content else { return [] }
      return Set(
        manifest.bindings.compactMap {
          if case .secret(let name) = $0.binding { return name }
          return nil
        })
    }
    func source(_ entry: ComponentOutputEntry) throws -> FileTransaction.Source {
      switch entry.output.content {
      case .file(_, let bytes): return .data(bytes)
      case .nativePlugin(_, let resource, _):
        guard let artifact = artifacts[entry.lowering.id + "/bundle"], let tree = artifact.tree,
          ledger.resources[resource] != nil
        else { throw CoreError.invalidState("missing frozen native container") }
        return .copy(tree)
      case .generatedLSPPlugin(_, let manifestPath, let manifest):
        let tree = workspace.appendingPathComponent(
          "native-tree-" + FileHash.sha256Hex(data: Data(entry.id.utf8)))
        let file = try PathSafety.resolvedChild(base: tree, subpath: manifestPath)
        try FileSystem.createDirectory(at: file.deletingLastPathComponent())
        let bytes = try generatedManifestBytes(manifest, values: nil)
        try bytes.write(to: file)
        return .copy(tree)
      default: throw CoreError.invalidState("native whole-object content has a regional shape")
      }
    }
    let exists = capture.exists
    if exists && !ownsCursor {
      guard !capture.isSymbolicLink else {
        throw CoreError.invalidState("native target replaced by link")
      }
      guard let old = old.first,
        let deployment = previous.deployments.first(where: { $0.id == old.id }),
        deployment.ownership == .generated
      else {
        throw CoreError.invalidState("native target contains unmanaged content")
      }
      switch old.output.content {
      case .file(_, let bytes):
        guard try Data(contentsOf: target.url) == bytes else {
          throw CoreError.invalidState("owned native file drifted")
        }
      case .nativePlugin(_, let resource, _):
        let observed = try LedgerResources.capture(target.url, embed: false, limits: .standard)
        guard observed.hash == previous.resources[resource]?.hash,
          observed.entries.map(\.executable)
            == previous.resources[resource]?.entries.map(\.executable)
        else { throw CoreError.invalidState("owned native tree drifted") }
      case .generatedLSPPlugin(_, let manifestPath, let manifest):
        let captured = try LedgerResources.capture(target.url, embed: false, limits: .standard)
        let expectedPaths = Set([
          ".", manifestPath, (manifestPath as NSString).deletingLastPathComponent,
        ])
        guard captured.entries.allSatisfy({ expectedPaths.contains($0.path) && !$0.executable })
        else {
          throw CoreError.invalidState("generated native container has unmanaged members")
        }
        let current = try NativeDocument(
          bytes: Data(contentsOf: target.url.appendingPathComponent(manifestPath)), format: .json,
          budget: nativeBudget())
        guard
          try Self.generatedManifestMatches(
            manifest, observed: current.read(.init(keys: []))?.value, selected: previous,
            privateGeneration: receipt != nil, store: store, roots: roots)
        else { throw CoreError.invalidState("owned generated native tree drifted") }
      default: throw CoreError.invalidState("invalid whole-object ownership")
      }
    }
    if let entry = next.first {
      let desired = try source(entry)
      let changed: Bool
      switch desired {
      case .data(let bytes): changed = try !exists || Data(contentsOf: target.url) != bytes
      case .copy(let tree):
        changed =
          try !exists || FileHash.folderHash(target.url) != FileHash.folderHash(tree)
          || FileHash.executableFlags(target.url) != FileHash.executableFlags(tree)
          || (entry.output.route == .antigravityLocalPlugin
            && !HostPluginConfigurationRoute.antigravityBundleHasManagedModes(at: target.url))
          || (cursor != nil && !ownsCursor)
      default: throw CoreError.invalidState("invalid native whole-object source")
      }
      if let privatePlan {
        switch entry.output.content {
        case .generatedLSPPlugin(_, let manifestPath, let manifest):
          let parts = manifestPath.split(separator: "/")
          var members: [PrivateTreeEntry] = []
          for count in 1..<parts.count {
            members.append(.init(parts.prefix(count).joined(separator: "/"), content: .directory))
          }
          let selected = ledger
          let selectedStore = store
          members.append(
            .init(
              manifestPath,
              content: .boundFile(bindings: bindingNames(entry)) {
                values in
                try Self.generatedManifestBytes(
                  manifest, values: values, selected: selected, store: selectedStore,
                  roots: selectedStore.ledgerRoots(recordedIn: previous))
              }))
          privateTrees.append((privatePlan, members))
        case .nativePlugin:
          guard case .copy(let tree) = desired else {
            throw CoreError.invalidState("native container has no frozen tree")
          }
          let captured = try LedgerResources.capture(tree, embed: false, limits: .standard)
          let members = try captured.entries.filter { $0.path != "." }.map { item in
            let content: PrivateTreeEntry.Content
            switch item.kind {
            case .directory: content = .directory
            case .file:
              content = .file(
                try Data(contentsOf: PathSafety.resolvedChild(base: tree, subpath: item.path)),
                executable: item.executable)
            case .symlink: content = .symlink(item.link!)
            }
            return PrivateTreeEntry(item.path, content: content)
          }
          privateTrees.append((privatePlan, members))
        case .file(_, let bytes):
          privateWrites.append((privatePlan, [], { _ in bytes }))
        default: throw CoreError.invalidState("invalid private whole-object output")
        }
      } else if changed {
        if let cursor { cursorPublications.append(cursor) }
        writes[path] = desired
      }
      try record(
        entry, previous: previous, changed: changed || privatePlan != nil,
        readers: readers, privatePlan: privatePlan, bindings: bindingNames(entry).sorted(),
        ownership: .generated)
    } else if let entry = old.first,
      let deployment = previous.deployments.first(where: { $0.id == entry.id })
    {
      if entry.output.route == .cursorLocalPlugin {
        staleCursorHostReceipts.insert(target.url.lastPathComponent)
      }
      if exists { deletes.insert(path) }
      changes.append(
        .init(
          deployment: deployment, url: target.url, before: nil, after: nil,
          changed: exists, native: true, retired: true, accessChange: privatePlan?.accessChange,
          effectiveReaders: readers, privateMaterialization: privatePlan != nil,
          symbolicBefore: previous.components[entry.contribution.component]?.payload))
    }
  }

  private func prepareIgnore(
    path: String, next: [ComponentOutputEntry], old: [ComponentOutputEntry],
    previous: ResolvedLedger
  ) throws {
    let url = URL(fileURLWithPath: path)
    let capture = try TargetPrecondition.readingFile(url)
    targets[path] = try capture.evidence.capturingPublicationAccess()
    fingerprints.append(try capture.evidence.displayEvidence(includeContent: false))
    let opening = "# >>> agents context ignore v1\n"
    let closing = "# <<< agents context ignore v1\n"
    func block(_ entries: [ComponentOutputEntry]) throws -> String {
      let lines = try entries.flatMap { entry -> [String] in
        guard case .ignore(let lines) = entry.output.content else {
          throw CoreError.invalidState("incompatible ignore owners")
        }
        return lines
      }
      return entries.isEmpty ? "" : opening + lines.joined(separator: "\n") + "\n" + closing
    }
    let before = capture.bytes ?? Data()
    guard let text = String(data: before, encoding: .utf8) else {
      throw CoreError.invalidState("ignore document is not UTF8")
    }
    let starts = text.components(separatedBy: opening).count - 1
    let ends = text.components(separatedBy: closing).count - 1
    guard starts == ends, starts <= 1 else {
      throw CoreError.invalidState("ambiguous managed ignore block")
    }
    let after: String
    let desired = try block(next)
    if let start = text.range(of: opening), let end = text.range(of: closing),
      start.lowerBound < end.upperBound
    {
      let range = start.lowerBound..<end.upperBound
      guard !old.isEmpty, String(text[range]) == (try block(old)) else {
        throw CoreError.invalidState("ignore block is unmanaged or drifted")
      }
      after = text.replacingCharacters(in: range, with: desired)
    } else {
      after =
        text + (!text.isEmpty && !text.hasSuffix("\n") && !desired.isEmpty ? "\n" : "") + desired
    }
    let changed = before != Data(after.utf8)
    if changed {
      if after.isEmpty,
        previous.deployments.contains(where: {
          $0.created && (try? $0.target.resolve(roots: roots).path) == path
        })
      {
        deletes.insert(path)
      } else {
        writes[path] = .data(Data(after.utf8))
      }
    }
    let readers = Array(Set((next + old).flatMap { $0.contribution.knownReaders })).sorted {
      $0.rawValue < $1.rawValue
    }
    for entry in next { try record(entry, previous: previous, changed: changed, readers: readers) }
    if next.isEmpty {
      for deployment in previous.deployments
      where (try? deployment.target.resolve(roots: roots).path) == path {
        changes.append(
          .init(
            deployment: deployment, url: url, before: nil, after: nil, changed: changed,
            native: true, retired: true, effectiveReaders: readers,
            symbolicBefore: previous.components[deployment.owners[0]]?.payload))
      }
    }
  }

  private static func registrationValues(_ path: String, _ excluded: String?) -> [(
    String, NativeValue
  )] {
    var values: [(String, NativeValue)] = [("entries", .object(["path": .string(path)]))]
    if let excluded { values.append(("exclude", .string(excluded))) }
    return values
  }

  private struct NativeRegionOwner {
    let key: String
    var region: NativeRegion
    var deployments: [String] = []
    var append = false
    var selected = true
    var bindings: Set<String>
    let symbolic: LedgerValue
    var render: (RuntimeBindingValues?) throws -> NativeValue
  }

  private func prepareNative(
    path: String, contributions: [(LockedLowering, NativeMCPContribution, MaterializationTarget)],
    previous: ResolvedLedger, changingAccess: Bool,
    components: [ComponentOutputEntry] = [], oldComponents: [ComponentOutputEntry] = []
  ) throws {
    let url = URL(fileURLWithPath: path)
    let old = try previous.lowerings.filter { $0.format.hasSuffix("-mcp@1") }.compactMap {
      lowering -> NativeMCPContribution? in
      let c = try MCPLayoutV1.contribution(lowering, ledger: previous)
      return try physicalPath(
        DeploymentConstruction.physicalRoute(
          DeploymentConstruction.route(c), ledger: previous, store: store)) == path ? c : nil
    }
    let priorTarget = try old.first.map {
      try store.nativeTarget(
        for: DeploymentConstruction.physicalRoute(
          DeploymentConstruction.route($0), ledger: previous, store: store))
    }
    guard
      let target = contributions.first?.2 ?? components.first?.target ?? oldComponents.first?.target
        ?? priorTarget
    else { return }
    func componentBindings(_ entries: [ComponentOutputEntry]) -> Bool {
      entries.contains { entry in
        switch entry.output.content {
        case .member(_, let value): !value.bindings.isEmpty
        case .hook(let hook): !hook.value.bindings.isEmpty
        case .generatedLSPPlugin(_, _, let value): !value.bindings.isEmpty
        default: false
        }
      }
    }
    let recordedOldBindings =
      old.contains { $0.bindings.contains { !$0.reference } } || componentBindings(oldComponents)
    let sensitiveBindings =
      recordedOldBindings
      || contributions.contains { $0.1.bindings.contains { !$0.reference } }
      || componentBindings(components)
    let sensitive = try sensitiveBindings || store.materializationReceipt(for: target) != nil
    let privatePlan =
      try sensitive
      ? store.preparePrivateMaterialization(
        target, changingAccess: changingAccess,
        requiringReceiptForExistingTarget: recordedOldBindings) : nil
    let capture = try TargetPrecondition.readingFile(url)
    targets[path] = try capture.evidence.capturingPublicationAccess()
    fingerprints.append(try capture.evidence.displayEvidence(includeContent: false))
    let format =
      components.first?.output.route.documentFormat ?? oldComponents.first?.output.route
      .documentFormat
      ?? contributions.first?.1.descriptor.documentFormat ?? old.first!.descriptor.documentFormat
    let budget = nativeBudget()
    let document = try NativeDocument(
      bytes: capture.bytes ?? Data((format == .toml ? "" : "{}\n").utf8),
      format: format, budget: budget)
    let selectedStore = store
    let planningRoots = roots
    func valueRoots(_ values: RuntimeBindingValues?) -> [String: URL] {
      values == nil ? planningRoots : selectedStore.ledgerRoots(recordedIn: previous)
    }
    func names(_ bindings: [NativeComponentBindingPlacement]) -> Set<String> {
      Set(
        bindings.compactMap {
          switch $0.binding {
          case .environment(let n), .secret(let n): n
          case .literal: nil
          }
        })
    }
    func mcp(_ c: NativeMCPContribution, selected: ResolvedLedger) throws -> NativeRegionOwner? {
      guard
        let lowering = selected.lowerings.first(where: {
          $0.inputs.contains(c.component) && $0.format.hasSuffix("-mcp@1")
            && $0.layout.object?["surface"]?.text == c.descriptor.request.surface.rawValue
        })
      else { throw CoreError.invalidState("missing MCP lowering") }
      let region = try c.descriptor.region(
        server: c.name,
        nativeProjectKey: c.descriptor.request.scope == .local
          ? try store.nativeTarget(for: .claudeMCPProject).url.deletingLastPathComponent().path
          : nil)
      let key = try ResolvedLedgerCodec.digest(c.descriptor.request.scope.rawValue + ":" + c.name)
      if try !isSelected(c.component, in: selected, recipients: c.recipients) {
        guard let observed = try document.read(region)?.value else { return nil }
        return .init(
          key: key, region: region,
          deployments: [lowering.id], selected: false, bindings: [], symbolic: c.value,
          render: { _ in observed })
      }
      let bindings = Set(
        c.bindings.filter { !$0.reference }.compactMap {
          switch $0.binding {
          case .environment(let n), .secret(let n): n
          case .literal: nil
          }
        })
      return .init(
        key: key, region: region,
        deployments: [lowering.id], bindings: bindings, symbolic: c.value,
        render: {
          try Self.nativeValue(
            c, values: $0, ledger: selected, store: selectedStore,
            roots: valueRoots($0))
        })
    }
    func regional(_ entry: ComponentOutputEntry, selected: ResolvedLedger) throws
      -> [NativeRegionOwner]
    {
      let active = try isSelected(
        entry.contribution.component, in: selected, recipients: entry.contribution.recipients)
      func region(
        _ keys: [String], symbolic: LedgerValue,
        bindings: Set<String> = [], render: @escaping (RuntimeBindingValues?) throws -> NativeValue
      ) throws -> NativeRegionOwner {
        .init(
          key: try ResolvedLedgerCodec.digest(keys), region: .init(keys: keys),
          deployments: [entry.id], selected: active, bindings: bindings,
          symbolic: symbolic, render: render)
      }
      switch entry.output.content {
      case .member(let member, let value):
        if case .cursorPlugin = member,
          case .object(let fields) = try value.referenceValue(budget: nativeBudget())
        {
          return try fields.keys.sorted().map { key in
            try region(
              member.keys + [key],
              symbolic: selected.components[entry.contribution.component]!.payload,
              render: { _ in fields[key]! })
          }
        }
        if !active {
          guard let observed = try document.read(.init(keys: member.keys))?.value else { return [] }
          return [
            try region(
              member.keys, symbolic: selected.components[entry.contribution.component]!.payload,
              render: { _ in observed })
          ]
        }
        return [
          try region(
            member.keys, symbolic: selected.components[entry.contribution.component]!.payload,
            bindings: names(value.bindings),
            render: {
              try Self.componentValue(
                value, values: $0, selected: selected, store: selectedStore, roots: valueRoots($0))
            })
        ]
      case .claudePermissions(let policy):
        var values: [(String, NativeValue)] = []
        for (key, strings) in [("allow", policy.allow), ("ask", policy.ask), ("deny", policy.deny)]
        {
          if let strings { values.append((key, .array(strings.map(NativeValue.string)))) }
        }
        if let mode = policy.defaultMode { values.append(("defaultMode", .string(mode))) }
        return try values.map { key, value in
          try region(
            ["permissions", key],
            symbolic: selected.components[entry.contribution.component]!.payload,
            render: { _ in value })
        }
      case .registration(let path, let excluded):
        let identity = try LedgerImpact.identity(
          selected.components[entry.contribution.component]!, ledger: selected, roots: roots)
        return Self.registrationValues(path, excluded).map { key, value in
          .init(
            key: key + ":" + identity, region: .init(keys: [key]),
            deployments: [entry.id], append: true, selected: active, bindings: [],
            symbolic: selected.components[entry.contribution.component]!.payload,
            render: { _ in value })
        }
      case .hook(let hook):
        let identity = try LedgerImpact.identity(
          selected.components[entry.contribution.component]!, ledger: selected,
          roots: roots)
        return [
          .init(
            key: "hook:" + identity + ":" + String(entry.index), region: .init(keys: hook.keys),
            deployments: [entry.id], append: true,
            selected: active,
            bindings: names(hook.value.bindings),
            symbolic: selected.components[entry.contribution.component]!.payload,
            render: {
              try Self.componentValue(
                hook.value, values: $0, selected: selected, store: selectedStore,
                roots: valueRoots($0))
            })
        ]
      case .orderedPermissions(let rules):
        let identity = try LedgerImpact.identity(
          selected.components[entry.contribution.component]!, ledger: selected,
          roots: roots)
        return rules.enumerated().map { index, rule in
          .init(
            key: "permission:" + identity + ":" + String(index),
            region: .init(keys: ["permissions"]), deployments: [entry.id], append: true,
            selected: active,
            bindings: [], symbolic: selected.components[entry.contribution.component]!.payload,
            render: { _ in
              .object([
                "action": .string(rule.tool), "resource": .string(rule.resource),
                "effect": .string(rule.effect.rawValue),
              ])
            })
        }
      default:
        throw CoreError.invalidState("whole native content cannot be prepared as a shared region")
      }
    }
    let desiredItems =
      try contributions.compactMap { try mcp($0.1, selected: ledger) }
      + components.flatMap { try regional($0, selected: ledger) }
    let oldItems =
      try old.compactMap { try mcp($0, selected: previous) }
      + oldComponents.flatMap { try regional($0, selected: previous) }
    func keyed(_ items: [NativeRegionOwner]) throws -> [String: NativeRegionOwner] {
      var result: [String: NativeRegionOwner] = [:]
      for item in items {
        if let existing = result[item.key] {
          guard
            (existing.bindings.isEmpty && item.bindings.isEmpty)
              || existing.symbolic == item.symbolic,
            try existing.render(nil) == item.render(nil)
          else { throw CoreError.invalidState("conflicting native physical region owners") }
        }
        var combined = item
        combined.deployments = Array(Set((result[item.key]?.deployments ?? []) + item.deployments))
          .sorted()
        result[item.key] = combined
      }
      return result
    }
    var desired = try keyed(desiredItems)
    var prior = try keyed(oldItems)
    let keys = Set(desired.keys).union(prior.keys).sorted()
    let receiptArrays = try store.materializationReceipt(for: target)?.nativeArrays ?? []
    let authority = previous.nativeAuthorities?.first {
      (try? $0.target.resolve(roots: roots).path) == path
    }
    var retained: [NativeObservation] = []
    var retainedOwners: [[String]] = []
    var expected: [String: NativeExpectedRegion] = [:]
    var staleKeys = Set<String>()
    var staleRegions: [LedgerNativeOwnedRegion] = []
    func preserveRetired(_ key: String) -> Bool {
      guard desired[key] == nil, let item = prior[key] else { return false }
      for deployment in previous.deployments where item.deployments.contains(deployment.id) {
        orphan(
          deployment, path: path, previous: previous,
          region: item.region.steps.compactMap { if case .key(let key) = $0 { key } else { nil } }
            .joined(separator: "."))
      }
      staleKeys.insert(key)
      return true
    }
    for key in keys {
      if let old = prior[key], old.append, capture.bytes != nil {
        let records =
          authority?.regions.filter { !Set($0.deployments).isDisjoint(with: old.deployments) } ?? []
        let index =
          oldItems.filter { $0.deployments == old.deployments && $0.append }.firstIndex {
            $0.key == key
          } ?? 0
        guard records.indices.contains(index) else {
          if cold, try document.read(old.region) == nil {
            prior.removeValue(forKey: key)
            expected[key] = .absent
            continue
          }
          if preserveRetired(key) { continue }
          throw CoreError.invalidState("missing durable native occurrence authority")
        }
        let region: NativeRegion
        do {
          region = try NativeAuthorityComposition.region(
            records[index].path, document: document, arrays: receiptArrays)
        } catch {
          if preserveRetired(key) { continue }
          guard let next = desired[key], !next.selected else { throw error }
          staleKeys.insert(key)
          staleRegions.append(.init(deployments: next.deployments, path: records[index].path))
          desired[key]!.bindings = []
          continue
        }
        prior[key]!.region = region
        if desired[key] != nil { desired[key]!.region = region }
      }
      let region = (prior[key] ?? desired[key])!.region
      if prior[key] == nil, desired[key]?.append == true {
        expected[key] = try document.read(region).map(NativeExpectedRegion.owned) ?? .absent
        continue
      }
      if let observation = try document.read(region) {
        if prior[key] == nil, components.first?.output.route == .cursorSettings {
          expected[key] = .owned(observation)
          continue
        }
        guard let old = prior[key] else { throw NativeDocumentError.ownershipMismatch(region) }
        if cold && preserveRetired(key) { continue }
        if old.selected && old.bindings.isEmpty, try observation.value != old.render(nil) {
          if preserveRetired(key) { continue }
          throw NativeDocumentError.ownershipMismatch(region)
        }
        expected[key] = .owned(observation)
        if var next = desired[key] {
          if !next.selected {
            next.bindings = []
            next.render = { _ in observation.value! }
            desired[key] = next
          }
          retained.append(observation)
          retainedOwners.append(next.deployments)
        }
      } else {
        expected[key] = .absent
      }
    }
    var created: [NativeRegion] = []
    for container in authority?.createdContainers ?? [] where capture.bytes != nil {
      let region = try NativeAuthorityComposition.region(
        container.path, document: document, arrays: receiptArrays)
      if try document.read(region) != nil { created.append(region) }
    }
    var editKeys: [String] = []
    func edits(_ values: RuntimeBindingValues?) throws -> [NativeRegionEdit] {
      var result: [NativeRegionEdit] = []
      editKeys = []
      for key in keys where !staleKeys.contains(key) {
        if let next = desired[key] {
          if !next.selected { continue }
          editKeys.append(key)
          if next.append, prior[key] == nil || capture.bytes == nil {
            let array = try document.read(next.region)
            result.append(
              .append(
                region: next.region, expected: array.map(NativeExpectedRegion.owned) ?? .absent,
                value: try next.render(values)))
          } else {
            result.append(
              .put(region: next.region, expected: expected[key]!, value: try next.render(values)))
          }
        } else if case .owned = expected[key] {
          editKeys.append(key)
          result.append(.remove(region: prior[key]!.region, expected: expected[key]!))
        }
      }
      if (components + oldComponents).contains(where: {
        if case .hook(let hook) = $0.output.content { return hook.layout == .cursorVersion1 }
        return false
      }),
        try document.read(.init(keys: ["version"])) == nil
      {
        result.append(.put(region: .init(keys: ["version"]), expected: .absent, value: .integer(1)))
      }
      let selectedOldDeployments = Set(
        prior.filter { !staleKeys.contains($0.key) && $0.value.selected }.values.flatMap(
          \.deployments))
      let appendedArrays = result.compactMap { edit -> NativeRegion? in
        if case .append(let region, _, _) = edit { return region }
        return nil
      }
      for region in created
      where !appendedArrays.contains(region)
        && authority?.createdContainers.contains(where: { record in
          !Set(record.deployments).isDisjoint(with: selectedOldDeployments)
            && (try? NativeAuthorityComposition.region(
              record.path, document: document, arrays: receiptArrays)) == region
        }) == true
      {
        result.append(.pruneCreatedContainer(region: region, observed: try document.read(region)!))
      }
      return result
    }
    let tracking =
      try capture.bytes == nil
      ? []
      : receiptArrays.map {
        try NativeAuthorityComposition.region($0.path, document: document)
      }
    let preview = try document.prepare(edits(nil), retaining: retained, trackingArrays: tracking)
    let confirmedKeys = editKeys
    let changed = preview.bytes != (capture.bytes ?? Data((format == .toml ? "" : "{}\n").utf8))
    let bindings = desired.values.reduce(into: Set<String>()) { $0.formUnion($1.bindings) }
    let selectedTarget = location(target)
    let authorityRoute: NativeTargetRoute
    if let entry = (components + oldComponents).first {
      authorityRoute = try DeploymentConstruction.route(
        entry.output, request: entry.contribution.request)
    } else {
      authorityRoute = try DeploymentConstruction.route((contributions.map(\.1) + old).first!)
    }
    let targetRoute = try DeploymentConstruction.physicalRoute(
      authorityRoute, ledger: previous, store: store
    ).rawValue
    func finish(_ result: PreparedNativeChange) throws -> NativeAuthorityComposition.Result {
      let final = try NativeDocument(bytes: result.bytes, format: format, budget: budget)
      var owners: [(NativeObservation, [String])] = []
      for remap in result.survivingRegions {
        if let observation = remap.observation {
          owners.append((observation, retainedOwners[remap.index]))
        }
      }
      for append in result.appendedOccurrences {
        owners.append((append.observation, desired[confirmedKeys[append.editIndex]]!.deployments))
      }
      // Keyed regions replaced by put retain their stable address even when their old value changes.
      for key in keys where desired[key]?.append == false {
        if let next = desired[key], let observation = try final.read(next.region),
          !owners.contains(where: { $0.0.region == observation.region })
        {
          owners.append((observation, next.deployments))
        }
      }
      let finalEvidence = try NativeAuthorityComposition.finish(
        result, document: final, owners: owners,
        containers: created + result.createdContainers,
        previousArrays: capture.bytes == nil ? [] : receiptArrays,
        sensitive: sensitive, format: format)
      var containers = finalEvidence.containers
      let surviving = LedgerNativeOwnedRegion.retaining(
        staleRegions, alongside: finalEvidence.regions)
      for original in authority?.createdContainers ?? [] {
        guard !containers.contains(where: { $0.path == original.path }) else { continue }
        let owners = Set(
          surviving.filter {
            $0.path.count > original.path.count && $0.path.starts(with: original.path)
          }.flatMap(\.deployments))
        guard !owners.isEmpty else { continue }
        containers.append(
          .init(deployments: owners.sorted(), path: original.path, kind: original.kind))
      }
      let removed =
        capture.bytes == nil
        ? receiptArrays.map { PrivateNativeArrayTransition(previous: $0, current: nil) } : []
      return .init(
        regions: finalEvidence.regions + surviving, containers: containers,
        transitions: removed + finalEvidence.transitions)
    }
    let previewAuthority = try finish(preview)
    recordNativeAuthority(
      previewAuthority, target: selectedTarget, route: targetRoute, path: path, format: format)
    if let privatePlan {
      nativePrivateWrites.append(
        (
          privatePlan, bindings,
          { [unowned self] values in
            let actual = try document.prepare(
              edits(values), retaining: retained, trackingArrays: tracking)
            guard
              actual.appendedOccurrences.map(\.editIndex)
                == preview.appendedOccurrences.map(\.editIndex),
              actual.createdContainers == preview.createdContainers,
              actual.survivingRegions.map({ $0.observation != nil })
                == preview.survivingRegions.map({ $0.observation != nil })
            else {
              throw CoreError.invalidState("private rendering changed confirmed native structure")
            }
            let evidence = try finish(actual)
            self.recordNativeAuthority(
              evidence, target: selectedTarget, route: targetRoute, path: path, format: format)
            return .init(bytes: actual.bytes, nativeArrayTransitions: evidence.transitions)
          }
        ))
    } else if changed {
      writes[path] = .data(preview.bytes)
    }
    var readers = Set((old + contributions.map(\.1)).flatMap { $0.descriptor.knownReaders })
    readers.formUnion((components + oldComponents).flatMap { $0.contribution.knownReaders })
    for entry in components + oldComponents {
      readers.formUnion(
        try DeploymentConstruction.route(entry.output, request: entry.contribution.request)
          .knownReaders)
    }
    let effectiveReaders = readers.sorted { $0.rawValue < $1.rawValue }
    for (lowering, contribution, _) in contributions {
      let deployment = LedgerDeployment(
        id: lowering.id, target: location(target), route: lowering.format,
        owners: [contribution.component], recipients: contribution.recipients,
        ownership: .ownedValues,
        expectedHash: try ResolvedLedgerCodec.digest(contribution.value),
        created: previous.deployments.first { $0.id == lowering.id }?.created
          ?? (capture.bytes == nil))
      ledger.deployments.removeAll { $0.id == lowering.id }
      ledger.deployments.append(deployment)
      if let i = ledger.lowerings.firstIndex(where: { $0.id == lowering.id }) {
        ledger.lowerings[i].deployments = [lowering.id]
      }
      changes.append(
        .init(
          deployment: deployment, url: url, before: nil, after: nil, changed: changed || sensitive,
          native: true, accessChange: privatePlan?.accessChange, effectiveReaders: effectiveReaders,
          privateMaterialization: sensitive,
          requiredBindings: contribution.bindings.filter { !$0.reference }.compactMap {
            switch $0.binding {
            case .environment(let n), .secret(let n): n
            case .literal: nil
            }
          }.sorted(),
          symbolicBefore: old.first { $0.name == contribution.name }?.value,
          symbolicAfter: contribution.value))
    }
    for entry in components {
      let ownBindings: [String]
      switch entry.output.content {
      case .member(_, let value): ownBindings = Array(names(value.bindings)).sorted()
      case .hook(let hook): ownBindings = Array(names(hook.value.bindings)).sorted()
      default: ownBindings = []
      }
      try record(
        entry, previous: previous, changed: changed || sensitive, readers: effectiveReaders,
        privatePlan: privatePlan, bindings: ownBindings)
    }
    for deployment in previous.deployments
    where (try? deployment.target.resolve(roots: roots).path) == path {
      let oldOwners = try Set(
        deployment.owners.map {
          try LedgerImpact.identity(
            previous.components[$0]!, ledger: previous, roots: roots)
        })
      let retained = try ledger.deployments.contains { next in
        guard next.route == deployment.route,
          (try? next.target.resolve(roots: roots).path) == path
        else { return false }
        return try Set(
          next.owners.map {
            try LedgerImpact.identity(
              ledger.components[$0]!, ledger: ledger, roots: roots)
          }) == oldOwners
      }
      if retained || orphanIDs.contains(deployment.id) { continue }
      changes.append(
        .init(
          deployment: deployment, url: url, before: nil, after: nil, changed: changed,
          native: true, retired: true, accessChange: privatePlan?.accessChange,
          effectiveReaders: effectiveReaders,
          privateMaterialization: sensitive,
          symbolicBefore: previous.components[deployment.owners[0]]?.payload))
    }
  }

  private func recordNativeAuthority(
    _ result: NativeAuthorityComposition.Result, target: LedgerLocation,
    route: String, path: String, format: NativeDocumentFormat
  ) {
    var records = ledger.nativeAuthorities ?? []
    records.removeAll { (try? $0.target.resolve(roots: roots).path) == path }
    if !result.regions.isEmpty {
      records.append(
        .init(
          target: target, targetRoute: route,
          documentFormat: NativeAuthorityComposition.dialect(format), regions: result.regions,
          createdContainers: result.containers))
    }
    ledger.nativeAuthorities = records.isEmpty ? nil : records
  }

  private typealias GeneratedEntry = (
    LockedLowering, NativeGeneratedPluginContribution, MaterializationTarget
  )
  private func generatedEntries(_ selected: ResolvedLedger, _ outputs: [String: ReplayedArtifact])
    throws
    -> [String: GeneratedEntry]
  {
    var result: [String: GeneratedEntry] = [:]
    for lowering in selected.lowerings where lowering.format.hasSuffix("-generated-plugin@1") {
      let contribution = try NativeGeneratedPluginContribution.decode(
        lowering, ledger: selected,
        artifacts: lowering.artifacts.map {
          guard let output = outputs[$0.name] else {
            throw CoreError.invalidState("missing generated native artifact")
          }
          return output
        }, limits: .standard)
      let route = try DeploymentConstruction.generatedRoute(lowering, ledger: selected)
      let target = try store.nativeTarget(for: route)
      let path = try physicalPath(route)
      guard result[path] == nil else {
        throw CoreError.invalidState("overlapping generated native containers")
      }
      result[path] = (lowering, contribution, target)
    }
    return result
  }

  private func prepareGeneratedPlugins(
    previous: ResolvedLedger, next: [String: GeneratedEntry], old: [String: GeneratedEntry],
    workspace: URL, changingAccess: Bool
  ) throws -> Set<String> {
    func bindings(_ contribution: NativeGeneratedPluginContribution) -> Set<String> {
      var names = Set<String>()
      func collect(_ binding: RuntimeBinding) {
        switch binding {
        case .secret(let name), .environment(let name): names.insert(name)
        case .literal: break
        }
      }
      for member in contribution.members {
        switch member.content {
        case .mcp(let value):
          for placement in value.bindings where !placement.reference { collect(placement.binding) }
        case .component(let value):
          for output in value.outputs {
            switch output.content {
            case .hook(let hook):
              for placement in hook.value.bindings { collect(placement.binding) }
            case .generatedLSPPlugin(_, _, let manifest):
              for placement in manifest.bindings { collect(placement.binding) }
            default: break
            }
          }
        case .skill: break
        }
      }
      return names
    }
    func bindingPlaceholder(_ name: String) -> String {
      "agents-symbolic-binding-" + FileHash.sha256Hex(data: Data(name.utf8))
    }
    let selectedEnvironment = store.environment
    let generatedBudget = nativeBudget()
    func bundle(
      _ contribution: NativeGeneratedPluginContribution, target: MaterializationTarget,
      values: RuntimeBindingValues, symbolic: Bool = false
    ) throws -> [String: Data] {
      var environment = selectedEnvironment
      if symbolic {
        for name in bindings(contribution) {
          environment.environment[name] = bindingPlaceholder(name)
        }
      }
      return try Self.generatedPluginFiles(
        contribution, target: target, values: values, environment: environment,
        budget: generatedBudget)
    }
    func symbolicFiles(
      _ contribution: NativeGeneratedPluginContribution, target: MaterializationTarget
    ) throws -> [String: Data] {
      let values = RuntimeBindingValues(
        Dictionary(
          uniqueKeysWithValues: bindings(contribution).map {
            ($0, Data(bindingPlaceholder($0).utf8))
          }))
      return try bundle(contribution, target: target, values: values, symbolic: true)
    }
    func preview(
      _ contribution: NativeGeneratedPluginContribution, target: MaterializationTarget,
      selected: ResolvedLedger, files: [String: Data]
    ) throws -> String {
      var sections = ["Target: " + target.url.path]
      for path in files.keys.sorted() {
        guard let text = String(data: files[path]!, encoding: .utf8) else {
          throw CoreError.invalidState("generated native preview is not UTF-8")
        }
        var displayed = text
        for name in bindings(contribution).sorted() {
          // Native conversion sees inert literals; display labels use the native JSON escaper.
          let label = try Self.configurationPreview(.string("«binding:" + name + "»"))
          displayed = displayed.replacingOccurrences(
            of: bindingPlaceholder(name), with: String(label.dropFirst().dropLast()))
        }
        sections.append(path + "\n" + displayed)
      }
      let skillResources = Set(
        contribution.members.compactMap { member -> String? in
          if case .skill(_, let resource) = member.content { return resource }
          return nil
        })
      for placement in contribution.resourcePlacements {
        let resource = contribution.resources[placement.resource]!
        sections.append("Resource: " + placement.path)
        for entry in resource.entries where entry.kind != .directory {
          let suffix = entry.path == "." ? "" : "/" + entry.path
          let detail =
            entry.kind == .symlink
            ? " -> " + (entry.link ?? "") : entry.executable ? " (executable)" : ""
          sections.append(placement.path + suffix + detail)
          if skillResources.contains(placement.resource), entry.path == "SKILL.md" {
            let bytes: Data?
            if let object = entry.object, let captured = selected.contentObjects[object] {
              bytes = captured
            } else if let source = resources[placement.resource] {
              bytes = try Data(
                contentsOf: PathSafety.resolvedChild(base: source, subpath: entry.path))
            } else {
              bytes = nil
            }
            if let bytes, let text = String(data: bytes, encoding: .utf8) {
              sections.append(text)
            } else {
              sections.append("Recorded skill content is unavailable in this preview.")
            }
          }
        }
      }
      return sections.joined(separator: "\n\n")
    }
    for path in Set(next.keys).union(old.keys).sorted() {
      let entry = next[path] ?? old[path]!
      let target = entry.2
      let staleCursorReceipt = try HostPluginConfigurationRoute.requireCursorComponentAuthority(
        for: target, store: store)
      let capture = try TargetPrecondition(target.url).capturingPublicationAccess()
      targets[path] = capture
      fingerprints.append(try capture.displayEvidence(includeContent: false))
      let receipt = try store.materializationReceipt(for: target)
      let selected = try isSelected(
        entry.1.component, in: next[path] == nil ? previous : ledger, recipients: entry.1.recipients
      )
      let names = bindings(entry.1)
      let priorNames = old[path].map { bindings($0.1) } ?? []
      let sensitive = !names.isEmpty || !priorNames.isEmpty || receipt != nil
      let privatePlan: PreparedPrivateMaterialization?
      do {
        privatePlan =
          try sensitive
          ? store.preparePrivateMaterialization(
            target, changingAccess: changingAccess,
            requiringReceiptForExistingTarget: !priorNames.isEmpty) : nil
      } catch {
        guard capture.exists, next[path] == nil, let prior = old[path],
          let deployment = previous.deployments.first(where: { $0.id == prior.0.id })
        else { throw error }
        orphan(deployment, path: path, previous: previous)
        continue
      }
      let exists = capture.exists
      let priorFiles = try old[path].map { try symbolicFiles($0.1, target: target) }
      let configurationBefore = try old[path].map {
        try preview($0.1, target: target, selected: previous, files: priorFiles!)
      }
      if exists && selected {
        guard let prior = old[path],
          previous.deployments.contains(where: { $0.id == prior.0.id && $0.ownership == .generated }
          )
        else {
          throw CoreError.invalidState("generated native container contains unmanaged content")
        }
        if receipt == nil {
          let expected = priorFiles!
          guard capture.isDirectory,
            (try? Self.generatedTreeMatches(prior.1, target: target, files: expected)) == true
          else {
            if next[path] == nil,
              let deployment = previous.deployments.first(where: { $0.id == prior.0.id })
            {
              orphan(deployment, path: path, previous: previous)
              continue
            }
            throw CoreError.invalidState("owned generated native container drifted")
          }
        }
      }
      if let current = next[path] {
        let deployment = LedgerDeployment(
          id: current.0.id, target: location(target), route: current.0.format,
          owners: [current.1.component], recipients: current.1.recipients, ownership: .generated,
          expectedHash: current.0.artifacts[0].hash,
          created: previous.deployments.first { $0.id == current.0.id }?.created ?? !exists)
        ledger.deployments.removeAll { $0.id == deployment.id }
        ledger.deployments.append(deployment)
        if let index = ledger.lowerings.firstIndex(where: { $0.id == current.0.id }) {
          ledger.lowerings[index].deployments = [deployment.id]
        }
        let symbolic = try symbolicFiles(current.1, target: target)
        if selected {
          if let staleCursorReceipt { staleCursorHostReceipts.insert(staleCursorReceipt) }
          let tree = workspace.appendingPathComponent(
            "generated-" + FileHash.sha256Hex(data: Data(path.utf8)))
          try FileSystem.createDirectory(at: tree)
          for placement in current.1.resourcePlacements {
            guard let source = resources[placement.resource],
              let resource = ledger.resources[placement.resource]
            else { throw CoreError.invalidState("missing generated native resource") }
            let captured = try LedgerResources.capture(
              source, embed: true, limits: .standard, sourceRoot: snapshotRoots[placement.resource])
            guard captured.hash == resource.hash else {
              throw CoreError.invalidState("generated native resource changed")
            }
            var embedded = resource
            embedded.kind = .embedded
            embedded.entries = captured.entries
            embedded.support = captured.support
            let base = Self.generatedResourceBase(placement, resource: resource)
            let destination = try PathSafety.resolvedChild(base: tree, subpath: base)
            try LedgerResources.materialize(embedded, objects: captured.objects, at: destination)
            if !resource.support.isEmpty && placement.path.hasPrefix("skills/") {
              let alias = try PathSafety.resolvedChild(base: tree, subpath: placement.path)
              try FileSystem.createDirectory(at: alias.deletingLastPathComponent())
              try FileManager.default.createSymbolicLink(
                atPath: alias.path, withDestinationPath: "../" + base + "/" + resource.path)
            }
          }
          for (file, bytes) in symbolic {
            let destination = try PathSafety.resolvedChild(base: tree, subpath: file)
            guard !FileManager.default.fileExists(atPath: destination.path) else {
              throw CoreError.invalidState("generated native bundle collision")
            }
            try FileSystem.createDirectory(at: destination.deletingLastPathComponent())
            try bytes.write(to: destination)
          }
          if let privatePlan {
            let captured = try LedgerResources.capture(tree, embed: false, limits: .standard)
            let members = try captured.entries.filter { $0.path != "." }.map {
              item -> PrivateTreeEntry in
              if symbolic[item.path] != nil {
                return .init(
                  item.path,
                  content: .boundFile(bindings: names) { values in
                    let actual = try bundle(current.1, target: target, values: values)
                    guard Set(actual.keys) == Set(symbolic.keys), let bytes = actual[item.path]
                    else {
                      throw CoreError.invalidState(
                        "private rendering changed generated native structure")
                    }
                    return bytes
                  })
              }
              switch item.kind {
              case .directory: return .init(item.path, content: .directory)
              case .file:
                return .init(
                  item.path,
                  content: .file(
                    try Data(contentsOf: tree.appendingPathComponent(item.path)),
                    executable: item.executable))
              case .symlink: return .init(item.path, content: .symlink(item.link!))
              }
            }
            privateTrees.append((privatePlan, members))
          } else if try !exists || FileHash.folderHash(tree) != FileHash.folderHash(target.url) {
            writes[path] = .copy(tree)
          }
        }
        changes.append(
          .init(
            deployment: deployment, url: target.url, before: nil, after: nil,
            changed: selected && (writes[path] != nil || privatePlan != nil), native: true,
            accessChange: privatePlan?.accessChange, effectiveReaders: current.1.knownReaders,
            privateMaterialization: sensitive, requiredBindings: names.sorted(),
            configurationBefore: configurationBefore,
            configurationAfter: try preview(
              current.1, target: target, selected: ledger, files: symbolic)))
      } else if selected,
        let deployment = previous.deployments.first(where: { $0.id == entry.0.id })
      {
        if exists { deletes.insert(path) }
        changes.append(
          .init(
            deployment: deployment, url: target.url, before: nil, after: nil, changed: exists,
            native: true, retired: true,
            privateMaterialization: sensitive,
            configurationBefore: configurationBefore))
      }
    }
    return Set(next.keys).union(old.keys)
  }

  private static func generatedTreeMatches(
    _ contribution: NativeGeneratedPluginContribution,
    target: MaterializationTarget, files: [String: Data]
  ) throws -> Bool {
    var entries: [String: LedgerEntry] = [
      ".": .init(path: ".", kind: .directory, executable: false)
    ]
    func add(_ entry: LedgerEntry, at path: String) throws {
      var copy = entry
      copy.path = path
      if let existing = entries[path], existing != copy {
        throw CoreError.invalidState("conflicting generated native resource placement")
      }
      entries[path] = copy
      let parents = path.split(separator: "/").dropLast()
      if !parents.isEmpty {
        for count in 1...parents.count {
          let parent = parents.prefix(count).joined(separator: "/")
          let directory = LedgerEntry(path: parent, kind: .directory, executable: false)
          if let existing = entries[parent], existing.kind != .directory {
            throw CoreError.invalidState("generated native resource ancestor collision")
          }
          entries[parent] = directory
        }
      }
    }
    for (path, bytes) in files {
      try add(
        .init(
          path: path, kind: .file, object: "sha256:" + FileHash.sha256Hex(data: bytes),
          executable: false, byteCount: bytes.count), at: path)
    }
    for placement in contribution.resourcePlacements {
      let resource = contribution.resources[placement.resource]!
      let base = generatedResourceBase(placement, resource: resource)
      let primary = generatedResourcePath(placement, resource: resource)
      for entry in resource.entries {
        try add(entry, at: entry.path == "." ? primary : primary + "/" + entry.path)
      }
      for entry in resource.support {
        try add(entry, at: entry.path == "." ? base : base + "/" + entry.path)
      }
      if !resource.support.isEmpty && placement.path.hasPrefix("skills/") {
        try add(
          .init(
            path: placement.path, kind: .symlink, link: "../" + base + "/" + resource.path,
            executable: false), at: placement.path)
      }
    }
    let actual = try LedgerResources.capture(target.url, embed: true, limits: .standard)
    guard actual.entries.count == entries.count else { return false }
    guard
      actual.entries.allSatisfy({ entry in
        guard let expected = entries[entry.path] else { return false }
        return entry.kind == expected.kind && entry.executable == expected.executable
          && (expected.object == nil || entry.object == expected.object)
          && entry.link == expected.link
      })
    else { return false }
    for placement in contribution.resourcePlacements {
      let resource = contribution.resources[placement.resource]!
      let observed = try LedgerResources.capture(
        target.url.appendingPathComponent(generatedResourcePath(placement, resource: resource)),
        embed: false, limits: .standard)
      guard observed.hash == resource.hash else { return false }
    }
    return true
  }

  package static func generatedResourceBase(
    _ placement: NativeGeneratedPluginContribution.ResourcePlacement,
    resource: LedgerResource
  ) -> String {
    resource.support.isEmpty
      ? placement.path
      : "resources/" + placement.resource.replacingOccurrences(of: "sha256:", with: "")
  }

  package static func generatedResourcePath(
    _ placement: NativeGeneratedPluginContribution.ResourcePlacement,
    resource: LedgerResource
  ) -> String {
    resource.support.isEmpty
      ? placement.path : generatedResourceBase(placement, resource: resource) + "/" + resource.path
  }

  private static func generatedPluginFiles(
    _ contribution: NativeGeneratedPluginContribution,
    target: MaterializationTarget, values: RuntimeBindingValues, environment: RuntimeEnvironment,
    budget: NativeDocumentBudget
  ) throws -> [String: Data] {
    let paths = try Dictionary(
      contribution.resourcePlacements.map {
        (
          $0.resource,
          try PathSafety.resolvedChild(
            base: target.url,
            subpath: Self.generatedResourcePath($0, resource: contribution.resources[$0.resource]!)
          ).path
        )
      }, uniquingKeysWith: { a, _ in a })
    let rendered = try contribution.stagedBundle(
      bindings: values, environment: environment,
      resourcePaths: paths, budget: budget, cursorCommandShell: .posix)
    var result = rendered.files
    for (path, value) in rendered.documents {
      guard result[path] == nil else {
        throw CoreError.invalidState("generated native file collision")
      }
      guard case .object(let fields) = value else {
        throw CoreError.invalidState("generated native document must be an object")
      }
      let document = try NativeDocument(bytes: Data("{}".utf8), format: .json, budget: budget)
      result[path] = try document.prepare(
        fields.keys.sorted().map { key in
          .put(region: .init(keys: [key]), expected: .absent, value: fields[key]!)
        }
      ).bytes
    }
    return result
  }

  private func nativeBudget() -> NativeDocumentBudget {
    NativeDocumentBudget(
      limits: .init(
        storage: LedgerLimits.standard.resourceBytes,
        work: LedgerLimits.standard.encodedBytes, nodes: LedgerLimits.standard.nodes,
        depth: LedgerLimits.standard.depth, uninterruptedBytes: LedgerLimits.standard.keyBytes))
  }

  private static func nativeValue(
    _ contribution: NativeMCPContribution, values: RuntimeBindingValues?, ledger: ResolvedLedger,
    store: StateStore, roots: [String: URL]
  ) throws -> NativeValue {
    func convert(_ value: LedgerValue, path: [MCPValueStep]) throws -> NativeValue {
      if let resource = contribution.resourcePlacements.first(where: { $0.path == path }),
        ledger.resources[resource.resource] != nil
      {
        let destination = try ledger.resourceDestination(
          resource.resource, store: store, roots: roots)
        return .string(destination.path)
      }
      switch value.kind {
      case .environment, .secret:
        guard let name = value.text else { throw CoreError.invalidState("missing binding name") }
        if let values {
          guard let text = String(data: try values.value(for: name), encoding: .utf8) else {
            throw CoreError.invalidState("runtime binding is not UTF8")
          }
          return .string(text)
        }
        return .string("<binding:" + name + ">")
      case .string, .literal: return .string(value.text!)
      case .integer: return .integer(value.integer!)
      case .decimal: return .decimal(value.text!)
      case .boolean: return .boolean(value.boolean!)
      case .null: return .null
      case .array:
        return .array(
          try value.array!.enumerated().map {
            try convert($0.element, path: path + [.index($0.offset)])
          })
      case .object:
        return .object(
          try value.object!.mapValuesWithKey { try convert($1, path: path + [.key($0)]) })
      }
    }
    return try convert(contribution.value, path: [])
  }

  package func validate(excludingTargets excluded: Set<String> = []) throws {
    for (path, access) in archiveDestinations where !excluded.contains(path) {
      try access.validate()
    }
    for change in changes
    where
      (change.deployment.route == "agents/instructions@1"
      || change.deployment.route == InstructionLocations.Rule.cursor.rawValue)
      && ledger.deployments.contains(where: { $0.id == change.deployment.id })
    {
      if let bytes = change.after {
        try InstructionTargets(store: store).validateRenderedLinks(bytes, at: change.url)
      }
    }
    let paths = targets.keys.sorted().map { URL(fileURLWithPath: $0) }
    for (index, path) in paths.enumerated() {
      if paths.prefix(index).contains(where: {
        PathSafety.isContained(path, in: $0) || PathSafety.isContained($0, in: path)
      }) {
        throw CoreError.invalidState("overlapping deployment targets")
      }
    }
    for (path, evidence) in targets where !excluded.contains(path) {
      // Publishing a sibling can create the parent of an already absent retired target.
      if !excluded.isEmpty && !evidence.exists {
        try evidence.validateDuringPublication()
      } else {
        try evidence.validate()
      }
    }
    for evidence in resourceEvidence
    where !excluded.contains(where: {
      PathSafety.isContained(evidence.url, in: URL(fileURLWithPath: $0))
    }) { try evidence.validate() }
  }

  package func requireSkillOwnership() throws {
    if let reason = unownedSkills.sorted().first { throw CoreError.invalidSkill(reason) }
  }

  package func requireOwnership() throws {
    try requireSkillOwnership()
    guard antigravityConflicts.isEmpty else {
      throw InstructionError.antigravityConflicts(antigravityConflicts.sorted())
    }
    guard cursorConflicts.isEmpty else {
      throw InstructionError.cursorConflicts(cursorConflicts.sorted())
    }
    guard replace || unownedInstructions.isEmpty else {
      throw InstructionError.unownedTargets(unownedInstructions.sorted())
    }
  }

  package func stage(
    transaction: FileTransaction, provider: any RuntimeBindingProvider, roots: [String: URL]
  ) throws {
    var staged = Set<String>()
    for (id, source) in resources.sorted(by: { $0.key < $1.key }) {
      guard let resource = ledger.resources[id], resource.kind != .liveEdit,
        resource.kind != .archive, resource.kind != .git
      else { continue }
      let destination = try ledger.resourceDestination(id, store: store, roots: roots)
      let retainedArtifact = resource.kind == .artifact && resource.location != nil
      let container =
        retainedArtifact
        ? destination
        : store.cacheDirectory.appendingPathComponent("artifact-content/" + String(id.dropFirst(7)))
      guard staged.insert(container.path).inserted else { continue }
      let artifactFlags =
        retainedArtifact
        ? Dictionary(
          uniqueKeysWithValues: resource.entries.filter { $0.kind == .file }.map {
            ($0.path, $0.executable)
          }) : nil
      if FileManager.default.fileExists(atPath: container.path) {
        let actual = try LedgerResources.capture(destination, embed: false, limits: .standard)
        guard actual.hash == resource.hash, artifactFlags.map({ $0 == actual.flags }) ?? true else {
          throw CoreError.invalidState("retained resource mismatch")
        }
      } else if retainedArtifact {
        try transaction.replace(
          container, with: .copy(source), expectedHash: resource.hash,
          executableFlags: artifactFlags)
      } else if let capsule = capsules[id] {
        try transaction.replace(container, with: .copy(capsule))
      } else {
        throw CoreError.invalidState("missing retained resource capsule")
      }
    }
    for path in writes.keys.sorted() {
      let source = writes[path]!
      let hash: String? = { if case .link = source { nil } else { skillContent[path]?.0 } }()
      if let access = archiveDestinations[path] {
        try transaction.replaceArchive(
          access, with: source, skill: skillTargets[path], expectedHash: hash)
      } else if skillWritePaths.contains(path), let target = skillTargets[path] {
        try transaction.replaceSkill(
          target, with: source, expectedHash: hash, expecting: targets[path])
      } else {
        try transaction.replace(
          URL(fileURLWithPath: path), with: source, expectedHash: hash,
          executableFlags: skillContent[path]?.1, expecting: targets[path])
      }
    }
    for path in deletes.sorted() {
      if skillDeletePaths.contains(path), let target = skillTargets[path] {
        try transaction.deleteSkill(target, expecting: targets[path])
      } else {
        try transaction.delete(URL(fileURLWithPath: path), expecting: targets[path])
      }
    }
    try HostPluginConfigurationRoute.stageCursorReceipts(
      cursorPublications, removing: staleCursorHostReceipts, in: transaction, store: store)
    for (prepared, entries) in privateTrees {
      try transaction.replacePrivateTree(prepared, entries: entries, provider: provider)
    }
    for (prepared, bindings, produce) in nativePrivateWrites {
      try transaction.replacePrivate(
        prepared, bindings: bindings, provider: provider, produce: produce)
    }
    for (prepared, bindings, render) in privateWrites {
      try transaction.replacePrivate(
        prepared, bindings: bindings, provider: provider, render: render)
    }
  }
}

extension Dictionary {
  fileprivate func mapValuesWithKey<T>(_ transform: (Key, Value) throws -> T) rethrows -> [Key: T] {
    try [Key: T](uniqueKeysWithValues: map { (key, value) in (key, try transform(key, value)) })
  }
}

extension ArtifactAggregation {
  package static func nativeExposure(
    _ deployment: LedgerDeployment, ledger: ResolvedLedger, store: StateStore,
    roots admittedRoots: [String: URL]? = nil
  ) throws -> (readers: [AgentID]?, sensitive: Bool) {
    guard
      deployment.ownership == .ownedValues || deployment.route.hasSuffix("-components@1")
        || deployment.route.hasSuffix("-generated-plugin@1")
    else {
      return (nil, false)
    }
    let roots = admittedRoots ?? store.ledgerRoots
    let path = try deployment.target.resolve(roots: roots).path
    var identities = Set<NativeTargetIdentity>()
    for route in try DeploymentConstruction.routes(ledger) {
      let target = try store.nativeTarget(for: route)
      if target.url.path == path, let identity = try store.nativeTargetIdentity(for: route) {
        identities.insert(identity)
      }
    }
    func matches(_ route: NativeTargetRoute, _ target: MaterializationTarget) throws -> Bool {
      if target.url.path == path { return true }
      return try store.nativeTargetIdentity(for: route).map(identities.contains) ?? false
    }
    var readers = Set<AgentID>()
    var sensitive = false
    for lowering in ledger.lowerings where lowering.format.hasSuffix("-mcp@1") {
      let c = try MCPLayoutV1.contribution(lowering, ledger: ledger)
      let target = try store.nativeTarget(
        for: DeploymentConstruction.physicalRoute(
          DeploymentConstruction.route(c), ledger: ledger, store: store))
      if target.url.path == path {
        readers.formUnion(c.descriptor.knownReaders)
        sensitive =
          try sensitive || c.bindings.contains(where: { !$0.reference })
          || store.materializationReceipt(for: target) != nil
      }
    }
    func hasBinding(_ value: LedgerValue) -> Bool {
      value.kind == .secret || value.kind == .environment
        || (value.array ?? []).contains(where: hasBinding)
        || (value.object?.values ?? [:].values).contains(where: hasBinding)
    }
    for lowering in ledger.lowerings where lowering.format.hasSuffix("-components@1") {
      let input = try NativeComponentLayoutsV1.input(lowering, ledger: ledger, limits: .standard)
      var selected = ledger
      selected.lowerings = [lowering]
      for route in try DeploymentConstruction.routes(selected) {
        let target = try store.nativeTarget(for: route)
        if try matches(route, target) {
          readers.formUnion(
            CapabilityRegistry.componentReaders(
              input.request, kind: DeclaredComponentKind(rawValue: input.record.kind)!))
          readers.formUnion(route.knownReaders)
          sensitive =
            try sensitive || hasBinding(input.record.payload)
            || store.materializationReceipt(for: target) != nil
        }
      }
    }
    for lowering in ledger.lowerings where lowering.format.hasSuffix("-generated-plugin@1") {
      let route = try DeploymentConstruction.generatedRoute(lowering, ledger: ledger)
      let target = try store.nativeTarget(for: route)
      if try matches(route, target) {
        readers.formUnion(route.knownReaders)
        if let surface = lowering.layout.object?["surface"]?.text.flatMap(
          NativeClientSurface.init(rawValue:)),
          let scope = lowering.layout.object?["scope"]?.text.flatMap(InstallScope.init(rawValue:))
        {
          for id in lowering.inputs {
            if let component = ledger.components[id],
              let kind = DeclaredComponentKind(rawValue: component.kind)
            {
              readers.formUnion(
                CapabilityRegistry.componentReaders(
                  .init(surface: surface, scope: scope), kind: kind))
              sensitive = sensitive || hasBinding(component.payload)
            }
          }
        }
        sensitive = try sensitive || store.materializationReceipt(for: target) != nil
      }
    }
    return (readers.isEmpty ? nil : readers.sorted { $0.rawValue < $1.rawValue }, sensitive)
  }

  /// Observes only the owned region. Private receipts validate the entire physical preimage.
  package static func inspectDeployment(
    _ deployment: LedgerDeployment, ledger: ResolvedLedger, store: StateStore,
    roots admittedRoots: [String: URL]? = nil, permitReplay: Bool = true, offline: Bool = false
  ) throws -> (status: String, diagnostic: String?) {
    let roots = admittedRoots ?? store.ledgerRoots
    if let rule = InstructionLocations.Rule(rawValue: deployment.route) {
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
    let url = try deployment.target.resolve(roots: roots)
    guard FileManager.default.fileExists(atPath: url.path) else {
      return ("missing", "managed target is missing")
    }
    do {
      if deployment.route == "agents/skill@1" {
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
      if deployment.ownership == .ownedValues,
        let lowering = ledger.lowerings.first(where: { $0.deployments.contains(deployment.id) }),
        lowering.format.hasSuffix("-mcp@1")
      {
        let c = try MCPLayoutV1.contribution(lowering, ledger: ledger)
        let target = try store.nativeTarget(
          for: DeploymentConstruction.physicalRoute(
            DeploymentConstruction.route(c), ledger: ledger, store: store))
        if try store.materializationReceipt(for: target) != nil { return ("current", nil) }
        if c.bindings.contains(where: { !$0.reference }) {
          return (
            "unverified",
            "native materialization needs its private receipt or resource placement evidence"
          )
        }
        let document = try NativeDocument(
          bytes: FileSystem.read(at: url), format: c.descriptor.documentFormat,
          budget: NativeDocumentBudget(
            limits: .init(
              storage: LedgerLimits.standard.resourceBytes,
              work: LedgerLimits.standard.encodedBytes, nodes: LedgerLimits.standard.nodes,
              depth: LedgerLimits.standard.depth, uninterruptedBytes: LedgerLimits.standard.keyBytes
            )))
        let region = try c.descriptor.region(
          server: c.name,
          nativeProjectKey: c.descriptor.request.scope == .local
            ? store.nativeTarget(for: .claudeMCPProject).url.deletingLastPathComponent().path : nil)
        guard let observed = try document.read(region) else {
          return ("missing", "managed native region is missing")
        }
        return try observed.value
          == nativeValue(c, values: nil, ledger: ledger, store: store, roots: roots)
          ? ("current", nil) : ("drifted", "managed native region changed")
      }
      if deployment.route.hasSuffix("-generated-plugin@1"),
        let lowering = ledger.lowerings.first(where: { $0.deployments.contains(deployment.id) })
      {
        guard permitReplay else {
          return ("unverified", "This native layout needs resource replay to verify drift.")
        }
        return try LedgerReplay.withLockedResources(
          ledger, store: store, roots: roots, limits: .standard,
          lowerings: [lowering.id], offline: offline
        ) { artifacts, _, _ in
          let contribution = try NativeGeneratedPluginContribution.decode(
            lowering, ledger: ledger, artifacts: artifacts, limits: .standard)
          let target = try store.nativeTarget(
            for: DeploymentConstruction.generatedRoute(lowering, ledger: ledger))
          if try store.materializationReceipt(for: target) != nil { return ("current", nil) }
          let budget = NativeDocumentBudget(
            limits: .init(
              storage: LedgerLimits.standard.resourceBytes,
              work: LedgerLimits.standard.encodedBytes,
              nodes: LedgerLimits.standard.nodes, depth: LedgerLimits.standard.depth,
              uninterruptedBytes: LedgerLimits.standard.keyBytes))
          let files = try generatedPluginFiles(
            contribution, target: target, values: .init([:]), environment: store.environment,
            budget: budget)
          return try generatedTreeMatches(contribution, target: target, files: files)
            ? ("current", nil) : ("drifted", "managed generated native container changed")
        }
      }
      if deployment.route.hasSuffix("-components@1"),
        let lowering = ledger.lowerings.first(where: { $0.deployments.contains(deployment.id) })
      {
        guard permitReplay else {
          return ("unverified", "This native layout needs resource replay to verify drift.")
        }
        let siblings = Set(ledger.deployments.filter { $0.target == deployment.target }.map(\.id))
        let contributors = ledger.lowerings.filter {
          $0.format.hasSuffix("-components@1") && !siblings.isDisjoint(with: $0.deployments)
        }
        return try LedgerReplay.withLockedResources(
          ledger, store: store, roots: roots, limits: .standard,
          lowerings: Set(contributors.map(\.id)), offline: offline
        ) {
          artifacts, _, _ in
          let table = Dictionary(uniqueKeysWithValues: artifacts.map { ($0.name, $0) })
          let contribution = try NativeComponentLayoutsV1.contribution(
            lowering, ledger: ledger,
            artifacts: try lowering.artifacts.map { item in
              guard let artifact = table[item.name] else {
                throw CoreError.invalidState("missing sealed native output")
              }
              return artifact
            }, limits: .standard)
          guard
            let index = contribution.outputs.indices.first(where: {
              lowering.id + ":" + String($0) == deployment.id
            })
          else {
            throw CoreError.invalidState("missing native deployment output")
          }
          let output = contribution.outputs[index]
          let target = try store.nativeTarget(
            for: DeploymentConstruction.physicalRoute(
              DeploymentConstruction.route(output, request: contribution.request), ledger: ledger,
              store: store))
          let privateGeneration = try store.materializationReceipt(for: target) != nil
          if privateGeneration {
            switch output.content {
            case .file, .nativePlugin, .generatedLSPPlugin, .hook, .orderedPermissions: break
            default: return ("current", nil)
            }
          }
          let budget = NativeDocumentBudget(
            limits: .init(
              storage: LedgerLimits.standard.resourceBytes,
              work: LedgerLimits.standard.encodedBytes, nodes: LedgerLimits.standard.nodes,
              depth: LedgerLimits.standard.depth, uninterruptedBytes: LedgerLimits.standard.keyBytes
            ))
          let matches: Bool
          switch output.content {
          case .file(_, let bytes): matches = try Data(contentsOf: url) == bytes
          case .member(let member, let value):
            let document = try NativeDocument(
              bytes: Data(contentsOf: url), format: output.route.documentFormat!, budget: budget)
            let expected = try componentValue(
              value, values: nil, selected: ledger, store: store, roots: roots)
            if case .cursorPlugin = member, case .object(let fields) = expected {
              matches = try fields.allSatisfy { key, value in
                try document.read(.init(keys: member.keys + [key]))?.value == value
              }
            } else {
              matches = try document.read(.init(keys: member.keys))?.value == expected
            }
          case .claudePermissions(let policy):
            let document = try NativeDocument(
              bytes: Data(contentsOf: url), format: .json, budget: budget)
            var expected: [(String, NativeValue)] = []
            for (key, strings) in [
              ("allow", policy.allow), ("ask", policy.ask), ("deny", policy.deny),
            ] {
              if let strings { expected.append((key, .array(strings.map(NativeValue.string)))) }
            }
            if let mode = policy.defaultMode { expected.append(("defaultMode", .string(mode))) }
            matches = try expected.allSatisfy {
              try document.read(.init(keys: ["permissions", $0.0]))?.value == $0.1
            }
          case .nativePlugin(_, let resource, _):
            let observed = try LedgerResources.capture(url, embed: false, limits: .standard)
            matches =
              observed.hash == ledger.resources[resource]?.hash
              && observed.entries.map(\.executable)
                == ledger.resources[resource]?.entries.map(\.executable)
          case .ignore:
            var patterns: [String] = []
            for candidate in contributors {
              let other = try NativeComponentLayoutsV1.contribution(
                candidate, ledger: ledger,
                artifacts: try candidate.artifacts.map { item in
                  guard let artifact = table[item.name] else {
                    throw CoreError.invalidState("missing sealed native output")
                  }
                  return artifact
                }, limits: .standard)
              for output in other.outputs {
                let target = try store.nativeTarget(
                  for: DeploymentConstruction.physicalRoute(
                    DeploymentConstruction.route(output, request: other.request), ledger: ledger,
                    store: store))
                if target.url.path == url.path, case .ignore(let lines) = output.content {
                  patterns += lines
                }
              }
            }
            let text = try String(contentsOf: url, encoding: .utf8)
            let opening = "# >>> agents context ignore v1\n"
            let closing = "# <<< agents context ignore v1\n"
            matches =
              text.components(separatedBy: opening).count == 2
              && text.components(separatedBy: closing).count == 2
              && text.contains(opening + patterns.joined(separator: "\n") + "\n" + closing)
          case .generatedLSPPlugin(_, let manifestPath, let manifest):
            let captured = try LedgerResources.capture(url, embed: false, limits: .standard)
            let paths = Set([
              ".", manifestPath, (manifestPath as NSString).deletingLastPathComponent,
            ])
            let document = try NativeDocument(
              bytes: Data(contentsOf: url.appendingPathComponent(manifestPath)), format: .json,
              budget: budget)
            matches =
              try captured.entries.allSatisfy {
                paths.contains($0.path) && !$0.executable
              }
              && generatedManifestMatches(
                manifest, observed: document.read(.init(keys: []))?.value, selected: ledger,
                privateGeneration: privateGeneration, store: store, roots: roots)
          case .hook, .orderedPermissions, .registration:
            let document = try NativeDocument(
              bytes: Data(contentsOf: url), format: output.route.documentFormat!, budget: budget)
            let state = try store.readCheckoutState()
            let applied = state?.appliedLedger ?? ledger
            let identity = try CheckoutReconciler.identity(deployment, in: ledger, roots: roots)
            let local = try applied.deployments.first {
              try CheckoutReconciler.identity($0, in: applied, roots: roots) == identity
            }
            guard let local,
              let authority = applied.nativeAuthorities?.first(where: {
                (try? $0.target.resolve(roots: roots)) == url
              })
            else {
              return ("unverified", "managed native occurrence authority is missing")
            }
            let records = authority.regions.filter { $0.deployments.contains(local.id) }
            let expected: [NativeValue]
            switch output.content {
            case .hook(let hook):
              expected = [
                try componentValue(
                  hook.value, values: nil, selected: ledger, store: store, roots: roots)
              ]
            case .registration(let path, let excluded):
              expected = Self.registrationValues(path, excluded).map(\.1)
            case .orderedPermissions(let rules):
              expected = rules.map {
                .object([
                  "action": .string($0.tool), "resource": .string($0.resource),
                  "effect": .string($0.effect.rawValue),
                ])
              }
            default: expected = []
            }
            matches =
              try records.count == expected.count
              && zip(records, expected).allSatisfy { record, value in
                let region = try NativeAuthorityComposition.region(
                  record.path, document: document,
                  arrays: store.materializationReceipt(for: target)?.nativeArrays ?? [])
                return try privateGeneration
                  ? document.read(region) != nil : document.read(region)?.value == value
              }
          }
          return matches ? ("current", nil) : ("drifted", "managed native contribution changed")
        }
      }
      let bytes = try FileSystem.read(at: url)
      let hash =
        deployment.ownership == .importBlock
        ? try InstructionTargets.ownedImportBytes(bytes).map {
          "sha256:" + FileHash.sha256Hex(data: $0)
        }
        : "sha256:" + FileHash.sha256Hex(data: bytes)
      return hash == deployment.expectedHash
        ? ("current", nil) : ("drifted", "managed instructions changed")
    } catch {
      return (
        "unverified", "managed target could not be verified; inspect ownership, format and access"
      )
    }
  }
}
