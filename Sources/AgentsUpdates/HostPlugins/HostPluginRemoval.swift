import AgentsCore
import Foundation
import NativeDocuments

struct HostPluginRemoval: Sendable {
  let target: HostPluginTarget
  let mode: HostPluginRemoveCleanup
  let remaining: [HostPluginTarget]
  let locations: HostPluginLocations

  static let staleDiagnostic = "agents.yaml changed during removal; retry the command."

  private var store: StateStore {
    StateStore(scope: target.scope, environment: locations.environment)
  }
  private var disabling: Bool { mode == .disable }

  struct Plan {
    let preview: HostPluginPreview
    var nativeEdit = false
    var settingsBytes: Data?
    var bundleRemoval: HostPluginConfigurationRoute.AntigravityBundleRemoval?

    var hasWork: Bool {
      !preview.commands.isEmpty || nativeEdit || !preview.fileChanges.isEmpty
    }
  }

  private func report(
    _ drift: HostPluginDrift, _ diagnostic: String? = nil, observed: ObservedHostPlugin? = nil,
    command: [String]? = nil, changes: [HostPluginConfigurationChange] = [],
    files: [HostPluginFileChange] = [], nativeEdit: Bool = false, settingsBytes: Data? = nil,
    bundleRemoval: HostPluginConfigurationRoute.AntigravityBundleRemoval? = nil
  ) -> Plan {
    let status = HostPluginStatus(
      agent: target.agent, scope: target.scope, claudeScope: target.claudeScope,
      name: target.name, pluginId: target.id, desiredEnabled: disabling ? false : nil,
      installed: observed?.installed, explicitEnabled: observed?.explicit,
      effectiveEnabled: observed?.effective, locations: observed?.locations ?? [],
      drift: drift, diagnostic: diagnostic)
    return .init(
      preview: .init(
        status: status, commands: command.map { [$0] } ?? [], configurationChanges: changes,
        fileChanges: files),
      nativeEdit: nativeEdit, settingsBytes: settingsBytes, bundleRemoval: bundleRemoval)
  }

  private var cursorUnmanageCommand: String {
    let name = "'" + target.name.replacingOccurrences(of: "'", with: "'\\''") + "'"
    let separator = target.name.hasPrefix("-") ? " -- " : " "
    return "agents plugin remove --scope user" + separator + name
  }

  private func cursorRemedy(_ reason: String, ownedID: String? = nil) -> String {
    if !disabling, let id = ownedID {
      return """
        \(reason) Restore the declared source, or unmanage the declaration and clean up ~/.cursor/plugins/local/\(id) manually.
        \(cursorUnmanageCommand)
        """
    }
    return """
      \(reason) To unmanage the declaration, run this command.
      \(cursorUnmanageCommand)
      """
  }

  private func unresolvedCursorRemoval(_ reason: String) throws -> Plan {
    guard let source = target.unresolvedCursorBundle else {
      return report(.unsupported, cursorRemedy(reason))
    }
    do {
      let id = try HostPluginConfigurationRoute.cursorMissingSourceCopyID(
        source: source, store: store)
      return report(.unsupported, cursorRemedy(reason, ownedID: id))
    } catch let error as CoreError where error.isRecoveryPending {
      throw error
    } catch CoreError.unsupported(let refusal) {
      return report(.unsupported, cursorRemedy(refusal))
    } catch {
      return report(.unsupported, cursorRemedy(reason))
    }
  }

  private func conflictsWithRemaining(_ id: String) -> Bool {
    let project = PathSafety.realPath(locations.project.path)
    let destination = target.localCopyDestination(store: store, project: project)
    return remaining.contains { other in
      guard other.agent == target.agent else { return false }
      if other.ownershipScope == target.ownershipScope || other.selector == nil {
        if other.issue != nil || other.id == id { return true }
      }
      guard let destination, let alias = other.localCopyDestination(store: store, project: project)
      else { return false }
      return HostPluginTarget.localCopyNamesMayFold(in: destination.deletingLastPathComponent())
        && HostPluginTarget.foldedCopyName(alias) == HostPluginTarget.foldedCopyName(destination)
    }
  }

