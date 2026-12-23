import AgentsCore
import AgentsManifest
import Components
import Foundation

extension ReconcilePlanStage.Deployment {
  /// Lower the personal graph while the repository's replay session is still borrowed.
  func withPersonal<T>(_ body: (Self) throws -> T) throws -> T {
    let candidate = scope.overlay.personal
    guard !candidate.components.isEmpty || !candidate.uses.isEmpty else { return try body(self) }
    var environment = scope.store.environment
    environment.offlinePins = intent.restoresOffline
    let store = StateStore(scope: .project, environment: environment)
    let roots = scope.roots
    let prior = scope.state?.appliedLedger ?? ResolvedLedger()
    let binding = DocumentIdentity(scope.overlay.report.localOverlayPath.path)
    let bytes =
      try DeclarationEditPlan.bytes(
        replacing: Declaration(), with: candidate, in: nil, identity: binding,
        environment: environment, role: .localOverlay) ?? Array("version: 1\n".utf8)
    let document = try DeclarationDocument(bytes: bytes, identity: binding, role: .localOverlay)
    let impact = try LedgerImpact(
      ledger: prior, roots: roots, kinds: [], names: [], updating: false)
    let platform = EffectivePlan.platform
    let policy = scope.sourcePolicy.effective
    let organizationPolicy = scope.organizationPolicy
    return try ComponentLinker.withLinkedComponents(
      document: document, store: store, platform: platform,
      preserving: intent.restoring ? impact.pins : [:],
      directPins: intent.restoring ? impact.directPins : [:], retaining: prior,
      sourcePolicy: policy, organization: organization.evaluator,
      admitOrganization: organizationPolicy.admit, acquisitions: acquisitions,
      projected: candidate
    ) { linked, session in
      let locations = try GraphLinkStage.sourceLocations(
        linked, declaration: candidate, store: store)
      let frozen = try LedgerFreeze.freezeWithSources(
        linked, session: session, locations: .init(sources: locations), limits: .standard)
      let native = try DeploymentConstruction.lowerNative(
        linked: linked, frozen: frozen, scope: .project, platform: platform)
      try scope.requireRoutes(for: native)
      let complete = try DeploymentConstruction.complete(
        native, linked: linked, store: store, previous: prior, platform: platform, roots: roots,
        session: session)
      try policy.require(complete.ledger, store: store, roots: roots)
      let originals = try linked.components.flatMap { c -> [TargetPrecondition] in
        if case .skill(_, .edit, _) = c.payload { return [] }
        return try c.resources.filter { $0.snapshot.revision == "live" }.map {
          try TargetPrecondition(session.resource(snapshot: $0.snapshot, path: $0.path))
        }
      }
      return try LedgerReplay.withPreparedLowerings(
        complete.ledger, store: store, roots: roots, limits: .standard, sourcePolicy: policy,
        requireRecordedTransport: organization.evaluator.requiresRecordedGitOrigin,
        acquisitions: acquisitions, previous: prior, borrowed: session
      ) { sealed, outputs, files, _ in
        var graph = self
        graph.repositoryDesired = next
        let combined = try CheckoutReconciler.merge(
          sealed, into: next,
          priorArtifacts: Dictionary(uniqueKeysWithValues: outputs.map { ($0.name, $0) }))
        graph.next = combined.0
        graph.artifacts += combined.1
        graph.resources = .init(
          files: resources.files.merging(files.files) { first, _ in first },
          snapshotRoots: resources.snapshotRoots.merging(files.snapshotRoots) { first, _ in first })
        graph.legacy = try scope.admit(graph.next, selection: selection, intent: intent)
        graph.decisionInputs += complete.inputs
        graph.originalInputs += originals
        return try body(graph)
      }
    }
  }
}

final class CheckoutOwnership {
  let graph: ReconcilePlanStage.Deployment
  let previous: ResolvedLedger
  let protected: ResolvedLedger
  let personal: Bool

