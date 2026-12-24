import AgentsCore
import Components
import Foundation
import NativeDocuments

/// Read-only host inventory and explicit, independently reconciled plugin synchronization.
public enum HostPluginExecutor {
  @TaskLocal static var beforeCommandReadbackForTesting: (@Sendable () async -> Void)?
  @TaskLocal static var beforeFileRevalidationForTesting: (@Sendable () throws -> Void)?

  public static func inspect(
    scope: InstallScope = .project, agents: [AgentID]? = nil,
    environment: RuntimeEnvironment = .init(), includeUnmanaged: Bool = true, pure: Bool = false
  ) throws -> [HostPluginStatus] {
    try ScopeAuditOperations.inspectHostPlugins(
      scope: scope, agents: agents, environment: environment, includeUnmanaged: includeUnmanaged,
      pure: pure)
  }

  static func inspect(observation: ScopeAuditOperations.Observation, inventory: PluginInventory)
    throws -> [HostPluginStatus]
  {
    let store = observation.store
    let agents = inventory.agents
    let includeUnmanaged = inventory.includeUnmanaged
    let scope = store.scope
    let environment = store.environment
    let targets = observation.pluginTargets
    let locations = HostPluginLocations(environment: environment)
    var result = targets.map {
      plan($0, locations: locations, audit: (observation.applied, inventory)).preview.status
    }
    if includeUnmanaged {
      for agent in AgentID.allCases
      where HostPluginTarget.supportedAgents.contains(agent) && (agents?.contains(agent) ?? true) {
        let declared = targets.filter { $0.agent == agent }
        do {
          let unmanaged = try unmanagedPlugins(
            agent: agent, scope: scope, declared: declared, locations: locations)
          result += unmanaged.map { plugin, selection in
            .init(
              agent: agent, scope: scope, claudeScope: selection, name: plugin.name,
              pluginId: plugin.id,
              desiredEnabled: nil, installed: plugin.installed, explicitEnabled: plugin.explicit,
              effectiveEnabled: plugin.effective, locations: plugin.locations,
              drift: plugin.installed == nil && !(agent == .cursor && plugin.explicit != nil)
                ? .unverified : .current,
              diagnostic: nil)
          }
        } catch  where !declared.isEmpty {
          // The declared entries already report the same unreadable host inventory.
        } catch {
          result.append(
            .init(
              agent: agent, scope: scope, claudeScope: nil, name: agent.displayName, pluginId: nil,
              desiredEnabled: nil, installed: nil, explicitEnabled: nil, effectiveEnabled: nil,
              locations: [], drift: .unverified,
              diagnostic: "Host plugin inventory could not be read."))
        }
      }
    }
    return result.sorted {
      ($0.agent.rawValue, $0.name, $0.pluginId ?? "", $0.claudeScope?.rawValue ?? "")
        < ($1.agent.rawValue, $1.name, $1.pluginId ?? "", $1.claudeScope?.rawValue ?? "")
    }
  }

  private static func unmanagedPlugins(
    agent: AgentID, scope: InstallScope, declared: [HostPluginTarget],
    locations: HostPluginLocations
  ) throws -> [(ObservedHostPlugin, ClaudePluginScope?)] {
    let inventory = try locations.inventory(agent: agent, scope: scope)
    var covered = Set(declared.compactMap(\.id))
    var result: [(ObservedHostPlugin, ClaudePluginScope?)] = []
    if agent == .claudeCode && scope == .project {
      let local = try locations.inventory(agent: agent, scope: scope, claudeScope: .local)
      for (selection, view) in [(ClaudePluginScope.project, inventory), (.local, local)] {
        let known = Set(declared.filter { $0.claudeScope == selection }.compactMap(\.id))
        // Both views include inherited IDs. Only a scoped row or setting identifies its owner.
        for plugin in view.plugins.values
        where plugin.claudeInstallationCount > 0 || plugin.explicit != nil {
          covered.insert(plugin.id)
          if !known.contains(plugin.id) { result.append((plugin, selection)) }
        }
      }
    }
    for plugin in inventory.plugins.values where !covered.contains(plugin.id) {
      result.append((plugin, nil))
    }
    return result
  }

  public static func preview(
    scope: InstallScope = .project, agents: [AgentID]? = nil,
    offline: Bool = false, pure: Bool = false, environment: RuntimeEnvironment = .init()
  ) throws -> [HostPluginPreview] {
    var environment = environment
    environment.offline = offline
    let locations = HostPluginLocations(environment: environment)
    return try HostPluginTarget.load(
      scope: scope, agents: agents, environment: environment, pure: pure
    )
    .map { plan($0, locations: locations).preview }
  }

  /// Cancellation reconciles any in-flight command and returns the targets already attempted.
  public static func sync(
    scope: InstallScope = .project, agents: [AgentID]? = nil, apply: Bool = false,
    vendorOnly: Bool = false,
    offline: Bool = false, pure: Bool = false, environment: RuntimeEnvironment = .init(),
    runner: any HostPluginCommandRunner = ProcessHostPluginCommandRunner()
  ) async throws -> [HostPluginSyncResult] {
    var environment = environment
    environment.offline = offline
    let targets = try HostPluginTarget.load(
      scope: scope, agents: agents, environment: environment, pure: pure
    )
    .filter { !vendorOnly || !$0.fileOnly }
    let locations = HostPluginLocations(environment: environment)
    if !apply {
      return targets.map {
        let preview = plan($0, locations: locations).preview
        return .init(
          preview: preview, status: preview.status, outcome: nil, commandsRun: [], diagnostic: nil)
      }
    }

    return try await synchronize(
      targets, scope: scope, agents: agents, environment: environment,
      runner: runner, vendorOnly: vendorOnly, pure: pure)
  }

