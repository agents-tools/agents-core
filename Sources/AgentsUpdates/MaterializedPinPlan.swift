import AgentsCore
import Components
import Foundation

/// Each prepared change owns the only transaction operation for its materialized pin.
struct MaterializedPinPlan: PreparedEvidence {
  enum Action: String, Encodable { case keep, create, replace, delete }

  struct Decision: Encodable {
    let path: String
    let action: Action
    let preimage: String?
    let closure: String?
    let live: String?
  }

  private struct Change {
    let precondition: TargetPrecondition
    let replacement: TargetPrecondition?
  }

  private struct Kept {
    let pin: LedgerGitPin
    let root: URL
    let digest: String
  }

  let decisions: [Decision]
  private let changes: [Change]
  private let kept: [Kept]
  let locations: [URL]
  var hasChanges: Bool { !changes.isEmpty }
  var verifiedPins: Set<RetentionReferences.Git> { Set(kept.map(\.pin.key)) }
  var createsPins: Bool { decisions.contains { $0.action == .create } }

  init(
    selection: ResolvedSelection, restoring: Bool, previous: ResolvedLedger, next: ResolvedLedger,
    deployed: ResolvedLedger, applied: ResolvedLedger, store: StateStore,
    roots: [String: URL], snapshotRoots: [String: URL], workspace: URL, watch: WatchState
  ) throws {
    let cache = SourceCache(store: store)
    let locked = try LedgerGitPin.collect(previous, roots: roots)
    let prior = try locked.merging(
      LedgerGitPin.collect(deployed, roots: roots), uniquingKeysWith: { first, _ in first })
    let protected = try LedgerGitPin.collect(applied, roots: roots)
    let candidate = try LedgerGitPin.collect(next, roots: roots)
    var watched = RetentionReferences()
    try watched.include(watch: watch)
    var snapshotRoots = snapshotRoots
    let filtered = selection.isFiltered
    let maintainsCache = !filtered && !restoring
    let before = try RetentionReferences(ledger: previous, roots: roots, applied: deployed)
    let after = try RetentionReferences(ledger: next, roots: roots, applied: applied)
    let directories = (before.live + after.live).sorted { $0.path < $1.path }
    let aliases = (before.liveAliases + after.liveAliases).sorted { $0.path < $1.path }
    let selected = try Self.selectedResources(selection, in: next, roots: roots)
      .union(Self.selectedResources(selection, in: previous, roots: roots))
    let relevant = Set(candidate.keys).union(prior.keys).filter { key in
      guard filtered else { return candidate[key] != nil || maintainsCache }
      if let nextPin = candidate[key],
        nextPin.resources.keys.contains(where: {
          locked[key]?.resources[$0] == nil
        })
      {
        return true
      }
      return (prior[key]?.resources.keys.contains(where: selected.contains) ?? false)
        || (candidate[key]?.resources.keys.contains(where: selected.contains) ?? false)
    }
    let sorted = relevant.sorted { ($0.source, $0.revision) < ($1.source, $1.revision) }
    var decisions: [Decision] = []
    var changes: [Change] = []
    var kept: [Kept] = []
    var locations: [URL] = []
    func record(_ url: URL, logicalPath: String, pin: LedgerGitPin?, allowShrink: Bool) throws {
      let physical = url.deletingLastPathComponent().resolvingSymlinksInPath()
        .appendingPathComponent(url.lastPathComponent)
      let veto =
        directories.first {
          PathSafety.isContained($0, in: physical) || PathSafety.isContained(physical, in: $0)
        } ?? aliases.first { PathSafety.isContained($0, in: physical) }
      let existing = FileManager.default.fileExists(atPath: url.path)
      var replacement: TargetPrecondition?
      var digest: String?
      let action: Action
      if let pin {
        let closure = try pin.closureDigest(snapshotRoots: snapshotRoots)
        digest = closure
        var satisfied = existing
        if existing {
          for (id, resource) in pin.resources.sorted(by: { $0.key < $1.key }) {
            let authority = snapshotRoots[id]
            do { try pin.verify(resource, in: url, authenticatingSupportFrom: authority) } catch let
              error as CoreError
            {
              switch error {
              case .invalidState, .notFound: satisfied = false
              default: throw error
              }
            }
          }
        }
        if satisfied, try veto != nil || !allowShrink || pin.matchesRetainedPaths(url) {
          action = .keep
          kept.append(.init(pin: pin, root: url, digest: closure))
        } else {
          if let veto {
            throw CoreError.unsafePath(
              "materialized pin \(logicalPath) overlaps live edit source \(veto.path)")
          }
          let assembly = workspace.appendingPathComponent(
            "pin-" + UUID().uuidString, isDirectory: true)
          try pin.assemble(from: snapshotRoots, at: assembly)
          replacement = try TargetPrecondition(assembly)
          action = existing ? .replace : .create
        }
      } else if existing, veto == nil {
        action = .delete
      } else {
        action = .keep
      }
      var preimage: String?
      if action != .keep {
        let precondition = try TargetPrecondition(materializedPin: url, store: store)
        guard precondition.exists == existing else {
          throw CoreError.invalidState("materialized pin changed during planning: " + logicalPath)
        }
        preimage = try precondition.snapshotDigest()
        changes.append(.init(precondition: precondition, replacement: replacement))
      }
      locations.append(url)
      decisions.append(
        .init(
          path: logicalPath, action: action, preimage: preimage, closure: digest, live: veto?.path))
    }
    func logical(_ url: URL) -> String {
      "cache/materialized/" + url.deletingLastPathComponent().lastPathComponent + "/"
        + url.lastPathComponent
    }
    let watchPaths = Set(
      watched.protectedGitRefs.map {
        logical(cache.materializedURL(sourceID: $0.source, revision: $0.revision))
      })
    var seen = watchPaths
    for key in sorted {
      let url =
        try cache.existingPinnedTree(sourceID: key.source, revision: key.revision)
        ?? cache.materializedURL(sourceID: key.source, revision: key.revision)
      let path = logical(url)
      seen.insert(path)
      guard var pin = candidate[key] else {
        if protected[key] == nil && !watchPaths.contains(path) {
          try record(url, logicalPath: path, pin: nil, allowShrink: false)
        }
        continue
      }
      if let retained = protected[key], FileManager.default.fileExists(atPath: url.path) {
        for (id, resource) in retained.resources where pin.resources[id] == nil {
          try retained.verify(
            resource, in: url, authenticatingSupportFrom: nil, uncoveredSupport: [])
          snapshotRoots[id] = url
          pin.resources[id] = resource
        }
      }
      try record(
        url, logicalPath: path, pin: pin, allowShrink: maintainsCache && !watchPaths.contains(path))
    }
    if maintainsCache {
      for url in try cache.existingMaterializedPins() where !seen.contains(logical(url)) {
        try record(url, logicalPath: logical(url), pin: nil, allowShrink: false)
      }
    }
    self.decisions = decisions
    self.changes = changes
    self.kept = kept
    self.locations = locations
  }

