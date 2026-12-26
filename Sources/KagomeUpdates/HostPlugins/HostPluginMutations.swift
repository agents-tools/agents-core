import Foundation
import KagomeCore
import KagomeManifest

extension HostPluginExecutor {
  /// Validate the complete candidate before publishing the declaration or running host commands.
  public static func add(
    _ request: HostPluginAddRequest, scope: InstallScope = .project,
    environment: RuntimeEnvironment = .init(), localOverlay: Bool = false,
    runner: any HostPluginCommandRunner = ProcessHostPluginCommandRunner()
  ) async throws -> HostPluginAddResult {
    var candidate = try requestedPlugin(request, scope: scope)
    if localOverlay && candidate.agents.contains(.claudeCode) {
      guard candidate.claudeScope != .project else {
        throw CoreError.invalidState("Use claudeScope: local for personal plugins.")
      }
      candidate.claudeScope = .local
    }
    let store = StateStore(scope: scope, environment: environment)
    let local = try localOverlay ? LocalDeclarationEdit(store) : nil
    let (baseline, repository) = try mutationBaseline(store, apply: request.apply && !localOverlay)
    let previous = local?.plan.local ?? repository
    let evidence = try local?.evidence ?? baseline.evidence(for: store.declarationURL)
    var next = previous
    let index: Int
    let declaration: HostPluginSpec
    let action: HostPluginDeclarationAction
    let sameName = declaredPlugins(previous).filter { $0.plugin.name == candidate.name }
    if let existing = sameName.first {
      guard
        try sameName.allSatisfy({ entry in
          let plugin = entry.plugin
          return try plugin.selector.normalizedBundlePath == candidate.selector
            && Set(plugin.agents) == Set(candidate.agents)
            && plugin.enabled == candidate.enabled
            && effectiveClaudeScope(plugin, scope) == effectiveClaudeScope(candidate, scope)
        })
      else {
        throw CoreError.invalidState(
          "Host plugin '\(candidate.name)' is already declared with different settings.")
      }
      index = existing.index
      declaration = existing.plugin
      action = .unchanged
    } else {
      index = next.components.count
      next.components.append(.plugin(.host(candidate)))
      declaration = candidate
      action = .added
    }
    if let local {
      try local.publish(next, apply: false)
    } else {
      _ = try store.planDeclaration(next, replacing: previous, prepared: baseline)
    }
    let all = try mutationTargets(local?.visible(next) ?? next, store: store)
    let selected = all.filter { $0.originComponentIndex == index }
    let locations = HostPluginLocations(environment: environment)
    let previews = try selected.map { target in
      if action == .added, let id = target.id,
        let other = all.first(where: {
          $0.originComponentIndex != index && $0.ownershipScope == target.ownershipScope
            && $0.id == id
        })
      {
        throw CoreError.invalidState(
          "Host plugin conflicts with existing declaration '\(other.name)' for \(target.agent.rawValue) (\(id))."
        )
      }
      if let issue = target.issue { throw CoreError.unsupported(issue.1) }
      if let claudeScope = target.claudeScope {
        try locations.validateClaudeAuthority(claudeScope, scope: scope)
      }
      if localOverlay && request.sync {
        var personalTarget = target
        personalTarget.personal = true
        try personalTarget.checkVendorTarget(in: store)
      }
      let preview = try mutationPreview(target, locations: locations)
      if preview.status.drift == .unsupported {
        throw CoreError.unsupported(
          preview.status.diagnostic ?? "Host plugin cannot be synchronized.")
      }
      return preview
    }
    func result(_ syncResults: [HostPluginSyncResult], diagnostic: String? = nil)
      -> HostPluginAddResult
    {
      var result = HostPluginAddResult(
        declaration: declaration, declarationAction: action, applied: request.apply,
        synced: request.sync, expectedTargetCount: request.sync ? declaration.agents.count : 0,
        syncResults: syncResults, diagnostic: diagnostic)
      result.editedPath = local?.url
      return result
    }
    guard request.apply else { return result(request.sync ? previews.map(previewResult) : []) }

    if let local {
      try local.publish(next)
    } else if action == .added {
      do {
        try store.withLock {
          try publishDeclaration(next, replacing: previous, evidence: evidence, store: store)
        }
      } catch is MutationDeclarationChanged {
        throw CoreError.invalidState("facet.yaml changed during preparation; retry the command.")
      }
    }
    guard request.sync else { return result([]) }

    let committedTargets =
      try localOverlay
      ? HostPluginTarget.load(scope: scope, agents: declaration.agents, environment: environment)
        .filter { $0.name == declaration.name && $0.selector == declaration.selector }
      : mutationTargets(next, store: store).filter { $0.originComponentIndex == index }
    let results = try await synchronize(
      committedTargets,
      scope: scope, agents: declaration.agents, environment: environment, runner: runner,
      adding: true)
    return result(
      results, diagnostic: Task.isCancelled ? "Host plugin synchronization was cancelled." : nil)
  }