  static func synchronize(
    _ targets: [HostPluginTarget], scope: InstallScope, agents: [AgentID]?,
    environment: RuntimeEnvironment, runner: any HostPluginCommandRunner, vendorOnly: Bool = false,
    adding: Bool = false, pure: Bool = false
  ) async throws -> [HostPluginSyncResult] {
    let locations = HostPluginLocations(environment: environment)
    var previews = try targets.map { try mutationPreview($0, locations: locations) }
    let files = targets.indices.filter { targets[$0].fileOnly }
    let store = StateStore(scope: scope, environment: environment)
    let unsupportedFiles = files.filter { previews[$0].status.drift == .unsupported }
    let runnableFiles = files.filter { previews[$0].status.drift != .unsupported }
    let unsupportedAgents = Set(unsupportedFiles.map { targets[$0].agent })
    func identity(_ index: Int) -> HostPluginIdentity {
      .init(targets[index].name, targets[index].agent)
    }
    let excluded = Set(
      targets.indices.filter { previews[$0].status.drift == .unsupported }.map(identity))
    var selected = Set(runnableFiles.map(identity))
    var retired = false
    if !vendorOnly && !adding {
      try store.withReadLock {
        let state = try store.readCheckoutState()
        func eligible(_ agent: AgentID) -> Bool {
          (agents?.contains(agent) ?? true) && !unsupportedAgents.contains(agent)
            && HostPluginSpec.usesFileTransaction(agent: agent, scope: scope)
        }
        retired = state?.bundles.isEmpty == false && eligible(.antigravity)
        for ledger in [state?.appliedLedger, try store.readLedger()].compactMap({ $0 }) {
          for component in ledger.components.values {
            for agent in component.recipients
            where eligible(agent) && component.isHostPlugin(for: [agent]) {
              if selected.insert(.init(component.name, agent)).inserted { retired = true }
            }
          }
        }
      }
    }
    var readbacks: [Int: (status: HostPluginStatus, updated: Bool)] = [:]
    var fileFailure: String?
    var abortAll: String?
    var appliedFiles = false
    let pendingBundles = targets.indices.filter {
      targets[$0].pendingBundleDigest != nil && !excluded.contains(identity($0))
    }
    selected.formUnion(pendingBundles.map(identity))
    if !runnableFiles.isEmpty || retired || !pendingBundles.isEmpty {
      do {
        try Task.checkCancellation()
        var filter = ExecutionFilter.hostPlugins(
          names: adding ? targets.map(\.name) : [], agents: agents)
        filter.hostTargets = selected
        filter.excludedHosts = excluded
        // A vendor-only publication must preserve existing file-host registrations and receipts.
        var request = ExecutionIntent.update(
          .init(filter: filter), options: .init(pruneObsolete: !adding && !vendorOnly))
        if adding && targets.allSatisfy(\.personal) {
          filter.hostTargetIDs = Set(runnableFiles.compactMap { targets[$0].id })
          request = .restore(
            filter, offline: environment.offline, options: .init(pruneObsolete: false))
        }
        request.options.offlineHostSync = environment.offline
        request.options.pure = pure
        // A disabled bundle can be absent from both ledgers but still needs a locked read.
        let routes = try runnableFiles.flatMap { try targets[$0].fileRoutes() }
        let checkpoint: (String) throws -> Void = { _ in }
        try UpdateOperations.prepare(
          request, scope: scope, environment: environment, checkpoint: checkpoint,
          provider: RequiredBindingProvider(), admittedRoutes: Set(routes)
        ) { update in
          // Another sync may have published between preflight and scope admission.
          try beforeFileRevalidationForTesting?()
          for index in runnableFiles {
            let preview = try mutationPreview(targets[index], locations: locations)
            previews[index] = preview
            if preview.status.drift == .unsupported {
              throw update.failure(
                CoreError.unsupported(preview.status.diagnostic ?? "Unsupported plugin target."))
            }
          }
          try Task.checkCancellation()
          _ = try update.apply()
          appliedFiles = true
          guard !runnableFiles.isEmpty else { return }
          var committed = try HostPluginTarget.effective(store: store, agents: agents, pure: pure)
          for index in runnableFiles {
            let original = targets[index]
            guard
              let match = committed.firstIndex(where: {
                $0.agent == original.agent && $0.name == original.name
                  && $0.originComponentIndex == original.originComponentIndex
              })
            else {
              throw CoreError.invalidState("Host plugin declaration changed during sync.")
            }
            let fresh = committed.remove(at: match)
            let status = try plan(fresh, locations: locations, propagateRecoveryPending: true)
              .preview.status
            guard status.drift == .current else {
              throw CoreError.invalidState(
                status.diagnostic ?? "Host plugin readback failed after publication.")
            }
            readbacks[index] = (status, fresh.revision != original.revision)
          }
        }
      } catch {
        let applyError = error as? UpdateApplyError
        let cause = applyError?.underlyingError ?? error
        if runnableFiles.isEmpty { throw error }
        if Task.isCancelled || cause is CancellationError {
          throw CancellationError()
        }
        if appliedFiles || (cause as? CoreError)?.isRecoveryPending == true
          || applyError?.disposition != .unchanged
        {
          abortAll = String(describing: cause)
        } else {
          do {
            try store.withReadLock {
              _ = try store.readLedger()
              _ = try store.readCheckoutState()
            }
            fileFailure = String(describing: cause)
          } catch {
            abortAll = String(describing: error)
          }
        }
      }
    }
    var result: [HostPluginSyncResult] = []
    for (index, target) in targets.enumerated() {
      let preview = previews[index]
      if Task.isCancelled { break }
      if preview.status.drift == .unsupported || abortAll != nil
        || (target.fileOnly && fileFailure != nil)
      {
        let failure = abortAll ?? fileFailure
        result.append(
          .init(
            preview: preview, status: preview.status,
            outcome: preview.status.drift == .unsupported ? .unsupported : .failed, commandsRun: [],
            diagnostic: preview.status.drift == .unsupported ? preview.status.diagnostic : failure))
      } else if let (status, updated) = readbacks[index] {
        let outcome: HostPluginOutcome
        switch preview.status.drift {
        case .current: outcome = updated ? .updated : .unchanged
        case .missing: outcome = .installed
        case .enablement: outcome = target.enabled == true ? .enabled : .disabled
        default: outcome = .updated
        }
        result.append(
          .init(
            preview: preview, status: status, outcome: status.drift == .current ? outcome : .failed,
            commandsRun: [], diagnostic: status.diagnostic))
      } else {
        try target.checkVendorTarget(in: store)
        let outcome = await applyTarget(
          target, locations: locations, runner: runner, enforceClaudeAuthority: adding)
        if target.personal, let id = target.id, let enabled = target.enabled,
          outcome.outcome?.isSuccess == true, outcome.status.explicitEnabled == enabled,
          target.agent == .codex || target.agent == .claudeCode
        {
          try recordToggle(
            store: store, agent: target.agent, id: id, enabled: enabled,
            previous: outcome.preview.status.explicitEnabled)
        }
        result.append(outcome)
      }
    }
    return result
  }

