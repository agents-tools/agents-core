import Foundation

package struct UnverifiableGitArchive: Error, CustomStringConvertible {
  let revision: String
  let path: String

  package var description: String { "Unverifiable Git archive at \(revision)/\(path)" }
}

/// A Git object's storage coordinates are independent of a worktree's HEAD and configuration.
struct GitObjectDirectory {
  let git: URL
  let objects: URL
  let format: String

  init(repository: URL, source: String? = nil, lock: Int32? = nil) throws {
    func coordinates(_ fields: [String]) throws -> String {
      let args = ["--no-optional-locks", "rev-parse", "--path-format=absolute"] + fields
      let output = try ProcessRunner.isolatedGit(args, in: repository, inheritingLock: lock)
      guard output.exitCode == 0, output.validUTF8, output.stdout.utf8.last == 10 else {
        throw gitFailure(
          args, output, source: source ?? repository.path, operation: .findRepositoryRoot,
          replacingPaths: [repository])
      }
      // Remove only the record terminator. Paths can themselves end in a newline.
      return String(decoding: output.stdout.utf8.dropLast(), as: UTF8.self)
    }
    let combined = try coordinates(["--git-dir", "--git-common-dir", "--show-object-format"])
    var values = combined.utf8.split(separator: 10, omittingEmptySubsequences: false).map {
      String(decoding: $0, as: UTF8.self)
    }
    if values.count > 3, let format = values.last {
      values = try [coordinates(["--git-dir"]), coordinates(["--git-common-dir"]), format]
    }
    guard values.count == 3, values[0].hasPrefix("/"), values[1].hasPrefix("/"),
      ["sha1", "sha256"].contains(values[2])
    else { throw CoreError.invalidState("invalid Git object directory coordinates") }
    git = URL(fileURLWithPath: values[0], isDirectory: true)
    objects = URL(fileURLWithPath: values[1], isDirectory: true).appendingPathComponent("objects")
    format = values[2]
  }

  static func initializeBare(at repository: URL, format: String) throws {
    let manager = FileManager.default
    for path in ["objects/info", "objects/pack", "refs/heads", "refs/tags"] {
      try manager.createDirectory(
        at: repository.appendingPathComponent(path), withIntermediateDirectories: true)
    }
    try Data("ref: refs/heads/unborn\n".utf8).write(to: repository.appendingPathComponent("HEAD"))
    let sha256 = format == "sha256"
    let config = repository.appendingPathComponent("config")
    try Data().write(to: config)
    var contents = "[core]\n\trepositoryformatversion = \(sha256 ? 1 : 0)\n\tbare = true\n"
    var info = stat()
    if lstat(repository.appendingPathComponent("CoNfIg").path, &info) == 0 {
      contents += "\tignorecase = true\n"
    }
    #if os(macOS)
      // Git precomposes command-line paths on volumes with decomposing name lookup.
      let composed = repository.appendingPathComponent(".probe-\u{00fc}")
      try Data().write(to: composed)
      let decomposed = repository.appendingPathComponent(".probe-u\u{0308}")
      let precomposes = lstat(decomposed.path, &info) == 0
      try manager.removeItem(at: composed)
      contents += "\tprecomposeunicode = \(precomposes)\n"
    #endif
    if sha256 { contents += "[extensions]\n\tobjectformat = sha256\n" }
    try Data(contents.utf8).write(to: config)
  }

  func borrow(in workspace: URL, named name: String) throws -> URL {
    let repository = workspace.appendingPathComponent(name, isDirectory: true)
    try Self.initializeBare(at: repository, format: format)
    // Quote the alternate as a Git pathname so its raw bytes occupy one line.
    let quoted = objects.path.utf8.map { byte -> String in
      if byte == 34 || byte == 92 || byte < 32 || byte >= 127 {
        return String(format: "\\%03o", byte)
      }
      return String(UnicodeScalar(byte))
    }.joined()
    try Data(("\"" + quoted + "\"\n").utf8).write(
      to: repository.appendingPathComponent("objects/info/alternates"))
    return repository
  }
}

private func gitFailure(
  _ arguments: [String], _ output: ProcessOutput, source: String,
  operation: GitError.Operation = .extractRevision, replacingPaths: [URL] = []
) -> GitError {
  GitError(
    operation: operation, source: source, stderr: output.stderr, command: ["git"] + arguments,
    exitCode: output.exitCode, replacingPaths: replacingPaths)
}