  func plan() throws -> Plan {
    if let issue = target.issue {
      if target.agent == .cursor, target.scope == .user, !disabling {
        return try unresolvedCursorRemoval(issue.1)
      }
      return report(issue.0, issue.1)
    }
    guard let id = target.id else {
      return report(.unverified, "Host plugin declaration could not be resolved.")
    }
    if conflictsWithRemaining(id) {
      return report(
        .unsupported,
        "Another active declaration still manages '\(id)' for \(target.agent.displayName).")
    }
    do {
      switch (target.agent, target.scope) {
      case (.codex, _): return try planCodex(id)
      case (.claudeCode, _): return try planClaude(id)
      case (.antigravity, .user): return try planAntigravityUser(id)
      case (.antigravity, .project): return try planAntigravityProject(id)
      case (.geminiCLI, .user):
        let route = try NativeTargetRoute.named(.geminiExtension, scope: .user, name: id)
        let url = try store.nativeTarget(for: route).url
        let present = try TargetPrecondition(url).isDirectory
        return report(
          present ? .enablement : .current,
          observed: .init(
            id: id, name: id, installed: present, effective: present,
            locations: present ? [url] : []),
          files: present ? [.init(action: .remove, destination: url)] : [])
      case (.cursor, .user): return try planCursorUser(id)
      case (.cursor, .project): return try planCursorProject(id)
      default: return report(.unsupported, "This host does not support plugin cleanup.")
      }
    } catch let error as CoreError where error.isRecoveryPending {
      throw error
    } catch CoreError.unsupported(let reason) {
      return report(.unsupported, reason)
    } catch CoreError.unsafePath(let reason) {
      return report(.unsupported, reason)
    } catch let error as NativeDocumentError {
      return report(.unsupported, error.description)
    } catch {
      return report(.unverified, "Host plugin inventory could not be read.")
    }
  }

  private func observe(_ id: String) throws -> (HostPluginInventory, ObservedHostPlugin) {
    let inventory = try locations.inventory(
      agent: target.agent, scope: target.scope, claudeScope: target.claudeScope,
      verifyMarketplace: target.marketplaceSource != nil)
    return (inventory, inventory.plugins[id] ?? .init(id: id, name: id, installed: false))
  }

  private func verifyMarketplace(_ inventory: HostPluginInventory) throws {
    guard let source = target.marketplaceSource, let name = target.marketplaceName else { return }
    let declared = inventory.declaredMarketplaces[name] ?? []
    guard let registered = inventory.marketplaces[name],
      (registered + declared).allSatisfy({ origin in
        origin.map { HostPluginExecutor.sameMarketplace($0, as: source) } ?? false
      })
    else {
      throw CoreError.unsupported(
        "Marketplace '\(name)' has different or unverifiable provenance. Reconcile its registration with the declared source."
      )
    }
  }

  private func planCodex(_ id: String) throws -> Plan {
    let route = HostPluginConfigurationRoute.codex
    try route.validateScope(store: store)
    try route.checkReceipt(store: store, forMutation: false)
    let file = locations.codexConfig(target.scope)
    let document = try HostPluginDocuments.read(file, format: .toml)
    if !disabling, target.scope == .project {
      let settings = try codexSettings(document, id: id)
      _ = try settings.bytes(in: document)
      let changed = !settings.changes.isEmpty
      if changed { try route.checkReceipt(store: store, forMutation: true) }
      return report(
        changed ? .content : .current,
        observed: .init(id: id, name: id, explicit: settings.explicit),
        changes: settings.changes, nativeEdit: changed)
    }

    let cache = disabling ? .absent : locations.codexRemovalCache(for: id)
    if cache == .unverifiable {
      return report(.unverified, "The Codex plugin cache could not be verified.")
    }
    let (inventory, observed) = try observe(id)
    let configured = observed.hasCodexConfigEntry
    let command: [String]?
    if disabling {
      command = nil
      if (observed.installed == false && !configured)
        || (observed.explicit == false
          && (observed.effective == false || observed.installed == nil))
      {
        return report(.current, observed: observed)
      }
      if observed.installed == nil && !configured {
        return report(
          .unverified, "The installed Codex plugin could not be verified.", observed: observed)
      }
    } else {
      if cache == .absent && !configured { return report(.current, observed: observed) }
      command = cache == .present ? ["codex", "plugin", "remove", id, "--json"] : nil
    }
    try verifyMarketplace(inventory)
    let settings = try codexSettings(document, id: id)
    _ = try settings.bytes(in: document)
    try route.checkReceipt(store: store, forMutation: true)
    return report(
      disabling ? .enablement : .content, observed: observed, command: command,
      changes: settings.changes, nativeEdit: !settings.changes.isEmpty)
  }

