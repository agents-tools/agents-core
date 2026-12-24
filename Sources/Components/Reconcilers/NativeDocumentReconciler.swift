import AgentsCore
import Foundation
import NativeDocuments

struct NativeDocumentReconciler: ResourceReconciler {
  let plan: ReconcileCoordinator
  let previous: ResolvedLedger
  let changingAccess: Bool

  func reconcile(_ unit: NativeDocumentUnit) throws {
    switch unit {
    case .shared(let outputs, let current, let prior):
      try preservingRetirements(outputs, hasServers: !current.isEmpty) {
        try prepareShared(outputs, contributions: current, priorServers: prior)
      }
    case .ignore(let outputs):
      try preservingRetirements(outputs) {
        if try selected(outputs) {
          try prepareIgnore(path: outputs.path, next: outputs.next, old: outputs.old)
        } else {
          for entry in outputs.next {
            try plan.record(
              entry, previous: previous, changed: false, readers: entry.contribution.knownReaders)
          }
        }
      }
    case .file(let outputs):
      try reconcileWhole(outputs) { target, capture in
        try prepareFile(outputs, target: target, capture: capture)
      }
    }
  }

  private func prepareFile(
    _ outputs: NativeOutputs, target: MaterializationTarget, capture: TargetPrecondition
  ) throws {
    let path = outputs.path
    let readers = try outputs.readers
    let privatePlan =
      try store.materializationReceipt(for: target) == nil
      ? nil : store.preparePrivateMaterialization(target, changingAccess: changingAccess)
    if capture.exists {
      guard !capture.isSymbolicLink else {
        throw CoreError.invalidState("native target replaced by link")
      }
      guard let old = outputs.old.first,
        previous.deployments.contains(where: { $0.id == old.id && $0.ownership == .generated }),
        case .file(_, let bytes) = old.output.content
      else { throw CoreError.invalidState("native target contains unmanaged content") }
      guard try Data(contentsOf: target.url) == bytes else {
        throw CoreError.invalidState("owned native file drifted")
      }
    }
    if let entry = outputs.next.first {
      guard case .file(_, let bytes) = entry.output.content else {
        throw CoreError.invalidState("expected native file content")
      }
      let changed = try !capture.exists || Data(contentsOf: target.url) != bytes
      if let privatePlan {
        plan.privateWrites.append((privatePlan, [], { _ in bytes }))
      } else if changed {
        plan.writes[path] = .data(bytes)
      }
      try plan.record(
        entry, previous: previous, changed: changed || privatePlan != nil,
        readers: readers, privatePlan: privatePlan, ownership: .generated)
    } else {
      retireWhole(
        outputs, target: target, exists: capture.exists, readers: readers, privatePlan: privatePlan)
    }
  }

