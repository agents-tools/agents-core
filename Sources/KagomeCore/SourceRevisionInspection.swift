import Foundation

extension SourceCache {
  /// Resolves selection intent without committing acquisition state. Direct Git inspects
  /// cached objects and advertised refs. Archive routes verify one exact archive request.
  package func inspectRevision(_ source: SourceDeclaration) throws -> SourceRevision {
    let route = try route(source)
    if case .archive = route {
      return try withResolvedSnapshot(source, cacheSource: false) { pin, _ in pin }
    }
    try source.requirement?.validate()
    guard source.kind != .wellKnown else {
      throw CoreError.invalidSource("well-known sources have no Git revisions")
    }
    if store.environment.gitSourceOverride != nil {
      return try resolveFixtureRevision(source)
    }
    if source.kind == .local {
      return try SourceResolutionSession.withTemporaryRead(
        store: store, sourcePolicy: sourcePolicy, requireRecordedTransport: requireRecordedTransport
      ) { session in
        try session.inspectLocalRevision(source)
      }
    }
    let id = try source.identity(environment: store.environment)
    func cachedCommit(_ object: String) throws -> String? {
      try? inspectCommit(object, sourceID: id, source: source.location)
    }
    if case .revision(let object) = source.requirement, Self.isObjectID(object),
      let commit = try cachedCommit(object)
    {
      return SourceRevision(revision: commit)
    }
    let managed = try ManagedSourceGit.select(route, environment: store.environment)
    let options = managed == nil ? try recordedGitOptions(source.gitURL) : []
    let output = try ProcessRunner.git(
      options + ["--no-optional-locks", "ls-remote", "--", source.gitURL],
      operation: .listRemoteReferences, source: source.location, managed: managed
    ).stdout
    var refs: [String: String] = [:]
    for line in output.split(separator: "\n") {
      let parts = line.split(separator: "\t", maxSplits: 1)
      guard parts.count == 2, Self.isObjectID(String(parts[0])) else { continue }
      refs[String(parts[1])] = String(parts[0])
    }
    let tags = refs.keys.filter { $0.hasPrefix("refs/tags/") && !$0.hasSuffix("^{}") }
      .map { String($0.dropFirst("refs/tags/".count)) }
    let ref = try SourceReference(requirement: source.requirement, tags: tags)
    if Self.isObjectID(ref.name) {
      let tag = refs.keys.sorted().first {
        $0.hasPrefix("refs/tags/") && !$0.hasSuffix("^{}") && refs[$0] == ref.name
      }
      let peeled = tag.flatMap { refs[$0 + "^{}"] } ?? ref.name
      if peeled != ref.name, let commit = try cachedCommit(peeled) {
        return SourceRevision(revision: commit)
      }
      // A peeled tag may still name a tree or blob. Branch heads establish commit identity.
      if refs.contains(where: { $0.key.hasPrefix("refs/heads/") && $0.value == peeled }) {
        return SourceRevision(revision: peeled)
      }
      throw CoreError.notFound(
        "source object cannot be resolved to a commit without fetching: \(ref.name)")
    }
    // Follow Git's ref disambiguation order, peeling annotated tags to their target commit.
    for name in [ref.name, "refs/" + ref.name, "refs/tags/" + ref.name, "refs/heads/" + ref.name] {
      if let revision = refs[name + "^{}"] ?? refs[name] {
        return SourceRevision(revision: revision, version: ref.version)
      }
    }
    throw CoreError.notFound("source reference cannot be resolved without fetching: \(ref.name)")
  }

  package static func isObjectID(_ value: String) -> Bool {
    let bytes = value.utf8
    return (bytes.count == 40 || bytes.count == 64)
      && bytes.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
}