  private func planClaude(_ id: String) throws -> Plan {
    guard let scope = target.claudeScope else {
      return report(.unsupported, "Claude Code plugin scope is unavailable.")
    }
    try locations.validateClaudeAuthority(scope, scope: target.scope)
    let (inventory, selected) = try observe(id)
    var observed = selected
    observed.installed = selected.claudeInstallationCount > 0
    // Uninstall also edits the primary checkout's toggle, even for a worktree-specific row.
    if scope == .local, !hasExclusiveClaudeLocalOwnership(of: locations.project) {
      return report(
        .current, "Skipped Claude local cleanup to preserve shared worktree settings.",
        observed: observed)
    }
    if (observed.installed == false && observed.explicit == nil)
      || (disabling && observed.explicit == false)
    {
      return report(.current, observed: observed)
    }
    try verifyMarketplace(inventory)
    let options = disabling ? ["disable"] : ["uninstall", "--keep-data"]
    return report(
      disabling ? .enablement : .content,
      disabling
        ? nil
        : "--keep-data preserves the plugin data directory. Claude Code may still clear stored options and secrets when uninstalling the last installation across scopes.",
      observed: observed,
      command: ["claude", "plugin"] + options + [id, "--scope", scope.rawValue])
  }

  private func planAntigravityUser(_ id: String) throws -> Plan {
    guard HostPluginDocuments.safeID(id) else {
      return report(.unsupported, "Antigravity requires a valid directory name.")
    }
    let (_, observed) = try observe(id)
    let conventional = locations.antigravityUser.appendingPathComponent("plugins")
      .appendingPathComponent(id)
    let discovery = observed.discoveredUserBundle
    if disabling {
      if let bundle = target.bundle, let discovery,
        !HostPluginExecutor.samePhysicalPath(discovery, bundle),
        !HostPluginExecutor.samePhysicalPath(discovery, conventional)
      {
        return report(
          .unsupported, "A different Antigravity plugin already uses directory name '\(id)'.",
          observed: observed)
      }
      if (observed.installed == false && observed.explicit == nil)
        || (observed.effective == false && observed.explicit == false)
      {
        return report(.current, observed: observed)
      }
    } else {
      if let discovery, !HostPluginExecutor.samePhysicalPath(discovery, conventional) {
        return report(
          .unsupported,
          "Antigravity user discovery resolves '\(id)' outside ~/.gemini/config/plugins; refusing to uninstall.",
          observed: observed)
      }
      guard (try? FileManager.default.destinationOfSymbolicLink(atPath: conventional.path)) == nil
      else { throw CoreError.unsupported("The Antigravity user bundle is a symbolic link.") }
      if let destination = PathSafety.realPath(conventional.path) {
        if let source = target.bundle.flatMap({ PathSafety.realPath($0.path) }),
          PathSafety.isContained(destination, in: source)
            || PathSafety.isContained(source, in: destination)
        {
          throw CoreError.unsupported("The Antigravity user bundle overlaps the declared source.")
        }
        guard observed.conventionalUserBundle != nil else {
          throw CoreError.unsupported("The Antigravity user bundle could not be verified.")
        }
      } else if observed.explicit == nil {
        return report(.current, observed: observed)
      }
    }
    return report(
      disabling ? .enablement : .content, observed: observed,
      command: ["agy", "plugin", disabling ? "disable" : "uninstall", id])
  }

  private func planAntigravityProject(_ id: String) throws -> Plan {
    try HostPluginConfigurationRoute.antigravityProject.validateScope(store: store)
    let (inventory, observed) = try observe(id)
    let bundle = try antigravityProjectBundle(id, observed: observed)
    if disabling,
      inventory.exclusions.contains(id) || observed.installed != true || observed.effective == false
    {
      return report(.current, observed: observed)
    }

    var removal: HostPluginConfigurationRoute.AntigravityBundleRemoval?
    var files: [HostPluginFileChange] = []
    if !disabling, let bundle, bundle.external {
      let candidate = HostPluginConfigurationRoute.AntigravityBundleRemoval(
        id: id, source: bundle.source)
      if try candidate.evidence(at: bundle.destination, store: store).source != nil {
        removal = candidate
        files = [.init(action: .remove, destination: bundle.destination)]
      }
    }
    let document = try HostPluginDocuments.read(locations.antigravityProject)
    let settings = try antigravitySettings(document, id: id, bundle: bundle)
    let bytes = try settings.bytes(in: document)
    let changed = !settings.changes.isEmpty || removal != nil
    return report(
      changed ? (disabling ? .enablement : .content) : .current, observed: observed,
      changes: settings.changes, files: files, nativeEdit: changed, settingsBytes: bytes,
      bundleRemoval: removal)
  }