struct GitTreeArchive {
  typealias Selection = GitSelection
  typealias Coverage = GitCoverage

  private struct Entry {
    let mode: Substring
    let type: Substring
    let oid: String
    let path: Data

    var isDirectory: Bool { mode == "040000" }
    var isLink: Bool { mode == "120000" }
    var isGitlink: Bool { mode == "160000" }
  }

  let repository: URL
  let workspace: URL
  let revision: String
  let source: String
  let lock: Int32?
  var historical = false
  var committedAttributesOnly = false

  struct MissingCommit: Error, CustomStringConvertible {
    let revision: String
    var description: String { "missing Git commit " + revision }
  }

  struct IncompatibleSelections: Error {}

  static var siblingArgumentBudget: Int {
    // The isolated Git environment and fixed arguments fit in the reserved space.
    min(32 * 1024, max(0, sysconf(Int32(_SC_ARG_MAX)) - 16 * 1024))
  }

  private func git(_ args: [String], input: Data? = nil, in directory: URL? = nil) throws -> String
  {
    try Task.checkCancellation()
    let file = workspace.appendingPathComponent("input")
    if let input { try input.write(to: file) }
    let handle = try input.map { _ in try FileHandle(forReadingFrom: file) }
    defer { try? handle?.close() }
    let output = try ProcessRunner.isolatedGit(
      args, in: directory ?? repository, inheritingLock: lock, input: handle)
    guard output.exitCode == 0 else {
      throw gitFailure(args, output, source: source, replacingPaths: [repository, workspace])
    }
    guard output.validUTF8 else {
      throw CoreError.invalidSource("invalid UTF-8 Git data at " + revision)
    }
    return output.stdout
  }

  private func readTree(_ tree: String, recursively: Bool = false) throws -> [Entry] {
    let args = ["ls-tree", "-z"] + (recursively ? ["-r", "-t"] : []) + [tree]
    var bytes = Data()
    let output = try ProcessRunner.isolatedGit(
      args, in: repository, inheritingLock: lock,
      output: { bytes = try $0.readToEnd() ?? Data() })
    guard output.exitCode == 0 else {
      throw gitFailure(args, output, source: source, replacingPaths: [repository, workspace])
    }
    guard bytes.isEmpty || bytes.last == 0 else { throw integrity(".", "invalid tree record") }
    return try bytes.split(separator: 0).map { record in
      guard let tab = record.firstIndex(of: 9) else { throw integrity(".", "invalid tree record") }
      let header = String(decoding: record[..<tab], as: UTF8.self).split(separator: " ")
      guard header.count == 3, SourceCache.isObjectID(String(header[2])) else {
        throw integrity(".", "invalid tree object")
      }
      return Entry(
        mode: header[0], type: header[1], oid: String(header[2]),
        path: Data(record[record.index(after: tab)...]))
    }
  }

  private func integrity(_ path: String, _ message: String) -> CoreError {
    .invalidState("Git commit \(revision) at \(path): \(message)")
  }

  @discardableResult
  private func checkObjects(_ objects: [String: String]) throws -> [String: Int] {
    guard !objects.isEmpty else { return [:] }
    let ids = objects.keys.sorted()
    let output = try git(
      ["cat-file", "--batch-check=%(objectname) %(objecttype) %(objectsize)"],
      input: Data((ids.joined(separator: "\n") + "\n").utf8))
    let records = output.split(separator: "\n")
    guard records.count == ids.count else { throw integrity(".", "invalid Git object evidence") }
    var sizes: [String: Int] = [:]
    for (id, record) in zip(ids, records) {
      if id == revision && record == "\(id) missing" { throw MissingCommit(revision: revision) }
      let fields = record.split(separator: " ", omittingEmptySubsequences: false)
      guard fields.count == 3, fields[0] == id, fields[1] == objects[id]! else {
        if id == revision {
          throw CoreError.invalidState("Git selection is not a commit: " + revision)
        }
        throw integrity(".", "missing or invalid object " + id)
      }
      guard !fields[2].isEmpty, fields[2].utf8.allSatisfy({ (48...57).contains($0) }),
        let size = Int(fields[2])
      else { throw integrity(".", "invalid Git object size " + id) }
      sizes[id] = size
    }
    return sizes
  }