  private static func selectedResources(
    _ selection: ResolvedSelection, in ledger: ResolvedLedger, roots: [String: URL]
  ) throws -> Set<String> {
    let direct = try Set(
      ledger.components.compactMap { id, component -> String? in
        if let agents = selection.hostAgents, !component.isHostPlugin(for: agents) { return nil }
        if let identities = selection.selectedIdentities {
          return try identities.contains(
            LedgerImpact.identity(component, ledger: ledger, roots: roots))
            ? id : nil
        }
        let name =
          component.kind == "skills" ? PathSafety.sanitizeName(component.name) : component.name
        let kind = DeclaredComponentKind(rawValue: component.kind)!
        return (selection.kinds?.contains(kind) ?? true)
          && (selection.names.isEmpty || selection.names.contains(name)) ? id : nil
      })
    let parents = Set(
      ledger.occurrences.filter {
        direct.contains($0.component) && ledger.components[$0.component]?.kind == "plugin"
      }.map(\.id))
    let members = ledger.occurrences.filter {
      $0.pluginMember.map { parents.contains($0.parent) } ?? false
    }.map(\.component)
    return Set(direct.union(members).flatMap { ledger.components[$0]?.resources ?? [] })
  }

  func validate(excludingTargets targets: Set<String> = []) throws {
    for change in changes {
      if !targets.contains(change.precondition.url.path) { try change.precondition.validate() }
      try change.replacement?.validate()
    }
    for observation in kept {
      var actual: [String: URL] = [:]
      for (id, resource) in observation.pin.resources {
        // The prepared closure digest below checks every support file against
        // the authoritative bytes already authenticated at planning time.
        try observation.pin.verify(
          resource, in: observation.root, authenticatingSupportFrom: nil, uncoveredSupport: [])
        actual[id] = observation.root
      }
      guard try observation.pin.closureDigest(snapshotRoots: actual) == observation.digest else {
        throw CoreError.invalidState(
          "materialized pin changed during preparation: " + observation.root.path)
      }
    }
  }

  func stage(in transaction: FileTransaction) throws {
    for change in changes {
      if let replacement = change.replacement {
        try transaction.replace(
          change.precondition.url, with: .copy(replacement.url),
          expecting: change.precondition)
      } else {
        try transaction.delete(change.precondition.url, expecting: change.precondition)
      }
    }
  }
}