  /// Vendor commands run first. File cleanup commits with the declaration and checkout.
  public static func remove(
    _ request: HostPluginRemoveRequest, scope: InstallScope = .project,
    environment: RuntimeEnvironment = .init(), localOverlay: Bool = false,
    runner: any HostPluginCommandRunner = ProcessHostPluginCommandRunner()
  ) async throws -> HostPluginRemoveResult {
    guard !request.target.isEmpty else { throw CoreError.invalidState("Specify a host plugin.") }
    if let agents = request.agents, agents.isEmpty || Set(agents).count != agents.count {
      throw CoreError.invalidState("Specify distinct host plugin agents.")
    }
    let store = StateStore(scope: scope, environment: environment)
    let local = try localOverlay ? LocalDeclarationEdit(store) : nil
    let (baseline, repository) = try mutationBaseline(store, apply: request.apply && !localOverlay)
    let previous = local?.plan.local ?? repository
    let evidence = try local?.evidence ?? baseline.evidence(for: store.declarationURL)
    let (index, declaration) = try matchPlugin(request, in: previous, scope: scope)
    let removed = declaration.agents.filter { request.agents?.contains($0) ?? true }
    var remaining = declaration
    remaining.agents.removeAll { removed.contains($0) }
    if !remaining.agents.contains(.claudeCode) { remaining.claudeScope = nil }
    let disabling = localOverlay && request.cleanup == .disable
    var disabled = declaration
    if disabling {
      disabled.enabled = false
      disabled.agents = removed
      if !removed.contains(.claudeCode) { disabled.claudeScope = nil }
    }
    let remainingDeclaration = remaining.agents.isEmpty ? (disabling ? disabled : nil) : remaining
    let action: HostPluginDeclarationAction = remainingDeclaration == nil ? .removed : .updated
    var next = previous
    if let remainingDeclaration {
      next.components[index] = .plugin(.host(remainingDeclaration))
      if disabling && !remaining.agents.isEmpty { next.components.append(.plugin(.host(disabled))) }
    } else {
      next.components.remove(at: index)
    }
    if let local {
      try local.publish(next, apply: false)
    } else {
      _ = try store.planDeclaration(next, replacing: previous, prepared: baseline)
    }
    let count = request.cleanup == .unmanage ? 0 : removed.count
    func result(
      _ results: [HostPluginSyncResult], action: HostPluginDeclarationAction,
      diagnostic: String? = nil
    ) -> HostPluginRemoveResult {
      var result = HostPluginRemoveResult(
        declaration: declaration, removedAgents: removed,
        remainingDeclaration: remainingDeclaration,
        declarationAction: action, cleanup: request.cleanup, applied: request.apply,
        expectedTargetCount: count, hostResults: results, diagnostic: diagnostic)
      result.editedPath = local?.url
      return result
    }

    if let local {
      let targetIndex = disabling && !remaining.agents.isEmpty ? next.components.count - 1 : index
      let targets = try mutationTargets(local.visible(disabling ? next : previous), store: store)
        .filter {
          $0.originComponentIndex == targetIndex && removed.contains($0.agent)
        }
      let previews = try targets.map {
        try previewResult(
          mutationPreview($0, locations: HostPluginLocations(environment: environment)))
      }
      guard request.apply else {
        return result(request.cleanup == .unmanage ? [] : previews, action: action)
      }
      try local.publish(next)
      if request.cleanup != .unmanage {
        _ = try UpdateOperations.withDomainUpdate(
          .restore(
            .hostPlugins(
              names: [declaration.name], agents: removed, targetIDs: Set(targets.compactMap(\.id))),
            options: .init(pruneObsolete: true)), scope: scope, environment: environment
        ) { try $0.apply() }
      }
      return result(
        request.cleanup == .unmanage
          ? []
          : try zip(targets, previews).map { target, before in
            let status = try mutationPreview(
              target, locations: HostPluginLocations(environment: environment)
            ).status
            return .init(
              preview: before.preview, status: status,
              outcome: disabling && status.effectiveEnabled == false
                ? .disabled
                : status.installed == false
                  ? .uninstalled : status == before.status ? .unchanged : .updated,
              commandsRun: [], diagnostic: nil)
          }, action: action)
    }
    var results: [HostPluginSyncResult] = []
    var files: [HostPluginRemoval] = []
    if request.cleanup != .unmanage {
      let selected = try mutationTargets(previous, store: store).filter {
        $0.originComponentIndex == index && removed.contains($0.agent)
      }
      let remaining = try mutationTargets(next, store: store)
      let locations = HostPluginLocations(environment: environment)
      let removals = selected.map {
        HostPluginRemoval(
          target: $0, mode: request.cleanup, remaining: remaining, locations: locations)
      }
      let plans = try removals.map { try $0.plan() }
      if !request.apply { return result(plans.map { previewResult($0.preview) }, action: action) }

      for (removal, plan) in zip(removals, plans) {
        if Task.isCancelled { break }
        if removal.target.fileOnly {
          let preview = plan.preview
          let status = preview.status
          if (try? evidence.validate()) == nil {
            results.append(
              .init(
                preview: preview, status: status, outcome: .failed,
                commandsRun: [], diagnostic: HostPluginRemoval.staleDiagnostic))
            return result(
              results, action: .unchanged, diagnostic: HostPluginRemoval.staleDiagnostic)
          }
          if status.drift == .unsupported || status.drift == .unverified {
            results.append(
              .init(
                preview: preview, status: status,
                outcome: status.drift == .unsupported ? .unsupported : .failed,
                commandsRun: [], diagnostic: status.diagnostic))
            continue
          }
          files.append(removal)
          results.append(previewResult(preview))
          continue
        }
        let attempt = await removal.apply(plan: plan, evidence: evidence, runner: runner)
        results.append(attempt.result)
        if attempt.staleDeclaration {
          return result(results, action: .unchanged, diagnostic: HostPluginRemoval.staleDiagnostic)
        }
      }
    }
    guard request.apply else { return result([], action: action) }

    let cancelled =
      "Host plugin removal was cancelled before updating facet.yaml; rerun the same remove command."
    guard !Task.isCancelled else {
      return result(results, action: .unchanged, diagnostic: cancelled)
    }
    guard results.count == count, results.allSatisfy({ $0.outcome?.isSuccess ?? true }) else {
      return result(results, action: .unchanged)
    }
    if !files.isEmpty {
      let digest = try store.declarationDocument(prepared: baseline)?.digest
      var edit = DeclarationEditIntent.declaration(
        next, expectedDeclarationDigest: digest,
        filter: .hostPlugins(names: [declaration.name], agents: removed))
      edit.hostRemovals = files
      let update = ExecutionIntent.edit(edit, options: .init(pruneObsolete: true))
      try UpdateOperations.withPreparedUpdate(update, scope: scope, environment: environment) {
        update in
        try evidence.validate()
        let pending = results.indices.filter { results[$0].outcome == nil }
        for (index, removal) in zip(pending, files) {
          let fresh = try removal.plan().preview
          guard fresh == results[index].preview else {
            throw CoreError.invalidState("Host plugin changed during removal. Retry removal.")
          }
          if scope == .user, let change = fresh.fileChanges.first,
            !update.report.pruned.contains(where: { $0.path == change.destination.path })
          {
            throw CoreError.unsupported(
              "Cannot remove a user bundle without matching checkout ownership.")
          }
        }
        _ = try update.apply()
        for (index, removal) in zip(pending, files) {
          results[index] = try removal.fileResult(after: results[index].preview)
        }
      }
      return result(results, action: action)
    }
    return try store.withLock {
      do {
        try publishDeclaration(next, replacing: previous, evidence: evidence, store: store)
      } catch is CancellationError {
        return result(results, action: .unchanged, diagnostic: cancelled)
      } catch is MutationDeclarationChanged {
        let diagnostic =
          request.cleanup == .unmanage
          ? HostPluginRemoval.staleDiagnostic
          : "Host cleanup succeeded, but facet.yaml changed concurrently; rerun the same remove command."
        return result(results, action: .unchanged, diagnostic: diagnostic)
      }
      return result(results, action: action)
    }
  }