  /// Resolve path components in filesystem order and export the corresponding archive entries.
  /// Optional selections are absent only after a successful lookup in the parent tree.
  func extract(
    _ requested: [Selection], into destination: URL, uncoveredSupport: Set<Data> = [],
    ordinarySiblings: Bool = false,
    observingCoverage: ((Coverage) -> Void)? = nil
  ) throws {
    guard SourceCache.isObjectID(revision) else {
      throw CoreError.invalidState("expected exact Git commit")
    }
    try Task.checkCancellation()
    let root: String
    do {
      root = try git(["rev-parse", "--verify", revision + "^{tree}"])
        .trimmingCharacters(in: .newlines)
      guard SourceCache.isObjectID(root) else { throw integrity(".", "invalid root tree") }
    } catch {
      // Only a missing exact commit allows the caller to consult another object store.
      try checkObjects([revision: "commit"])
      throw error
    }

    let attributesPath = Data(".gitattributes".utf8)
    var hasAttributes = !committedAttributesOnly
    var listings: [String: [Data: Entry]] = [:]
    func listing(_ tree: String) throws -> [Data: Entry] {
      if let cached = listings[tree] { return cached }
      var entries: [Data: Entry] = [:]
      for entry in try readTree(tree) {
        guard entries.updateValue(entry, forKey: entry.path) == nil else {
          throw integrity(".", "ambiguous tree entry")
        }
      }
      if entries[attributesPath] != nil { hasAttributes = true }
      listings[tree] = entries
      return entries
    }
    var found: [Data: Entry] = [:]
    var directories: [Data: String] = [:]
    var pathspecs: [Data: String] = [:]
    var expanded: Set<Data> = []
    var selectedEntries: Set<Data> = []
    var optionalPaths: [Selection: (traversed: Set<Data>, throughLinkEntry: Set<Data>?)] = [:]
    var links: [String: String] = [:]
    var requiredObjects = [revision: "commit"]
    guard root != revision else {
      try checkObjects(requiredObjects)
      throw integrity(".", "commit cannot be its own tree")
    }
    requiredObjects[root] = "tree"
    func select(_ entry: Entry) throws {
      guard ["040000", "100644", "100755", "120000", "160000"].contains(entry.mode),
        let path = String(data: entry.path, encoding: .utf8)
      else { throw integrity(".", "unsupported tree entry") }
      try ledgerPath(path)
      found[entry.path] = entry
      if !entry.isGitlink {
        let type = String(entry.type)
        guard requiredObjects[entry.oid].map({ $0 == type }) ?? true else {
          throw integrity(path, "conflicting tree object type")
        }
        requiredObjects[entry.oid] = type
      }
    }

    func resolve(_ request: Selection, nestedLink: Bool = false) throws {
      enum Step {
        case part(String)
        case finishLink
      }
      func steps(_ path: String) -> [Step] {
        path.utf8.split(separator: 47).reversed().map {
          .part(String(decoding: $0, as: UTF8.self))
        }
      }
      try ledgerPath(request.path)
      var pending = steps(request.path)
      var parents: [(name: String, tree: String)] = []
      var hops = 0
      var activeLinks = 0
      var filePath: String?
      let observingSelection = request.optional && observingCoverage != nil
      var traversed = Set<Data>()
      var throughLinkEntry: Set<Data>?
      while let step = pending.popLast() {
        guard case .part(let name) = step else {
          activeLinks -= 1
          continue
        }
        if let filePath { throw integrity(filePath, "path traverses a non-directory") }
        if name == "." { continue }
        if name == ".." {
          guard !parents.isEmpty else {
            throw CoreError.unsafePath("Git link escapes " + request.path)
          }
          parents.removeLast()
          continue
        }
        let path = (parents.map(\.name) + [name]).joined(separator: "/")
        let key = Data(path.utf8)
        guard let child = try listing(parents.last?.tree ?? root)[Data(name.utf8)] else {
          if ordinarySiblings { throw IncompatibleSelections() }
          if (request.optional && activeLinks == 0) || nestedLink { return }
          throw integrity(request.path, "missing locked path at " + path)
        }
        let entry = Entry(mode: child.mode, type: child.type, oid: child.oid, path: key)
        if ordinarySiblings {
          let eligible =
            pending.isEmpty
            ? entry.type == "blob" && (entry.mode == "100644" || entry.mode == "100755")
            : entry.isDirectory
          guard eligible else { throw IncompatibleSelections() }
        }
        try select(entry)
        if observingSelection { traversed.insert(key) }
        if entry.isLink {
          guard request.followsLinks else {
            throw CoreError.unsafePath("Git input is a link: " + path)
          }
          // Capture the exact requested entry before descending into its link target.
          if observingSelection && pending.isEmpty { throughLinkEntry = traversed }
          hops += 1
          guard hops <= 32 else { throw CoreError.unsafePath("Git link cycle at " + request.path) }
          pathspecs[key] = path
          let link = try links[entry.oid] ?? git(["cat-file", "blob", entry.oid])
          links[entry.oid] = link
          guard !link.isEmpty, !link.hasPrefix("/"), !link.contains("\0") else {
            throw CoreError.unsafePath("invalid Git link at " + path)
          }
          activeLinks += 1
          pending.append(.finishLink)
          if link.utf8.last == 47 { pending.append(.part(".")) }
          pending += steps(link)
          continue
        }
        if entry.isDirectory {
          directories[key] = path
          parents.append((name, entry.oid))
        } else {
          pathspecs[key] = path
          filePath = path
        }
      }
      if observingSelection { optionalPaths[request] = (traversed, throughLinkEntry) }
      guard filePath == nil, request.recursive else { return }
      let prefix = parents.map(\.name).joined(separator: "/")
      let key = Data(prefix.utf8)
      if expanded.contains(where: { $0.isEmpty || $0 == key || key.starts(with: $0 + Data([47])) })
      {
        return
      }
      expanded.insert(key)
      pathspecs[key] = prefix.isEmpty ? "." : prefix
      let descendants = prefix.isEmpty ? Data() : key + Data([47])
      for child in try readTree(parents.last?.tree ?? root, recursively: true) {
        if child.path.split(separator: 47).last?.elementsEqual(attributesPath) == true {
          hasAttributes = true
        }
        let entry = Entry(
          mode: child.mode, type: child.type, oid: child.oid, path: descendants + child.path)
        selectedEntries.insert(entry.path)
        try select(entry)
        let path = String(decoding: entry.path, as: UTF8.self)
        if entry.isDirectory {
          directories[entry.path] = path
        } else if entry.isLink {
          // Nested links are checked even when the request rejects links on its own path.
          try resolve(.init(path: path), nestedLink: true)
        }
      }
    }
    do {
      for request in requested { try resolve(request) }
    } catch let error as IncompatibleSelections {
      throw error
    } catch {
      try checkObjects([revision: "commit"])
      throw error
    }
    let objectSizes = try checkObjects(requiredObjects)
    func coverage(for entries: Set<Data>) -> Coverage {
      Coverage(
        entries: entries, links: Set(found.values.lazy.filter(\.isLink).map(\.path)),
        gitlinks: Set(found.values.lazy.filter(\.isGitlink).map(\.path)),
        omittedDirectories: Set(directories.keys.lazy.filter { !entries.contains($0) }),
        optionalSelections: optionalPaths.mapValues { paths in
          if paths.traversed.isSubset(of: entries) { return .available }
          if paths.throughLinkEntry?.isSubset(of: entries) == true { return .omittedTarget }
          return .spellingMiss
        })
    }
    try FileSystem.createDirectory(at: destination, durable: false)
    guard !pathspecs.isEmpty else {
      try createDirectories(directories.values, in: destination)
      observingCoverage?(coverage(for: Set(directories.keys)))
      return
    }
    let stateful =
      try hasAttributes
      && usesStatefulSubstitution(
        found.values.filter { $0.type == "blob" && !$0.isLink }.sorted {
          $0.path.lexicographicallyPrecedes($1.path)
        },
        sizes: objectSizes, uncoveredSupport: uncoveredSupport)
    let args = ["--literal-pathspecs", "archive", "--format=tar", revision]
    let selection =
      historical || stateful || expanded.contains(Data())
      ? [] : ["--"] + pathspecs.sorted { $0.key.lexicographicallyPrecedes($1.key) }.map(\.value)
    let filtered = workspace.appendingPathComponent("selected.tar")
    var archived = Set<Data>()
    let archiveArguments = args + selection
    let paths = Set(found.keys).union(directories.keys)
    func filter(_ stream: FileHandle) throws {
      archived = try GitTarSelection.copy(from: stream, to: filtered, keeping: paths)
    }
    var archiveRepository = repository
    var output = try ProcessRunner.isolatedGit(
      archiveArguments, in: archiveRepository, inheritingLock: lock, output: filter)
    if output.exitCode != 0, committedAttributesOnly, !selection.isEmpty {
      // Git's pathspec validation may visit trees outside the requested closure. Retry
      // with only verified paths and their committed attributes visible to the archiver.
      archiveRepository = try scopedArchiveRepository(
        root: root, expanded: expanded, entries: found.values,
        attribute: attributesPath, listing: listing)
      output = try ProcessRunner.archiveScopedGitTree(
        archiveArguments, in: archiveRepository, inheritingLock: lock, output: filter)
    }
    guard output.exitCode == 0 else {
      throw gitFailure(
        archiveArguments, output, source: source, replacingPaths: [archiveRepository, workspace])
    }
    try ProcessRunner.unpackGitArchive(filtered, into: destination)
    let structural = directories.filter {
      !archived.contains($0.key) && !selectedEntries.contains($0.key)
    }
    try createDirectories(structural.values, in: destination)
    // Compare spellings reported by the filesystem, including directories implicitly made by tar.
    var expected = Set(archived.union(structural.keys))
    for path in Array(expected) {
      let parts = path.split(separator: 47)
      for count in 1..<parts.count {
        expected.insert(Data(parts.prefix(count).joined(separator: [47])))
      }
    }
    let observed = observingCoverage.map { _ in coverage(for: expected) }
    guard let realRoot = PathSafety.realPath(destination.path) else {
      throw integrity(".", "archive directory disappeared")
    }
    func verify(_ parent: DirectoryHandle, prefix: String) throws {
      for name in try parent.names() {
        let path = prefix + name
        guard expected.remove(Data(path.utf8)) != nil, let info = try parent.info(name) else {
          throw integrity(path, "archive path spelling changed")
        }
        if info.st_mode & S_IFMT == S_IFDIR {
          try verify(parent.child(name, matching: info), prefix: path + "/")
        } else if info.st_mode & S_IFMT == S_IFLNK,
          try !PathSafety.linkStaysInside(parent.url.appendingPathComponent(name), root: realRoot)
        {
          throw CoreError.unsafePath("source symlink escapes committed tree")
        }
      }
    }
    try verify(DirectoryHandle(at: destination), prefix: "")
    if let missing = expected.first {
      throw integrity(String(decoding: missing, as: UTF8.self), "archive path spelling changed")
    }
    if let observed { observingCoverage?(observed) }
  }

