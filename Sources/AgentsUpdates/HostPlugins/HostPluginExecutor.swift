import AgentsCore
import Foundation
import NativeDocuments

/// Read-only host inventory and explicit, independently reconciled plugin synchronization.
public enum HostPluginExecutor {
  @TaskLocal static var beforeCommandReadbackForTesting: (@Sendable () async -> Void)?

  public static func inspect(
    scope: InstallScope = .project, agents: [AgentID]? = nil,
    environment: RuntimeEnvironment = .init(), includeUnmanaged: Bool = true
  ) throws -> [HostPluginStatus] {
    let targets = try HostPluginTarget.load(scope: scope, agents: agents, environment: environment)
    let locations = HostPluginLocations(environment: environment)
    var result = targets.map { plan($0, locations: locations).preview.status }
    if includeUnmanaged {
      for agent in AgentID.allCases
      where HostPluginTarget.supportedAgents.contains(agent) && (agents?.contains(agent) ?? true) {
        let known = Set(targets.filter { $0.agent == agent }.compactMap(\.id))
        do {
          let inventory = try locations.inventory(agent: agent, scope: scope)
          result += inventory.plugins.values.filter { !known.contains($0.id) }.map {
            .init(
              agent: agent, scope: scope, claudeScope: nil, name: $0.name, pluginId: $0.id,
              desiredEnabled: nil, installed: $0.installed, explicitEnabled: $0.explicit,
              effectiveEnabled: $0.effective, locations: $0.locations,
              drift: $0.installed == nil && !(agent == .cursor && $0.explicit != nil)
                ? .unverified : .current,
              diagnostic: nil)
          }
        } catch  where targets.contains(where: { $0.agent == agent }) {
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

  public static func preview(
    scope: InstallScope = .project, agents: [AgentID]? = nil,
    environment: RuntimeEnvironment = .init()
  ) throws -> [HostPluginPreview] {
    let locations = HostPluginLocations(environment: environment)
    return try HostPluginTarget.load(scope: scope, agents: agents, environment: environment)
      .map { plan($0, locations: locations).preview }
  }

  /// Cancellation reconciles any in-flight command and returns the targets already attempted.
  public static func sync(
    scope: InstallScope = .project, agents: [AgentID]? = nil, apply: Bool = false,
    environment: RuntimeEnvironment = .init(),
    runner: any HostPluginCommandRunner = ProcessHostPluginCommandRunner()
  ) async throws -> [HostPluginSyncResult] {
    let targets = try HostPluginTarget.load(scope: scope, agents: agents, environment: environment)
    let locations = HostPluginLocations(environment: environment)
    if !apply {
      return targets.map {
        let preview = plan($0, locations: locations).preview
        return .init(
          preview: preview, status: preview.status, outcome: nil, commandsRun: [], diagnostic: nil)
      }
    }

    var result: [HostPluginSyncResult] = []
    for target in targets {
      if Task.isCancelled { break }
      result.append(await applyTarget(target, locations: locations, runner: runner))
    }
    return result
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
    let bundleCopy: HostPluginConfigurationRoute.AntigravityBundleCopy?
    let ensuresLocalRegistration: Bool
    let syncsCursorBundle: Bool
  }

  private static let bundleDrift = "The installed plugin does not match its declared bundle."

  private static func plan(
    _ target: HostPluginTarget, locations: HostPluginLocations, stagedBundleDigest: Data? = nil
  ) -> Plan {
    // Regular sync reports pending recovery as unverified, like other inventory errors.
    try! plan(
      target, locations: locations, stagedBundleDigest: stagedBundleDigest,
      propagateRecoveryPending: false)
  }

  static func mutationPreview(_ target: HostPluginTarget, locations: HostPluginLocations) throws
    -> HostPluginPreview
  {
    try plan(target, locations: locations, propagateRecoveryPending: true).preview
  }

  private static func plan(
    _ target: HostPluginTarget, locations: HostPluginLocations, stagedBundleDigest: Data? = nil,
    propagateRecoveryPending: Bool = false
  ) throws -> Plan {
    var observed: ObservedHostPlugin?
    func report(
      _ drift: HostPluginDrift, _ reason: String? = nil, commands: [Command] = [],
      changes: [HostPluginConfigurationChange] = [], edits: [HostPluginConfigurationChange] = [],
      bundleCopy: HostPluginConfigurationRoute.AntigravityBundleCopy? = nil,
      fileChanges: [HostPluginFileChange] = [],
      ensuresLocalRegistration: Bool = false, syncsCursorBundle: Bool = false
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
        commands: commands, edits: edits, bundleCopy: bundleCopy,
        ensuresLocalRegistration: ensuresLocalRegistration, syncsCursorBundle: syncsCursorBundle)
    }
    if let issue = target.issue { return report(issue.0, issue.1) }
    guard let id = target.id, let enabled = target.enabled else {
      return report(.unverified, "Host plugin declaration could not be resolved.")
    }

    do {
      let store = StateStore(scope: target.scope, environment: locations.environment)
      if target.agent == .cursor {
        if target.scope == .project {
          try HostPluginConfigurationRoute.cursorProject.validateScope(store: store)
          let document = try HostPluginDocuments.read(
            locations.cursorSettings, format: HostPluginLocations.cursorSettingsFormat)
          let (explicit, changes) = try cursorProjectChanges(
            target, id: id, enabled: enabled, file: locations.cursorSettings, document: document)
          observed = .init(
            id: id, name: id, installed: nil, explicit: explicit, effective: explicit)
          return report(changes.isEmpty ? .current : .enablement, changes: changes, edits: changes)
        }
        guard let bundle = target.bundle else {
          observed = try? locations.cursorInventory(.user).plugins[id]
          return report(
            .unsupported,
            "Cursor installs marketplace plugins itself; declare a local bundle, or use project scope."
          )
        }
        let state = try HostPluginConfigurationRoute.cursorBundleStatus(
          id: id, source: bundle, enabled: enabled, store: store)
        observed = .init(
          id: id, name: id, installed: state.installed, effective: state.installed,
          locations: state.installed ? [state.destination] : [])
        let source = URL(fileURLWithPath: bundle.path, isDirectory: true)
        let destination = URL(fileURLWithPath: state.destination.path, isDirectory: true)
        switch state.change {
        case nil: return report(.current)
        case .clearReceipt: return report(.current, syncsCursorBundle: true)
        case .install, .refresh:
          let drift: HostPluginDrift = state.installed ? .content : .missing
          return report(
            drift, drift == .content ? bundleDrift : nil,
            fileChanges: [.init(action: .copy, source: source, destination: destination)],
            syncsCursorBundle: true)
        case .remove:
          return report(
            .enablement, fileChanges: [.init(action: .remove, destination: destination)],
            syncsCursorBundle: true)
        }
      }
      if target.agent == .codex {
        try HostPluginConfigurationRoute.codex.validateScope(store: store)
      }
      let inventory = try locations.inventory(
        agent: target.agent, scope: target.scope, claudeScope: target.claudeScope,
        verifyMarketplace: target.marketplaceSource != nil)
      observed = inventory.plugins[id] ?? .init(id: id, name: id, installed: false)
      if target.agent == .codex, target.scope == .user, observed?.ambiguousCache == true,
        observed?.installed != true || (enabled && target.bundle != nil)
      {
        return report(
          .unverified,
          "Multiple cached versions exist for this Codex plugin; freshness could not be verified."
        )
      }
      var needsMarketplace = false
      if let source = target.marketplaceSource, let catalog = target.marketplaceName {
        let registrations = inventory.marketplaces[catalog]
        let origins = (registrations ?? []) + (inventory.declaredMarketplaces[catalog] ?? [])
        guard
          origins.allSatisfy({ origin in
            origin.map { sameMarketplace($0, as: source) } ?? false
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
          if enabled, !live, let conventional,
            try vendorCopyDiffers(bundle, from: conventional, declaredDigest: stagedBundleDigest)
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
          external = !PathSafety.isContained(physical, in: root)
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
            projectRegistration = try locations.antigravityRegistration(
              for: id, registration: inventory.antigravityRegistration,
              observed: observed?.projectBundle)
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
      if let bundle = target.bundle {
        if missing && (target.agent != .antigravity || target.scope == .user) {
          if stagedBundleDigest == nil { _ = try declaredBundleDigest(bundle) }
        } else if !missing && enabled {
          if target.agent == .codex && target.scope == .user {
            if let installed = observed?.locations.first,
              try vendorCopyDiffers(bundle, from: installed)
            {
              refresh = bundleDrift
            }
          }
          if target.agent == .claudeCode, let catalog = target.marketplaceName,
            let marketplace = inventory.claudeMarketplaces[catalog], marketplace.kind == .directory
          {
            let manifest = try HostPluginLocations.claudeManifest(at: bundle)
            let desired =
              try manifest?.hostValue(["version"])?.pluginVersion
              ?? inventory.claudeDirectoryCatalogs[catalog]?.versions[id]
            if let desired {
              guard observed?.claudeInstallationCount == 1,
                let installed = observed?.claudeInstalledVersion
              else {
                return report(
                  .unverified, "The installed Claude Code plugin version could not be verified.")
              }
              if installed != desired {
                _ = try declaredBundleDigest(bundle)
                refresh =
                  "Installed version \(installed) does not match declared version \(desired)."
              }
            } else if let origin = marketplace.origin,
              let headCommit = claudeMarketplaceHead(origin)
            {
              let headShort = String(headCommit.prefix(12))
              guard observed?.claudeInstallationCount == 1,
                let installed = observed?.claudeInstalledGitCommitSha
                  ?? HostPluginDocuments.claudeCommit(
                    observed?.claudeInstalledRowVersion, length: 12)
              else {
                return report(
                  .unverified, "The installed Claude Code plugin commit could not be verified.")
              }
              if installed != headCommit && installed != headShort {
                _ = try declaredBundleDigest(bundle)
                let installedShort = String(installed.prefix(12))
                refresh =
                  "Installed commit \(installedShort) does not match marketplace commit \(headShort)."
              }
            }
          }
        }
      }
      let toggle =
        observed?.effective != enabled || observed?.explicit.map { $0 != enabled } == true
      if target.agent == .codex {
        try HostPluginConfigurationRoute.codex.checkReceipt(
          store: store, forMutation: missing || refresh != nil || toggle)
        // Codex CLI installation and marketplace registration write user settings.
        if target.scope == .project {
          try HostPluginConfigurationRoute.codex.checkReceipt(
            store: StateStore(scope: .user, environment: locations.environment),
            forMutation: missing)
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
            locations.claudeSettings(scope), key: ["enabledPlugins", id],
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
            locations.antigravityProject, key: ["entries"], before: nil, after: .appendPath(path),
            direct: true)
        }
        let prior = inventory.exclusions
        var next = prior.filter { $0 != id }
        if !enabled { next.append(id) }
        if next != prior {
          change(
            locations.antigravityProject, key: ["exclude"], before: .strings(prior),
            after: .strings(next), direct: true)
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
        commands: commands, changes: changes, edits: edits, bundleCopy: bundleCopy,
        fileChanges: fileChanges,
        ensuresLocalRegistration: external && (projectRegistration != nil || bundleCopy != nil))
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

  private static func declaredBundleDigest(_ bundle: URL, physicalPath: String? = nil) throws
    -> Data
  {
    guard let path = physicalPath ?? PathSafety.realPath(bundle.path) else {
      throw CoreError.notFound(bundle.path)
    }
    do {
      return try HostPluginBundleTree.digest(at: bundle, physicalPath: path)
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
    if let declaredDigest {
      desired = declaredDigest
    } else {
      guard let sourcePath = PathSafety.realPath(source.path) else {
        throw CoreError.notFound(source.path)
      }
      if sourcePath.utf8.elementsEqual(installedPath.utf8) { return false }
      desired = try declaredBundleDigest(source, physicalPath: sourcePath)
    }
    return try HostPluginBundleTree.digest(at: installed, physicalPath: installedPath) != desired
  }

  private static func antigravityCopy(id: String, source: URL, destination: URL) throws
    -> HostPluginConfigurationRoute.AntigravityBundleCopy?
  {
    let files = FileManager.default
    guard (try? files.destinationOfSymbolicLink(atPath: destination.path)) == nil else {
      throw CoreError.unsafePath("The local Antigravity bundle destination is a symbolic link.")
    }
    let hash = try FileHash.folderHash(source)
    let flags = try FileHash.executableFlags(source)
    var directory: ObjCBool = false
    if files.fileExists(atPath: destination.path, isDirectory: &directory) {
      guard directory.boolValue else {
        throw CoreError.unsafePath("The local Antigravity bundle destination is not a directory.")
      }
      if try FileHash.folderHash(destination) == hash,
        try FileHash.executableFlags(destination) == flags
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
      if let command = current.commands.first(where: {
        $0.role != .validate || snapshot == nil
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
          if enforceClaudeAuthority, let scope = target.claudeScope {
            try locations.validateClaudeAuthority(scope, scope: target.scope)
          }
          let result = await runner.run(argv: argv, environment: locations.environment)
          await beforeCommandReadbackForTesting?()
          let observed =
            Task.isCancelled
            ? await Task.detached {
              plan(target, locations: locations, stagedBundleDigest: stagedDigest)
            }
            .value
            : plan(target, locations: locations, stagedBundleDigest: stagedDigest)
          return (result, observed)
        }
        let observation: (HostPluginCommandResult, Plan)
        do {
          if codexStores.isEmpty {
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
          return finish(.failed, "Codex settings could not be verified before the host command.")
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

      let cursorBundleChange = current.syncsCursorBundle
      if !current.edits.isEmpty || current.bundleCopy != nil || cursorBundleChange {
        guard !edited else {
          return finish(.failed, unexpectedState)
        }
        edited = true
        do {
          if cursorBundleChange, let id = target.id, let bundle = target.bundle,
            let enabled = target.enabled
          {
            let store = StateStore(scope: .user, environment: locations.environment)
            switch try HostPluginConfigurationRoute.syncCursorBundle(
              id: id, source: bundle, enabled: enabled, store: store)
            {
            case .install: firstInstalled = true
            case .refresh: refreshed = true
            case .remove: changedEnablement = true
            case .clearReceipt, nil: break
            }
            current = plan(target, locations: locations)
            continue
          }
          let bundleCopy = current.bundleCopy
          let changes = current.edits
          let registersBundle = changes.contains { $0.key == ["entries"] }
          try edit(
            target: target, changes: changes, bundleCopy: bundleCopy,
            ensuresLocalRegistration: current.ensuresLocalRegistration,
            environment: locations.environment)
          current = plan(target, locations: locations)
          if initial.preview.status.installed != true, bundleCopy != nil || registersBundle {
            firstInstalled = true
          } else if bundleCopy != nil {
            refreshed = true
          }
          if changes.contains(where: { $0.key != ["entries"] }) { changedEnablement = true }
          continue
        } catch CoreError.unsupported(let reason) {
          current = plan(target, locations: locations)
          return finish(.unsupported, reason)
        } catch CoreError.unsafePath(let reason) where target.agent == .cursor {
          current = plan(target, locations: locations)
          return finish(.unsupported, reason)
        } catch CoreError.unsafePath(let reason) where target.agent == .antigravity {
          current = plan(target, locations: locations)
          return finish(.failed, reason)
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
    _ target: HostPluginTarget, id: String, enabled: Bool, file: URL, document: NativeDocument?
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

  private static func edit(
    target: HostPluginTarget, changes: [HostPluginConfigurationChange],
    bundleCopy: HostPluginConfigurationRoute.AntigravityBundleCopy?,
    ensuresLocalRegistration: Bool,
    environment: RuntimeEnvironment
  ) throws {
    let store = StateStore(scope: target.scope, environment: environment)
    let codex = target.agent == .codex
    let cursor = target.agent == .cursor
    let route: HostPluginConfigurationRoute =
      codex ? .codex : (cursor ? .cursorProject : .antigravityProject)
    let format: NativeDocumentFormat =
      codex ? .toml : (cursor ? HostPluginLocations.cursorSettingsFormat : .json)
    try route.edit(
      store: store, maximumFileBytes: HostPluginDocuments.maximumBytes, antigravityCopy: bundleCopy
    ) { bytes in
      let document = try HostPluginDocuments.parse(
        bytes ?? Data((codex ? "" : "{}\n").utf8), format: format)
      var edits: [NativeRegionEdit] = []
      var current = changes
      if cursor, let id = target.id, let enabled = target.enabled {
        current = try cursorProjectChanges(
          target, id: id, enabled: enabled,
          file: HostPluginLocations(environment: environment).cursorSettings, document: document
        ).changes
      }
      if ensuresLocalRegistration, let id = target.id {
        let locations = HostPluginLocations(environment: environment)
        current.removeAll { $0.key == ["entries"] }
        if let path = try locations.antigravityRegistration(for: id, document: document) {
          current.append(
            .init(
              file: locations.antigravityProject, key: ["entries"], before: nil,
              after: .appendPath(path)))
        }
      }
      for change in current {
        let region = NativeRegion(keys: change.key)
        let existing = try document.read(region)
        let expected = existing.map(NativeExpectedRegion.owned) ?? .absent
        switch change.after {
        case .boolean(let desired):
          _ = try HostPluginDocuments.boolean(existing?.value)
          edits.append(.put(region: region, expected: expected, value: .boolean(desired)))
        case .string(let desired):
          edits.append(.put(region: region, expected: expected, value: .string(desired)))
        case .remove:
          edits.append(.remove(region: region, expected: expected))
        case .appendPath(let path):
          let entries = try HostPluginDocuments.list(existing?.value)
          if !ensuresLocalRegistration,
            try entries.contains(where: {
              try HostPluginDocuments.fields($0)["path"]?.hostString == path
            })
          {
            continue
          }
          let entry = NativeValue.object(["path": .string(path)])
          if existing == nil {
            edits.append(.put(region: region, expected: .absent, value: .array([entry])))
          } else {
            edits.append(.append(region: region, expected: expected, value: entry))
          }
        case .strings:
          let id = target.id!
          let before = try HostPluginDocuments.strings(existing?.value)
          var after = before.filter { $0 != id }
          if target.enabled == false { after.append(id) }
          if before != after {
            edits.append(
              .put(
                region: region, expected: expected, value: .array(after.map(NativeValue.string))))
          }
        }
      }
      return try edits.isEmpty ? nil : document.prepare(edits).bytes
    }
  }
}