  private func prepareIgnore(
    path: String, next: [ComponentOutputEntry], old: [ComponentOutputEntry]
  ) throws {
    let url = URL(fileURLWithPath: path)
    let capture = try TargetPrecondition.readingFile(url)
    plan.targets[path] = try capture.evidence.capturingPublicationAccess()
    plan.fingerprints.append(try capture.evidence.displayEvidence(includeContent: false))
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
        plan.deletes.insert(path)
      } else {
        plan.writes[path] = .data(Data(after.utf8))
      }
    }
    let readers = Array(Set((next + old).flatMap { $0.contribution.knownReaders })).sorted {
      $0.rawValue < $1.rawValue
    }
    for entry in next {
      try plan.record(entry, previous: previous, changed: changed, readers: readers)
    }
    if next.isEmpty {
      for deployment in previous.deployments
      where (try? deployment.target.resolve(roots: roots).path) == path {
        plan.changes.append(
          .init(
            deployment: deployment, url: url, before: nil, after: nil, changed: changed,
            native: true, retired: true, effectiveReaders: readers,
            symbolicBefore: previous.components[deployment.owners[0]]?.payload))
      }
    }
  }

  static func registrationValues(_ path: String, _ excluded: String?) -> [(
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

  private func bindingNames(_ bindings: [NativeComponentBindingPlacement]) -> Set<String> {
    Set(
      bindings.compactMap {
        switch $0.binding {
        case .environment(let n), .secret(let n): n
        case .literal: nil
        }
      })
  }

  private func regionOwners(
    _ components: [ComponentOutputEntry], servers: [MCPDeployment], in selected: ResolvedLedger,
    document: NativeDocument
  ) throws -> [NativeRegionOwner] {
    let selectedStore = store
    let planningRoots = roots
    let previous = self.previous
    func valueRoots(_ values: RuntimeBindingValues?) -> [String: URL] {
      values == nil ? planningRoots : selectedStore.ledgerRoots(recordedIn: previous)
    }
    func mcp(_ entry: MCPDeployment) throws -> NativeRegionOwner? {
      let lowering = entry.lowering
      let c = entry.contribution
      let region = try c.descriptor.region(
        server: c.name,
        nativeProjectKey: c.descriptor.request.scope == .local
          ? try store.nativeTarget(for: .claudeMCPProject).url.deletingLastPathComponent().path
          : nil)
      let key = try ResolvedLedgerCodec.digest(c.descriptor.request.scope.rawValue + ":" + c.name)
      if try !plan.isSelected(c.component, in: selected, recipients: c.recipients) {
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
    func regional(_ entry: ComponentOutputEntry) throws
      -> [NativeRegionOwner]
    {
      let active = try plan.isSelected(
        entry.contribution.component, in: selected, recipients: entry.contribution.recipients)
      let component = selected.components[entry.contribution.component]!
      func region(
        _ keys: [String],
        bindings: Set<String> = [], render: @escaping (RuntimeBindingValues?) throws -> NativeValue
      ) throws -> NativeRegionOwner {
        .init(
          key: try ResolvedLedgerCodec.digest(keys), region: .init(keys: keys),
          deployments: [entry.id], selected: active, bindings: bindings,
          symbolic: component.payload, render: render)
      }
      switch entry.output.content {
      case .member(let member, let value):
        if case .cursorPlugin = member,
          case .object(let fields) = try value.referenceValue(budget: DeploymentIR.nativeBudget())
        {
          return try fields.keys.sorted().map { key in
            try region(
              member.keys + [key],
              render: { _ in fields[key]! })
          }
        }
        if !active {
          guard let observed = try document.read(.init(keys: member.keys))?.value else { return [] }
          return [
            try region(
              member.keys,
              render: { _ in observed })
          ]
        }
        return [
          try region(
            member.keys,
            bindings: bindingNames(value.bindings),
            render: {
              try DeploymentIR.componentValue(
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
            render: { _ in value })
        }
      case .registration(let path, let excluded):
        let identity = try LedgerImpact.identity(
          component, ledger: selected, roots: roots)
        return Self.registrationValues(path, excluded).map { key, value in
          .init(
            key: key + ":" + identity, region: .init(keys: [key]),
            deployments: [entry.id], append: true, selected: active, bindings: [],
            symbolic: component.payload,
            render: { _ in value })
        }
      case .hook(let hook):
        let identity = try LedgerImpact.identity(
          component, ledger: selected,
          roots: roots)
        return [
          .init(
            key: "hook:" + identity + ":" + String(entry.index), region: .init(keys: hook.keys),
            deployments: [entry.id], append: true,
            selected: active,
            bindings: bindingNames(hook.value.bindings),
            symbolic: component.payload,
            render: {
              try DeploymentIR.componentValue(
                hook.value, values: $0, selected: selected, store: selectedStore,
                roots: valueRoots($0))
            })
        ]
      case .orderedPermissions(let rules):
        let identity = try LedgerImpact.identity(
          component, ledger: selected,
          roots: roots)
        return rules.enumerated().map { index, rule in
          .init(
            key: "permission:" + identity + ":" + String(index),
            region: .init(keys: ["permissions"]), deployments: [entry.id], append: true,
            selected: active,
            bindings: [], symbolic: component.payload,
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
    return try servers.compactMap(mcp) + components.flatMap(regional)
  }

  private func prepareShared(
    _ outputs: NativeOutputs, contributions: [MCPDeployment], priorServers: [MCPDeployment]
  ) throws {
    let path = outputs.path
    let url = URL(fileURLWithPath: path)
    let components = outputs.next
    let oldComponents = outputs.old
    let old = priorServers.map(\.contribution)
    guard
      let target = contributions.first?.target ?? components.first?.target
        ?? oldComponents.first?.target ?? priorServers.first?.target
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
      || contributions.contains { $0.contribution.bindings.contains { !$0.reference } }
      || componentBindings(components)
    let sensitive = try sensitiveBindings || store.materializationReceipt(for: target) != nil
    let privatePlan =
      try sensitive
      ? store.preparePrivateMaterialization(
        target, changingAccess: changingAccess,
        requiringReceiptForExistingTarget: recordedOldBindings) : nil
    let capture = try TargetPrecondition.readingFile(url)
    plan.targets[path] = try capture.evidence.capturingPublicationAccess()
    plan.fingerprints.append(try capture.evidence.displayEvidence(includeContent: false))
    let format =
      components.first?.output.route.documentFormat ?? oldComponents.first?.output.route
      .documentFormat
      ?? contributions.first?.contribution.descriptor.documentFormat
      ?? old.first!.descriptor.documentFormat
    let budget = DeploymentIR.nativeBudget()
    let document = try NativeDocument(
      bytes: capture.bytes ?? Data((format == .toml ? "" : "{}\n").utf8),
      format: format, budget: budget)
    let desiredItems = try regionOwners(
      components, servers: contributions, in: ledger, document: document)
    let oldItems = try regionOwners(
      oldComponents, servers: priorServers, in: previous, document: document)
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
    for entry in components {
      guard case .registration(let path, _) = entry.output.content,
        let receipt = plan.priorBundles.first(where: { $0.registrationPath == path })
      else { continue }
      let identity = try LedgerImpact.identity(
        ledger.components[entry.contribution.component]!, ledger: ledger, roots: roots)
      for (field, value) in Self.registrationValues(
        path, receipt.excluded ? (path as NSString).lastPathComponent : nil)
      {
        let key = field + ":" + identity
        guard prior[key] == nil else { continue }
        let array = NativeRegion(keys: [field])
        guard let parent = try document.read(array), case .array(let items) = parent.value else {
          continue
        }
        let matches = items.indices.filter { items[$0] == value }
        guard matches.count <= 1 else {
          throw CoreError.invalidState("Ambiguous plugin registration at " + path)
        }
        guard let index = matches.first else { continue }
        let region = NativeRegion(array.steps + [.occurrence(parent.occurrences[index])])
        prior[key] = .init(
          key: key, region: region, deployments: [entry.id], bindings: [],
          symbolic: ledger.components[entry.contribution.component]!.payload, render: { _ in value }
        )
        desired[key]?.region = region
      }
    }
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
        plan.orphan(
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
          if plan.cold, try document.read(old.region) == nil {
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
        if plan.cold && preserveRetired(key) { continue }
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
    let selectedTarget = plan.location(target)
    let authorityRoute: NativeTargetRoute
    if let entry = (components + oldComponents).first {
      authorityRoute = try DeploymentConstruction.route(
        entry.output, request: entry.contribution.request)
    } else {
      authorityRoute = try DeploymentConstruction.route(
        (contributions.map(\.contribution) + old).first!)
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
    plan.recordNativeAuthority(
      previewAuthority, target: selectedTarget, route: targetRoute, path: path, format: format)
    if let privatePlan {
      plan.nativePrivateWrites.append(
        (
          privatePlan, bindings,
          { [unowned plan] values in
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
            plan.recordNativeAuthority(
              evidence, target: selectedTarget, route: targetRoute, path: path, format: format)
            return .init(bytes: actual.bytes, nativeArrayTransitions: evidence.transitions)
          }
        ))
    } else if changed {
      plan.writes[path] = .data(preview.bytes)
    }
    var readers = Set(
      (old + contributions.map(\.contribution)).flatMap { $0.descriptor.knownReaders })
    readers.formUnion(try outputs.readers)
    let effectiveReaders = readers.sorted { $0.rawValue < $1.rawValue }
    for entry in contributions {
      let lowering = entry.lowering
      let contribution = entry.contribution
      let deployment = LedgerDeployment(
        id: lowering.id, target: plan.location(target), route: lowering.format,
        owners: [contribution.component], recipients: contribution.recipients,
        ownership: .ownedValues,
        expectedHash: try ResolvedLedgerCodec.digest(contribution.value),
        created: previous.deployments.first { $0.id == lowering.id }?.created
          ?? (capture.bytes == nil))
      plan.bind(deployment, to: lowering)
      plan.changes.append(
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
      case .member(_, let value): ownBindings = Array(bindingNames(value.bindings)).sorted()
      case .hook(let hook): ownBindings = Array(bindingNames(hook.value.bindings)).sorted()
      default: ownBindings = []
      }
      try plan.record(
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
      if retained || plan.orphanIDs.contains(deployment.id) { continue }
      plan.changes.append(
        .init(
          deployment: deployment, url: url, before: nil, after: nil, changed: changed,
          native: true, retired: true, accessChange: privatePlan?.accessChange,
          effectiveReaders: effectiveReaders,
          privateMaterialization: sensitive,
          symbolicBefore: previous.components[deployment.owners[0]]?.payload))
    }
  }

  static func inspectServer(
    _ lowering: LockedLowering, at url: URL, ledger: ResolvedLedger, store: StateStore,
    roots: [String: URL]
  ) throws -> (String, String?) {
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
      budget: DeploymentIR.nativeBudget())
    let region = try c.descriptor.region(
      server: c.name,
      nativeProjectKey: c.descriptor.request.scope == .local
        ? store.nativeTarget(for: .claudeMCPProject).url.deletingLastPathComponent().path : nil)
    guard let observed = try document.read(region) else {
      return ("missing", "managed native region is missing")
    }
    return try observed.value
      == nativeValue(
        c, values: nil, ledger: ledger, store: store, roots: roots)
      ? ("current", nil) : ("drifted", "managed native region changed")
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

}

extension Dictionary {
  fileprivate func mapValuesWithKey<T>(_ transform: (Key, Value) throws -> T) rethrows -> [Key: T] {
    try [Key: T](uniqueKeysWithValues: map { (key, value) in (key, try transform(key, value)) })
  }
}