  private func scopedArchiveRepository(
    root: String, expanded: Set<Data>, entries: some Sequence<Entry>, attribute: Data,
    listing: (String) throws -> [Data: Entry]
  ) throws -> URL {
    let objects = try GitObjectDirectory(repository: repository, source: source, lock: lock)
    let scoped = try objects.borrow(in: workspace, named: "scoped-archive")
    var children: [Data: [Entry]] = [:]
    for entry in entries {
      let parent = entry.path.lastIndex(of: 47).map { Data(entry.path[..<$0]) } ?? Data()
      children[parent, default: []].append(entry)
    }
    func writeTree(_ tree: String, at path: Data) throws -> String {
      if expanded.contains(path) { return tree }
      var records = Data()
      func append(_ entry: Entry, name: Data, oid: String) {
        records.append(contentsOf: "\(entry.mode) \(entry.type) \(oid)\t".utf8)
        records.append(name)
        records.append(0)
      }
      var selectedAttributes = false
      for entry in children[path, default: []] {
        let start = entry.path.lastIndex(of: 47).map { $0 + 1 } ?? entry.path.startIndex
        let name = Data(entry.path[start...])
        let oid = try entry.isDirectory ? writeTree(entry.oid, at: entry.path) : entry.oid
        append(entry, name: name, oid: oid)
        selectedAttributes = selectedAttributes || name == attribute
      }
      if !selectedAttributes, let entry = try listing(tree)[attribute],
        entry.mode == "100644" || entry.mode == "100755"
      {
        append(entry, name: attribute, oid: entry.oid)
      }
      let oid = try git(["mktree", "-z"], input: records, in: scoped)
        .trimmingCharacters(in: .newlines)
      guard SourceCache.isObjectID(oid) else { throw integrity(".", "invalid scoped tree") }
      return oid
    }
    let scopedRoot = try writeTree(root, at: Data())
    // Replace only the root tree in this private namespace. Git still reads the exact
    // original commit, including its author, dates and tree ID for export-subst.
    let refs = scoped.appendingPathComponent("refs/replace")
    try FileManager.default.createDirectory(at: refs, withIntermediateDirectories: false)
    try Data((scopedRoot + "\n").utf8).write(to: refs.appendingPathComponent(root))
    return scoped
  }