  private static func recordToggle(
    store: StateStore, agent: AgentID, id: String, enabled: Bool, previous: Bool?
  ) throws {
    try store.withLock {
      let baseline = try StatePrecondition(store: store)
      let old = try store.readCheckoutState(prepared: baseline)
      var state = try old ?? CheckoutState(appliedLedger: store.readLedger(prepared: baseline))
      if let index = state.vendorPlugins.firstIndex(where: { $0.agent == agent && $0.id == id }) {
        state.vendorPlugins[index].enabled = enabled
      } else {
        state.vendorPlugins.append(
          .init(agent: agent, id: id, enabled: enabled, previous: previous, owners: [.personal]))
        state.vendorPlugins.sort { ($0.agent.rawValue, $0.id) < ($1.agent.rawValue, $1.id) }
      }
      guard state != old else { return }
      let transaction = FileTransaction(store: store)
      transaction.requireUnchanged(since: baseline)
      try transaction.stageCheckoutState(
        state, expecting: baseline.evidence(for: store.installedStateURL))
      try transaction.commit()
    }
  }

  private enum CommandRole: Sendable {
    case marketplace, validate, install, refresh, toggle
  }

  private struct Command: Sendable {
    let role: CommandRole
    let argv: [String]
  }

  private struct Plan: Sendable {
    let preview: HostPluginPreview
    let commands: [Command]
    let edits: [HostPluginConfigurationChange]
  }

  private static let bundleDrift = "The installed plugin does not match its declared bundle."

  private static func plan(
    _ target: HostPluginTarget, locations: HostPluginLocations,
    audit: (applied: ResolvedLedger, inventory: PluginInventory)? = nil,
    stagedBundleDigest: Data? = nil
  ) -> Plan {
    // Read-only preview reports pending recovery as unverified, like other inventory errors.
    try! plan(
      target, locations: locations, audit: audit, stagedBundleDigest: stagedBundleDigest,
      propagateRecoveryPending: false)
  }

  static func mutationPreview(_ target: HostPluginTarget, locations: HostPluginLocations) throws
    -> HostPluginPreview
  {
    try plan(target, locations: locations, propagateRecoveryPending: true).preview
  }

