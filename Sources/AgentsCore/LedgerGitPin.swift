import Foundation

/// The repository-relative closure owned by the root authority, including contained sources.
package struct LedgerGitPin {
  package let key: RetentionReferences.Git
  package let source: SourceDeclaration
  package var resources: [String: LedgerResource]

  package static func collect(
    _ ledger: ResolvedLedger, roots: [String: URL], ids: Set<String>? = nil
  ) throws -> [RetentionReferences.Git: Self] {
    var sources: [RetentionReferences.Git: SourceDeclaration] = [:]
    var groups: [RetentionReferences.Git: [String: LedgerResource]] = [:]
    for (id, resource) in ledger.resources
    where resource.kind == .git && (ids?.contains(id) ?? true) {
      var sourceID = resource.source
      while let parent = ledger.sources[sourceID]?.container { sourceID = parent }
      guard let source = ledger.sources[sourceID] else {
        throw CoreError.invalidState("missing Git resource authority")
      }
      let identity = try ledger.sourceIdentity(sourceID, roots: roots)
      let key = RetentionReferences.Git(source: identity, revision: source.revision)
      if let transport = source.transport {
        sources[key] = .init(
          kind: .git, location: transport, requirement: .revision(source.revision))
      } else if let location = source.location {
        sources[key] = try .init(
          kind: .local, location: location.resolve(roots: roots).path,
          requirement: .revision(source.revision))
      } else {
        throw CoreError.invalidState("missing pinned source coordinates")
      }
      groups[key, default: [:]][id] = resource
    }
    return Dictionary(
      uniqueKeysWithValues: groups.map { key, resources in
        (key, Self(key: key, source: sources[key]!, resources: resources))
      })
  }

  var selection: [GitTreeArchive.Selection] {
    var requests = Set<GitTreeArchive.Selection>()
    for resource in resources.values {
      requests.insert(.init(path: resource.path))
      for entry in resource.support {
        requests.insert(.init(path: entry.path, recursive: false))
      }
    }
    return requests.sorted { ($0.path, $0.recursive ? 1 : 0) < ($1.path, $1.recursive ? 1 : 0) }
  }

  var firstSupportFile: String? {
    resources.values.flatMap(\.support).filter { $0.kind == .file }.map(\.path).sorted().first
  }

  package var needsSupportAuthentication: Bool { firstSupportFile != nil }

  /// Directory hashes cover selected files and symlink spellings, excluding external support.
  func uncoveredSupportPaths() throws -> Set<Data> {
    var support = Set<Data>()
    var covered = Set<Data>()
    for resource in resources.values {
      let coordinates = Set(resource.support.filter { $0.kind == .file }.map { Data($0.path.utf8) })
      support.formUnion(coordinates)
      for entry in try LedgerResources.pinEntries(resource) where entry.kind == .file {
        let path = Data(entry.path.utf8)
        if !coordinates.contains(path) { covered.insert(path) }
      }
    }
    return support.subtracting(covered)
  }

  package func file(_ resource: LedgerResource, in root: URL) throws -> URL {
    let file = try PathSafety.resolvedChild(base: root, subpath: resource.path)
    let base = root.resolvingSymlinksInPath()
    guard let physical = PathSafety.realPath(file.path),
      PathSafety.isContained(URL(fileURLWithPath: physical), in: base)
    else { throw invalid(resource.path, "locked resource is missing or escapes its pin") }
    return file
  }

  package func verify(
    _ resource: LedgerResource, in root: URL, authenticatingSupportFrom canonical: URL?,
    uncoveredSupport: Set<Data>? = nil
  ) throws {
    let file = try file(resource, in: root)
    let captured = try LedgerResources.capture(
      file, embed: false, limits: .standard, sourceRoot: root)
    guard captured.hash == resource.hash, captured.entries == resource.entries,
      captured.support == resource.support
    else { throw invalid(resource.path, "locked resource content or execute bits changed") }
    for entry in resource.support where entry.kind == .file {
      if let uncoveredSupport, !uncoveredSupport.contains(Data(entry.path.utf8)) { continue }
      guard let canonical else { throw invalid(entry.path, "unverifiable locked Git support") }
      // Exact extraction admits contextual support only when a selected resource hashes its bytes.
      if root == canonical { continue }
      let actual = try PathSafety.resolvedChild(base: root, subpath: entry.path)
      let expected = try PathSafety.resolvedChild(base: canonical, subpath: entry.path)
      guard let expectedBytes = try TargetPrecondition.readingFile(expected).bytes else {
        throw invalid(entry.path, "unverifiable locked Git support")
      }
      guard try TargetPrecondition.readingFile(actual).bytes == expectedBytes else {
        throw invalid(
          entry.path, "unverifiable locked Git support: bytes differ from the exact archive")
      }
    }
  }

  private func invalid(_ path: String, _ reason: String) -> CoreError {
    .invalidState("\(key.source) at \(key.revision)/\(path): \(reason)")
  }

  /// Includes structural parents and physical paths reached through committed links.
  private func entries() throws -> [Data: LedgerEntry] {
    var result: [Data: LedgerEntry] = [:]
    func append(_ entry: LedgerEntry) throws {
      let bytes = Data(entry.path.utf8)
      if let prior = result[bytes], prior != entry {
        throw invalid(entry.path, "conflicting locked Git coordinates")
      }
      result[bytes] = entry
    }
    for resource in resources.values {
      for entry in try LedgerResources.pinEntries(resource) {
        try append(entry)
        for path in LedgerResources.ancestors(of: entry.path) {
          try append(.init(path: path, kind: .directory, executable: false))
        }
      }
    }
    return result
  }

  package func matchesRetainedPaths(_ root: URL) throws -> Bool {
    let expected = try entries()
    var remaining = Set(expected.keys.filter { $0 != Data(".".utf8) })
    func exact(_ directory: DirectoryHandle, prefix: String) throws -> Bool {
      for name in try directory.names() {
        let path = prefix + name
        guard remaining.remove(Data(path.utf8)) != nil else { return false }
        if expected[Data(path.utf8)]?.kind == .directory,
          try !exact(directory.child(name), prefix: path + "/")
        {
          return false
        }
      }
      return true
    }
    return try exact(DirectoryHandle(at: root), prefix: "") && remaining.isEmpty
  }

  package func closureDigest(snapshotRoots: [String: URL]) throws -> String {
    var records: [(String, Data)] = []
    for (id, resource) in resources.sorted(by: { $0.key < $1.key }) {
      guard let root = snapshotRoots[id] else {
        throw invalid(resource.path, "missing prepared Git input")
      }
      records.append((id, try ResolvedLedgerCodec.bytes(resource)))
      for entry in resource.support where entry.kind == .file {
        let file = try PathSafety.resolvedChild(base: root, subpath: entry.path)
        let input = try TargetPrecondition.readingFile(file, maximumFileBytes: entry.byteCount)
        guard let bytes = input.bytes else {
          throw invalid(entry.path, "missing locked Git support")
        }
        records.append((id + "/" + entry.path, Data(FileHash.sha256Hex(data: bytes).utf8)))
      }
    }
    return FileHash.hashRecords(records)
  }

  /// Builds only entries owned by the ledger, even when the borrowed tree is a legacy superset.
  package func assemble(from snapshotRoots: [String: URL], at output: URL) throws {
    var owned: [Data: URL] = [:]
    let selected = try entries()
    for (id, resource) in resources.sorted(by: { $0.key < $1.key }) {
      guard let root = snapshotRoots[id] else {
        throw invalid(resource.path, "missing prepared Git input")
      }
      for entry in try LedgerResources.pinEntries(resource) {
        let name = Data(entry.path.utf8)
        let origin = try PathSafety.resolvedChild(base: root, subpath: entry.path)
        if let prior = owned[name], entry.kind == .file, prior != origin,
          try FileSystem.read(at: prior) != FileSystem.read(at: origin)
        {
          throw invalid(entry.path, "conflicting locked Git bytes")
        }
        owned[name] = origin
      }
    }
    try FileSystem.createDirectory(at: output, durable: false)
    let directory = try DirectoryHandle(at: output)
    for (name, entry) in selected.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
      try Task.checkCancellation()
      if entry.path == "." { continue }
      let parts = entry.path.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }
      let parent = try parts.dropLast().reduce(directory) { try $0.child($1) }
      let basename = parts.last!
      switch entry.kind {
      case .directory:
        try parent.makeDirectory(basename, syncParent: false)
      case .symlink:
        guard let link = entry.link else { throw invalid(entry.path, "missing link") }
        try parent.link(basename, destination: link, syncParent: false)
      case .file:
        guard let origin = owned[name],
          let bytes = try TargetPrecondition.readingFile(origin, maximumFileBytes: entry.byteCount)
            .bytes,
          bytes.count == entry.byteCount
        else { throw invalid(entry.path, "locked bytes changed during preparation") }
        try parent.write(
          basename, data: bytes, mode: entry.executable ? 0o755 : 0o644, durable: false)
      }
    }
    for resource in resources.values {
      try verify(resource, in: output, authenticatingSupportFrom: output)
    }
  }
}