  private func createDirectories(_ directories: some Sequence<String>, in root: URL) throws {
    let base = try DirectoryHandle(at: root)
    for path in directories.sorted() {
      var parent = base
      for part in path.utf8.split(separator: 47) {
        let name = String(decoding: part, as: UTF8.self)
        parent = try parent.directory(name) ?? parent.makeDirectory(name, syncParent: false)
      }
    }
  }

  private func usesStatefulSubstitution(
    _ files: [Entry], sizes: [String: Int], uncoveredSupport: Set<Data>
  ) throws -> Bool {
    guard !files.isEmpty else { return false }
    let input = Data(files.flatMap { Array($0.path) + [0] })
    let output = try git(
      ["check-attr", "--source=" + revision, "-z", "--stdin", "export-subst"], input: input)
    let fields = output.utf8.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    guard fields.count == files.count * 3 else {
      throw integrity(".", "invalid archive attributes")
    }
    let substitutions = files.enumerated().compactMap { index, file in
      fields[index * 3 + 2] == "set" ? file : nil
    }
    var stateful = false
    for file in substitutions {
      let path = String(decoding: file.path, as: UTF8.self)
      guard let bytes = sizes[file.oid], bytes <= LedgerLimits.standard.resourceBytes else {
        throw UnverifiableGitArchive(revision: revision, path: path)
      }
      let args = ["cat-file", "blob", file.oid]
      var blob = Data()
      let result = try ProcessRunner.isolatedGit(args, in: repository, inheritingLock: lock) {
        stream in
        while let chunk = try stream.read(upToCount: 65_536), !chunk.isEmpty {
          guard chunk.count <= bytes - blob.count else {
            throw integrity(path, "archive blob grew during inspection")
          }
          blob.append(chunk)
        }
      }
      guard result.exitCode == 0, blob.count == bytes else {
        throw gitFailure(args, result, source: source, replacingPaths: [repository, workspace])
      }
      let marker = Data("$Format:".utf8)
      var start = blob.startIndex
      while let prefix = blob.range(of: marker, in: start..<blob.endIndex),
        let end = blob[prefix.upperBound...].firstIndex(of: 36)
      {
        start = end + 1
        let (reproducible, describe, unstable) = Self.substitution(blob[prefix.upperBound..<end])
        stateful = stateful || describe
        if (unstable && !historical)
          || (!reproducible && uncoveredSupport.contains(file.path))
        {
          throw UnverifiableGitArchive(revision: revision, path: path)
        }
      }
    }
    return stateful
  }