  private static func plan(
    _ target: HostPluginTarget, locations: HostPluginLocations,
    audit: (applied: ResolvedLedger, inventory: PluginInventory)? = nil,
    stagedBundleDigest: Data? = nil,
    propagateRecoveryPending: Bool = false
  ) throws -> Plan {
    var observed: ObservedHostPlugin?
    func report(
      _ drift: HostPluginDrift, _ reason: String? = nil, commands: [Command] = [],
      changes: [HostPluginConfigurationChange] = [], edits: [HostPluginConfigurationChange] = [],
      fileChanges: [HostPluginFileChange] = []
    ) -> Plan {
      let status = HostPluginStatus(
        agent: target.agent, scope: target.scope, claudeScope: target.claudeScope,
        name: target.name, pluginId: target.id, desiredEnabled: target.enabled,
        installed: observed?.installed, explicitEnabled: observed?.explicit,
        effectiveEnabled: observed?.effective, locations: observed?.locations ?? [],
        drift: drift, diagnostic: reason)
      return .init(
        preview: .init(
          status: status, commands: commands.map(\.argv), configurationChanges: changes,
          fileChanges: fileChanges),
        commands: commands, edits: edits)
    }
    if let issue = target.issue { return report(issue.0, issue.1) }
    guard let id = target.id, let enabled = target.enabled else {
      return report(.unverified, "Host plugin declaration could not be resolved.")
    }

    do {
      let store = StateStore(scope: target.scope, environment: locations.environment)
      if enabled, target.fileOnly, target.revision != nil, let source = target.bundle,
        !FileManager.default.fileExists(atPath: source.path),
        let route = try target.fileRoutes().first(where: \.isContainer)
      {
        let destination = try store.nativeTarget(for: route).url
        if try !TargetPrecondition(destination).exists {
          observed = .init(id: id, name: id, installed: false, effective: false)
          return report(
            .missing, fileChanges: [.init(action: .copy, source: source, destination: destination)])
        }
      }
      if target.agent == .geminiCLI, let source = target.bundle {
        let route = try NativeTargetRoute.named(.geminiExtension, scope: target.scope, name: id)
        let destination = try store.nativeTarget(for: route).url
        let installed = try TargetPrecondition(destination).isDirectory
        observed = .init(
          id: id, name: id, installed: installed, effective: installed,
          locations: installed ? [destination] : [])
        if try enabled
          && (!installed || FileHash.folderHash(source) != FileHash.folderHash(destination)
            || FileHash.executableFlags(source) != FileHash.executableFlags(destination))
        {
          return report(
            installed ? .content : .missing,
            fileChanges: [.init(action: .copy, source: source, destination: destination)])
        }
        if !enabled && installed {
          return report(
            .enablement, fileChanges: [.init(action: .remove, destination: destination)])
        }
        return report(.current)
      }
      if target.agent == .cursor {
        if target.scope == .project {
          try HostPluginConfigurationRoute.cursorProject.validateScope(store: store)
          let document = try HostPluginDocuments.read(
            locations.cursorSettings, format: HostPluginLocations.cursorSettingsFormat)
          let (explicit, changes) = try cursorProjectChanges(
            target, id: id, enabled: enabled, file: locations.cursorSettings, document: document,
            store: store, applied: audit?.applied)
          observed = .init(
            id: id, name: id, installed: nil, explicit: explicit, effective: explicit)
          if target.cursorGit != nil, try document?.hostValue(["plugins", id]) == nil {
            return report(.missing, changes: changes)
          }
          return report(changes.isEmpty ? .current : .enablement, changes: changes)
        }
        guard let bundle = target.bundle else {
          observed = try? locations.cursorInventory(.user).plugins[id]
          return report(
            .unsupported,
            "Cursor installs marketplace plugins itself; declare a local bundle, or use project scope."
          )
        }
        let state = try HostPluginConfigurationRoute.cursorBundleStatus(
          id: id, source: bundle, enabled: enabled, store: store,
          committedBundle: target.cursorSnapshot)
        observed = .init(
          id: id, name: id, installed: state.installed, effective: state.installed,
          locations: state.installed ? [state.destination] : [])
        let source = URL(fileURLWithPath: bundle.path, isDirectory: true)
        let destination = URL(fileURLWithPath: state.destination.path, isDirectory: true)
        switch state.change {
        case nil: return report(.current)
        case .clearReceipt: return report(.current)
        case .install, .refresh:
          let drift: HostPluginDrift = state.installed ? .content : .missing
          return report(
            drift, drift == .content ? bundleDrift : nil,
            fileChanges: [.init(action: .copy, source: source, destination: destination)])
        case .remove:
          return report(
            .enablement, fileChanges: [.init(action: .remove, destination: destination)])
        }
      }
      if target.agent == .codex {
        try HostPluginConfigurationRoute.codex.validateScope(store: store)
      }
      if target.claudeScope == .local {
        try locations.validateClaudeAuthority(.local, scope: target.scope)
      }
      let inventory = try locations.inventory(
        agent: target.agent, scope: target.scope, claudeScope: target.claudeScope,
        verifyMarketplace: target.marketplaceSource != nil)
      observed = inventory.plugins[id] ?? .init(id: id, name: id, installed: false)
      if target.agent == .codex, target.scope == .user, observed?.ambiguousCache == true,
        observed?.installed != true || target.bundle != nil
      {
        return report(
          .unverified,
          "Multiple cached versions exist for this Codex plugin; freshness could not be verified."
        )
      }
      if target.agent == .claudeCode, let count = observed?.claudeInstallationCount, count > 1 {
        return report(
          .unverified, "Multiple Claude Code installations match the selected scope and project.")
      }
      var needsMarketplace = false
      if let source = target.marketplaceSource, let catalog = target.marketplaceName {
        let registrations = inventory.marketplaces[catalog]
        let origins = (registrations ?? []) + (inventory.declaredMarketplaces[catalog] ?? [])
        guard
          origins.allSatisfy({ origin in
            guard let origin else { return false }
            return sameMarketplace(origin, as: source)
              || target.gitMarketplaceOrigin.map { sameMarketplace(origin, as: $0) } == true
          })
        else {
          return report(
            .unsupported,
            "Marketplace '\(catalog)' has different or unverifiable provenance. Reconcile its registration with the declared source."
          )
        }
        if registrations != nil {
          needsMarketplace = false
        } else if observed?.installed == true {
          return report(
            .unverified, "The installed plugin's marketplace source could not be verified.")
        } else {
          needsMarketplace = true
        }
      }

      var bundleCopy: HostPluginConfigurationRoute.AntigravityBundleCopy?
      var fileChanges: [HostPluginFileChange] = []
      var projectRegistration: String?
      var refresh: String?
      var external = false
      var manifestDisabled = target.manifestDisabled
      if target.agent == .antigravity {
        if target.scope == .user, let bundle = target.bundle {
          let conventional = observed?.conventionalUserBundle
          let discovery = observed?.discoveredUserBundle
          let live =
            if let discovery, let path = PathSafety.realPath(discovery.path),
              let bundlePath = target.antigravityUserBundlePath
            {
              path.utf8.elementsEqual(bundlePath.utf8)
            } else {
              false
            }
          if discovery != nil, !live, !samePhysicalPath(discovery, conventional) {
            return report(
              .unsupported, "A different Antigravity plugin already uses directory name '\(id)'.")
          }
          if !live, let conventional,
            try vendorCopyDiffers(
              bundle, from: conventional,
              declaredDigest: stagedBundleDigest ?? target.pendingBundleDigest)
          {
            refresh = bundleDrift
          }
        }
        if target.scope == .project, let bundle = target.bundle {
          guard let physical = PathSafety.realPath(bundle.path),
            let root = PathSafety.realPath(locations.project.path)
          else {
            return report(.unverified, "The Antigravity project or plugin bundle is unavailable.")
          }
          let source = URL(fileURLWithPath: physical, isDirectory: true)
          external = target.externalBundle || !PathSafety.isContained(physical, in: root)
          let destination =
            external
            ? try HostPluginConfigurationRoute.plannedAntigravityBundleURL(id: id, store: store)
            : source
          if external {
            try HostPluginConfigurationRoute.validateAntigravityBundleSpelling(
              id: id, at: destination)
            try HostPluginConfigurationRoute.validateAntigravityBundleOverlap(
              source: source, project: locations.project, destination: destination)
          }
          guard
            let manifest = try HostPluginLocations.antigravityManifest(
              at: source, boundary: external ? physical : root)
          else {
            return report(
              .unsupported,
              "The bundle has no readable Antigravity plugin manifest within its allowed root.")
          }
          manifestDisabled =
            try HostPluginDocuments.boolean(manifest.hostValue(["disabled"])) ?? false
          if let registered = observed?.projectBundle {
            guard let registeredPath = PathSafety.realPath(registered.path),
              PathSafety.realPath(destination.path)?.utf8.elementsEqual(registeredPath.utf8) == true
            else {
              return report(
                .unsupported,
                "A different Antigravity project bundle already uses directory name '\(id)'.")
            }
          } else {
            observed?.installed = false
          }
          if external {
            bundleCopy = try antigravityCopy(id: id, source: source, destination: destination)
            if bundleCopy != nil {
              let directory = URL(fileURLWithPath: destination.path, isDirectory: true)
              fileChanges = [.init(action: .copy, source: source, destination: directory)]
            }
            if observed?.projectBundle == nil {
              projectRegistration =
                HostPluginConfigurationRoute.antigravityLocalPluginsPath + "/" + id
            }
          } else if observed?.installed != true {
            projectRegistration = locations.antigravityInProjectRegistration(
              bundle: bundle, source: source, id: id, projectRoot: root)
          }
        }
        if enabled {
          if target.scope == .project, observed?.globalDisabled == true {
            return report(
              .unsupported, "Project scope cannot re-enable a globally disabled Antigravity plugin."
            )
          }
          if inventory.inheritedExclusions.contains(id) {
            return report(
              .unsupported,
              "The Antigravity plugin is excluded by a personal or inherited discovery manifest.")
          }
          if manifestDisabled
            || (bundleCopy == nil && refresh == nil && observed?.manifestDisabled == true)
          {
            return report(.unsupported, "The Antigravity plugin manifest disables the plugin.")
          }
        }
      }

      let missing = observed?.installed != true
      var declaredBundle = target.bundle
      if declaredBundle == nil, target.agent == .claudeCode, let catalog = target.marketplaceName,
        inventory.claudeMarketplaces[catalog]?.kind == .directory
      {
        declaredBundle = try inventory.claudeDirectoryCatalogs[catalog]?.localBundle(for: id)
      }
      if let bundle = declaredBundle {
        if missing && (target.agent != .antigravity || target.scope == .user) {
          if stagedBundleDigest == nil, target.pendingBundleDigest == nil {
            _ = try declaredBundleDigest(bundle)
          }
        } else if !missing {
          if target.agent == .codex && target.scope == .user {
            if let installed = observed?.locations.first,
              try vendorCopyDiffers(
                bundle, from: installed, declaredDigest: target.pendingBundleDigest)
            {
              refresh = bundleDrift
            }
          }
          if target.agent == .claudeCode, let catalog = target.marketplaceName,
            let marketplace = inventory.claudeMarketplaces[catalog], marketplace.kind == .directory
          {
            if !samePhysicalPath(bundle, observed?.claudeSelectedInstallPath) {
              let manifest = try HostPluginLocations.claudeManifest(at: bundle)
              let desired =
                try manifest?.hostValue(["version"])?.pluginVersion
                ?? inventory.claudeDirectoryCatalogs[catalog]?.versions[id]
              let installed = observed?.claudeInstalledVersion
              if let desired, let installed, desired != installed {
                refresh =
                  "Installed version \(installed) does not match declared version \(desired)."
              } else if let path = observed?.claudeSelectedInstallPath,
                let matches = try claudeCopyMatches(bundle, installed: path)
              {
                if !matches { refresh = bundleDrift }
              } else if desired != nil {
                if installed == nil {
                  return report(
                    .unverified, "The installed Claude Code plugin version could not be verified.")
                }
              } else if let origin = marketplace.origin,
                let headCommit = claudeMarketplaceHead(origin)
              {
                guard
                  let commit = observed?.claudeInstalledGitCommitSha
                    ?? HostPluginDocuments.claudeCommit(
                      observed?.claudeInstalledRowVersion, length: 12)
                else {
                  return report(
                    .unverified, "The installed Claude Code plugin commit could not be verified.")
                }
                let short = String(headCommit.prefix(12))
                if commit != headCommit && commit != short {
                  refresh =
                    "Installed commit \(commit.prefix(12)) does not match marketplace commit \(short)."
                }
              } else {
                return report(
                  .unverified,
                  "The Claude Code installation has no readable tree or version evidence.")
              }
            }
          }
        }
      }
      if locations.environment.offline && (missing || refresh != nil) && !target.fileOnly {
        var local = target.agent == .antigravity && target.bundle != nil
        if let name = target.marketplaceName {
          let origins = inventory.marketplaces[name] ?? []
          let origin = target.marketplaceSource ?? origins.first ?? nil
          if let origin, origin.hasPrefix("/"),
            origins.allSatisfy({ $0.map { sameMarketplace($0, as: origin) } == true })
          {
            if target.pendingBundleDigest != nil {
              local = true
            } else {
              let catalog = try HostMarketplace.read(
                at: URL(fileURLWithPath: origin),
                manifest: HostPluginTarget.marketplaceManifest(for: target.agent))
              local = try catalog?.localBundle(for: id) != nil
            }
          }
        }
        guard local else {
          return report(
            .unsupported,
            "Offline cache miss for \(id). Run online to cache the marketplace and plugin bundle."
          )
        }
      }
      let toggle =
        (!enabled && (missing || refresh != nil)) || observed?.effective != enabled
        || observed?.explicit.map { $0 != enabled } == true
      if target.agent == .codex {
        let mutation = missing || refresh != nil || toggle
        if let audit {
          try HostPluginConfigurationRoute.codex.checkAdmittedReceipt(
            store: store, forMutation: mutation)
          try (missing ? audit.inventory.userMutation : audit.inventory.userReceipt).get()
        } else {
          try HostPluginConfigurationRoute.codex.checkReceipt(
            store: store, forMutation: mutation)
          // Codex CLI installation and marketplace registration write user settings.
          if target.scope == .project {
            try HostPluginConfigurationRoute.codex.checkReceipt(
              store: StateStore(scope: .user, environment: locations.environment),
              forMutation: missing)
          }
        }
      }
      if !missing && !toggle && refresh == nil && bundleCopy == nil && projectRegistration == nil {
        return report(.current)
      }
      var commands: [Command] = []
      var changes: [HostPluginConfigurationChange] = []
      var edits: [HostPluginConfigurationChange] = []
      func command(_ role: CommandRole, _ argv: [String]) {
        commands.append(.init(role: role, argv: argv))
      }
      func change(
        _ file: URL, key: [String], before: HostPluginConfigurationValue?,
        after: HostPluginConfigurationValue,
        direct: Bool = false
      ) {
        let value = HostPluginConfigurationChange(
          file: file, key: key, before: before, after: after)
        changes.append(value)
        if direct { edits.append(value) }
      }

      switch target.agent {
      case .codex:
        if missing || refresh != nil {
          if needsMarketplace, let source = target.marketplaceSource {
            command(.marketplace, ["codex", "plugin", "marketplace", "add", source])
          }
          command(missing ? .install : .refresh, ["codex", "plugin", "add", id, "--json"])
        }
        if toggle {
          change(
            locations.codexConfig(target.scope), key: ["plugins", id, "enabled"],
            before: observed?.explicit.map(HostPluginConfigurationValue.boolean),
            after: .boolean(enabled),
            direct: true)
        }
      case .claudeCode:
        let scope = target.claudeScope!
        let args = ["--scope", scope.rawValue]
        if missing {
          if needsMarketplace, let source = target.marketplaceSource {
            command(.marketplace, ["claude", "plugin", "marketplace", "add", source])
          }
          command(.install, ["claude", "plugin", "install", id] + args)
        }
        if refresh != nil {
          command(.refresh, ["claude", "plugin", "update", id] + args)
        }
        if toggle {
          command(.toggle, ["claude", "plugin", enabled ? "enable" : "disable", id] + args)
          change(
            try locations.claudeSettings(scope), key: ["enabledPlugins", id],
            before: observed?.explicit.map(HostPluginConfigurationValue.boolean),
            after: .boolean(enabled))
        }
      case .antigravity where target.scope == .user:
        if missing || refresh != nil {
          let selector: String
          if let bundle = target.bundle {
            command(.validate, ["agy", "plugin", "validate", bundle.path])
            selector = bundle.path
          } else if case .marketplace(let raw, _)? = target.selector {
            selector = raw
          } else {
            return report(
              .unsupported, "Antigravity requires a readable plugin directory or marketplace ID.")
          }
          command(missing ? .install : .refresh, ["agy", "plugin", "install", selector])
        }
        if toggle {
          command(.toggle, ["agy", "plugin", enabled ? "enable" : "disable", id])
          change(
            locations.antigravityUser.appendingPathComponent("config.json"),
            key: ["plugins", id, "enabled"],
            before: observed?.explicit.map(HostPluginConfigurationValue.boolean),
            after: .boolean(enabled))
        }
      case .antigravity:
        if missing && target.bundle == nil {
          return report(
            .unsupported,
            "A project Antigravity plugin needs a local bundle or an existing installation.")
        }
        if let path = projectRegistration {
          change(
            locations.antigravityProject, key: ["entries"], before: nil, after: .appendPath(path))
        }
        let prior = inventory.exclusions
        var next = prior.filter { $0 != id }
        if !enabled { next.append(id) }
        if next != prior {
          change(
            locations.antigravityProject, key: ["exclude"], before: .strings(prior),
            after: .strings(next))
        }
      default:
        return report(
          .unsupported, "agents does not manage \(target.agent.displayName) plugins in this scope.")
      }
      let drift: HostPluginDrift
      if missing {
        drift = observed?.installed == nil ? .unverified : .missing
      } else if refresh != nil || bundleCopy != nil {
        drift = .content
      } else {
        drift = projectRegistration != nil ? .missing : .enablement
      }
      return report(
        drift,
        drift == .content ? refresh ?? bundleDrift : nil,
        commands: commands, changes: changes, edits: edits, fileChanges: fileChanges)
    } catch let error as CoreError where propagateRecoveryPending && error.isRecoveryPending {
      throw error
    } catch CoreError.unsupported(let reason) {
      return report(.unsupported, reason)
    } catch CoreError.unsafePath(let reason)
      where target.agent == .cursor || (target.agent == .antigravity && target.scope == .project)
    {
      return report(.unsupported, reason)
    } catch {
      return report(.unverified, "Host plugin inventory could not be read.")
    }
  }