  private func planCursorUser(_ id: String) throws -> Plan {
    guard let bundle = target.bundle else {
      return report(.unsupported, "Cursor installs and removes user marketplace plugins itself.")
    }
    do {
      let state = try HostPluginConfigurationRoute.cursorBundleStatus(
        id: id, source: bundle, enabled: false, store: store, distinguishReceiptDrift: true)
      let observed = ObservedHostPlugin(
        id: id, name: id, installed: state.installed, effective: state.installed,
        locations: state.installed ? [state.destination] : [])
      let removesCopy = state.change == .remove
      return report(
        removesCopy ? (disabling ? .enablement : .content) : .current,
        observed: observed,
        files: removesCopy ? [.init(action: .remove, destination: state.destination)] : [],
        nativeEdit: state.change != nil)
    } catch let error as HostPluginConfigurationRoute.CursorBundleReceiptDrift {
      return report(.unsupported, cursorRemedy(error.reason, ownedID: id))
    } catch CoreError.notFound {
      return report(
        .unsupported, cursorRemedy("The declared Cursor bundle source could not be read."))
    } catch CoreError.unsupported(let reason) {
      return report(.unsupported, cursorRemedy(reason))
    }
  }

  private func planCursorProject(_ id: String) throws -> Plan {
    try HostPluginConfigurationRoute.cursorProject.validateScope(store: store)
    let document = try HostPluginDocuments.read(
      locations.cursorSettings, format: HostPluginLocations.cursorSettingsFormat)
    let settings = try cursorSettings(document, id: id)
    let bytes = try settings.bytes(in: document)
    let changed = !settings.changes.isEmpty
    return report(
      changed ? (disabling ? .enablement : .content) : .current,
      observed: .init(
        id: id, name: id, explicit: settings.explicit, effective: settings.explicit),
      changes: settings.changes, nativeEdit: changed, settingsBytes: bytes)
  }
}

extension HostPluginRemoval {
  private struct SettingsEdits {
    let file: URL
    var edits: [NativeRegionEdit] = []
    var changes: [HostPluginConfigurationChange] = []
    var explicit: Bool?

    mutating func remove(_ observation: NativeObservation, key: [String]) {
      edits.append(.remove(region: observation.region, expected: .owned(observation)))
      changes.append(.init(file: file, key: key, before: nil, after: .remove))
    }

    mutating func disable(_ document: NativeDocument?, key: [String]) throws {
      let region = NativeRegion(keys: key)
      let value = try document?.read(region)
      explicit = try HostPluginDocuments.boolean(value?.value)
      guard explicit != false else { return }
      edits.append(
        .put(
          region: region, expected: value.map(NativeExpectedRegion.owned) ?? .absent,
          value: .boolean(false)))
      changes.append(
        .init(
          file: file, key: key, before: explicit.map(HostPluginConfigurationValue.boolean),
          after: .boolean(false)))
    }

    func bytes(in document: NativeDocument?) throws -> Data? {
      guard !edits.isEmpty, let document else { return nil }
      return try document.prepare(edits).bytes
    }
  }

  private func codexSettings(_ document: NativeDocument?, id: String) throws -> SettingsEdits {
    var settings = SettingsEdits(file: locations.codexConfig(target.scope))
    let key = ["plugins", id]
    if disabling {
      try settings.disable(document, key: key + ["enabled"])
      return settings
    }
    guard let document, let entry = try document.read(.init(keys: key)) else { return settings }
    settings.explicit = try HostPluginDocuments.boolean(
      document.hostValue(key + ["enabled"]))
    let removal = try HostPluginDocuments.codexRemoval(document, id: id, entry: entry)
    settings.remove(removal.entry, key: removal.key)
    return settings
  }