  init(graph: ReconcilePlanStage.Deployment, missingRestore: Bool) throws {
    self.graph = graph
    let scope = graph.scope
    let state = scope.state
    var applied = scope.deployed
    let pure = graph.intent.options.pure
    let hasPersonal =
      state?.deploymentOwners.values.contains { $0.contains(.personal) } == true
      || state?.bundles.contains { $0.owners.contains(.personal) } == true
      || state?.vendorPlugins.isEmpty == false
    personal = !pure && (hasPersonal || graph.repositoryDesired != nil)
    if graph.selection.shouldPrune(graph.intent), let state, !state.bundles.isEmpty,
      graph.selection.kinds?.contains(.plugin) ?? true,
      graph.selection.agents?.contains(.antigravity) ?? true
    {
      let wanted = Set(
        graph.next.components.values.filter { $0.isHostPlugin(for: [.antigravity]) }.map(\.name))
      let retiring = Set(
        state.bundles.compactMap { receipt -> String? in
          let name = (receipt.destinationPath as NSString).lastPathComponent
          guard !wanted.contains(name),
            graph.selection.names.isEmpty || graph.selection.names.contains(name),
            !(pure && receipt.owners.contains(.personal)),
            !(missingRestore && receipt.owners.contains(.repository))
          else { return nil }
          return name
        })
      if !retiring.isEmpty {
        applied = try CheckoutReconciler.releasingProjectPlugins(
          applied, names: retiring, agents: [.antigravity])
      }
    }
    guard (pure && hasPersonal) || missingRestore else {
      previous = applied
      protected = ResolvedLedger()
      return
    }
    let preserved = Set(
      applied.lowerings.filter { lowering in
        lowering.deployments.contains { id in
          let owners = state?.deploymentOwners[id] ?? [.repository]
          let stillWanted =
            graph.next.deployments.contains { $0.id == id }
            || graph.next.lowerings.contains { $0.id == lowering.id }
          return
            (pure && owners.contains(.personal) && (!owners.contains(.repository) || !stillWanted))
            || (missingRestore && owners.contains(.repository))
        }
      }.map(\.id))
    let selected = Set(applied.lowerings.map(\.id)).subtracting(preserved)
    previous =
      try selected.isEmpty
      ? ResolvedLedger() : CheckoutReconciler.slice(applied, lowerings: selected)
    protected =
      try preserved.isEmpty
      ? ResolvedLedger() : CheckoutReconciler.slice(applied, lowerings: preserved)
  }

  func owners(for deployment: LedgerDeployment, in ledger: ResolvedLedger) -> Set<LayerOwner> {
    let overlay = graph.scope.overlay
    var owners = Set<LayerOwner>()
    for id in deployment.owners {
      guard let component = ledger.components[id] else { continue }
      let matches = overlay.report.components.filter {
        $0.kind == component.kind
          && ($0.name == component.name || $0.name == "*" || $0.name == "instructions")
          && !Set(deployment.recipients).isDisjoint(with: $0.agents)
      }
      owners.formUnion(matches.flatMap(\.owners))
      if matches.isEmpty && graph.repositoryDesired?.components[id] == nil
        && graph.repositoryDesired != nil
      {
        owners.insert(.personal)
      }
    }
    if !owners.isEmpty { return owners }
    if !graph.intent.options.pure
      && graph.next.deployments.contains(where: { $0.id == deployment.id })
    {
      return [.repository]
    }
    return graph.scope.state?.deploymentOwners[deployment.id] ?? [.repository]
  }

  func checkout(_ reconciliation: ReconcileCoordinator, prepared: CheckoutState? = nil) throws
    -> CheckoutState
  {
    var state = try reconciliation.checkoutState(previous: previous)
    let old = graph.scope.state
    if !protected.lowerings.isEmpty {
      let retained = try CheckoutReconciler.merge(
        protected, into: state.appliedLedger, priorArtifacts: [:]
      ).0
      state.appliedLedger = retained
    }
    state.deploymentOwners = Dictionary(
      uniqueKeysWithValues: state.appliedLedger.deployments.map { deployment in
        let preserved = protected.deployments.first {
          $0.target == deployment.target && $0.owners == deployment.owners
        }
        let layers =
          preserved.flatMap { old?.deploymentOwners[$0.id] }
          ?? owners(for: deployment, in: state.appliedLedger)
        return (deployment.id, layers)
      })
    for index in state.driftedOrphans.indices {
      let orphan = state.driftedOrphans[index]
      if let d = previous.deployments.first(where: {
        $0.owners.contains { previous.components[$0]?.name == orphan.name }
      }) {
        state.driftedOrphans[index].owners = old?.deploymentOwners[d.id] ?? [.repository]
      }
    }
    if let prepared {
      state.vendorPlugins = prepared.vendorPlugins
      state.bundles = prepared.bundles
      state.driftedOrphans = prepared.driftedOrphans
      state.appliedLedger = try CheckoutReconciler.slice(
        state.appliedLedger, lowerings: Set(prepared.appliedLedger.lowerings.map(\.id)))
      state.deploymentOwners = prepared.deploymentOwners
      return state
    }
    state.vendorPlugins = old?.vendorPlugins ?? []
    try reconcilePlugins(reconciliation, state: &state)
    return state
  }

  func checkTargets(_ reconciliation: ReconcileCoordinator, checkout: CheckoutState) throws {
    guard personal, let resolver = graph.scope.overlay.resolver else { return }
    for change in reconciliation.changes where change.changed {
      let owners =
        change.retired
        ? graph.scope.state?.deploymentOwners[change.deployment.id]
        : checkout.deploymentOwners[change.deployment.id]
          ?? self.owners(for: change.deployment, in: reconciliation.ledger)
      guard owners == [.personal] else { continue }
      let path = PathSafety.relativePath(
        change.url.path, to: graph.scope.store.environment.projectDirectory.path)
      try resolver.requireUntrackedTarget(path)
    }
  }
}
