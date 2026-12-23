import AgentsCore
import Foundation
import Synchronization

/// One fixture scope's retained Git objects. Related consumers can share the producer graph.
package final class FakeGitSourceBackend: GitSourceBackend {
  private enum Entry: Sendable {
    case directory
    case file(Data, executable: Bool)
    case link(String)
  }

  private struct Revision: Sendable {
    let parent: String?
    let entries: [Data: Entry]
  }

  private struct Repository: Sendable {
    var head: String
    var defaultBranch: String
    var branches: [String: String] = [:]
    var tags: [String: String] = [:]
    var revisions: [String: Revision] = [:]

    var catalog: SourceCatalog {
      var refs = Dictionary(
        uniqueKeysWithValues: branches.map { ("refs/heads/" + $0.key, $0.value) })
      for (name, commit) in tags { refs["refs/tags/" + name] = commit }
      refs["HEAD"] = branches[defaultBranch]
      return SourceCatalog(tags: tags, references: refs)
    }

    func resolve(_ expression: String) -> String? {
      let base = String(expression.prefix { $0 != "^" && $0 != "~" })
      let suffix = expression.dropFirst(base.count)
      guard let first = resolveRef(base) else { return nil }
      if suffix.isEmpty || suffix == "^{commit}" { return first }
      let distance = suffix == "^" ? 1 : suffix.first == "~" ? Int(suffix.dropFirst()) : nil
      guard let distance, distance >= 0, distance <= revisions.count else { return nil }
      var commit: String? = first
      for _ in 0..<distance { commit = commit.flatMap { revisions[$0]?.parent } }
      return commit
    }

    private func resolveRef(_ ref: String) -> String? {
      if revisions[ref] != nil { return ref }
      if ref == "HEAD" { return branches[defaultBranch] }
      if ref.hasPrefix("refs/heads/") { return branches[String(ref.dropFirst(11))] }
      if ref.hasPrefix("refs/tags/") { return tags[String(ref.dropFirst(10))] }
      let matches = [branches[ref], tags[ref]].compactMap { $0 }
      if matches.count == 1 { return matches.first }
      if matches.isEmpty, ref.utf8.count >= 4,
        ref.utf8.allSatisfy({
          (48...57).contains($0) || (97...102).contains($0)
        })
      {
        let objects = revisions.keys.filter { $0.hasPrefix(ref) }
        return objects.count == 1 ? objects.first : nil
      }
      return nil
    }
  }

  private final class Graph: Sendable {
    let repositories = Mutex<[String: Repository]>([:])
  }

  private let graph: Graph
  private let retained = Mutex<[String: Set<String>]>([:])

  package init(sharingSourcesWith peer: FakeGitSourceBackend? = nil) {
    graph = peer?.graph ?? Graph()
  }

  private static func localKey(_ directory: URL) -> String {
    directory.standardizedFileURL.path
  }

  private static func key(_ source: SourceDeclaration) throws -> String {
    switch source.kind {
    case .local:
      guard source.location.hasPrefix("/") else {
        throw CoreError.invalidState("fixture Git source needs an absolute local path")
      }
      return localKey(URL(fileURLWithPath: source.location))
    case .git:
      if let url = URL(string: source.location), url.isFileURL {
        return localKey(url)
      }
      return source.location
    case .wellKnown:
      throw CoreError.unsupported("fixture Git cannot resolve a well-known source")
    }
  }

  @discardableResult
  package func commit(
    _ directory: URL, branch initialBranch: String = "main", tag: String? = nil
  ) throws -> String {
    let root = directory.standardizedFileURL
    let entries = try Self.freeze(root)
    let key = Self.localKey(root)
    let identifier =
      UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
      + "00000000"
    return graph.repositories.withLock { repositories in
      var repository =
        repositories[key] ?? Repository(head: initialBranch, defaultBranch: initialBranch)
      let parent = repository.branches[repository.head]
      repository.revisions[identifier] = Revision(parent: parent, entries: entries)
      repository.branches[repository.head] = identifier
      if let tag { repository.tags[tag] = identifier }
      repositories[key] = repository
      return identifier
    }
  }

  package func publish(_ directory: URL, as remote: String) {
    graph.repositories.withLock { repositories in
      repositories[remote] = repositories[Self.localKey(directory)]
    }
  }

  package func head(_ directory: URL, ref: String? = nil) throws -> String {
    try repository(Self.localKey(directory)) { repository in
      let reference = ref ?? "refs/heads/" + repository.head
      guard let result = repository.resolve(reference) else {
        throw CoreError.notFound("fixture Git reference " + reference)
      }
      return result
    }
  }

  package func tag(_ name: String, at directory: URL) throws {
    let revision = try head(directory)
    try change(directory) { $0.tags[name] = revision }
  }

  package func selectBranch(_ name: String, at directory: URL, create: Bool = false) throws {
    try change(directory) { repository in
      if create { repository.branches[name] = repository.branches[repository.head] }
      guard repository.branches[name] != nil else {
        throw CoreError.notFound("fixture Git branch " + name)
      }
      repository.head = name
      repository.defaultBranch = name
    }
  }

  package func createBranch(_ name: String, at directory: URL) throws {
    try change(directory) { repository in
      repository.branches[name] = repository.branches[repository.head]
    }
  }

  private func change(_ directory: URL, _ body: (inout Repository) throws -> Void) throws {
    let key = Self.localKey(directory)
    try graph.repositories.withLock { repositories in
      guard repositories[key] != nil else { throw CoreError.notFound("fixture Git repository") }
      try body(&repositories[key]!)
    }
  }

  private func repository<T>(_ key: String, _ body: (Repository) throws -> T) throws -> T {
    let repository = try graph.repositories.withLock { repositories in
      guard let repository = repositories[key] else {
        throw CoreError.notFound("fixture Git repository " + key)
      }
      return repository
    }
    return try body(repository)
  }

  package func isRepository(at directory: URL) throws -> Bool {
    let path = Self.localKey(directory)
    return FileManager.default.fileExists(atPath: path)
      && graph.repositories.withLock { $0[path] != nil }
  }

  package func catalog(for source: SourceDeclaration) throws -> (
    catalog: SourceCatalog, resolve: @Sendable (String) -> String?
  ) {
    let key = try Self.key(source)
    try requireProducer(key)
    return try repository(key) { repository in
      (repository.catalog, { repository.resolve($0) })
    }
  }

  package func resolveCommit(
    _ expression: String, of source: SourceDeclaration, offline: Bool
  ) throws -> String {
    let key = try Self.key(source)
    let result = try repository(key) { repository in
      guard let commit = repository.resolve(expression) else {
        throw CoreError.notFound("fixture Git revision " + expression)
      }
      return commit
    }
    let identity = try source.kind == .local ? "local:" + key : source.transportIdentity()
    try requireAvailable(result, at: key, sourceID: identity, offline: offline)
    return result
  }

  private func requireAvailable(
    _ commit: String, at key: String, sourceID: String, offline: Bool
  ) throws {
    if retained.withLock({ $0[sourceID]?.contains(commit) == true }) { return }
    if key.hasPrefix("/") {
      guard FileManager.default.fileExists(atPath: key) else {
        throw CoreError.notFound("fixture Git objects at " + key)
      }
    } else if offline {
      throw CoreError.notFound("offline fixture Git objects at " + key)
    }
  }

  private func requireProducer(_ key: String) throws {
    if key.hasPrefix("/"), !FileManager.default.fileExists(atPath: key) {
      throw CoreError.notFound("fixture Git producer " + key)
    }
  }

  package func watchRevision(of source: SourceDeclaration, expression: String?) throws -> String {
    try requireProducer(Self.key(source))
    let ref: String
    if let expression {
      ref = expression
    } else if case .branch(let branch) = source.requirement {
      ref = "refs/heads/" + branch
    } else {
      ref = "HEAD"
    }
    return try resolveCommit(ref, of: source, offline: false)
  }

  package func commitCount(
    sourceID: String, location: String, from seen: String, to current: String
  ) throws -> Int {
    try repository(Self.retentionKey(sourceID: sourceID, location: location)) { repository in
      func ancestry(_ head: String) throws -> Set<String> {
        guard repository.revisions[head] != nil else {
          throw CoreError.notFound("fixture Git revision " + head)
        }
        var commits = Set<String>()
        var node: String? = head
        while let revision = node {
          commits.insert(revision)
          node = repository.revisions[revision]?.parent
        }
        return commits
      }
      return try ancestry(current).subtracting(ancestry(seen)).count
    }
  }

  package func retain(
    sourceID: String, location: String, commits: [String], offline: Bool
  ) throws {
    let key = Self.retentionKey(sourceID: sourceID, location: location)
    try repository(key) { repository in
      for commit in commits {
        guard repository.revisions[commit] != nil else {
          throw CoreError.notFound("fixture Git revision " + commit)
        }
        try requireAvailable(commit, at: key, sourceID: sourceID, offline: offline)
      }
    }
    retained.withLock { $0[sourceID, default: []].formUnion(commits) }
  }

  private static func retentionKey(sourceID: String, location: String) -> String {
    if sourceID.hasPrefix("local:") { return String(sourceID.dropFirst(6)) }
    if let url = URL(string: location), url.isFileURL { return localKey(url) }
    return location
  }

  private static func freeze(_ directory: URL) throws -> [Data: Entry] {
    var entries: [Data: Entry] = [:]
    let manager = FileManager.default
    let properties: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]
    func read(_ path: URL, prefix: String) throws {
      for file in try manager.contentsOfDirectory(
        at: path, includingPropertiesForKeys: Array(properties))
      {
        let name = file.lastPathComponent
        if name == ".git" { continue }
        guard name != ".gitattributes" else {
          throw CoreError.unsupported("fixture Git does not interpret committed attributes")
        }
        let relative = prefix + name
        let key = Data(relative.utf8)
        let info = try file.resourceValues(forKeys: properties)
        if info.isSymbolicLink == true {
          entries[key] = .link(try manager.destinationOfSymbolicLink(atPath: file.path))
        } else if info.isDirectory == true {
          let count = entries.count
          try read(file, prefix: relative + "/")
          if entries.count != count { entries[key] = .directory }
        } else if info.isRegularFile == true {
          let mode = try manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
          entries[key] = .file(
            try Data(contentsOf: file), executable: (mode?.intValue ?? 0) & 0o111 != 0)
        } else {
          throw CoreError.unsupported("fixture Git entry type " + relative)
        }
      }
    }
    try read(directory, prefix: "")
    return entries
  }

  package func export(
    _ source: SourceDeclaration, commit: String, selections: [GitSelection], offline: Bool,
    historical: Bool, uncoveredSupport: Set<Data>, into directory: URL
  ) throws -> GitCoverage {
    guard !historical else {
      throw CoreError.unsupported("fixture Git requires ordinary committed content")
    }
    let actual = try resolveCommit(commit, of: source, offline: offline)
    guard actual == commit else {
      throw CoreError.invalidState("fixture Git needs an exact commit")
    }
    let entries = try repository(Self.key(source)) { $0.revisions[commit]!.entries }
    var selected = Set<Data>()
    var expanded = Set<Data>()
    var lookups: [GitSelection: SourceSnapshot.Lookup] = [:]

    func walk(_ path: String, followsLinks: Bool) throws -> (Data, Bool)? {
      var parts = path.split(separator: "/").reversed().map(String.init)
      var resolved: [String] = []
      var links = 0
      while let part = parts.popLast() {
        if part == "." { continue }
        if part == ".." {
          guard !resolved.isEmpty else {
            throw CoreError.unsafePath("fixture Git link escapes tree")
          }
          resolved.removeLast()
          continue
        }
        resolved.append(part)
        let key = Data(resolved.joined(separator: "/").utf8)
        guard let entry = entries[key] else { return nil }
        selected.insert(key)
        switch entry {
        case .directory: break
        case .file:
          guard parts.isEmpty else { return nil }
        case .link(let target):
          guard followsLinks, links < 32, !target.hasPrefix("/"), !target.isEmpty
          else { throw CoreError.unsafePath("fixture Git link at " + path) }
          links += 1
          resolved.removeLast()
          parts += target.split(separator: "/").reversed().map(String.init)
        }
      }
      let key = Data(resolved.joined(separator: "/").utf8)
      if key.isEmpty { return (key, true) }
      if case .directory = entries[key] { return (key, true) }
      return (key, false)
    }

    func expand(_ root: Data) throws {
      guard expanded.insert(root).inserted else { return }
      let prefix = root.isEmpty ? root : root + Data([47])
      for (path, entry) in entries where path.starts(with: prefix) {
        try Task.checkCancellation()
        selected.insert(path)
        if case .link = entry,
          let (target, isDirectory) = try walk(
            String(decoding: path, as: UTF8.self), followsLinks: true),
          isDirectory
        {
          try expand(target)
        }
      }
    }

    for selection in selections {
      let path = try PathSafety.sanitizeSubpath(selection.path)
      guard let (resolved, isDirectory) = try walk(path, followsLinks: selection.followsLinks)
      else {
        if selection.optional {
          lookups[selection] = .spellingMiss
          continue
        }
        throw CoreError.invalidState("Git commit \(commit) at \(path): missing locked path")
      }
      if selection.recursive && isDirectory { try expand(resolved) }
      if selection.optional { lookups[selection] = .available }
    }
    let manager = FileManager.default
    var links = Set<Data>()
    for path in selected.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
      let file = try PathSafety.resolvedChild(
        base: directory, subpath: String(decoding: path, as: UTF8.self))
      switch entries[path]! {
      case .directory:
        try manager.createDirectory(at: file, withIntermediateDirectories: false)
      case .file(let data, let executable):
        try data.write(to: file)
        if executable {
          try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
      case .link(let target):
        try manager.createSymbolicLink(atPath: file.path, withDestinationPath: target)
        links.insert(path)
      }
    }
    return GitCoverage(entries: selected, links: links, optionalSelections: lookups)
  }
}
