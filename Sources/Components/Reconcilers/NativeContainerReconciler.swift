import Foundation
import KagomeCore
import NativeDocuments

struct NativeContainerReconciler: ResourceReconciler {
  let plan: ReconcileCoordinator
  let previous: ResolvedLedger
  let artifacts: [String: ReplayedArtifact]
  let workspace: URL
  let changingAccess: Bool

  func reconcile(_ unit: NativeContainerUnit) throws {
    switch unit {
    case .generated(let path, let next, let old):
      try prepareGenerated(path: path, next: next, old: old)
    case .bundle(let outputs):
      try reconcileWhole(outputs) { target, capture in
        try prepareBundle(outputs, target: target, capture: capture)
      }
    }
  }

  static func generatedManifestMatches(
    _ manifest: NativeComponentValue, observed: NativeValue?, selected: ResolvedLedger,
    privateGeneration: Bool, store: StateStore, roots: [String: URL]
  ) throws -> Bool {
    guard let observed else { return false }
    let first = try DeploymentIR.componentValue(
      manifest, values: nil, selected: selected, store: store, roots: roots)
    guard privateGeneration, !manifest.bindings.isEmpty else { return observed == first }
    let second = try DeploymentIR.componentValue(
      manifest, values: nil, selected: selected, store: store, roots: roots, symbolicVariant: 1)
    // Only the leaves that vary between symbolic renderings can contain bound values.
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

  private static func generatedManifestBytes(
    _ manifest: NativeComponentValue, values: RuntimeBindingValues?,
    selected: ResolvedLedger, store: StateStore, roots: [String: URL]
  ) throws -> Data {
    guard
      case .object(let fields) = try DeploymentIR.componentValue(
        manifest, values: values, selected: selected, store: store, roots: roots)
    else { throw CoreError.invalidState("generated native manifest must be an object") }
    let document = try NativeDocument(
      bytes: Data("{}".utf8), format: .json,
      budget: DeploymentIR.nativeBudget())
    return try document.prepare(
      fields.keys.sorted().map {
        .put(region: .init(keys: [$0]), expected: .absent, value: fields[$0]!)
      }
    ).bytes
  }

  private func prepareBundle(
    _ outputs: NativeOutputs, target: MaterializationTarget, capture: TargetPrecondition
  ) throws {
    let path = outputs.path
    let next = outputs.next
    let old = outputs.old
    let readers = try outputs.readers
    var cursor: HostPluginConfigurationRoute.CursorPublication?
    var ownsCursor = false
    if (next.first ?? old.first)?.output.route == .cursorLocalPlugin {
      func checkout(_ entry: ComponentOutputEntry?, in state: ResolvedLedger, gitOnly: Bool = false)
        throws -> URL?
      {
        guard let entry, case .nativePlugin(_, let id, _) = entry.output.content,
          let resource = state.resources[id], let producer = state.sources[resource.source],
          let origin = producer.location
        else { return nil }
        if gitOnly || resource.kind != .embedded {
          guard resource.kind == .git, producer.kind == .local,
            let path = state.components[entry.contribution.component]?.payload.object?["path"]?.text
          else { return nil }
          // Resource paths already include the discovery root. Requirements belong to uses.
          let uses = try state.sourceUses.filter { use in
            guard use.source == resource.source else { return false }
            return try PathSafety.sanitizeSubpath(use.root + "/" + path) == resource.path
          }
          guard !uses.isEmpty, uses.allSatisfy({ $0.requirement == nil }) else { return nil }
        }
        return try origin.appendingAuthoredPath(resource.path).resolve(roots: roots)
      }
      (cursor, ownsCursor) = try HostPluginConfigurationRoute.cursorPublication(
        for: target, source: checkout(next.first, in: ledger),
        previousSource: next.isEmpty ? nil : checkout(old.first, in: previous, gitOnly: true),
        capture: capture,
        retiring: next.isEmpty, store: store)
      if capture.exists, !ownsCursor, let entry = old.first,
        previous.components[entry.contribution.component]?.payload.object?["mode"]?.text == "host"
      {
        throw CoreError.unsupported(
          "Missing Cursor ownership receipt for '\(target.url.lastPathComponent)'.")
      }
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
      plan.fingerprints.append(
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
    func sourceTree(_ entry: ComponentOutputEntry) throws -> URL {
      switch entry.output.content {
      case .nativePlugin(_, let resource, _):
        guard let artifact = artifacts[entry.lowering.id + "/bundle"], let tree = artifact.tree,
          ledger.resources[resource] != nil
        else { throw CoreError.invalidState("missing frozen native container") }
        return tree
      case .generatedLSPPlugin(_, let manifestPath, let manifest):
        let tree = workspace.appendingPathComponent(
          "native-tree-" + FileHash.sha256Hex(data: Data(entry.id.utf8)))
        let file = try PathSafety.resolvedChild(base: tree, subpath: manifestPath)
        try FileSystem.createDirectory(at: file.deletingLastPathComponent())
        let bytes = try Self.generatedManifestBytes(
          manifest, values: nil, selected: ledger, store: store, roots: roots)
        try bytes.write(to: file)
        return tree
      default: throw CoreError.invalidState("native whole-object content has a regional shape")
      }
    }
    let exists = capture.exists
    let priorBundle = plan.priorBundles.first { $0.destinationPath == path }
    if exists, let priorBundle, next.first?.output.route == .antigravityLocalPlugin {
      guard !capture.isSymbolicLink,
        try HostPluginBundleTree.installedDigest(at: target.url) == priorBundle.bundleDigest
      else { throw CoreError.invalidState("owned native tree drifted") }
    } else if exists && !ownsCursor {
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
      case .nativePlugin(_, let resource, _):
        let observed = try LedgerResources.capture(
          target.url, embed: false, limits: .standard, filter: .init())
        let repairFlags =
          old.output.route == .geminiExtension && !next.isEmpty
          && previous.components[old.contribution.component]?.payload.object?["mode"]?.text
            == "host"
        guard observed.hash == previous.resources[resource]?.hash,
          repairFlags
            || observed.entries.map(\.executable)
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
          budget: DeploymentIR.nativeBudget())
        guard
          try Self.generatedManifestMatches(
            manifest, observed: current.read(.init(keys: []))?.value, selected: previous,
            privateGeneration: receipt != nil, store: store, roots: roots)
        else { throw CoreError.invalidState("owned generated native tree drifted") }
      default: throw CoreError.invalidState("invalid whole-object ownership")
      }
    }
    if let entry = next.first {
      let tree = try sourceTree(entry)
      if entry.output.route == .antigravityLocalPlugin {
        try PathSafety.validateCopyLinks(tree)
        let registration =
          HostPluginConfigurationRoute.antigravityLocalPluginsPath + "/"
          + target.url.lastPathComponent
        plan.currentBundles[entry.lowering.id] = .init(
          destinationPath: path, bundleDigest: try HostPluginBundleTree.installedDigest(at: tree),
          registrationPath: registration, owners: [.repository],
          excluded: ledger.components[entry.contribution.component]?.payload.object?["enabled"]?
            .boolean == false)
      }
      let changed =
        try !exists
        || FileHash.folderHash(target.url, filter: .init())
          != FileHash.folderHash(tree, filter: .init())
        || FileHash.executableFlags(target.url, filter: .init())
          != FileHash.executableFlags(tree, filter: .init())
        || (entry.output.route == .antigravityLocalPlugin
          && !HostPluginConfigurationRoute.antigravityBundleHasManagedModes(at: target.url))
        || (cursor != nil && !ownsCursor) || cursor?.refreshReceipt == true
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
                [previous] values in
                try Self.generatedManifestBytes(
                  manifest, values: values, selected: selected, store: selectedStore,
                  roots: selectedStore.ledgerRoots(recordedIn: previous))
              }))
          plan.privateTrees.append((privatePlan, members))
        case .nativePlugin:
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
          plan.privateTrees.append((privatePlan, members))
        default: throw CoreError.invalidState("invalid private whole-object output")
        }
      } else if changed {
        if let cursor { plan.cursorPublications.append(cursor) }
        plan.writes[path] = .copy(tree)
      }
      try plan.record(
        entry, previous: previous, changed: changed || privatePlan != nil,
        readers: readers, privatePlan: privatePlan, bindings: bindingNames(entry).sorted(),
        ownership: .generated)
    } else {
      if old.first?.output.route == .cursorLocalPlugin {
        plan.staleCursorHostReceipts.insert(target.url.lastPathComponent)
      }
      retireWhole(
        outputs, target: target, exists: capture.exists, readers: readers, privatePlan: privatePlan)
    }
  }

  private func prepareGenerated(
    path: String, next: GeneratedPluginDeployment?, old: GeneratedPluginDeployment?
  ) throws {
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
    let generatedBudget = DeploymentIR.nativeBudget()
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
          let label = try DeploymentIR.configurationPreview(.string("«binding:" + name + "»"))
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
            } else if let source = plan.resources[placement.resource] {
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
    let entry = next ?? old!
    let target = entry.target
    let staleCursorReceipt = try HostPluginConfigurationRoute.requireCursorComponentAuthority(
      for: target, store: store)
    let capture = try TargetPrecondition(target.url).capturingPublicationAccess()
    plan.targets[path] = capture
    plan.fingerprints.append(try capture.displayEvidence(includeContent: false))
    let receipt = try store.materializationReceipt(for: target)
    let selected = try plan.isSelected(
      entry.contribution.component, in: next == nil ? previous : ledger,
      recipients: entry.contribution.recipients
    )
    let names = bindings(entry.contribution)
    let priorNames = old.map { bindings($0.contribution) } ?? []
    let sensitive = !names.isEmpty || !priorNames.isEmpty || receipt != nil
    let privatePlan: PreparedPrivateMaterialization?
    do {
      privatePlan =
        try sensitive
        ? store.preparePrivateMaterialization(
          target, changingAccess: changingAccess,
          requiringReceiptForExistingTarget: !priorNames.isEmpty) : nil
    } catch {
      guard capture.exists, next == nil, let prior = old,
        let deployment = previous.deployments.first(where: { $0.id == prior.lowering.id })
      else { throw error }
      plan.orphan(deployment, path: path, previous: previous)
      return
    }
    let exists = capture.exists
    let priorFiles = try old.map { try symbolicFiles($0.contribution, target: target) }
    let configurationBefore = try old.map {
      try preview($0.contribution, target: target, selected: previous, files: priorFiles!)
    }
    if exists && selected {
      guard let prior = old,
        previous.deployments.contains(where: {
          $0.id == prior.lowering.id && $0.ownership == .generated
        }
        )
      else {
        throw CoreError.invalidState("generated native container contains unmanaged content")
      }
      if receipt == nil {
        let expected = priorFiles!
        guard capture.isDirectory,
          (try? Self.generatedTreeMatches(prior.contribution, target: target, files: expected))
            == true
        else {
          if next == nil,
            let deployment = previous.deployments.first(where: { $0.id == prior.lowering.id })
          {
            plan.orphan(deployment, path: path, previous: previous)
            return
          }
          throw CoreError.invalidState("owned generated native container drifted")
        }
      }
    }
    if let current = next {
      let deployment = LedgerDeployment(
        id: current.lowering.id, target: plan.location(target), route: current.lowering.format,
        owners: [current.contribution.component], recipients: current.contribution.recipients,
        ownership: .generated,
        expectedHash: current.lowering.artifacts[0].hash,
        created: previous.deployments.first { $0.id == current.lowering.id }?.created ?? !exists)
      plan.bind(deployment, to: current.lowering)
      let symbolic = try symbolicFiles(current.contribution, target: target)
      if selected {
        if let staleCursorReceipt { plan.staleCursorHostReceipts.insert(staleCursorReceipt) }
        let tree = workspace.appendingPathComponent(
          "generated-" + FileHash.sha256Hex(data: Data(path.utf8)))
        try FileSystem.createDirectory(at: tree)
        for placement in current.contribution.resourcePlacements {
          guard let source = plan.resources[placement.resource],
            let resource = ledger.resources[placement.resource]
          else { throw CoreError.invalidState("missing generated native resource") }
          let captured = try LedgerResources.capture(
            source, embed: true, limits: .standard,
            sourceRoot: plan.snapshotRoots[placement.resource])
          guard captured.hash == resource.hash else {
            throw CoreError.invalidState("generated native resource changed")
          }
          var embedded = resource
          embedded.kind = .embedded
          embedded.entries = captured.entries
          embedded.support = captured.support
          let base = DeploymentIR.generatedResourceBase(placement, resource: resource)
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
                  let actual = try bundle(current.contribution, target: target, values: values)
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
          plan.privateTrees.append((privatePlan, members))
        } else if try !exists || FileHash.folderHash(tree) != FileHash.folderHash(target.url) {
          plan.writes[path] = .copy(tree)
        }
      }
      plan.changes.append(
        .init(
          deployment: deployment, url: target.url, before: nil, after: nil,
          changed: selected && (plan.writes[path] != nil || privatePlan != nil), native: true,
          accessChange: privatePlan?.accessChange,
          effectiveReaders: current.contribution.knownReaders,
          privateMaterialization: sensitive, requiredBindings: names.sorted(),
          configurationBefore: configurationBefore,
          configurationAfter: try preview(
            current.contribution, target: target, selected: ledger, files: symbolic)))
    } else if selected,
      let deployment = previous.deployments.first(where: { $0.id == entry.lowering.id })
    {
      if exists { plan.deletes.insert(path) }
      plan.changes.append(
        .init(
          deployment: deployment, url: target.url, before: nil, after: nil, changed: exists,
          native: true, retired: true,
          privateMaterialization: sensitive,
          configurationBefore: configurationBefore))
    }
  }

  static func inspectGenerated(
    _ lowering: LockedLowering, artifacts: [ReplayedArtifact], ledger: ResolvedLedger,
    store: StateStore
  ) throws -> (String, String?) {
    let contribution = try NativeGeneratedPluginContribution.decode(
      lowering, ledger: ledger, artifacts: artifacts, limits: .standard)
    let target = try store.nativeTarget(
      for: DeploymentConstruction.generatedRoute(lowering, ledger: ledger))
    if try store.materializationReceipt(for: target) != nil { return ("current", nil) }
    let budget = DeploymentIR.nativeBudget()
    let files = try generatedPluginFiles(
      contribution, target: target, values: .init([:]), environment: store.environment,
      budget: budget)
    return try generatedTreeMatches(
      contribution, target: target, files: files)
      ? ("current", nil) : ("drifted", "managed generated native container changed")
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
      let base = DeploymentIR.generatedResourceBase(placement, resource: resource)
      let primary = DeploymentIR.generatedResourcePath(placement, resource: resource)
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
        target.url.appendingPathComponent(
          DeploymentIR.generatedResourcePath(placement, resource: resource)),
        embed: false, limits: .standard)
      guard observed.hash == resource.hash else { return false }
    }
    return true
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
            subpath: DeploymentIR.generatedResourcePath(
              $0, resource: contribution.resources[$0.resource]!)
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

}