  static func samePhysicalPath(_ lhs: URL?, _ rhs: URL?) -> Bool {
    guard let lhs, let rhs, let path = PathSafety.realPath(lhs.path) else { return false }
    return PathSafety.realPath(rhs.path)?.utf8.elementsEqual(path.utf8) == true
  }

  static func declaredBundleDigest(
    _ bundle: URL, physicalPath: String? = nil, filter: BundleTreeFilter? = nil
  ) throws
    -> Data
  {
    guard let path = physicalPath ?? PathSafety.realPath(bundle.path) else {
      throw CoreError.notFound(bundle.path)
    }
    do {
      return try HostPluginBundleTree.digest(at: bundle, physicalPath: path, filter: filter)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw CoreError.unsupported(
        "The declared plugin bundle could not be read safely. Check for broken, external, or cyclic links."
      )
    }
  }

  private static func vendorCopyDiffers(
    _ source: URL, from installed: URL, declaredDigest: Data? = nil
  ) throws -> Bool {
    guard let installedPath = PathSafety.realPath(installed.path) else {
      throw CoreError.notFound(installed.path)
    }
    let desired: Data
    let filter: BundleTreeFilter
    if let declaredDigest {
      filter = .init()
      desired = declaredDigest
    } else {
      guard let sourcePath = PathSafety.realPath(source.path) else {
        throw CoreError.notFound(source.path)
      }
      if sourcePath.utf8.elementsEqual(installedPath.utf8) { return false }
      filter = try BundleTreeFilter(at: source)
      desired = try declaredBundleDigest(source, physicalPath: sourcePath, filter: filter)
    }
    return try HostPluginBundleTree.installedCopyDigest(
      at: installed, physicalPath: installedPath, filter: filter)
      != desired
  }

