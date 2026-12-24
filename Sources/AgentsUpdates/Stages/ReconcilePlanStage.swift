import AgentsCore
import AgentsInstructions
import AgentsManifest
import AgentsSkills
import Components
import Foundation

final class ReconcilePlanStage {
  /// The workspace and replayed files are valid until the preparation callback returns.
  struct Deployment {
    let scope: ScopeAdmission
    let intent: ExecutionIntent
    let selection: ResolvedSelection
    let organization: OrganizationInstallEvaluation
    let initialFindings: [OrganizationPolicyFinding]
    var legacy: [SkillLinkAudit.Finding]
    var repositoryDesired: ResolvedLedger?
    var next: ResolvedLedger
    let change: DeclarationChange?
    var artifacts: [ReplayedArtifact]
    var resources: ReplayedResources
    let workspace: URL
    var decisionInputs: [TargetPrecondition]
    var originalInputs: [TargetPrecondition]
    let retargetedInstructions: Set<String>
    let bundlePublications: [BundleSourceInputs.Publication]
    let bundleRemovals: [TargetPrecondition]
    let acquisitions: GitAcquisitionCaptures
    let preserveLedger: Bool
  }

  static func withPlan<T>(
    _ graph: GraphLinkStage.Output, checkpoint: (String) throws -> Void,
    marketplaceLock: ((MarketplaceLockPlan) throws -> T)?,
    instructionPreview: ((CombinedUpdateReport) throws -> T)?,
    _ body: (ReconcilePlanStage) throws -> T
  ) throws -> T {
    let scope = graph.scope
    let intent = graph.intent
    var selection = graph.selection
    let organization = graph.organization
    let initialFindings = graph.initialFindings
    let store = scope.store
    let roots = scope.roots
    let baseline = scope.baseline
    let previous = scope.previous
    let deployed = scope.deployed
    let declaration = scope.declaration
    let sourcePolicy = scope.sourcePolicy
    let watch = scope.watch
    func reconcile(_ deployment: Deployment) throws -> T {
      try deployment.withPersonal { try body(Self($0)) }
    }
    switch graph.content {
    case .locked(let next, let acquisitions):
      let legacy = try scope.admit(next, selection: selection, intent: intent)
      return try LedgerReplay.withLockedResources(
        next, store: store, roots: roots, limits: .standard,
        offline: intent.restoresOffline,
        sourcePolicy: sourcePolicy.effective,
        requireRecordedTransport: organization.evaluator.requiresRecordedGitOrigin,
        acquisitions: acquisitions, previous: intent.deployPendingMarketplace ? previous : nil
      ) { artifacts, resources, workspace in
        let publications = try MarketplaceGraphChange.restoreProducers(
          next.marketplaceGraph, replayed: resources.files, store: store)
        let removals =
          try intent.deployPendingMarketplace
          ? MarketplaceGraphChange.pruneProducers(
            previous: previous, next: next, store: store, roots: roots,
            declaration: declaration, watch: watch) : []
        return try reconcile(
          Deployment(
            scope: scope, intent: intent, selection: selection, organization: organization,
            initialFindings: initialFindings, legacy: legacy,
            next: next,
            change: nil, artifacts: artifacts, resources: resources,
            workspace: workspace,
            decisionInputs: [], originalInputs: [],
            retargetedInstructions: [], bundlePublications: publications,
            bundleRemovals: removals, acquisitions: acquisitions, preserveLedger: false))
      }
    case .linked(let compilation):
      let session = compilation.session
      let linked = compilation.linked
      let frozen = compilation.frozen
      let candidate = compilation.candidate
      let change = compilation.change
      let platform = compilation.platform
      let retargetedInstructions = compilation.retargetedInstructions
      let bundleSources = compilation.bundleSources
      if let instructionPreview {
        let complete = try DeploymentConstruction.complete(
          frozen.ledger, linked: linked, store: store, previous: previous, platform: platform,
          roots: roots, session: session)
        return try instructionPreview(
          InstructionOutputPreview.report(
            complete, previous: previous, store: store, baseline: baseline, roots: roots,
            sourcePolicy: sourcePolicy, organization: organization,
            initialFindings: initialFindings,
            acquisitions: session.acquisitions))
      }
      let lowered = try DeploymentConstruction.lowerNative(
        linked: linked, frozen: frozen, scope: store.scope, platform: platform)
      let native = try MarketplaceChanges.pin(
        lowered, declaration: candidate, previous: previous, marketplace: intent.marketplace,
        store: store,
        sourceIDs: frozen.sources, producers: bundleSources.producers)
      let migration = try AntigravityLedgerMigration(previous: previous, next: native)
      let projectedPrevious = migration.projecting(previous, as: native)
      if marketplaceLock != nil {
        let identities = try MarketplaceGraphChange.deploymentIdentities(
          from: previous, to: native, roots: roots)
        try LedgerImpact.requireProtected(
          previous: projectedPrevious, next: native, kinds: Set(DeclaredComponentKind.allCases),
          roots: roots,
          selectedIdentities: identities)
      }
      if let installation = compilation.bundle {
        let selected = try installation.selectedIdentities(native, roots: roots)
        if intent.marketplace == nil {
          selection.selectedIdentities = selected
        }
      }
      try scope.requireRoutes(for: native)
      let filtered =
        selection.kinds != nil || !selection.names.isEmpty || selection.selectedIdentities != nil
      if filtered {
        let kinds = selection.kinds ?? Set(DeclaredComponentKind.allCases)
        try LedgerImpact.requireProtected(
          previous: projectedPrevious, next: native, kinds: kinds, names: Set(selection.names),
          roots: roots, selectedIdentities: selection.selectedIdentities,
          hostAgents: selection.hostAgents, retargetedInstructions: retargetedInstructions)
      }
      let complete = try DeploymentConstruction.complete(
        native, linked: linked, store: store, previous: scope.hasLock ? deployed : previous,
        platform: platform, roots: roots,
        session: session)
      let desired = complete.ledger
      let legacy =
        try marketplaceLock == nil ? scope.admit(desired, selection: selection, intent: intent) : []
      let originals = try linked.components.flatMap { c -> [TargetPrecondition] in
        if case .skill(_, .edit, _) = c.payload { return [] }
        return try c.resources.filter { $0.snapshot.revision == "live" }.map {
          try TargetPrecondition(session.resource(snapshot: $0.snapshot, path: $0.path))
        }
      }
      let originalInputs = originals + compilation.importInputs + bundleSources.preconditions
      try checkpoint("plan.skills")
      return try LedgerReplay.withPreparedLowerings(
        desired, store: store, roots: roots, limits: .standard,
        sourcePolicy: sourcePolicy.effective,
        requireRecordedTransport: organization.evaluator.requiresRecordedGitOrigin,
        acquisitions: session.acquisitions, previous: previous, borrowed: session
      ) { sealed, artifacts, resources, workspace in
        try migration.prove(previous: previous, sealed: sealed, inputs: resources)
        var next = sealed
        try next.retainReachableContentObjects()
        try MarketplaceGraphChange.validateProducers(
          next.marketplaceGraph, replayed: resources.files)
        if let marketplaceLock, let graphChange = intent.marketplace?.graphChange {
          return try marketplaceLock(
            MarketplaceLockPlan(
              store: store, baseline: baseline, sourcePolicy: sourcePolicy,
              organization: organization, initialFindings: initialFindings,
              graphChange: graphChange, previous: previous, desired: next, declaration: change,
              roots: roots, resources: resources.files,
              decisionInputs: complete.inputs,
              originalInputs: originalInputs,
              acquisitions: session.acquisitions))
        }
        func prepare(
          _ next: ResolvedLedger, _ artifacts: [ReplayedArtifact], _ resources: ReplayedResources,
          _ workspace: URL, preserveLedger: Bool = false
        ) throws -> T {
          let removals = try MarketplaceGraphChange.pruneProducers(
            previous: previous, next: next, store: store, roots: roots,
            declaration: candidate, watch: watch)
          return try reconcile(
            Deployment(
              scope: scope, intent: intent, selection: selection, organization: organization,
              initialFindings: initialFindings, legacy: legacy,
              next: next,
              change: change, artifacts: artifacts, resources: resources,
              workspace: workspace,
              decisionInputs: complete.inputs,
              originalInputs: originalInputs,
              retargetedInstructions: retargetedInstructions,
              bundlePublications: bundleSources.publications, bundleRemovals: removals,
              acquisitions: session.acquisitions, preserveLedger: preserveLedger))
        }
        if filtered, change == nil,
          migration.onlyRepresentationChanged(previous: previous, sealed: next, deployed: deployed)
        {
          return try LedgerReplay.withLockedResources(
            previous, store: store, roots: roots, limits: .standard,
            sourcePolicy: sourcePolicy.effective,
            requireRecordedTransport: organization.evaluator.requiresRecordedGitOrigin,
            acquisitions: session.acquisitions
          ) { artifacts, resources, workspace in
            try prepare(previous, artifacts, resources, workspace, preserveLedger: true)
          }
        }
        return try prepare(next, artifacts, resources, workspace)
      }
    }
  }