  private func cursorSettings(_ document: NativeDocument?, id: String) throws -> SettingsEdits {
    var settings = SettingsEdits(file: locations.cursorSettings)
    guard let key = HostPluginLocations.cursorSettingsKey(for: id) else {
      throw CoreError.unsupported("Cursor requires a valid plugin settings key.")
    }
    let path = ["plugins", key]
    guard let entry = try document?.read(.init(keys: path)) else { return settings }
    let fields = try HostPluginDocuments.fields(try document?.hostValue(path))
    if let git = target.cursorGit {
      for (key, expected) in [("gitUrl", git.url), ("gitRef", git.ref), ("gitPath", git.path)] {
        guard fields[key] == expected.map(NativeValue.string) else {
          throw CoreError.unsupported("Cursor plugin '\(id)' has different Git coordinates.")
        }
      }
    } else if !disabling, ["gitUrl", "gitRef", "gitPath"].contains(where: { fields[$0] != nil }) {
      throw CoreError.unsupported("Cursor plugin '\(id)' has unmanaged Git coordinates.")
    }
    if disabling {
      try settings.disable(document, key: path + ["enabled"])
    } else {
      settings.explicit = try HostPluginDocuments.boolean(fields["enabled"])
      settings.remove(entry, key: path)
    }
    return settings
  }

  private struct ProjectBundle {
    let source: URL
    let destination: URL
    let relativePath: String
    var external: Bool { source != destination }
  }

  private func antigravityProjectBundle(_ id: String, observed: ObservedHostPlugin) throws
    -> ProjectBundle?
  {
    guard let bundle = target.bundle else { return nil }
    guard let physical = PathSafety.realPath(bundle.path),
      let root = PathSafety.realPath(locations.project.path)
    else { throw CoreError.unsupported("The Antigravity project or plugin bundle is unavailable.") }
    let source = URL(fileURLWithPath: physical, isDirectory: true)
    let external = target.externalBundle || !PathSafety.isContained(physical, in: root)
    let destination =
      external
      ? try HostPluginConfigurationRoute.plannedAntigravityBundleURL(id: id, store: store)
      : source
    if let registered = observed.projectBundle,
      !HostPluginExecutor.samePhysicalPath(registered, destination)
    {
      throw CoreError.unsupported(
        "A different Antigravity project bundle already uses directory name '\(id)'.")
    }
    let relative =
      external
      ? HostPluginConfigurationRoute.antigravityLocalPluginsPath + "/" + id
      : locations.antigravityInProjectRegistration(
        bundle: bundle, source: source, id: id, projectRoot: root)
    return .init(source: source, destination: destination, relativePath: relative)
  }

  private func antigravitySettings(
    _ document: NativeDocument?, id: String, bundle: ProjectBundle?
  ) throws -> SettingsEdits {
    let file = locations.antigravityProject
    var settings = SettingsEdits(file: file)
    let exclude = NativeRegion(keys: ["exclude"])
    let field = try document?.read(exclude)
    let exclusions = try HostPluginDocuments.strings(field?.value)
    let after = disabling ? exclusions + [id] : exclusions.filter { $0 != id }
    if after != exclusions {
      if disabling, let field {
        settings.edits.append(.append(region: exclude, expected: .owned(field), value: .string(id)))
      } else {
        settings.edits.append(
          .put(
            region: exclude, expected: field.map(NativeExpectedRegion.owned) ?? .absent,
            value: .array(after.map(NativeValue.string))))
      }
      settings.changes.append(
        .init(
          file: file, key: ["exclude"], before: field == nil ? nil : .strings(exclusions),
          after: .strings(after)))
    }

    let entries = NativeRegion(keys: ["entries"])
    guard !disabling, let bundle, let document, let array = try document.read(entries) else {
      return settings
    }
    let catalog = HostPluginConfigurationRoute.antigravityLocalPluginsPath
    let removeCatalog =
      try bundle.external
      && HostPluginDocuments.directory(
        bundle.destination.deletingLastPathComponent(), includingHidden: true
      ).allSatisfy { $0.lastPathComponent.utf8.elementsEqual(id.utf8) }
    for (index, entry) in try HostPluginDocuments.list(
      document.hostValue(["entries"])
    ).enumerated() {
      let fields = try HostPluginDocuments.fields(entry)
      guard fields.count == 1, let path = fields["path"]?.hostString,
        let relative = try? PathSafety.sanitizeSubpath(path),
        relative.utf8.elementsEqual(bundle.relativePath.utf8)
          || (removeCatalog && relative == catalog)
      else { continue }
      if !bundle.external,
        !locations.matchesAntigravityProjectRegistration(
          path: path, id: id, destination: bundle.destination)
      {
        continue
      }
      let region = NativeRegion(entries.steps + [.occurrence(array.occurrences[index])])
      if let occurrence = try document.read(region) {
        settings.remove(occurrence, key: ["entries", String(index)])
      }
    }
    return settings
  }

