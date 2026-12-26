import Foundation
import KagomeCore
import KagomeInstructions
import KagomeSkills
import NativeDocuments

protocol ResourceReconciler {
  associatedtype Resource
  var plan: ReconcileCoordinator { get }
  var previous: ResolvedLedger { get }
  func reconcile(_ resource: Resource) throws
}

extension ResourceReconciler {
  var store: StateStore { plan.store }
  var ledger: ResolvedLedger { plan.ledger }
  var roots: [String: URL] { plan.roots }

  func selected(_ outputs: NativeOutputs) throws -> Bool {
    try outputs.next.contains {
      try plan.isSelected(
        $0.contribution.component, in: ledger, recipients: $0.contribution.recipients)
    }
      || outputs.old.contains {
        try plan.isSelected(
          $0.contribution.component, in: previous, recipients: $0.contribution.recipients)
      }
  }

  /// A failed retirement preserves the entire preimage unless another edit still needs it.
  func preservingRetirements(
    _ outputs: NativeOutputs, hasServers: Bool = false, _ prepare: () throws -> Void
  ) throws {
    do {
      try prepare()
    } catch {
      let path = outputs.path
      guard outputs.next.isEmpty, !hasServers, plan.writes[path] == nil,
        !plan.deletes.contains(path), !outputs.priorDeployments.isEmpty
      else { throw error }
      let capture = try plan.targets[path] ?? TargetPrecondition(URL(fileURLWithPath: path))
      guard capture.exists else { throw error }
      plan.targets[path] = capture
      plan.fingerprints.append(try capture.displayEvidence(includeContent: false))
      for deployment in outputs.priorDeployments {
        plan.orphan(deployment, path: path, previous: previous)
      }
    }
  }

  func reconcileWhole(
    _ outputs: NativeOutputs, _ prepare: (MaterializationTarget, TargetPrecondition) throws -> Void
  ) throws {
    try preservingRetirements(outputs) {
      guard try selected(outputs) else {
        for entry in outputs.next {
          let privatePlan =
            try store.materializationReceipt(for: entry.target) == nil
            ? nil : store.preparePrivateMaterialization(entry.target)
          try plan.record(
            entry, previous: previous, changed: false, readers: outputs.readers,
            privatePlan: privatePlan, ownership: .generated)
        }
        return
      }
      guard outputs.next.count <= 1, outputs.old.count <= 1,
        let target = (outputs.next.first ?? outputs.old.first)?.target
      else { throw CoreError.invalidState("conflicting native whole-object owners") }
      let capture = try TargetPrecondition(target.url).capturingPublicationAccess()
      plan.targets[outputs.path] = capture
      plan.fingerprints.append(try capture.displayEvidence(includeContent: false))
      try prepare(target, capture)
    }
  }

  func retireWhole(
    _ outputs: NativeOutputs, target: MaterializationTarget, exists: Bool, readers: [AgentID],
    privatePlan: PreparedPrivateMaterialization?
  ) {
    guard let entry = outputs.old.first,
      let deployment = previous.deployments.first(where: { $0.id == entry.id })
    else { return }
    if exists { plan.deletes.insert(outputs.path) }
    plan.changes.append(
      .init(
        deployment: deployment, url: target.url, before: nil, after: nil,
        changed: exists, native: true, retired: true, accessChange: privatePlan?.accessChange,
        effectiveReaders: readers, privateMaterialization: privatePlan != nil,
        symbolicBefore: previous.components[entry.contribution.component]?.payload))
  }
}