  let graph: Deployment
  let report: CombinedUpdateReport
  let workspacePolicy: OrganizationWorkspaceInspection

  struct Admission {
    let fingerprint: String
    let baseline: StatePrecondition
    let sourcePolicy: SourcePolicySnapshot
    let organizationPolicy: OrganizationPolicySnapshot
    let workspacePolicy: OrganizationWorkspaceInspection

    func validate() throws {
      try baseline.validate()
      try sourcePolicy.validate()
      try organizationPolicy.validate()
      try workspacePolicy.validate()
    }
  }

  var admission: Admission {
    .init(
      fingerprint: report.displayedFingerprint, baseline: graph.scope.baseline,
      sourcePolicy: graph.scope.sourcePolicy, organizationPolicy: graph.organization.policy,
      workspacePolicy: workspacePolicy)
  }
  let next: ResolvedLedger
  let reconciliation: ReconcileCoordinator
  let pins: MaterializedPinPlan
  let ledgerReplacement: Data?
  let ownership: CheckoutOwnership
  let checkout: CheckoutState
  let stageCheckout: Bool
  let inputs: UpdateInputs
  let receipts: [InstallResult]

  private init(_ graph: Deployment) throws {
    self.graph = graph
    let intent = graph.intent
    let selection = graph.selection
    let store = graph.scope.store
    let baseline = graph.scope.baseline
    let sourcePolicy = graph.scope.sourcePolicy
    let previous = graph.scope.previous
    let deployed = graph.scope.deployed
    let roots = graph.scope.roots
    let state = graph.scope.state
    let installations = Array(graph.scope.installations.values)
    let organization = graph.organization
    let next = graph.next
    let change = graph.change
    let resources = graph.resources.files
    let decisionInputs = graph.decisionInputs
    let bundlePublications = graph.bundlePublications
    let bundleRemovals = graph.bundleRemovals
    inputs = try UpdateInputs(
      ledger: next, roots: roots, resources: resources, decisions: decisionInputs,
      originals: graph.originalInputs + bundlePublications.map(\.destination) + bundleRemovals,
      overlay: graph.scope.overlay)
    let lockBytes = try baseline.bytes(for: store.resolvedURL)
    let lockMissing = lockBytes == nil
    let missingRestore = intent.restoring && lockMissing
    var retirementBaseline = previous
    let recipients: Set<AgentID>?
    switch intent.operation {
    case .update, .restore, .deployPending:
      if intent.options.pruneObsolete == false { retirementBaseline = ResolvedLedger() }
      recipients = selection.agents.map(Set.init)
    default: recipients = selection.hostAgents
    }
    let ownership = try CheckoutOwnership(graph: graph, missingRestore: missingRestore)
    var prior = ownership.previous
    if store.scope == .project, !intent.hostRemovals.isEmpty {
      prior = try CheckoutReconciler.releasingProjectPlugins(
        prior, names: Set(selection.names), agents: Set(intent.hostRemovals.map { $0.target.agent })
      )
    }
    reconciliation = try ReconcileCoordinator(
      ledger: next, previous: prior,
      artifacts: graph.artifacts,
      resources: graph.resources, workspace: graph.workspace, store: store, roots: roots,
      replace: intent.options.replace,
      changingAccess: intent.options.changingAccess, kinds: selection.kinds,
      names: Set(selection.names), selectedIdentities: selection.selectedIdentities,
      installations: installations, retargetedInstructions: graph.retargetedInstructions,
      offlineBaseline: intent.restoresOffline || sourcePolicy.effective.isConfigured,
      sourcePolicy: sourcePolicy.effective, verifyPriorSkillLinks: intent.deployPendingMarketplace,
      pinBaseline: retirementBaseline, cold: state == nil && previous.nativeAuthorities == nil,
      prune: selection.shouldPrune(intent) && (!lockMissing || ownership.personal),
      agents: recipients, hostAgents: selection.hostAgents, hostTargets: intent.filter.hostTargets,
      lockMissing: lockMissing && !ownership.personal,
      legacy: graph.legacy,
      priorOrphans: state?.driftedOrphans ?? [], priorBundles: state?.bundles ?? [])
    if case .catalog(let preparation) = intent.discovery?.addition?.source {
      try preparation.validateStandalone(replacing: reconciliation.changes.map(\.url))
    }
    if case .importing(let imported) = intent.discovery?.addition?.source {
      for resource in imported.proposal.resources
      where resource.selected && resource.requiresStandaloneSource {
        guard
          let source = imported.proposal.sources.first(where: { $0.alias == resource.sourceAlias })?
            .declaration,
          source.kind == .local
        else { continue }
        let sourceEnvironment = source.environment?.runtime ?? store.environment
        let identity = try source.identity(environment: sourceEnvironment)
        let root = URL(fileURLWithPath: String(identity.dropFirst(6)))
        if reconciliation.changes.contains(where: {
          PathSafety.isContained(root, in: $0.url) || PathSafety.isContained($0.url, in: root)
        }) {
          throw CoreError.invalidState(
            "import requires an independent authoring source before replacing its installed content"
          )
        }
      }
    }
    self.ownership = ownership
    checkout = try ownership.checkout(reconciliation)
    try ownership.checkTargets(reconciliation, checkout: checkout)
    var portable =
      graph.preserveLedger
      ? previous
      : try CheckoutReconciler.portable(
        graph.repositoryDesired ?? next, pin: previous, applied: reconciliation.ledger, roots: roots
      )
    if let targets = intent.filter.hostTargets, !intent.filter.excludedHosts.isEmpty {
      // Keep prior pins for blocked hosts, including retired entries on those hosts.
      let blockedAgents = Set(intent.filter.excludedHosts.map(\.agent))
      let retained = previous.lowerings.filter { lowering in
        guard let surface = lowering.layout.object?["surface"]?.text,
          let agent = NativeClientSurface(rawValue: surface)?.agent, blockedAgents.contains(agent)
        else { return false }
        return lowering.inputs.contains { id in
          guard let component = previous.components[id] else { return false }
          return component.isHostPlugin(for: [agent])
            && !targets.contains(.init(component.name, agent))
        }
      }
      if !retained.isEmpty {
        let slice = try CheckoutReconciler.slice(
          previous, lowerings: Set(retained.map(\.id)), projectHostRecipients: true)
        portable = try CheckoutReconciler.merge(
          slice, into: portable, priorArtifacts: [:],
          currentArtifacts: Dictionary(uniqueKeysWithValues: graph.artifacts.map { ($0.name, $0) })
        ).0
      }
    }
    portable.nativeAuthorities = nil
    self.next = portable
    try self.next.validate()
    workspacePolicy = try OrganizationWorkspaceInspection(
      evaluator: organization.evaluator, store: store, ledger: self.next, previous: previous,
      roots: roots, inspectDrift: false)
    let policyReport = try organization.policy.report(
      graph.initialFindings + organization.closure(reconciliation.ledger, roots: roots)
        + workspacePolicy.findings)
    try policyReport.requireAdmission()
    let stagesLedger =
      try baseline.bytes(for: store.declarationURL) != nil || change != nil
      || !lockMissing || previous.deployments != self.next.deployments
    stageCheckout =
      ((stagesLedger && !missingRestore) || ownership.personal)
      && (checkout != state || reconciliation.hasDeferredLedgerEvidence)
    if stagesLedger && intent.operation != .restore && !missingRestore {
      ledgerReplacement = try ResolvedLedgerCodec.replacement(
        self.next, existing: lockBytes, limits: .standard)
    } else {
      ledgerReplacement = nil
    }
    pins = try MaterializedPinPlan(
      selection: selection, restoring: intent.restoring, previous: previous, next: next,
      deployed: deployed,
      applied: checkout.appliedLedger, store: store, roots: roots,
      snapshotRoots: graph.resources.snapshotRoots, workspace: graph.workspace,
      watch: graph.scope.watch)
    let before = try (lockMissing ? previous : deployed).domainProjection(roots: roots)
    let after = try next.domainProjection(roots: roots)
    let allResults = try UpdateReporting.skills(
      previous: lockMissing && !ownership.personal ? previous : deployed, next: next,
      resources: resources,
      changes: reconciliation.changes, store: store, roots: roots,
      lockMissing: lockMissing && !ownership.personal,
      included: selection.kinds == nil || selection.kinds!.contains(.skills),
      selectedIdentities: selection.selectedIdentities, names: Set(selection.names))
    let results =
      selection.names.isEmpty
      ? allResults : allResults.filter { selection.names.contains($0.skill) }
    receipts = results.flatMap(\.installed)
    let publicResults = results.map {
      var result = $0
      result.installed = []
      return result
    }
    func instructionArtifacts(_ ledger: ResolvedLedger) -> [String: String] {
      var result: [String: String] = [:]
      for lowering in ledger.lowerings
      where InstructionLocations.isInstructionFormat(lowering.format)
        || lowering.format == "agents/chatgpt"
        || lowering.format == LockedLowering.instructionCopyFormat
      {
        for artifact in lowering.artifacts {
          result[lowering.format + ":" + artifact.name] = artifact.hash
        }
      }
      return result
    }
    let instructions = try UpdateReporting.instructions(
      before: before.instructions, after: after.instructions,
      changes: reconciliation.changes, ledger: self.next, artifacts: graph.artifacts,
      lockMissing: lockMissing,
      included: selection.kinds == nil || selection.kinds!.contains(.instructions), store: store,
      stateChanged: instructionArtifacts(previous) != instructionArtifacts(self.next)
        || (change != nil && selection.kinds == [.instructions]),
      conflicts: reconciliation.instructionConflicts)
    struct Fingerprint: Encodable {
      let version = 1
      let overlay: String
      let effective: ResolvedLedger
      let operation: String
      let installed: String?
      let prune: Bool
      let scope: InstallScope
      let kinds: [String]?
      let names: [String]
      let selectedIdentities: [String]?
      let replace: Bool
      let changingAccess: Bool
      let candidate: ResolvedLedger
      let baseline: ResolvedLedger
      let declaration: String?
      let marketplaceState: String?
      let targets: [String]
      let pins: [MaterializedPinPlan.Decision]
      let instructionOutputs: [String: String]
      let sourcePolicy: String?
      let organizationPolicy: String?
      let organizationFindings: [OrganizationPolicyFinding]?
    }
    var semanticCandidate = self.next
    semanticCandidate.nativeAuthorities = nil
    var semanticBaseline = previous
    semanticBaseline.nativeAuthorities = nil
    let fingerprint = try ResolvedLedgerCodec.digest(
      Fingerprint(
        overlay: graph.scope.overlay.fingerprint, effective: next,
        operation: intent.operation.rawValue,
        installed: try baseline.evidence(for: store.installedStateURL).generationEvidence(),
        prune: selection.shouldPrune(intent), scope: store.scope,
        kinds: selection.kinds?.map(\.rawValue).sorted(),
        names: selection.names.sorted(), selectedIdentities: selection.selectedIdentities?.sorted(),
        replace: intent.options.replace,
        changingAccess: intent.options.changingAccess,
        candidate: semanticCandidate, baseline: semanticBaseline,
        declaration: try (change?.bytes ?? baseline.bytes(for: store.declarationURL)).map {
          "sha256:" + FileHash.sha256Hex(data: $0)
        },
        marketplaceState: intent.deployPendingMarketplace
          ? try MarketplaceGraphChange.stateDigest(in: baseline, store: store) : nil,
        targets: (reconciliation.fingerprints
          + (try decisionInputs.map { try $0.displayEvidence(includeContent: false) })).sorted(),
        pins: pins.decisions,
        instructionOutputs: Dictionary(
          uniqueKeysWithValues: instructions.outputs.map {
            ($0.id, FileHash.sha256Hex(data: $0.content))
          }),
        sourcePolicy: sourcePolicy.isConfigured ? sourcePolicy.fingerprint : nil,
        organizationPolicy: policyReport.policies.isEmpty ? nil : organization.policy.fingerprint,
        organizationFindings: policyReport.findings.isEmpty ? nil : policyReport.findings))
    var readDeclarations: [Declaration] = []
    if !intent.restoring {
      readDeclarations.append(graph.scope.declaration)
    }
    if let change {
      readDeclarations.append(
        try ManifestProjection.declaration(
          of: DeclarationDocument(
            bytes: Array(change.bytes), identity: DocumentIdentity(store.declarationURL.path),
            role: store.manifestRole),
          environment: store.environment))
    }
    let readPaths =
      try UpdateOperations.readLocations(
        declarations: readDeclarations, ledgers: [previous, deployed, self.next], store: store,
        roots: roots)
      + decisionInputs.map(\.url) + installations.map(\.url) + pins.locations
      + reconciliation.instructionDecisionLocations + sourcePolicy.readDependencies.map(\.url)
      + organization.policy.readDependencies.map(\.url)
      + (intent.marketplace?.graphChange?.directoryInputs.flatMap(\.readLocations) ?? [])
    let finalNext = self.next
    let effective = reconciliation.ledger
    let retirements = reconciliation.changes.filter { $0.retired && $0.changed }
    var pruned = retirements.compactMap { change -> PrunedDeployment? in
      guard let owner = change.deployment.owners.first, let c = deployed.components[owner] else {
        return nil
      }
      return .init(
        path: change.url.path, kind: c.kind, name: c.name,
        region: change.deployment.ownership == .generated
          ? nil : change.deployment.importReference ?? c.name)
    }
    pruned += reconciliation.legacyPruned.map {
      .init(path: $0, kind: "skills", name: URL(fileURLWithPath: $0).lastPathComponent, region: nil)
    }
    report = CombinedUpdateReport(
      scope: store.scope, skills: publicResults, instructions: instructions,
      lockMissing: lockMissing,
      hasChanges: reconciliation.supplementalChanges || ledgerReplacement != nil || stageCheckout
        || !reconciliation.legacyPruned.isEmpty
        || pins.hasChanges || change != nil
        || !bundlePublications.isEmpty || !bundleRemovals.isEmpty
        || reconciliation.needsRetainedArtifactPublication
        || reconciliation.changes.contains(where: \.changed),
      displayedFingerprint: fingerprint,
      marketplaceChanges: MarketplacePackageUpdate.between(previous, finalNext),
      marketplaceGraphChange: MarketplaceGraphUpdate.between(previous, finalNext),
      organizationPolicy: policyReport.policies.isEmpty ? nil : policyReport,
      archiveRepresentationChanges: SourceArchiveRepresentationChange.between(previous, finalNext),
      readLocations: Set(readPaths.map(\.path)).sorted().map {
        URL(fileURLWithPath: $0, isDirectory: false)
      },
      components: try reconciliation.changes.filter { change in
        guard change.native else { return false }
        guard let identities = selection.selectedIdentities else { return true }
        return try change.deployment.owners.contains { owner in
          let ledger = change.retired ? deployed : effective
          return try identities.contains(
            LedgerImpact.identity(
              ledger.components[owner]!, ledger: ledger, roots: roots))
        }
      }.map { change in
        let owner = change.deployment.owners[0]
        let ledger = change.retired ? deployed : effective
        let component = ledger.components[owner]!
        return ComponentUpdateChange(
          sourceIdentity: try ledger.sourceIdentity(component.source, roots: roots),
          revision: component.revision, version: component.version,
          format: change.deployment.route, ownership: change.deployment.ownership.rawValue,
          resources: component.resources.compactMap { ledger.resources[$0] }.map { resource in
            ComponentResourceInfo(
              path: resource.path, hash: resource.hash,
              executableFiles: Dictionary(
                uniqueKeysWithValues: resource.entries.filter { $0.kind == .file }.map {
                  ($0.path, $0.executable)
                }))
          }, requiredBindings: change.requiredBindings, effectiveReaders: change.effectiveReaders,
          privateMaterialization: change.privateMaterialization,
          permissionChange: change.accessChange.map { access in
            ComponentPermissionChange(
              beforeOwner: access.before.owner, beforeGroup: access.before.group,
              beforeMode: UInt32(access.before.mode), afterOwner: access.owner,
              afterMode: access.mode, ownerOnly: true,
              members: change.memberAccessChanges.map {
                ComponentMemberPermissionChange(
                  path: $0.path, beforeOwner: $0.before.owner, beforeGroup: $0.before.group,
                  beforeMode: UInt32($0.before.mode), afterOwner: $0.owner, afterMode: $0.mode)
              })
          },
          symbolicBefore: try change.configurationBefore
            ?? change.symbolicBefore.map {
              try UpdateOperations.symbolicConfigurationText($0)
            },
          symbolicAfter: try change.configurationAfter
            ?? change.symbolicAfter.map {
              try UpdateOperations.symbolicConfigurationText($0)
            },
          kind: component.kind, name: component.name, path: change.url.path,
          agents: change.deployment.recipients, changed: change.changed)
      }, pruned: pruned.sorted { ($0.path, $0.kind, $0.name) < ($1.path, $1.kind, $1.name) },
      driftedOrphans: checkout.driftedOrphans.map(DriftedOrphan.init))
    try admission.validate()
  }

}