  private static func antigravityCopy(id: String, source: URL, destination: URL) throws
    -> HostPluginConfigurationRoute.AntigravityBundleCopy?
  {
    let files = FileManager.default
    guard (try? files.destinationOfSymbolicLink(atPath: destination.path)) == nil else {
      throw CoreError.unsafePath("The local Antigravity bundle destination is a symbolic link.")
    }
    let filter = try BundleTreeFilter(at: source)
    let hash = try FileHash.folderHash(source, filter: filter)
    let flags = try FileHash.executableFlags(source, filter: filter)
    var directory: ObjCBool = false
    if files.fileExists(atPath: destination.path, isDirectory: &directory) {
      guard directory.boolValue else {
        throw CoreError.unsafePath("The local Antigravity bundle destination is not a directory.")
      }
      if try FileHash.folderHash(destination, filter: .init()) == hash,
        try FileHash.executableFlags(destination, filter: .init()) == flags
      {
        try PathSafety.validateCopyLinks(destination)
        if try HostPluginConfigurationRoute.antigravityBundleHasManagedModes(at: destination) {
          return nil
        }
      }
    }
    return .init(id: id, source: source, hash: "sha256:" + hash, executableFlags: flags)
  }

  static func sameMarketplace(_ observed: String, as expected: String) -> Bool {
    if observed.hasPrefix("/") || expected.hasPrefix("/") {
      guard observed.hasPrefix("/"), expected.hasPrefix("/"),
        let physical = PathSafety.realPath(observed)
      else { return false }
      return PathSafety.realPath(expected)?.utf8.elementsEqual(physical.utf8) == true
    }
    func origin(_ value: String) -> SourceOrigin? {
      let path = value.split(separator: "/", omittingEmptySubsequences: false)
      let shorthand = path.count == 2 && !path[0].contains(".") && !value.contains("@")
      return try? .git(shorthand ? "https://github.com/" + value : value)
    }
    guard let actual = origin(observed) else { return observed == expected }
    return actual == origin(expected)
  }