/// One prepared physical replacement owns all logical contributions at that destination.
package final class ReconcileCoordinator: PreparedEvidence {
  package private(set) var ledger: ResolvedLedger
  package internal(set) var changes: [AggregatedChange] = []
  package internal(set) var fingerprints: [String] = []
  let priorBundles: [CheckoutBundleReceipt]
  package internal(set) var currentBundles = [String: CheckoutBundleReceipt]()
  package var supplementalChanges = false
  var antigravityConflicts: [String] = []
  private(set) var orphanIDs = Set<String>()
  private var priorArtifacts = [String: ReplayedArtifact]()
  private var appliedArtifacts = [String: ReplayedArtifact]()
  private var orphans = [DriftedOrphanRecord]()
  package internal(set) var legacyPruned = [String]()
  var cursorConflicts: [String] = []
  package var instructionConflicts: [String] { antigravityConflicts + cursorConflicts }
  package internal(set) var instructionDecisionLocations: [URL] = []
  package internal(set) var needsRetainedArtifactPublication = false
  package var hasDeferredLedgerEvidence: Bool { !nativePrivateWrites.isEmpty }
  let store: StateStore
  let roots: [String: URL]
  let resources: [String: URL]
  let snapshotRoots: [String: URL]
  let replace: Bool
  let cold: Bool
  private var untouched = Set<String>()
  private let hostAgents: Set<AgentID>?
  private let hostTargets: Set<HostPluginIdentity>?
  private let selectedAgents: Set<AgentID>?
  private let selectedKinds: Set<DeclaredComponentKind>?
  private let selectedNames: Set<String>
  private let selectedIdentities: Set<String>?
  private let retargetedInstructions: Set<String>
  var unownedInstructions: [String] = []
  var unownedSkills: [String] = []
  var targets: [String: TargetPrecondition] = [:]
  var writes: [String: FileTransaction.Source] = [:]
  var archiveDestinations: [String: ArchiveDeploymentAccess] = [:]
  var deletes = Set<String>()
  private var capsules: [String: URL] = [:]
  private(set) var skillTargets: [String: SkillInstallationTarget] = [:]
  var skillWritePaths = Set<String>()
  var skillDeletePaths = Set<String>()
  var skillContent: [String: (String, [String: Bool])] = [:]
  var privateWrites:
    [(PreparedPrivateMaterialization, Set<String>, (RuntimeBindingValues) throws -> Data)] = []
  var nativePrivateWrites:
    [(
      PreparedPrivateMaterialization, Set<String>,
      (RuntimeBindingValues) throws -> PrivateMaterializationResult
    )] = []
  var privateTrees: [(PreparedPrivateMaterialization, [PrivateTreeEntry])] = []
  var resourceEvidence: [TargetPrecondition] = []
  var cursorPublications: [HostPluginConfigurationRoute.CursorPublication] = []
  var staleCursorHostReceipts: Set<String> = []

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
    agents: Set<AgentID>? = nil, hostAgents: Set<AgentID>? = nil,
    hostTargets: Set<HostPluginIdentity>? = nil, lockMissing: Bool = false,
    legacy: [SkillLinkAudit.Finding] = [],
    priorOrphans: [DriftedOrphanRecord] = [], priorBundles: [CheckoutBundleReceipt] = []
  ) throws {
    self.priorBundles = priorBundles
    self.ledger = ledger
    self.store = store
    self.roots = roots
    resources = replayed.files
    snapshotRoots = replayed.snapshotRoots
    self.replace = replace
    if ledger.sources.values.contains(where: { $0.archive != nil }) {
      try SourceCache(store: store).requireArchivePublicationAccess()
    }
    for target in installations { skillTargets[target.url.path] = target }
    self.cold = cold
    self.hostAgents = hostAgents
    self.hostTargets = hostTargets
    selectedAgents = agents
    selectedKinds = kinds
    selectedNames = names
    self.selectedIdentities = selectedIdentities
    self.retargetedInstructions = retargetedInstructions
    let retainedArtifactEvidence = try prepareResources(workspace: workspace)
    func nativeOutput(_ lowering: LockedLowering) -> Bool {
      lowering.format.hasSuffix("-components") || lowering.format.hasSuffix("-generated-plugin")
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
      where deployment.route != "agents/skill"
        && !InstructionLocations.isInstructionFormat(deployment.route)
      {
        let path = try installationURL(deployment)
        if try TargetPrecondition(path).exists {
          throw CoreError.invalidState("restore facet.lock before reconciling installed files")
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
        prune: prune, agents: agents, selected: { try isSelected($0, in: $1, recipients: $2) })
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
      let skills = SkillReconciler(
        plan: self, previous: previous, retainedArtifactEvidence: retainedArtifactEvidence,
        verifyPriorSkillLinks: verifyPriorSkillLinks, lockMissing: lockMissing)
      try skills.pruneLegacy(legacy)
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
      let units = try DeploymentIR(plan: self).units(
        candidate: candidate, previous: previous, artifacts: artifacts,
        priorArtifacts: priorArtifacts)
      let instructions = InstructionReconciler(plan: self, previous: previous)
      let rules = RuleReconciler(plan: self, previous: previous, lockMissing: lockMissing)
      let documents = NativeDocumentReconciler(
        plan: self, previous: previous, changingAccess: changingAccess)
      let containers = NativeContainerReconciler(
        plan: self, previous: previous, artifacts: artifacts, workspace: workspace,
        changingAccess: changingAccess)
      for unit in units {
        switch unit {
        case .skill(let file): try skills.reconcile(file)
        case .instruction(let file): try instructions.reconcile(file)
        case .rule(let rule, let file): try rules.reconcile((rule, file))
        case .document(let document): try documents.reconcile(document)
        case .container(let container): try containers.reconcile(container)
        }
      }
    }
    orphans = Array(Set(orphans)).sorted {
      ($0.path, $0.component, $0.name, $0.region ?? "") < (
        $1.path, $1.component, $1.name, $1.region ?? ""
      )
    }
    try validate()
  }

  private func prepareResources(workspace: URL) throws -> [String: TargetPrecondition] {
    for (id, file) in resources where ledger.resources[id]?.kind != .liveEdit {
      if let resource = ledger.resources[id], resource.kind == .git,
        try file.standardizedFileURL == resourceDestination(id).standardizedFileURL
      {
        continue
      }
      resourceEvidence.append(try TargetPrecondition(file))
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
    return retainedArtifactEvidence
  }

  func selected(_ deployment: LedgerDeployment, in ledger: ResolvedLedger) throws -> Bool {
    if let agents = selectedAgents, !deployment.recipients.isEmpty,
      agents.isDisjoint(with: deployment.recipients)
    {
      return false
    }
    return try deployment.owners.contains { try isSelected($0, in: ledger) }
  }

  func orphan(
    _ deployment: LedgerDeployment, path: String, previous: ResolvedLedger,
    reason: String = "installed content differs from the applied version", region: String? = nil
  ) {
    orphanIDs.insert(deployment.id)
    for owner in deployment.owners {
      guard let component = previous.components[owner] else { continue }
      let kind: DriftedOrphanRecord.Kind =
        deployment.route == "agents/skill"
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

  func resourceDestination(_ id: String, in selected: ResolvedLedger? = nil) throws -> URL {
    try (selected ?? ledger).resourceDestination(id, store: store, roots: roots)
  }

  func installationURL(_ deployment: LedgerDeployment) throws -> URL {
    if let rule = InstructionLocations.Rule(rawValue: deployment.route) {
      guard deployment.target.root == rule.root(in: store.scope) else {
        throw CoreError.invalidState("\(rule.agent.displayName) rule belongs to another scope")
      }
      return try rule.file(deployment.target.path, store: store)
    }
    guard deployment.route == "agents/skill" else {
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

  func isSelected(_ id: String, in selected: ResolvedLedger, recipients: [AgentID] = [])
    throws -> Bool
  {
    if let selectedAgents, !recipients.isEmpty && selectedAgents.isDisjoint(with: recipients) {
      return false
    }
    guard !untouched.contains(id), let c = selected.components[id] else { return false }
    if let hostAgents, !c.isHostPlugin(for: hostAgents) { return false }
    if let hostTargets {
      return (recipients.isEmpty ? c.recipients : recipients).contains {
        hostTargets.contains(.init(c.name, $0))
      }
    }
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

  func location(_ target: MaterializationTarget) -> LedgerLocation {
    let parts = target.path.split(separator: "/", maxSplits: 1)
    return .init(kind: .registered, root: String(parts[0]), path: String(parts[1]))
  }

  func recordNativeAuthority(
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

  func bind(_ deployment: LedgerDeployment, to lowering: LockedLowering) {
    ledger.deployments.removeAll { $0.id == deployment.id }
    ledger.deployments.append(deployment)
    if let index = ledger.lowerings.firstIndex(where: { $0.id == lowering.id }),
      !ledger.lowerings[index].deployments.contains(deployment.id)
    {
      ledger.lowerings[index].deployments.append(deployment.id)
    }
  }

  func record(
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
    bind(deployment, to: entry.lowering)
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

  package func validate(excludingTargets excluded: Set<String> = []) throws {
    for (path, access) in archiveDestinations where !excluded.contains(path) {
      try access.validate()
    }
    for change in changes
    where
      (change.deployment.route == "agents/instructions"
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
        PathSafety.isLexicallyContained(path, in: $0)
          || PathSafety.isLexicallyContained($0, in: path)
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
      PathSafety.isLexicallyContained(evidence.url, in: URL(fileURLWithPath: $0))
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
        : store.deploymentDirectory.appendingPathComponent(
          "artifact-content/" + String(id.dropFirst(7)))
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

extension ReconcileCoordinator {
  /// Observes only the owned region. Private receipts validate the entire physical preimage.
  package static func inspectDeployment(
    _ deployment: LedgerDeployment, ledger: ResolvedLedger, store: StateStore,
    roots admittedRoots: [String: URL]? = nil, applied: ResolvedLedger, permitReplay: Bool = true,
    offline: Bool = false
  ) throws -> (status: String, diagnostic: String?) {
    let roots = admittedRoots ?? store.ledgerRoots
    if let rule = InstructionLocations.Rule(rawValue: deployment.route) {
      return RuleReconciler.inspect(rule, deployment: deployment, store: store)
    }
    let url = try deployment.target.resolve(roots: roots)
    guard FileManager.default.fileExists(atPath: url.path) else {
      return ("missing", "managed target is missing")
    }
    do {
      if deployment.route == "agents/skill" {
        return try SkillReconciler.inspect(
          deployment, at: url, ledger: ledger, store: store, roots: roots)
      }
      if deployment.ownership == .ownedValues,
        let lowering = ledger.lowerings.first(where: { $0.deployments.contains(deployment.id) }),
        lowering.format.hasSuffix("-mcp")
      {
        return try NativeDocumentReconciler.inspectServer(
          lowering, at: url, ledger: ledger, store: store, roots: roots)
      }
      if deployment.route.hasSuffix("-generated-plugin"),
        let lowering = ledger.lowerings.first(where: { $0.deployments.contains(deployment.id) })
      {
        guard permitReplay else {
          return ("unverified", "This native layout needs resource replay to verify drift.")
        }
        return try LedgerReplay.withLockedResources(
          ledger, store: store, roots: roots, limits: .standard,
          lowerings: [lowering.id], offline: offline
        ) { artifacts, _, _ in
          try NativeContainerReconciler.inspectGenerated(
            lowering, artifacts: artifacts, ledger: ledger, store: store)
        }
      }
      if deployment.route.hasSuffix("-components"),
        let lowering = ledger.lowerings.first(where: { $0.deployments.contains(deployment.id) })
      {
        guard permitReplay else {
          return ("unverified", "This native layout needs resource replay to verify drift.")
        }
        let siblings = Set(ledger.deployments.filter { $0.target == deployment.target }.map(\.id))
        let contributors = ledger.lowerings.filter {
          $0.format.hasSuffix("-components") && !siblings.isDisjoint(with: $0.deployments)
        }
        return try LedgerReplay.withLockedResources(
          ledger, store: store, roots: roots, limits: .standard,
          lowerings: Set(contributors.map(\.id)), offline: offline
        ) {
          artifacts, _, _ in
          let table = Dictionary(uniqueKeysWithValues: artifacts.map { ($0.name, $0) })
          let contribution = try NativeComponentLayouts.contribution(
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
          let budget = DeploymentIR.nativeBudget()
          let matches: Bool
          switch output.content {
          case .file(_, let bytes): matches = try Data(contentsOf: url) == bytes
          case .member(let member, let value):
            let document = try NativeDocument(
              bytes: Data(contentsOf: url), format: output.route.documentFormat!, budget: budget)
            let expected = try DeploymentIR.componentValue(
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
            let observed = try LedgerResources.capture(
              url, embed: false, limits: .standard, filter: .init())
            matches =
              observed.hash == ledger.resources[resource]?.hash
              && observed.entries.map(\.executable)
                == ledger.resources[resource]?.entries.map(\.executable)
          case .ignore:
            var patterns: [String] = []
            for candidate in contributors {
              let other = try NativeComponentLayouts.contribution(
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
              && NativeContainerReconciler.generatedManifestMatches(
                manifest, observed: document.read(.init(keys: []))?.value, selected: ledger,
                privateGeneration: privateGeneration, store: store, roots: roots)
          case .hook, .orderedPermissions, .registration:
            let document = try NativeDocument(
              bytes: Data(contentsOf: url), format: output.route.documentFormat!, budget: budget)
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
                try DeploymentIR.componentValue(
                  hook.value, values: nil, selected: ledger, store: store, roots: roots)
              ]
            case .registration(let path, let excluded):
              expected = NativeDocumentReconciler.registrationValues(path, excluded).map(\.1)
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
      return try InstructionReconciler.inspect(deployment, at: url)
    } catch {
      return (
        "unverified", "managed target could not be verified; inspect ownership, format and access"
      )
    }
  }
}

extension ReconcileCoordinator {
  /// Compose sibling document keys with the already prepared native write.
  package func editSettings(_ url: URL, transform: (Data?) throws -> Data?) throws {
    let capture = try TargetPrecondition.readingFile(url)
    let path = url.path
    let before: Data?
    if case .data(let bytes) = writes[path] {
      before = bytes
    } else if deletes.contains(path) {
      before = nil
    } else {
      before = capture.bytes
    }
    guard let after = try transform(before), after != before else { return }
    guard !changes.contains(where: { $0.url.path == path && $0.privateMaterialization }) else {
      throw CoreError.invalidState("Cannot combine plugin settings with private materialization.")
    }
    targets[path] = capture.evidence
    deletes.remove(path)
    writes[path] = .data(after)
    supplementalChanges = true
    fingerprints.append(try capture.evidence.displayEvidence(includeContent: false))
    fingerprints.append(FileHash.sha256Hex(data: after))
  }

  package func retireBundle(_ receipt: CheckoutBundleReceipt) throws -> Bool {
    let url = URL(fileURLWithPath: receipt.destinationPath)
    let target = try HostPluginConfigurationRoute.plannedAntigravityBundleURL(
      id: url.lastPathComponent, store: store)
    guard target.path == receipt.destinationPath,
      receipt.registrationPath == HostPluginConfigurationRoute.antigravityLocalPluginsPath + "/"
        + url.lastPathComponent
    else { throw CoreError.unsafePath("Invalid bundle receipt destination.") }
    let capture = try TargetPrecondition(target)
    targets[target.path] = capture
    fingerprints.append(try capture.displayEvidence(includeContent: false))
    guard capture.exists else { return true }
    guard !capture.isSymbolicLink,
      (try? HostPluginBundleTree.installedDigest(at: target)) == receipt.bundleDigest
    else { return false }
    deletes.insert(target.path)
    supplementalChanges = true
    return true
  }
}