  private static func mutationBaseline(_ store: StateStore, apply: Bool) throws
    -> (StatePrecondition, Declaration)
  {
    if apply, try store.openIfPresent(store.stateDirectory) != nil {
      do { try store.withLock {} } catch CoreError.transactionRecovered {
        // An empty recovery pass completed. Prepare against the recovered declaration.
      }
    }
    return try store.withReadLock {
      let baseline = try StatePrecondition(store: store)
      return (baseline, try store.readDeclaration(prepared: baseline))
    }
  }

  private static func mutationTargets(_ declaration: Declaration, store: StateStore) throws
    -> [HostPluginTarget]
  {
    try HostPluginTarget.load(
      declaration: declaration, scope: store.scope, agents: nil, environment: store.environment)
  }

  private struct MutationDeclarationChanged: Error {}

  private static func publishDeclaration(
    _ declaration: Declaration, replacing previous: Declaration,
    evidence: TargetPrecondition, store: StateStore
  ) throws {
    try Task.checkCancellation()
    let outcome = TransactionOutcome()
    do {
      try evidence.validate()
      let fresh = try StatePrecondition(store: store)
      guard try evidence.sameGeneration(as: fresh.evidence(for: store.declarationURL)) else {
        throw MutationDeclarationChanged()
      }
      let change = try store.planDeclaration(declaration, replacing: previous, prepared: fresh)
      let transaction = FileTransaction(store: store, outcome: outcome)
      try store.stageDeclaration(change, in: transaction, prepared: fresh)
      try Task.checkCancellation()
      try transaction.commit()
    } catch {
      if outcome.disposition == .unchanged, (try? evidence.validate()) == nil {
        throw MutationDeclarationChanged()
      }
      throw error
    }
  }