  private static func claudeCopyMatches(_ source: URL, installed: URL) throws -> Bool? {
    do {
      return try HostPluginBundleTree.matchesCopy(
        source.resolvingSymlinksInPath(), installed: installed.resolvingSymlinksInPath())
    } catch CoreError.invalidState, CoreError.notFound {
      return nil
    }
  }

  private static func claudeMarketplaceHead(_ origin: String) -> String? {
    guard let path = PathSafety.realPath(origin),
      let output = try? ProcessRunner.isolatedGit(
        ["rev-parse", "--show-prefix", "--verify", "HEAD^{commit}"],
        in: URL(fileURLWithPath: path, isDirectory: true)),
      output.exitCode == 0, output.stdout.hasPrefix("\n")
    else { return nil }
    // The empty prefix establishes that HEAD belongs to the marketplace directory.
    return HostPluginDocuments.claudeCommit(output.stdout.trimmingCharacters(in: .newlines))
  }

  static func applyTarget(
    _ target: HostPluginTarget, locations: HostPluginLocations, runner: any HostPluginCommandRunner,
    enforceClaudeAuthority: Bool = false
  ) async -> HostPluginSyncResult {
    // Revalidate the published bundle and directory marketplace before running host commands.
    var target = target
    target.pendingBundleDigest = nil
    let initial = plan(target, locations: locations)
    var current = initial
    var ran: [[String]] = []
    var edited = false
    var refreshed = false
    var firstInstalled = false
    var changedEnablement = false
    var snapshot: HostPluginBundleTree.Snapshot?
    defer { try? snapshot?.remove() }
    let unexpectedState =
      "\(target.agent.displayName) did not report the expected plugin state after the change."
    func finish(_ outcome: HostPluginOutcome, _ diagnostic: String? = nil) -> HostPluginSyncResult {
      .init(
        preview: initial.preview, status: current.preview.status, outcome: outcome,
        commandsRun: ran, diagnostic: diagnostic ?? current.preview.status.diagnostic)
    }

    while !Task.isCancelled {
      let status = current.preview.status
      if status.drift == .unsupported { return finish(.unsupported) }
      let staleClaude = refreshed && target.agent == .claudeCode && status.drift == .content
      if staleClaude && (target.enabled != false || changedEnablement) {
        return finish(
          .failed,
          "Claude Code still reports stale plugin content after update. Bump the plugin version or explicitly reinstall after reviewing stored options and secrets."
        )
      }
      if let command = current.commands.first(where: {
        if staleClaude { return $0.role == .toggle }
        return $0.role != .validate || snapshot == nil
      }) {
        if command.role == .validate {
          guard let bundle = target.bundle, let physicalPath = target.antigravityUserBundlePath
          else { return finish(.failed, unexpectedState) }
          do {
            snapshot = try HostPluginBundleTree.stage(at: bundle, physicalPath: physicalPath)
          } catch is CancellationError {
            return finish(.failed, "Host plugin synchronization was cancelled.")
          } catch {
            return finish(
              .failed, "The declared Antigravity plugin bundle could not be staged safely.")
          }
        }
        let argv =
          if let snapshot, [.validate, .install, .refresh].contains(command.role) {
            Array(command.argv.dropLast()) + [snapshot.url.path]
          } else {
            command.argv
          }
        guard !ran.contains(argv) else {
          return finish(.failed, unexpectedState)
        }
        // Reconcile host changes against the same bundle that the host validated.
        let stagedDigest = snapshot?.digest
        let codexStores =
          target.agent == .codex
          ? (target.scope == .user ? [InstallScope.user] : [.user, .project]).map {
            StateStore(scope: $0, environment: locations.environment)
          } : []
        func runAndReadBack() async throws -> (HostPluginCommandResult, Plan) {
          if let scope = target.claudeScope, enforceClaudeAuthority || scope == .local {
            try locations.validateClaudeAuthority(scope, scope: target.scope)
          }
          let result = await runner.run(argv: argv, environment: locations.environment)
          await beforeCommandReadbackForTesting?()
          let observed =
            Task.isCancelled
            ? await Task.detached { [target] in
              plan(target, locations: locations, stagedBundleDigest: stagedDigest)
            }
            .value
            : plan(target, locations: locations, stagedBundleDigest: stagedDigest)
          return (result, observed)
        }
        let observation: (HostPluginCommandResult, Plan)
        do {
          if target.claudeScope == .local {
            observation = try await HostPluginConfigurationRoute.withClaudeLocalCommandLock(
              store: StateStore(scope: target.scope, environment: locations.environment)
            ) { try await runAndReadBack() }
          } else if codexStores.isEmpty {
            observation = try await runAndReadBack()
          } else {
            observation = try await HostPluginConfigurationRoute.withCodexCommandLocks(
              stores: codexStores
            ) {
              try await runAndReadBack()
            }
          }
        } catch CoreError.unsupported(let reason) {
          current = plan(target, locations: locations)
          return finish(.unsupported, reason)
        } catch is CancellationError {
          return finish(.failed, "Host plugin synchronization was cancelled.")
        } catch {
          return finish(
            .failed,
            "\(target.agent.displayName) settings could not be verified before the host command.")
        }
        ran.append(argv)
        let (result, observed) = observation
        current = observed
        if Task.isCancelled {
          return finish(.failed, "Host plugin synchronization was cancelled.")
        }
        switch result {
        case .success:
          if command.role == .install, initial.preview.status.installed != true {
            firstInstalled = true
          }
          if command.role == .refresh { refreshed = true }
          if command.role == .toggle { changedEnablement = true }
          continue
        case .cliUnavailable: return finish(.cliUnavailable)
        case .authRequired: return finish(.authRequired)
        case .timeout: return finish(.timeout)
        case .failed: return finish(.failed)
        }
      }

      if !current.edits.isEmpty {
        guard !edited, target.agent == .codex else { return finish(.failed, unexpectedState) }
        edited = true
        do {
          let store = StateStore(scope: target.scope, environment: locations.environment)
          try HostPluginConfigurationRoute.codex.edit(
            store: store, maximumFileBytes: HostPluginDocuments.maximumBytes
          ) { bytes in
            let document = try HostPluginDocuments.parse(bytes ?? Data(), format: .toml)
            let edits = try current.edits.map { change -> NativeRegionEdit in
              guard case .boolean(let enabled) = change.after else {
                throw CoreError.invalidState("invalid Codex plugin toggle")
              }
              let region = NativeRegion(keys: change.key)
              let existing = try document.read(region)
              _ = try HostPluginDocuments.boolean(existing?.value)
              return .put(
                region: region, expected: existing.map(NativeExpectedRegion.owned) ?? .absent,
                value: .boolean(enabled))
            }
            return try document.prepare(edits).bytes
          }
          changedEnablement = true
          current = plan(target, locations: locations)
          continue
        } catch CoreError.unsupported(let reason) {
          current = plan(target, locations: locations)
          return finish(.unsupported, reason)
        } catch {
          current = plan(target, locations: locations)
          return finish(.failed, "Host plugin settings could not be edited.")
        }
      }
      guard status.drift == .current else {
        return finish(.failed, ran.isEmpty && !edited ? status.diagnostic : unexpectedState)
      }
      if firstInstalled { return finish(.installed) }
      if refreshed { return finish(.updated) }
      if changedEnablement { return finish(target.enabled == true ? .enabled : .disabled) }
      return finish(.unchanged)
    }
    return finish(.failed, "Host plugin synchronization was cancelled.")
  }

