import Foundation

package struct OfflineCacheMiss: Error, CustomStringConvertible {
  package let description: String

  package init(source: SourceDeclaration, revision: String? = nil) {
    let ref = revision ?? source.requirement?.value ?? "default revision"
    description =
      "Offline cache miss for \(source.location) at \(ref). Run online to cache this source."
  }
}

/// Owns disposable exact snapshots for one scope-locked preparation.
package final class SourceResolutionSession {
  package let sourcePolicy: EffectiveSourcePolicy
  package var sourceAccess: SourceAccessConfiguration { store.environment.sourceAccess }
  package let acquisitions: GitAcquisitionCaptures
  private let capturesExactExports: Bool
  private let store: StateStore
  private let stagedLocalSources: [String: URL]
  private let cache: SourceCache
  package enum ReadMode { case persistentCache, temporary }
  private let mode: ReadMode
  private let temporaryCache: SourceCache
  /// Exact-object acquisition cannot update the mirror behind frozen reference evidence.
  private let objectCache: SourceCache
  private var archiveTrees: [PrivateSourceRecovery.Reference: URL] = [:]
  private var commits: [SourceSnapshotID: String] = [:]
  private var catalogs: [String: SourceCatalog] = [:]
  private var fixtureCatalogs:
    [String: (
      catalog: SourceCatalog, resolve: @Sendable (String) -> String?
    )] = [:]
  private var localRepositoryChecks: [URL: Bool] = [:]
  private var localCatalogs: [String: LocalGitCatalog] = [:]
  private var expandedGit: [SourceSnapshotID: [GitTreeArchive.Selection: SourceSnapshot.Lookup]] =
    [:]
  private var expandedPaths: [SourceSnapshotID: GitTreeArchive.Coverage] = [:]
  private var expandedSubtrees: [SourceSnapshotID: Set<Data>] = [:]
  private var gitInputs: [SourceSnapshotID: (source: SourceDeclaration, offline: Bool)] = [:]
  private var offlineSelections:
    [String: [(pin: SourceRevision, requirements: [SourceRequirement?])]] = [:]
  private var retainedPins: [RetentionReferences.Git: LedgerGitPin] = [:]
  private var verifiedRetainedPins = Set<RetentionReferences.Git>()
  private var advertisements: [String: GitAcquisition.Advertisement] = [:]
  private var observedSelections: [SourceSnapshotID: Set<String>] = [:]
  private var exact: [SourceSnapshotID: SourceSnapshot] = [:]
  private var localTrees: [String: SourceSnapshot] = [:]
  private var closed = false
  private var borrowed: [SourceSnapshotID: SourceSnapshot] = [:]
  private var evidence: [SourceSnapshotID: SourceSnapshotEvidence] = [:]
  package private(set) var bundlePackageNames: [SourceSnapshotID: String] = [:]
  package private(set) var bundleSources: [SourceSnapshotID: [PortableSourceEvidence]] = [:]
  private let workspaceDirectory: DirectoryHandle
  private var workspace: URL { workspaceDirectory.url }

  package init(
    store: StateStore, mode: ReadMode = .persistentCache,
    sourcePolicy: EffectiveSourcePolicy = .init(), requireRecordedTransport: Bool = false,
    stagedLocalSources: [String: URL] = [:], acquisitions: GitAcquisitionCaptures? = nil
  ) throws {
    self.sourcePolicy = sourcePolicy
    capturesExactExports = acquisitions != nil
    let acquisitions = acquisitions ?? GitAcquisitionCaptures()
    self.acquisitions = acquisitions
    self.stagedLocalSources = stagedLocalSources
    self.mode = mode
    self.store = store
    cache = SourceCache(
      store: store, sourcePolicy: sourcePolicy, requireRecordedTransport: requireRecordedTransport,
      acquisitions: acquisitions)
    let directory = try PrivateSourceRecovery.makeWorkspace(prefix: "agents-resolution-")
    workspaceDirectory = directory
    var environment = store.environment
    environment.projectDirectory = directory.url.appendingPathComponent("sources")
    temporaryCache = SourceCache(
      store: StateStore(scope: .project, environment: environment), sourcePolicy: sourcePolicy,
      requireRecordedTransport: requireRecordedTransport, acquisitions: acquisitions)
    environment.projectDirectory = directory.url.appendingPathComponent("objects")
    objectCache = SourceCache(
      store: StateStore(scope: .project, environment: environment), sourcePolicy: sourcePolicy,
      requireRecordedTransport: requireRecordedTransport, acquisitions: acquisitions)
  }

  deinit {
    if !closed { try? PrivateSourceRecovery.removeWorkspace(workspaceDirectory) }
  }

  /// All borrowed views must be consumed inside this closure. Cleanup errors are observable.
  package static func withTemporaryRead<T>(
    store: StateStore, sourcePolicy: EffectiveSourcePolicy = .init(),
    requireRecordedTransport: Bool = false, stagedLocalSources: [String: URL] = [:],
    acquisitions: GitAcquisitionCaptures? = nil,
    _ body: (SourceResolutionSession) throws -> T
  ) throws -> T {
    let session = try SourceResolutionSession(
      store: store, mode: .temporary, sourcePolicy: sourcePolicy,
      requireRecordedTransport: requireRecordedTransport, stagedLocalSources: stagedLocalSources,
      acquisitions: acquisitions)
    let result: T
    do {
      result = try body(session)
      try Task.checkCancellation()
    } catch {
      try? session.close()
      throw error
    }
    try session.close()
    return result
  }

  package func close() throws {
    guard !closed else { return }
    if !capturesExactExports { try acquisitions.cleanup() }
    try PrivateSourceRecovery.removeWorkspace(workspaceDirectory)
    closed = true
    exact.removeAll()
    expandedGit.removeAll()
    localRepositoryChecks.removeAll()
    expandedPaths.removeAll()
    expandedSubtrees.removeAll()
    gitInputs.removeAll()
    retainedPins.removeAll()
    verifiedRetainedPins.removeAll()
    localCatalogs.removeAll()
    fixtureCatalogs.removeAll()
    localTrees.removeAll()
    borrowed.removeAll()
    evidence.removeAll()
    archiveTrees.removeAll()
    bundleSources.removeAll()
    bundlePackageNames.removeAll()
    commits.removeAll()
    advertisements.removeAll()
    observedSelections.removeAll()
  }

  private func requireOpen() throws {
    guard !closed else { throw CoreError.invalidState("source session is closed") }
    if mode == .temporary { try Task.checkCancellation() }
  }

  /// Bundle storage has its own admission path, where the seal is checked before copying.
  package func requireSource(_ source: SourceDeclaration) throws {
    if source.kind == .local,
      BundleSourceLocation.container(of: source.localURL(environment: store.environment), in: store)
        != nil
    {
      guard source.requirement == nil else {
        throw CoreError.invalidSource("bundle sources cannot select Git revisions")
      }
      return
    }
    _ = try cache.route(source)
  }

  /// Candidate evidence is captured once per normalized source, including revision expressions
  /// first encountered later during backtracking. No persistent mirror or ref is written.
  package func candidates(
    for source: SourceDeclaration, requirements: [SourceRequirement?],
    spending: (Int) throws -> Void = { _ in }
  ) throws -> [SourceRevision] {
    try requireOpen()
    let route = try cache.route(source)
    for requirement in requirements { try requirement?.validate() }
    if store.environment.offline && source.kind != .local {
      let identity = try source.identity(environment: store.environment)
      let retained = offlineSelections[identity, default: []].filter { selection in
        requirements.allSatisfy { requirement in
          guard let requirement else { return true }
          if case .revision(let ref) = requirement, SourceCache.isObjectID(ref) {
            return ref == selection.pin.revision
          }
          if requirement.isVersionRequirement {
            return selection.pin.version.flatMap(SemanticVersion.init).map(requirement.matches)
              == true
          }
          return selection.requirements.contains(requirement)
        }
      }
      if !retained.isEmpty { return retained.map(\.pin) }
      guard case .git = route else { throw OfflineCacheMiss(source: source) }
      return try cachedCandidates(
        source, identity: identity, requirements: requirements, spending: spending)
    }
    if case .archive(let repository, let profile) = route {
      let selectors = try requirements.compactMap { requirement in
        try requirement.map { try VCSArchiveRef(requirement: $0) }
      }
      guard let ref = selectors.first else { throw SourceAccessError.discoveryUnavailable }
      guard selectors.allSatisfy({ $0 == ref }) else { return [] }
      try spending(1)
      let request = try VCSArchiveRequest(repository: repository, ref: ref, mirror: profile)
      return [try observeArchive(source, route: route, request: request, profile: profile)]
    }
    let source = declaringSource(source)
    let id = try source.identity(environment: store.environment)
    let exactObjects = requirements.compactMap { requirement -> String? in
      if case .revision(let object) = requirement, SourceCache.isObjectID(object) { return object }
      return nil
    }
    if !exactObjects.isEmpty, exactObjects.count == requirements.compactMap({ $0 }).count,
      fixtureCatalogs[id] == nil
    {
      let selected = try exactObjects.map { object in
        try spending(1)
        return try commit(object, source: source)
      }
      return Set(selected).count == 1 ? [SourceRevision(revision: selected[0])] : []
    }
    if let backend = store.environment.gitSourceOverride {
      let fixtureSource = cache.fixtureSource(source)
      var frozen: (catalog: SourceCatalog, resolve: @Sendable (String) -> String?)
      if let existing = fixtureCatalogs[id] {
        frozen = existing
      } else {
        frozen = try backend.catalog(for: fixtureSource)
        for _ in frozen.catalog.references { try spending(1) }
      }
      for requirement in requirements {
        guard case .revision(let expression) = requirement,
          frozen.catalog.references[expression] == nil
        else { continue }
        try spending(1)
        frozen.catalog.references[expression] = frozen.resolve(expression)
      }
      fixtureCatalogs[id] = frozen
      let pins = try frozen.catalog.candidates(requirements: requirements, spending: spending)
      for pin in pins {
        guard try commit(pin.revision, source: source) == pin.revision else {
          throw CoreError.invalidState("fixture catalog did not name an exact Git commit")
        }
      }
      try Task.checkCancellation()
      return pins
    }
    if catalogs[id] == nil {
      if source.kind == .local, try isGitSource(source) {
        catalogs[id] = try localCatalog(source, identity: id, spending: spending).catalog
      } else if let acquisition = cache.anonymousAcquisition(source),
        let advertisement = try cache.attemptAnonymous({ try acquisition.discover() }),
        remoteResolves(requirements, in: advertisement.catalog)
      {
        for _ in advertisement.catalog.references { try spending(1) }
        advertisements[id] = advertisement
        catalogs[id] = advertisement.catalog
      } else {
        catalogs[id] = try temporaryCache.referenceCatalog(source, spending: spending)
      }
      try Task.checkCancellation()
    } else if let advertisement = advertisements[id],
      !remoteResolves(requirements, in: advertisement.catalog)
    {
      let complete = try temporaryCache.referenceCatalog(source, spending: spending)
      guard
        advertisement.catalog.references.filter({
          $0.key == "HEAD" || $0.key.hasPrefix("refs/heads/") || $0.key.hasPrefix("refs/tags/")
        })
          == complete.references.filter({
            $0.key == "HEAD" || $0.key.hasPrefix("refs/heads/") || $0.key.hasPrefix("refs/tags/")
          })
      else { throw CoreError.invalidState("Git references changed during source resolution") }
      catalogs[id] = complete
      advertisements[id] = nil
    }
    var catalog = catalogs[id]!
    for requirement in requirements {
      if case .revision(let expression) = requirement, catalog.references[expression] == nil {
        if SourceCache.isObjectID(expression) {
          try spending(1)
          catalog.references[expression] = try commit(expression, source: source)
        } else if let advertisement = advertisements[id] {
          catalog.references[expression] =
            GitAcquisition.reference(
              expression, in: advertisement.catalog)?.1
        } else if let local = localCatalogs[id] {
          if local.resolvesInAdvertisement(expression) {
            catalog.references[expression] = try local.revision(expression)
          } else {
            catalog.references[expression] = try local.transportRevision(
              expression, source: source.localURL(environment: store.environment),
              workspace: workspace, spending: spending)
          }
          if let revision = catalog.references[expression] {
            commits[.init(source: id, revision: revision)] = revision
          }
        } else {
          catalog.references[expression] = try temporaryCache.catalogRevision(
            expression, source: source)
        }
      }
    }
    catalogs[id] = catalog
    let selected = try catalog.candidates(requirements: requirements, spending: spending)
    if let local = localCatalogs[id] {
      let unchecked = Set(
        selected.map(\.revision).filter {
          commits[.init(source: id, revision: $0)] != $0
        })
      try local.validateCommits(unchecked, in: workspace)
      for revision in unchecked { commits[.init(source: id, revision: revision)] = revision }
    }
    if let advertisement = advertisements[id] {
      for pin in selected {
        let availableTags = advertisement.catalog.tags.filter { $0.value == pin.revision }
        let key = SourceSnapshotID(source: id, revision: pin.revision)
        for requirement in requirements.isEmpty ? [nil] : requirements {
          if case .revision(let object) = requirement, SourceCache.isObjectID(object) { continue }
          if let reference = try? SourceReference(
            requirement: requirement, tags: Array(availableTags.keys)),
            let (name, object) = GitAcquisition.reference(
              reference.name, in: advertisement.catalog), object == pin.revision
          {
            observedSelections[key, default: []].insert(name)
          }
        }
      }
    }
    return selected
  }

  private func cachedCandidates(
    _ source: SourceDeclaration, identity: String, requirements: [SourceRequirement?],
    spending: (Int) throws -> Void
  ) throws -> [SourceRevision] {
    var catalog = try catalogs[identity] ?? cache.cachedCatalog(source, spending: spending)
    for requirement in requirements.isEmpty ? [nil] : requirements {
      let ref: String
      switch requirement {
      case .revision(let object) where SourceCache.isObjectID(object):
        catalog.references[object] = object
        continue
      case .revision(let expression): ref = expression
      case .branch(let branch): ref = "refs/heads/" + branch
      case nil: ref = "HEAD"
      default: continue
      }
      guard catalog.references[ref] == nil else { continue }
      if let backend = store.environment.gitSourceOverride {
        do {
          catalog.references[ref] = try backend.resolveCommit(ref, of: source, offline: true)
        } catch CoreError.notFound { throw OfflineCacheMiss(source: source) }
      } else {
        catalog.references[ref] =
          try cache.catalogRevision(ref, source: source)
          ?? cache.anonymousAcquisition(source)?.observedRevision(ref)
      }
    }
    catalogs[identity] = catalog
    let matches = try catalog.candidates(requirements: requirements, spending: spending)
    guard !matches.isEmpty else { throw OfflineCacheMiss(source: source) }
    return matches
  }

  private func observeArchive(
    _ source: SourceDeclaration, route: SourceRoute, request: VCSArchiveRequest,
    profile: SourceArchiveMirror
  ) throws -> SourceRevision {
    let key = Data((source.gitURL + "\0" + request.url.absoluteString).utf8)
    if let prior = acquisitions.archiveSelections[key] { return prior }
    let bytes = try PrivateSourceRecovery.download(
      request, route: route, environment: store.environment)
    let verified = try VerifiedVCSArchive(bytes)
    let archive = SourceArchiveEvidence(
      effectiveURL: request.url, flavor: profile.flavor, ref: request.ref,
      treeDigest: verified.treeDigest, observedArchiveDigest: verified.byteDigest,
      requiredArchiveDigest: profile.requiresExactArchiveBytes ? verified.byteDigest : nil)
    var version: String?
    if case .tag(let name) = request.ref { version = SemanticVersion(name)?.description }
    let pin = SourceRevision(revision: archive.treeDigest, version: version, archive: archive)
    let reference = PrivateSourceRecovery.Reference(transport: source.gitURL, archive: archive)
    try acquisitions.captureArchive(bytes, verified: verified, reference: reference)
    acquisitions.archiveSelections[key] = pin
    return pin
  }

  private func archiveSnapshot(
    _ source: SourceDeclaration, pin: SourceRevision, reference: PrivateSourceRecovery.Reference,
    route: SourceRoute, request: VCSArchiveRequest, offline: Bool
  ) throws -> SourceSnapshot {
    guard pin.revision == reference.archive.treeDigest else {
      throw SourceAccessError.archiveChanged
    }
    let environment = store.environment
    let root: URL
    if let existing = archiveTrees[reference] {
      root = existing
    } else {
      let verified: VerifiedVCSArchive
      if let data = try acquisitions.readArchive(reference) {
        verified = try VerifiedVCSArchive(data)
      } else if let (_, retained) = try PrivateSourceRecovery(environment: environment).read(
        reference)
      {
        verified = retained
      } else {
        guard !offline else { throw SourceAccessError.recoveryUnavailable }
        let bytes = try PrivateSourceRecovery.download(
          request, route: route, environment: environment)
        verified = try VerifiedVCSArchive(bytes)
        try reference.archive.verify(verified)
        try acquisitions.captureArchive(bytes, verified: verified, reference: reference)
      }
      try reference.archive.verify(verified)
      root = try verified.extract(
        named: UUID().uuidString, in: workspaceDirectory, environment: environment, durable: false)
      archiveTrees[reference] = root
    }
    let key = try SourceSnapshotID(
      source: source.identity(environment: environment), revision: pin.revision)
    let base = try SourceSnapshot(snapshot: key, pin: pin, root: root)
    if let previous = evidence[key]?.archive, previous != reference.archive {
      throw SourceAccessError.ambiguousRoute
    }
    register(base, source: LockedSource(kind: .git, url: source.gitURL))
    return try SourceSnapshot(
      snapshot: key, pin: pin, root: root, discoveryPath: source.path ?? ".")
  }

  private func remoteResolves(
    _ requirements: [SourceRequirement?], in catalog: SourceCatalog
  ) -> Bool {
    requirements.allSatisfy { requirement in
      guard case .revision(let expression) = requirement, !SourceCache.isObjectID(expression)
      else { return true }
      return GitAcquisition.reference(expression, in: catalog) != nil
    }
  }

  package func snapshot(
    _ source: SourceDeclaration, at pin: SourceRevision, offline: Bool = false
  ) throws -> SourceSnapshot {
    try requireOpen()
    let route = try cache.route(source)
    let offline = offline || store.environment.offline
    if let request = try route.requireRecordedArchive(pin.archive), let archive = pin.archive {
      return try archiveSnapshot(
        source, pin: pin, reference: .init(transport: source.gitURL, archive: archive),
        route: route, request: request, offline: offline)
    }
    let source = declaringSource(source)
    let identity = try source.identity(environment: store.environment)
    var pin = pin
    if !offline {
      let revision = try commit(pin.revision, source: source)
      if store.environment.gitSourceOverride != nil, pin.revision != revision {
        throw CoreError.invalidState("expected exact Git commit")
      }
      pin.revision = revision
    }
    let key = SourceSnapshotID(source: identity, revision: pin.revision)
    let root: URL
    if let existing = exact[key] {
      root = existing.root
    } else {
      root = try workspaceDirectory.makeDirectory(UUID().uuidString, syncParent: false).url
      let view = try SourceSnapshot(snapshot: key, pin: pin, root: root) {
        [weak self] path, recursive, followsLinks, optional in
        guard let self else { throw CoreError.invalidState("source session is closed") }
        return try self.expandGit(
          .init(path: path, recursive: recursive, followsLinks: followsLinks, optional: optional),
          key: key, source: source, in: root, offline: offline)
      }
      exact[key] = view
      gitInputs[key] = (source, offline)
      register(
        view,
        source: LockedSource(
          kind: source.kind, url: source.kind == .git ? source.gitURL : nil,
          requirement: .revision(pin.revision)))
      if let refs = observedSelections[key], let advertisement = advertisements[identity],
        let acquisition = cache.anonymousAcquisition(source),
        let pack = try acquisition.exact(pin.revision, offline: true)
      {
        for ref in refs.sorted() {
          acquisition.note(ref, pack: pack, observedAt: advertisement.time)
        }
      }
    }
    return try SourceSnapshot(
      snapshot: key, pin: pin, root: root, discoveryPath: source.path ?? ".",
      localEnvironment: localEnvironment(for: source),
      liveRoot: source.kind == .local && source.requirement == nil
        ? source.localURL(environment: store.environment) : nil,
      expand: exact[key]?.expand)
  }

  package func borrowedGitTree(_ pin: LedgerGitPin) throws -> URL? {
    let key = SourceSnapshotID(source: pin.key.source, revision: pin.key.revision)
    guard let view = exact[key], let input = gitInputs[key] else { return nil }
    let requests = pin.selection
    let ordinaryFiles = Set(
      pin.resources.values.compactMap { resource -> Data? in
        guard resource.support.isEmpty,
          resource.entries.count == 1, resource.entries[0].kind == .file
        else { return nil }
        return Data(resource.path.utf8)
      })
    let budget = GitTreeArchive.siblingArgumentBudget
    func siblingParent(_ request: GitTreeArchive.Selection) -> Data? {
      let path = Data(request.path.utf8)
      guard path != Data(".".utf8), ordinaryFiles.contains(path) else { return nil }
      return path.lastIndex(of: 47).map { Data(path.prefix(upTo: $0)) } ?? Data()
    }
    func validate(_ request: GitTreeArchive.Selection) throws {
      _ = try view.resource(
        request.path, recursive: request.recursive, followsLinks: request.followsLinks)
    }
    var index = requests.startIndex
    while index < requests.endIndex {
      let first = requests[index]
      if try coveredGit(first, key: key, root: view.root) != nil {
        try validate(first)
        index += 1
        continue
      }
      var end = index + 1
      var pending = [first]
      if let parent = siblingParent(first) {
        var seen = Set([Data(first.path.utf8)])
        var bytes = first.path.utf8.count + 1 + MemoryLayout<UnsafeRawPointer>.size
        while end < requests.endIndex, siblingParent(requests[end]) == parent {
          let request = requests[end]
          guard seen.insert(Data(request.path.utf8)).inserted else { break }
          let cost = request.path.utf8.count + 1 + MemoryLayout<UnsafeRawPointer>.size
          guard cost <= budget - bytes else { break }
          if (try? coveredGit(request, key: key, root: view.root)) == nil {
            pending.append(request)
            bytes += cost
          }
          end += 1
        }
      }
      if pending.count > 1 {
        var beganMerge = false
        do {
          try expandGit(
            pending, key: key, source: input.source, in: view.root, offline: input.offline,
            beforeMerge: { beganMerge = true })
        } catch is GitTreeArchive.IncompatibleSelections {
          // A ledger file can have different committed ancestry from the current request.
        } catch {
          try Task.checkCancellation()
          if error is CancellationError || beganMerge { throw error }
          for request in requests[index..<end] { try validate(request) }
          throw error
        }
      }
      for request in requests[index..<end] { try validate(request) }
      index = end
    }
    return view.root
  }

  package func preservingRetainedGit(in ledger: ResolvedLedger, roots: [String: URL]) throws {
    retainedPins = try LedgerGitPin.collect(ledger, roots: roots)
    guard store.environment.offline else { return }
    let uses = Dictionary(grouping: ledger.sourceUses, by: \.source)
    for id in ledger.sources.keys.sorted() {
      guard let source = ledger.sources[id], source.kind == .git, source.transport != nil else {
        continue
      }
      let identity = try ledger.sourceIdentity(id, roots: roots)
      let pin = SourceRevision(
        revision: source.revision, version: source.version, archive: source.archive)
      offlineSelections[identity, default: []].append(
        (pin, uses[id, default: []].map(\.requirement)))
    }
  }

  /// One exact archive selection serves all requested resources of a locked pin.
  package func lockedGitTree(
    _ pin: LedgerGitPin, offline: Bool, historical: Bool = false
  ) throws -> URL {
    try lockedGitTree(
      pin, selections: pin.selection, uncoveredSupport: pin.uncoveredSupportPaths(),
      offline: offline, historical: historical)
  }

  /// A retained pin can prove historical support through another selected resource's hash.
  package func verifyRetainedGitTree(_ pin: LedgerGitPin, in root: URL, offline: Bool) throws {
    let uncovered = try pin.uncoveredSupportPaths()
    let selections = pin.selection.filter {
      !$0.recursive && uncovered.contains(Data($0.path.utf8))
    }
    let canonical =
      try selections.isEmpty
      ? nil
      : lockedGitTree(pin, selections: selections, uncoveredSupport: uncovered, offline: offline)
    for resource in pin.resources.values.sorted(by: { $0.path < $1.path }) {
      try pin.verify(
        resource, in: root, authenticatingSupportFrom: canonical, uncoveredSupport: uncovered)
    }
  }

  private func lockedGitTree(
    _ pin: LedgerGitPin, selections: [GitTreeArchive.Selection], uncoveredSupport: Set<Data>,
    offline: Bool, historical: Bool = false
  ) throws -> URL {
    try requireOpen()
    let offline = offline || store.environment.offline
    let root = workspace.appendingPathComponent(UUID().uuidString, isDirectory: true)
    func take(_ tree: URL) throws -> URL {
      try FileManager.default.moveItem(at: tree, to: root)
      return root
    }
    do {
      return try cache.withGitSelection(
        pin.source, revision: pin.key.revision, selections: selections,
        offline: store.environment.gitSourceOverride == nil || offline, historical: historical,
        uncoveredSupport: uncoveredSupport, take)
    } catch CoreError.notFound where !offline && store.environment.gitSourceOverride == nil {
      return try objectCache.withGitSelection(
        declaringSource(pin.source), revision: pin.key.revision, selections: selections,
        offline: false, historical: historical, uncoveredSupport: uncoveredSupport, take)
    } catch CoreError.notFound where pin.firstSupportFile != nil {
      throw CoreError.invalidState(
        "unverifiable locked Git support at \(pin.key.source) \(pin.key.revision)/\(pin.firstSupportFile!)"
      )
    }
  }

  private func coveredGit(
    _ selection: GitTreeArchive.Selection, key: SourceSnapshotID, root: URL
  ) throws -> SourceSnapshot.Lookup? {
    if let lookup = expandedGit[key]?[selection] { return lookup }
    guard
      expandedSubtrees[key, default: []].contains(where: {
        Self.subtree($0, contains: selection.path)
      })
    else { return nil }
    return try Self.coveredAvailability(
      selection, in: root, coverage: expandedPaths[key, default: .init()])
  }

  private static func subtree(_ subtree: Data, contains path: String) -> Bool {
    let path = Data(path.utf8)
    return subtree == Data(".".utf8) || path == subtree || path.starts(with: subtree + Data([47]))
  }

  private func expandGit(
    _ selection: GitTreeArchive.Selection, key: SourceSnapshotID, source: SourceDeclaration,
    in root: URL, offline: Bool
  ) throws -> SourceSnapshot.Lookup {
    try requireOpen()
    if let lookup = try coveredGit(selection, key: key, root: root) { return lookup }
    do {
      try expandGit([selection], key: key, source: source, in: root, offline: offline)
    } catch CoreError.notFound where offline && source.kind == .git {
      throw OfflineCacheMiss(source: source, revision: key.revision)
    }
    return expandedGit[key]![selection]!
  }

  private func expandGit(
    _ selections: [GitTreeArchive.Selection], key: SourceSnapshotID, source: SourceDeclaration,
    in root: URL, offline: Bool, beforeMerge: () -> Void = {}
  ) throws {
    try requireOpen()
    let exactPin = RetentionReferences.Git(source: key.source, revision: key.revision)
    if let prior = retainedPins[exactPin], !verifiedRetainedPins.contains(exactPin) {
      if let existing = try cache.existingPinnedTree(sourceID: key.source, revision: key.revision) {
        try verifyRetainedGitTree(prior, in: existing, offline: offline)
      }
      verifiedRetainedPins.insert(exactPin)
    }

    func merge(
      _ tree: URL, coverage: GitTreeArchive.Coverage,
      lookups: [GitTreeArchive.Selection: SourceSnapshot.Lookup]
    ) throws {
      beforeMerge()
      let source = try DirectoryHandle(at: tree)
      let destination = try DirectoryHandle(at: root)
      try Self.mergeGitTree(source, into: destination, adding: false)
      try Self.mergeGitTree(source, into: destination, adding: true)
      for selection in selections where selection.recursive {
        // Only a plain directory path can stand as coverage for future requests.
        if try Self.coveredAvailability(
          selection, in: tree, coverage: coverage, directoryOnly: true)
          == .available
        {
          expandedSubtrees[key, default: []].insert(Data(selection.path.utf8))
        }
      }
      expandedPaths[key, default: .init()].entries.formUnion(coverage.entries)
      expandedPaths[key, default: .init()].links.formUnion(coverage.links)
      expandedPaths[key, default: .init()].gitlinks.formUnion(coverage.gitlinks)
      expandedPaths[key, default: .init()].omittedDirectories.formUnion(coverage.omittedDirectories)
      expandedGit[key, default: [:]].merge(lookups, uniquingKeysWith: { _, next in next })
    }

    if offline, let prior = retainedPins[exactPin],
      selections.allSatisfy({ selection in
        selection.followsLinks
          && prior.resources.values.contains {
            $0.path.utf8.elementsEqual(selection.path.utf8)
          }
      }),
      let existing = try cache.existingPinnedTree(sourceID: key.source, revision: key.revision)
    {
      let tree = workspace.appendingPathComponent(UUID().uuidString)
      try prior.assemble(from: prior.resources.mapValues { _ in existing }, at: tree)
      var lookups = Dictionary(
        uniqueKeysWithValues: prior.selection.map { ($0, SourceSnapshot.Lookup.available) })
      for selection in selections { lookups[selection] = .available }
      try merge(tree, coverage: .init(), lookups: lookups)
      return
    }

    let usesBackend = store.environment.gitSourceOverride != nil
    let exportKey =
      try capturesExactExports && !usesBackend
      ? cache.exportKey(source, revision: key.revision) : nil
    if let exportKey, selections.count == 1, let selection = selections.first {
      for capture in acquisitions.exports(for: exportKey) {
        let captured = capture.selections
        let coverage = capture.coverage
        let lookup: SourceSnapshot.Lookup?
        if captured.contains(selection) {
          lookup =
            selection.optional
            ? coverage.optionalSelections[selection] ?? .spellingMiss
            : .available
        } else if captured.contains(where: {
          $0.recursive && Self.subtree(Data($0.path.utf8), contains: selection.path)
        }) {
          lookup = try Self.coveredAvailability(selection, in: capture.tree, coverage: coverage)
        } else {
          lookup = nil
        }
        if let lookup {
          // The verified capture is private. Keep its complete coverage for later lookups.
          try merge(capture.tree, coverage: coverage, lookups: [selection: lookup])
          for request in captured where request.recursive {
            if try Self.coveredAvailability(
              request, in: capture.tree, coverage: coverage, directoryOnly: true) == .available
            {
              expandedSubtrees[key, default: []].insert(Data(request.path.utf8))
            }
          }
          return
        }
      }
    }

    // The disposable caches can already own the objects behind a frozen selection.
    let available: SourceCache
    if usesBackend {
      available = cache
    } else if try temporaryCache.catalogRevision(key.revision, source: source) == key.revision {
      available = temporaryCache
    } else if try objectCache.catalogRevision(key.revision, source: source) == key.revision {
      available = objectCache
    } else {
      available = cache
    }
    var coverage = GitTreeArchive.Coverage()
    try available.withGitSelection(
      source, revision: key.revision, selections: selections, offline: !usesBackend || offline,
      ordinarySiblings: selections.count > 1,
      observingCoverage: { coverage = $0 },
      { tree in
        let lookups = Dictionary(
          uniqueKeysWithValues: selections.map { selection in
            (
              selection,
              selection.optional
                ? coverage.optionalSelections[selection] ?? .spellingMiss
                : .available
            )
          })
        try merge(tree, coverage: coverage, lookups: lookups)
        if let exportKey {
          try acquisitions.retainExport(
            tree, for: exportKey, selections: selections, coverage: coverage)
        }
      }
    )
  }

  /// A nil result requires an exact tree walk.
  private static func coveredAvailability(
    _ selection: GitTreeArchive.Selection, in root: URL, coverage: GitTreeArchive.Coverage,
    directoryOnly: Bool = false
  ) throws -> SourceSnapshot.Lookup? {
    var parent = try DirectoryHandle(at: root)
    var components = selection.path.utf8.split(separator: 47)[...]
    var path = Data()
    while let part = components.popFirst() {
      if part.elementsEqual(".".utf8) { continue }
      let name = String(decoding: part, as: UTF8.self)
      if !path.isEmpty { path.append(47) }
      path.append(contentsOf: part)
      let exact = coverage.entries.contains(path)
      let info = try exact ? parent.info(name) : nil
      if coverage.links.contains(path) || (info?.st_mode ?? 0) & S_IFMT == S_IFLNK {
        if !selection.followsLinks {
          throw CoreError.unsafePath(
            "Git input is a link: " + String(decoding: path, as: UTF8.self))
        }
        // A dangling link and a missing ordinary suffix have different admission rules.
        return nil
      }
      guard let info else {
        // A scoped request can materialize a directory omitted from a recursive archive.
        if components.isEmpty, selection.optional, !directoryOnly,
          !coverage.omittedDirectories.contains(path)
        {
          return .spellingMiss
        }
        return nil
      }
      if coverage.gitlinks.contains(path) {
        // Tar represents gitlinks as directories. The committed entry is not traversable.
        return components.isEmpty && !directoryOnly ? .available : nil
      }
      let kind = info.st_mode & S_IFMT
      if components.isEmpty { return !directoryOnly || kind == S_IFDIR ? .available : nil }
      guard kind == S_IFDIR else { return nil }
      parent = try parent.child(name, matching: info)
    }
    return .available
  }

  private static func mergeGitTree(
    _ source: DirectoryHandle, into destination: DirectoryHandle, adding: Bool
  ) throws {
    var names = Set(try destination.names().map { Data($0.utf8) })
    for name in try source.names() {
      guard let incoming = try source.info(name) else {
        throw CoreError.invalidState("archive entry disappeared: " + name)
      }
      if let current = try destination.info(name) {
        guard names.contains(Data(name.utf8)),
          current.st_mode & S_IFMT == incoming.st_mode & S_IFMT
        else { throw CoreError.invalidState("conflicting archive entry: " + name) }
        if incoming.st_mode & S_IFMT == S_IFDIR {
          try mergeGitTree(
            source.child(name, matching: incoming),
            into: destination.child(name, matching: current),
            adding: adding)
        } else if !adding {
          guard let a = try FileSnapshot.read(name, from: source),
            let b = try FileSnapshot.read(name, from: destination),
            a.digest == b.digest, a.executable == b.executable
          else { throw CoreError.invalidState("conflicting archive bytes: " + name) }
        }
      } else if adding {
        try destination.copy(name, from: source, named: name, durable: false) { _ in
          try Task.checkCancellation()
        }
        names.insert(Data(name.utf8))
      }
    }
  }

  private func localCatalog(
    _ source: SourceDeclaration, identity: String, spending: (Int) throws -> Void = { _ in }
  ) throws -> LocalGitCatalog {
    if let captured = localCatalogs[identity] { return captured }
    let captured = try LocalGitCatalog(
      source: source.localURL(environment: store.environment), workspace: workspace,
      spending: spending)
    localCatalogs[identity] = captured
    return captured
  }

  func inspectLocalRevision(_ source: SourceDeclaration) throws -> SourceRevision {
    if let pin = try candidates(for: source, requirements: [source.requirement]).first {
      return pin
    }
    if store.environment.gitSourceOverride != nil {
      throw CoreError.notFound("source has no matching revision: " + source.location)
    }
    let local = try localCatalog(source, identity: source.identity(environment: store.environment))
    let ref = try SourceReference(
      requirement: source.requirement, tags: Array(local.catalog.tags.keys))
    let arguments = ["rev-parse", "--verify", "--end-of-options", ref.name + "^{commit}"]
    let output = try ProcessRunner.isolatedGit(arguments, in: local.repository)
    // Alternate objects may explain a missing ref, but cannot extend the advertisement.
    guard output.exitCode != 0 else {
      throw CoreError.notFound("source reference is not advertised: " + ref.name)
    }
    throw GitError(
      operation: .resolveRevision(revision: ref.name), source: source.location,
      stderr: output.stderr, command: ["git"] + arguments, exitCode: output.exitCode,
      replacingPaths: [local.repository, workspace])
  }

  private func commit(_ object: String, source: SourceDeclaration) throws -> String {
    guard SourceCache.isObjectID(object) else {
      throw CoreError.invalidState("snapshot requires an exact Git object")
    }
    let key = try SourceSnapshotID(
      source: source.identity(environment: store.environment), revision: object)
    if let existing = commits[key] { return existing }
    let resolved: String
    if let backend = store.environment.gitSourceOverride {
      try cache.requireGit(source)
      resolved = try backend.resolveCommit(object, of: cache.fixtureSource(source), offline: false)
      guard SourceCache.isObjectID(resolved) else {
        throw CoreError.invalidState("invalid fixture Git commit")
      }
    } else if advertisements[key.source] != nil,
      let acquisition = cache.anonymousAcquisition(source),
      let pack = try cache.attemptAnonymous({ try acquisition.exact(object) })
    {
      acquisition.remember(pack)
      resolved = pack.revision
    } else if let cached = try cache.catalogRevision(object, source: source) {
      resolved = cached
    } else if source.kind == .local, try isGitSource(source) {
      let local = try localCatalog(source, identity: key.source)
      guard let admitted = try local.admittedCommit(object) else {
        throw CoreError.notFound("Git object is outside the advertised closure: " + object)
      }
      resolved = admitted
    } else if let frozen = try temporaryCache.catalogRevision(object, source: source) {
      resolved = frozen
    } else {
      resolved = try objectCache.acquireCommit(object, source: source)
    }
    commits[key] = resolved
    commits[SourceSnapshotID(source: key.source, revision: resolved)] = resolved
    try Task.checkCancellation()
    return resolved
  }

  private func declaringSource(_ source: SourceDeclaration) -> SourceDeclaration {
    var source = source
    if source.environment == nil {
      source.environment = SourceEnvironment(
        projectDirectory: store.environment.projectDirectory,
        homeDirectory: store.environment.homeDirectory)
    }
    return source
  }

  /// Non-Git local producers are copied once, then identified by bytes and executable flags.
  package func localSnapshot(_ source: SourceDeclaration) throws -> SourceSnapshot {
    try requireOpen()
    let id = try source.identity(environment: store.environment)
    let live = source.localURL(environment: store.environment)
    let bundleContainer = BundleSourceLocation.container(of: live, in: store)
    try requireSource(source)
    let bundled = bundleContainer != nil
    let local = bundled ? nil : localEnvironment(for: source)
    if let existing = localTrees[id] {
      return try SourceSnapshot(
        snapshot: existing.snapshot, pin: nil, root: existing.root,
        discoveryPath: source.path ?? ".", localEnvironment: local,
        liveRoot: existing.liveRoot)
    }
    guard source.kind == .local, source.requirement == nil else {
      throw CoreError.invalidSource("a non-Git source cannot have a Git requirement")
    }
    let root = workspace.appendingPathComponent(UUID().uuidString)
    let input: URL
    if let staged = stagedLocalSources[id] {
      guard bundleContainer != nil else {
        throw CoreError.invalidState("invalid staged bundle source")
      }
      input = staged.resolvingSymlinksInPath()
    } else if let bundleContainer {
      // Only the caller's configured base may resolve an alias. The bundle store and its
      // contents are opened through no-follow directory handles.
      let base = store.directory.deletingLastPathComponent().resolvingSymlinksInPath()
      input = base.appendingPathComponent(store.directory.lastPathComponent)
        .appendingPathComponent(BundleSourceLocation.directory)
        .appendingPathComponent(bundleContainer.lastPathComponent)
        .appendingPathComponent(BundleSourceLocation.tree)
    } else {
      input = live.resolvingSymlinksInPath()
    }
    let marker =
      try bundled ? BundleStoredSource.readMarker(input.deletingLastPathComponent()) : nil
    if let marker {
      try sourcePolicy.requireBundleSources(
        marker.sources, reference: bundleContainer!.lastPathComponent)
    }
    let origin = try DirectoryHandle(at: input)
    try workspaceDirectory.copy(root.lastPathComponent, from: origin, named: ".", durable: false) {
      _ in
      try Task.checkCancellation()
    }
    try Self.validateLinks(root)
    try marker?.validateTree(root)
    let flags = try FileHash.executableFlags(root)
    let content = try FileHash.folderHash(root)
    let evidence = FileHash.hashRecords(
      [("content", Data(content.utf8))]
        + flags.keys.sorted().map {
          ("execute\0" + $0, Data([flags[$0]! ? 1 : 0]))
        })
    let result = try SourceSnapshot(
      snapshot: SourceSnapshotID(
        source: id, revision: "sha256:" + evidence),
      pin: nil, root: root, discoveryPath: source.path ?? ".",
      localEnvironment: local, liveRoot: bundled ? nil : live)
    localTrees[id] = result
    bundleSources[result.snapshot] = marker?.sources
    if marker?.marketplaceNode == nil { bundlePackageNames[result.snapshot] = marker?.package.name }
    register(result)
    try Task.checkCancellation()
    return result
  }

  /// Registers only a borrowed view; closing the session invalidates all resource access.
  package func register(_ view: SourceSnapshot, source: LockedSource? = nil) {
    borrowed[view.snapshot] = view
    if source == nil, evidence[view.snapshot] != nil { return }
    let container =
      view.packageIdentity == view.snapshot.source
      ? nil
      : SourceSnapshotID(
        source: view.packageIdentity, revision: view.snapshot.revision)
    let descriptor =
      source
      ?? (container == nil
        ? LockedSource(
          kind: view.snapshot.source.hasPrefix("local:") ? .local : .wellKnown) : nil)
    evidence[view.snapshot] = SourceSnapshotEvidence(
      snapshot: view.snapshot,
      pin: view.pin.map { pin in
        pin.archive == nil ? SourceRevision(revision: pin.revision) : pin
      }, source: descriptor, container: container,
      archive: container == nil ? view.pin?.archive : nil)
  }

  package func sourceEvidence(for snapshots: Set<SourceSnapshotID>) -> [SourceSnapshotEvidence] {
    var required = snapshots
    var pending = Array(snapshots)
    while let snapshot = pending.popLast() {
      if let container = evidence[snapshot]?.container, required.insert(container).inserted {
        pending.append(container)
      }
    }
    return required.compactMap { evidence[$0] }.sorted {
      $0.snapshot.source == $1.snapshot.source
        ? $0.snapshot.revision < $1.snapshot.revision : $0.snapshot.source < $1.snapshot.source
    }
  }

  package func resource(snapshot: SourceSnapshotID, path: String) throws -> URL {
    try requireOpen()
    guard let view = borrowed[snapshot] else { throw CoreError.notFound("source snapshot") }
    return try view.resource(path)
  }

  package func fileSnapshot(
    source: String, revision: String, files: [String: Data], executableFlags: [String: Bool] = [:]
  ) throws
    -> SourceSnapshot
  {
    try requireOpen()
    let id = SourceSnapshotID(source: source, revision: revision)
    if let existing = borrowed[id] { return existing }
    let root = try workspaceDirectory.makeDirectory(UUID().uuidString, syncParent: false).url
    for path in files.keys.sorted() {
      try Task.checkCancellation()
      let file = try PathSafety.resolvedChild(base: root, subpath: path)
      try FileSystem.createDirectory(at: file.deletingLastPathComponent(), durable: false)
      try FileSystem.write(files[path]!, to: file, durable: false)
      try FileManager.default.setAttributes(
        [.posixPermissions: executableFlags[path] == true ? 0o755 : 0o644], ofItemAtPath: file.path)
    }
    let result = try SourceSnapshot(snapshot: id, pin: nil, root: root)
    register(result)
    return result
  }

  /// Reborrows an admitted artifact closure without consulting its index or download coordinates.
  package func artifactSnapshot(
    source: String, resource: LedgerResource, objects: [String: Data]
  ) throws -> SourceSnapshot {
    try requireOpen()
    guard resource.kind == .artifact, let artifact = resource.artifact else {
      throw CoreError.invalidState("missing pinned artifact resource")
    }
    try artifact.validate()
    let id = SourceSnapshotID(source: source, revision: artifact.digest)
    if let existing = borrowed[id] { return existing }
    let root = workspace.appendingPathComponent(UUID().uuidString)
    let destination =
      resource.support.isEmpty
      ? try PathSafety.resolvedChild(base: root, subpath: resource.path) : root
    var embedded = resource
    embedded.kind = .embedded
    try LedgerResources.materialize(embedded, objects: objects, at: destination)
    let result = try SourceSnapshot(snapshot: id, pin: nil, root: root)
    let captured = try LedgerResources.capture(
      result.resource(resource.path), embed: false, limits: .standard, sourceRoot: root)
    guard captured.hash == resource.hash else {
      throw CoreError.invalidState("pinned artifact resource hash mismatch")
    }
    register(result)
    return result
  }

  package func liveSnapshot(_ source: SourceDeclaration) throws -> SourceSnapshot {
    try requireOpen()
    try sourcePolicy.require(source, environment: store.environment)
    guard source.kind == .local, source.requirement == nil else {
      throw CoreError.invalidSource("edit requires an actual local source with no requirement")
    }
    let root = source.localURL(environment: store.environment)
    guard BundleSourceLocation.container(of: root, in: store) == nil else {
      throw CoreError.invalidSource("bundle sources are immutable")
    }
    let result = try SourceSnapshot(
      snapshot: SourceSnapshotID(
        source: source.identity(environment: store.environment), revision: "live"),
      pin: nil, root: root, discoveryPath: source.path ?? ".",
      localEnvironment: localEnvironment(for: source), liveRoot: root)
    register(result)
    return result
  }

  package func isGitSource(_ source: SourceDeclaration) throws -> Bool {
    try requireSource(source)
    guard source.kind == .local else { return source.kind == .git }
    let local = source.localURL(environment: store.environment)
    if BundleSourceLocation.container(of: local, in: store) != nil { return false }
    if let checked = localRepositoryChecks[local] { return checked }
    let checked: Bool
    if let backend = store.environment.gitSourceOverride {
      checked = try backend.isRepository(at: local)
    } else {
      checked = try SourceCache.isLocalRepository(local)
    }
    localRepositoryChecks[local] = checked
    return checked
  }

  private func localEnvironment(for source: SourceDeclaration) -> SourceEnvironment? {
    guard source.kind == .local else { return nil }
    return SourceEnvironment(
      projectDirectory: source.localURL(environment: store.environment),
      homeDirectory: source.environment?.homeDirectory ?? store.environment.homeDirectory)
  }

  private static func validateLinks(_ root: URL) throws {
    guard let real = PathSafety.realPath(root.path),
      let entries = FileManager.default.enumerator(
        at: root, includingPropertiesForKeys: [.isSymbolicLinkKey])
    else { return }
    for case let entry as URL in entries {
      try Task.checkCancellation()
      if try entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true,
        try !PathSafety.linkStaysInside(entry, root: real)
      {
        throw CoreError.unsafePath("local source symlink escapes snapshot")
      }
    }
  }

  package func withSnapshot<T>(
    _ source: SourceDeclaration, _ body: (SourceRevision, URL) throws -> T
  ) throws -> T {
    try requireOpen()
    if !store.environment.offline, case .git = try cache.route(source),
      cache.anonymousAcquisition(source) == nil
    {
      return try cache.withResolvedSnapshot(source, cacheSource: mode == .persistentCache, body)
    }
    guard let pin = try candidates(for: source, requirements: [source.requirement]).first else {
      throw CoreError.notFound("Git source has no matching revision: " + source.location)
    }
    let view = try snapshot(source, at: pin)
    _ = try view.directory()
    return try body(pin, view.root)
  }
}