  // Explicit project cleanup also covers registrations made before a checkout was recorded.
  func stageProjectCleanup(in transaction: FileTransaction) throws {
    let route: HostPluginConfigurationRoute =
      target.agent == .cursor ? .cursorProject : .antigravityProject
    try route.checkAdmittedReceipt(store: store, forMutation: true)
    let settings = try store.nativeTarget(
      for: target.agent == .cursor ? .cursorSettingsProject : .antigravityPluginsProject)
    let before = try TargetPrecondition(settings.url)
    let current = try plan()
    let status = current.preview.status
    guard status.drift != .unsupported, status.drift != .unverified else {
      throw CoreError.unsupported(status.diagnostic ?? "Cannot verify plugin ownership.")
    }
    if let removal = current.bundleRemoval {
      let url = try HostPluginConfigurationRoute.plannedAntigravityBundleURL(
        id: removal.id, store: store)
      let evidence = try removal.evidence(at: url, store: store)
      if let source = evidence.source {
        try transaction.delete(url, expecting: evidence.bundle)
        // The pin plan validates the entire materialization and can retire it in this commit.
        if target.revision == nil { transaction.requireUnchanged(since: source) }
      }
    }
    if let bytes = current.settingsBytes {
      try transaction.replace(settings.url, with: .data(bytes), expecting: before)
    } else {
      transaction.requireUnchanged(since: before)
    }
  }

  func fileResult(after preview: HostPluginPreview) throws -> HostPluginSyncResult {
    let status: HostPluginStatus
    if let route = try target.userBundleRoute() {
      let url = try store.nativeTarget(for: route).url
      let installed = try TargetPrecondition(url).exists
      status =
        report(
          installed ? .content : .current,
          observed: .init(
            id: route.basename, name: target.name, installed: installed,
            effective: installed, locations: installed ? [url] : [])
        ).preview.status
    } else if target.agent == .antigravity, let id = target.id {
      // The transaction may have retired the source pin along with its managed copy.
      let (_, observed) = try observe(id)
      status = report(.current, observed: observed).preview.status
    } else {
      status = try plan().preview.status
    }
    let outcome: HostPluginOutcome =
      preview.status.drift == .current ? .unchanged : (disabling ? .disabled : .uninstalled)
    return .init(
      preview: preview, status: status, outcome: status.drift == .current ? outcome : .failed,
      commandsRun: [], diagnostic: status.diagnostic)
  }

  private func editCodex(id: String, evidence: TargetPrecondition) throws {
    try HostPluginConfigurationRoute.codex.edit(
      store: store, maximumFileBytes: HostPluginDocuments.maximumBytes,
      declarationEvidence: evidence
    ) { bytes in
      let document = try HostPluginDocuments.parse(bytes ?? Data(), format: .toml)
      if disabling || target.scope == .user {
        let (inventory, observed) = try observe(id)
        if disabling, observed.installed != true, !observed.hasCodexConfigEntry { return nil }
        if !disabling, locations.codexRemovalCache(for: id) != .absent {
          throw CoreError.unsupported("The Codex plugin cache is still present or unverifiable.")
        }
        if observed.hasCodexConfigEntry || disabling { try verifyMarketplace(inventory) }
      }
      return try codexSettings(document, id: id).bytes(in: document)
    }
  }

  private struct StaleDeclaration: Error {}

  private func requireCurrentDeclaration(_ evidence: TargetPrecondition) throws {
    try Task.checkCancellation()
    do { try evidence.validate() } catch { throw StaleDeclaration() }
  }

  private func readbackPlan() async throws -> Plan {
    if Task.isCancelled { return try await Task.detached { try plan() }.value }
    return try plan()
  }