  private static func requestedPlugin(_ request: HostPluginAddRequest, scope: InstallScope) throws
    -> HostPluginSpec
  {
    let agents = Set(request.agents)
    guard !agents.isEmpty, agents.count == request.agents.count else {
      throw CoreError.invalidState("Specify distinct host plugin agents.")
    }
    guard agents.isSubset(of: HostPluginTarget.supportedAgents) else {
      throw CoreError.unsupported("One or more requested agents do not support host plugins.")
    }
    if case .marketplace(_, let marketplace) = request.selector {
      guard agents.count == 1 else {
        throw CoreError.invalidState("A marketplace plugin requires one explicit recipient.")
      }
      if marketplace != nil && agents.isDisjoint(with: [.codex, .claudeCode]) {
        throw CoreError.invalidState("Only Codex and Claude Code accept a marketplace location.")
      }
    }
    if let claudeScope = request.claudeScope {
      guard agents.contains(.claudeCode),
        scope == .user ? claudeScope == .user : claudeScope != .user
      else {
        throw CoreError.invalidState("Claude Code plugin scope exceeds declaration authority.")
      }
    }
    let selector = try request.selector.normalizedBundlePath
    let name: String
    if let supplied = request.name {
      name = supplied
    } else {
      switch selector {
      case .marketplace(let id, _):
        name = String(id.prefix(while: { $0 != "@" }))
      case .bundle(let source, let path):
        if path != ".", let segment = path.split(separator: "/").last {
          name = String(segment)
        } else if source != "." {
          name = source
        } else {
          throw CoreError.invalidState(
            "Specify --name when adding a bundle at the current project root.")
        }
      }
    }
    return .init(
      name: name, selector: selector, agents: request.agents, enabled: request.enabled,
      claudeScope: request.claudeScope)
  }

  private static func effectiveClaudeScope(_ plugin: HostPluginSpec, _ scope: InstallScope)
    -> ClaudePluginScope?
  {
    plugin.agents.contains(.claudeCode)
      ? plugin.claudeScope ?? (scope == .user ? .user : .project) : nil
  }

  private static func declaredPlugins(_ declaration: Declaration)
    -> [(index: Int, plugin: HostPluginSpec)]
  {
    declaration.components.enumerated().compactMap { index, component in
      if case .plugin(.host(let plugin)) = component { return (index, plugin) }
      return nil
    }
  }

  private static func matchPlugin(
    _ request: HostPluginRemoveRequest, in declaration: Declaration, scope: InstallScope
  ) throws -> (Int, HostPluginSpec) {
    let entries = declaredPlugins(declaration)
    var matches = entries.filter { $0.plugin.name == request.target }
    if matches.isEmpty {
      matches = entries.filter {
        if case .marketplace(let id, _) = $0.plugin.selector { return id == request.target }
        return false
      }
    }
    guard !matches.isEmpty else {
      throw CoreError.notFound(
        "Host plugin '\(request.target)' is not declared in \(scope.rawValue) scope; Facet does not modify unmanaged host plugins."
      )
    }
    if let agents = request.agents {
      matches = matches.filter { Set(agents).isSubset(of: $0.plugin.agents) }
      guard !matches.isEmpty else {
        throw CoreError.notFound(
          "Host plugin '\(request.target)' is not declared for the requested agent(s) in \(scope.rawValue) scope."
        )
      }
    }
    guard matches.count == 1, let match = matches.first else {
      throw CoreError.invalidState(
        "Host plugin '\(request.target)' matches multiple declarations; specify the exact declaration name or --agent."
      )
    }
    return match
  }

  private static func previewResult(_ preview: HostPluginPreview) -> HostPluginSyncResult {
    .init(preview: preview, status: preview.status, outcome: nil, commandsRun: [], diagnostic: nil)
  }
}

extension HostPluginSelector {
  fileprivate var normalizedBundlePath: Self {
    get throws {
      if case .bundle(let source, let path) = self {
        return .bundle(source: source, path: try PathSafety.sanitizeSubpath(path))
      }
      return self
    }
  }
}