  private static func cursorProjectChanges(
    _ target: HostPluginTarget, id: String, enabled: Bool, file: URL, document: NativeDocument?,
    store: StateStore, applied: ResolvedLedger?
  ) throws -> (explicit: Bool?, changes: [HostPluginConfigurationChange]) {
    guard let key = HostPluginLocations.cursorSettingsKey(for: id) else {
      throw CoreError.invalidState("invalid Cursor project plugin ID")
    }
    let entry = ["plugins", key]
    let fields = try HostPluginDocuments.fields(document?.hostValue(entry))
    let explicit = try HostPluginDocuments.boolean(fields["enabled"])
    var changes: [HostPluginConfigurationChange] = []
    if explicit != enabled {
      changes.append(
        .init(
          file: file, key: entry + ["enabled"],
          before: explicit.map(HostPluginConfigurationValue.boolean),
          after: .boolean(enabled)))
    }
    if let git = target.cursorGit {
      for (field, desired) in [("gitUrl", git.url), ("gitRef", git.ref), ("gitPath", git.path)] {
        let existing = fields[field]?.hostString
        guard fields[field] == nil || existing != nil else {
          throw CoreError.invalidState("Cursor project plugin has an invalid " + field)
        }
        if desired == nil, let existing,
          try !DeploymentIR.ownsCursorGitPath(existing, plugin: key, store: store, applied: applied)
        {
          continue
        }
        if existing != desired {
          changes.append(
            .init(
              file: file, key: entry + [field],
              before: existing.map(HostPluginConfigurationValue.string),
              after: desired.map(HostPluginConfigurationValue.string) ?? .remove))
        }
      }
    }
    return (explicit, changes)
  }
}