  func apply(plan initial: Plan, evidence: TargetPrecondition, runner: any HostPluginCommandRunner)
    async -> (result: HostPluginSyncResult, staleDeclaration: Bool)
  {
    var current = initial
    var ran: [[String]] = []
    var changed = false
    func finish(
      _ outcome: HostPluginOutcome, _ diagnostic: String? = nil, stale: Bool = false
    ) -> (HostPluginSyncResult, Bool) {
      (
        .init(
          preview: initial.preview, status: current.preview.status, outcome: outcome,
          commandsRun: ran, diagnostic: diagnostic ?? current.preview.status.diagnostic), stale
      )
    }
    let unexpected =
      "\(target.agent.displayName) did not report the expected plugin state after cleanup."
    let cancelled = "Host plugin removal was cancelled."

    do {
      guard let id = target.id else {
        return finish(initial.preview.status.drift == .unsupported ? .unsupported : .failed)
      }
      try requireCurrentDeclaration(evidence)
      current = try plan()
      if current.preview.status.drift == .unsupported { return finish(.unsupported) }
      if !current.preview.commands.isEmpty {
        func runAndObserve(_ checked: Plan) async throws
          -> (HostPluginCommandResult?, Result<Plan, any Error>)
        {
          guard let command = checked.preview.commands.first else {
            return (nil, .success(checked))
          }
          try requireCurrentDeclaration(evidence)
          if let scope = target.claudeScope {
            try locations.validateClaudeAuthority(scope, scope: target.scope)
          }
          let outcome = await runner.run(argv: command, environment: locations.environment)
          ran.append(command)
          await HostPluginExecutor.beforeCommandReadbackForTesting?()
          do {
            return (outcome, .success(try await readbackPlan()))
          } catch {
            return (outcome, .failure(error))
          }
        }
        let (outcome, observed) =
          if target.agent == .codex {
            try await HostPluginConfigurationRoute.withCodexCommandLocks(stores: [store]) {
              try requireCurrentDeclaration(evidence)
              return try await runAndObserve(plan())
            }
          } else if target.claudeScope == .local {
            try await HostPluginConfigurationRoute.withClaudeLocalCommandLock(store: store) {
              try await runAndObserve(plan())
            }
          } else {
            try await runAndObserve(current)
          }
        current = try observed.get()
        if outcome == nil, current.preview.status.drift == .unsupported {
          return finish(.unsupported)
        }
        if Task.isCancelled { return finish(.failed, cancelled) }
        switch outcome {
        case nil: break
        case .success: changed = true
        case .cliUnavailable: return finish(.cliUnavailable)
        case .authRequired: return finish(.authRequired)
        case .timeout: return finish(.timeout)
        case .failed: return finish(.failed)
        }
        if !current.preview.commands.isEmpty { return finish(.failed, unexpected) }
      }

      if current.nativeEdit {
        try requireCurrentDeclaration(evidence)
        try editCodex(id: id, evidence: evidence)
        changed = true
        current = try await readbackPlan()
      }
      if Task.isCancelled { return finish(.failed, cancelled) }
      guard current.preview.status.drift == .current, !current.hasWork else {
        return finish(.failed, changed ? unexpected : nil)
      }
      return finish(changed ? (disabling ? .disabled : .uninstalled) : .unchanged)
    } catch is StaleDeclaration {
      return finish(.failed, Self.staleDiagnostic, stale: true)
    } catch is CancellationError {
      return finish(.failed, cancelled)
    } catch {
      if (try? evidence.validate()) == nil {
        return finish(.failed, Self.staleDiagnostic, stale: true)
      }
      if let drift = error as? HostPluginConfigurationRoute.CursorBundleReceiptDrift {
        return finish(.unsupported, cursorRemedy(drift.reason, ownedID: target.id))
      }
      if case CoreError.unsupported(let reason) = error {
        return finish(
          .unsupported,
          target.agent == .cursor && target.scope == .user ? cursorRemedy(reason) : reason)
      }
      if let error = error as? NativeDocumentError {
        return finish(.unsupported, error.description)
      }
      return finish(.failed, String(describing: error))
    }
  }
}

extension HostPluginDocuments {
  static func codexRemoval(_ document: NativeDocument, id: String, entry: NativeObservation) throws
    -> (key: [String], entry: NativeObservation)
  {
    let key = ["plugins", id]
    do {
      _ = try document.prepare([.remove(region: .init(keys: key), expected: .owned(entry))])
      return (key, entry)
    } catch NativeDocumentError.unsupportedEdit(.wouldRewriteUnownedStructure, _, _) {
      let parent = NativeRegion(keys: ["plugins"])
      guard let plugins = try document.read(parent),
        try fields(plugins.value).keys.map({ $0 }) == [id],
        plugins.valueRange == nil, plugins.entryRanges == entry.entryRanges
      else {
        throw CoreError.unsupported(
          "The Codex plugin entry cannot be removed without rewriting unrelated settings.")
      }
      return (["plugins"], plugins)
    }
  }
}