  private static func substitution(_ format: Data.SubSequence) -> (Bool, Bool, Bool) {
    var tokens = format[...]
    var reproducible = true
    var describe = false
    var unstable = false
    while let marker = tokens.firstIndex(of: 37) {
      tokens = tokens[(marker + 1)...]
      if tokens.first == 37 {
        tokens = tokens.dropFirst()
        continue
      }
      if let modifier = tokens.first, [32, 43, 45].contains(modifier) {
        tokens = tokens.dropFirst()
        if tokens.first == 37 { continue }
      }
      guard let token = tokens.popFirst() else { return (false, describe, unstable) }
      switch token {
      case 110, 72, 84, 80, 115, 102, 98, 66, 101:
        // %n %H %T %P %s %f %b %B %e
        break
      case 120:  // %xHH
        let hex = tokens.prefix(2)
        let valid =
          hex.count == 2
          && hex.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
          }
        if valid { tokens = tokens.dropFirst(2) }
        reproducible = reproducible && valid
      case 97, 99:  // %a and %c fields without mailmap or relative time
        let field = tokens.first
        unstable = unstable || field == 114 || field == 104
        let immutable = field.map { "netiIDs".utf8.contains($0) } ?? false
        if immutable { tokens = tokens.dropFirst() }
        reproducible = reproducible && immutable
      default:
        if token == 40, tokens.starts(with: "describe".utf8) {
          let suffix = tokens.dropFirst("describe".utf8.count).first
          describe = describe || suffix == 58 || suffix == 41
        }
        unstable = unstable || [104, 116, 112].contains(token)
        reproducible = false
      }
    }
    return (reproducible, describe, unstable)
  }
}
