import Foundation

/// Validated live cache references. Publication owns when a reduced set becomes authoritative.
package struct RetentionReferences: Sendable {
  package struct Git: Hashable, Sendable {
    package var source: String
    package var revision: String
  }
  var archives: Set<PrivateSourceRecovery.Reference> = []
  package private(set) var requiredGitObjects: Set<Git> = []
  private var provenanceGitRefs: Set<Git> = []
  package var protectedGitRefs: Set<Git> { requiredGitObjects.union(provenanceGitRefs) }
  package var artifacts: Set<String> = []
  package var live: [URL] = []
  package var liveAliases: [URL] = []
  package var sourceLocations: [String: String] = [:]

  package init() {}

  package init(ledger: ResolvedLedger, roots: [String: URL], applied: ResolvedLedger? = nil) throws
  {
    if let applied { try include(applied, roots: roots) }
    try include(ledger, roots: roots)
  }

  private mutating func include(_ ledger: ResolvedLedger, roots: [String: URL]) throws {
    try ledger.validate()
    if let pending = ledger.pendingDeployment {
      try include(pending.desired(in: ledger), roots: roots)
    }
    func root(_ id: String) -> String {
      var id = id
      while let parent = ledger.sources[id]?.container { id = parent }
      return id
    }
    var provenance = Set<String>()
    var independent = Set(ledger.groups.map { root($0.source) })
    let marketplace = Set(
      (ledger.marketplacePackages ?? []).flatMap(\.componentRecords)
        + (ledger.marketplaceGraph?.nodes ?? []).flatMap(\.componentRecords))
    independent.formUnion(
      ledger.resources.values.filter { $0.kind == .git }.map { root($0.source) })
    let occurrences = Dictionary(grouping: ledger.occurrences, by: \.component)
    for (id, component) in ledger.components {
      let source = root(component.source)
      let exact = ledger.sources[source].map { SourceCache.isObjectID($0.revision) } ?? false
      let inputs = component.resources.compactMap { ledger.resources[$0] }
      let selfContained =
        exact && component.kind == "instructions"
        && component.recipients.contains(.antigravity) && !inputs.isEmpty
        && inputs.allSatisfy { resource in
          resource.kind == .embedded
            && (resource.entries + resource.support).allSatisfy {
              $0.kind != .file || $0.object.flatMap { ledger.contentObjects[$0] } != nil
            }
        }
      let dependencies =
        occurrences[id, default: []].flatMap { occurrence in
          occurrence.dependencies + [occurrence.declaringSource]
            + (occurrence.pluginExpansion.map { [$0.source] } ?? [])
        }.map(root) + [root(component.declaringSource)] + inputs.map { root($0.source) }
      independent.formUnion(dependencies.filter { $0 != source || !selfContained })
      if selfContained && !marketplace.contains(id) {
        provenance.insert(source)
      } else {
        independent.insert(source)
      }
    }
    // Empty groups and independent edges still own exact objects even alongside legacy rules.
    for (id, source) in ledger.sources {
      guard source.container == nil else { continue }
      if let archive = source.archive, let transport = source.transport {
        archives.insert(.init(transport: transport, archive: archive))
        continue
      }
      guard source.kind != .wellKnown, SourceCache.isObjectID(source.revision) else { continue }
      let location: String
      let identity: String
      if let transport = source.transport {
        location = transport
        identity = try SourceDeclaration(kind: .git, location: transport).identity(
          environment: RuntimeEnvironment())
      } else if let authored = source.location {
        location = try authored.resolve(roots: roots).path
        identity = "local:" + location
      } else {
        throw CoreError.invalidState("missing retained source coordinates")
      }
      let pin = Git(source: identity, revision: source.revision)
      if provenance.contains(id), !independent.contains(id) {
        provenanceGitRefs.insert(pin)
      } else {
        requiredGitObjects.insert(pin)
      }
      sourceLocations[identity] = location
    }
    artifacts.formUnion(ledger.resources.filter { $0.value.kind != .liveEdit }.keys)
    for resource in ledger.resources.values {
      if let artifact = resource.artifact { retain(artifact) }
      if resource.kind == .liveEdit, let location = resource.location {
        let authored = try location.authoredPath(roots: roots)
        do {
          let observed = try LedgerResources.liveEditSource(resource, ledger: ledger, roots: roots)
          live.append(observed.directory)
        } catch CoreError.notFound {
          // A formerly live directory can be removed by reconciliation. Its authored
          // coordinates still protect the path until that generation is replaced.
          let url = URL(fileURLWithPath: authored)
          let parent = (authored as NSString).deletingLastPathComponent
          live.append(
            PathSafety.realPath(parent).map {
              URL(fileURLWithPath: $0).appendingPathComponent(url.lastPathComponent)
            } ?? url)
        }
        var spelling = ""
        for part in authored.utf8.split(separator: 47) {
          spelling += "/" + String(decoding: part, as: UTF8.self)
          var info = stat()
          if lstat(spelling, &info) == 0, info.st_mode & S_IFMT == S_IFLNK,
            let parent = PathSafety.realPath((spelling as NSString).deletingLastPathComponent)
          {
            liveAliases.append(
              URL(fileURLWithPath: parent).appendingPathComponent(
                String(decoding: part, as: UTF8.self)))
          }
        }
      }
    }
  }

  package mutating func include(watch: WatchState) throws {
    try watch.validate()
    for (id, source) in watch.sources {
      if sourceLocations[id] == nil {
        sourceLocations[id] = id.hasPrefix("local:") ? String(id.dropFirst(6)) : id
      }
      switch source.seen {
      case .revision(let revision): requiredGitObjects.insert(.init(source: id, revision: revision))
      case .artifacts(let objects): artifacts.formUnion(objects.values)
      }
    }
  }

  private mutating func retain(_ artifact: LockedArtifact) {
    artifacts.insert(artifact.digest)
    artifacts.formUnion((artifact.files ?? []).map(\.digest))
  }
}
