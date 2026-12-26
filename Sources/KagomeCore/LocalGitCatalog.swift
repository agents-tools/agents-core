import Foundation

/// Ref selection uses the producer's transport advertisement while object reads borrow its store.
struct LocalGitCatalog {
  let catalog: SourceCatalog
  let advertisement: String
  private let advertisedObjects: Set<String>
  let repository: URL

  init(source: URL, workspace: URL, spending: (Int) throws -> Void) throws {
    let objectDirectory = try GitObjectDirectory(repository: source)
    func head() throws -> String? {
      let output = try ProcessRunner.isolatedGit(
        ["--git-dir=" + objectDirectory.git.path, "rev-parse", "--quiet", "--verify", "HEAD"],
        in: source)
      return output.exitCode == 0 ? output.stdout.trimmingCharacters(in: .newlines) : nil
    }
    let before = try head()
    advertisement = try Self.advertise(source, in: workspace)
    let lines = advertisement.split(separator: "\n")
    var advertised: [String: String] = [:]
    var headRef: String?
    for line in lines {
      try spending(1)
      let fields = line.split(separator: "\t", maxSplits: 1)
      guard fields.count == 2 else {
        throw CoreError.invalidSource("invalid local Git advertisement")
      }
      let name = String(fields[1])
      if fields[0].hasPrefix("ref: ") {
        if name == "HEAD" { headRef = String(fields[0].dropFirst(5)) }
      } else if SourceCache.isObjectID(String(fields[0])) {
        advertised[name] = String(fields[0])
      } else {
        throw CoreError.invalidSource("invalid advertised local object")
      }
    }
    guard try before == head(), advertised["HEAD"].map({ $0 == before }) ?? true else {
      throw CoreError.invalidState("Git HEAD changed during source resolution: " + source.path)
    }
    advertisedObjects = Set(advertised.values)
    repository = try objectDirectory.borrow(in: workspace, named: "catalog-" + UUID().uuidString)
    let refs = advertised.filter { $0.key.hasPrefix("refs/") && !$0.key.hasSuffix("^{}") }
    var packed = Data("# pack-refs with: sorted\n".utf8)
    // A packed namespace preserves case-distinct names even on case-insensitive volumes.
    for (ref, oid) in refs.sorted(by: { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }) {
      guard Self.validRef(ref) else {
        throw CoreError.invalidSource("invalid advertised Git ref")
      }
      packed.append(contentsOf: "\(oid) \(ref)\n".utf8)
      if let peeled = advertised[ref + "^{}"] {
        packed.append(contentsOf: "^\(peeled)\n".utf8)
      }
    }
    if !refs.isEmpty {
      try packed.write(to: repository.appendingPathComponent("packed-refs"))
    }
    if let oid = advertised["HEAD"] {
      let head =
        headRef.flatMap { refs[$0] == oid ? "ref: " + $0 : nil } ?? oid
      try Data((head + "\n").utf8).write(to: repository.appendingPathComponent("HEAD"))
    }
    var tags: [String: String] = [:]
    for ref in refs.keys where ref.hasPrefix("refs/tags/") {
      let object = advertised[ref + "^{}"] ?? refs[ref]!
      tags[String(ref.dropFirst(10))] = object
      advertised[ref] = object
    }
    catalog = SourceCatalog(tags: tags, references: advertised)
  }

  private static func validRef(_ ref: String) -> Bool {
    let forbidden = "~^:?*[\\".utf8
    let bytes = ref.utf8
    return bytes.starts(with: "refs/".utf8) && bytes.last != 46
      && bytes.allSatisfy { $0 > 32 && $0 != 127 && !forbidden.contains($0) }
      && !zip(bytes, bytes.dropFirst()).contains {
        ($0 == 46 && $1 == 46) || ($0 == 64 && $1 == 123)
      }
      && bytes.split(separator: 47, omittingEmptySubsequences: false).allSatisfy {
        !$0.isEmpty && $0.first != 46 && !$0.suffix(5).elementsEqual(".lock".utf8)
      }
  }

  private static func run(
    _ arguments: [String], in directory: URL, localTransport: Bool = false
  ) throws {
    let output = try ProcessRunner.isolatedGit(
      arguments, in: directory, localTransport: localTransport)
    guard output.exitCode == 0 else {
      throw GitError(
        operation: .listReferences, source: "local Git catalog", stderr: output.stderr,
        command: ["git"] + arguments, exitCode: output.exitCode, replacingPaths: [directory])
    }
  }

  /// Expressions outside the advertised ref grammar can use only objects delivered by transport.
  func transportRevision(
    _ expression: String, source: URL, workspace: URL, spending: (Int) throws -> Void
  ) throws -> String? {
    func verifyAdvertisement() throws {
      guard try Self.advertise(source, in: workspace) == advertisement else {
        throw CoreError.invalidState("Git references changed during source resolution")
      }
    }
    try verifyAdvertisement()
    let clone = workspace.appendingPathComponent("transport-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: clone) }
    try Self.run(
      [
        "-c", "maintenance.auto=false", "-c", "gc.auto=0",
        "clone", "--mirror", "--no-local", "--template=", "--", source.path, clone.path,
      ],
      in: workspace, localTransport: true)
    let transported = try Self.advertise(clone, in: workspace).split(separator: "\n")
    try spending(transported.count)
    try verifyAdvertisement()
    // The clone must have received the frozen objects even if a producer ref changed
    // during transport and then changed back.
    func objectRecords(_ lines: [Substring]) -> Set<Substring> {
      Set(lines.filter { !$0.hasPrefix("ref: ") })
    }
    guard objectRecords(transported) == objectRecords(advertisement.split(separator: "\n")) else {
      throw CoreError.invalidState("Git references changed during source resolution")
    }
    return try Self.revision(expression, in: clone)
  }

  static func advertise(_ source: URL, in workspace: URL) throws -> String {
    let arguments = ["--no-optional-locks", "ls-remote", "--symref", "--", source.path]
    let output = try ProcessRunner.isolatedGit(arguments, in: workspace, localTransport: true)
    guard output.exitCode == 0, output.validUTF8 else {
      throw GitError(
        operation: .listRemoteReferences, source: source.path, stderr: output.stderr,
        command: ["git"] + arguments, exitCode: output.exitCode)
    }
    return output.stdout
  }

  /// Git can interpret reflogs, abbreviated IDs, message searches and other expressions using
  /// objects outside the advertised namespace. Only ref-rooted ancestry is provable here.
  func resolvesInAdvertisement(_ expression: String) -> Bool {
    let base = String(expression.prefix { $0 != "^" && $0 != "~" })
    let suffix = String(expression.dropFirst(base.count))
    guard
      base == "HEAD"
        || (!base.isEmpty && !base.contains("@{") && !base.contains(":")
          && !base.hasPrefix("-") && !SourceCache.isObjectID(base)),
      suffix.range(of: #"^(?:(?:[~^][0-9]*|\^\{(?:commit)?\}))*$"#, options: .regularExpression)
        != nil
    else { return false }
    return [base, "refs/" + base, "refs/tags/" + base, "refs/heads/" + base].contains {
      catalog.references[$0] != nil
    }
  }

  func admittedCommit(_ object: String) throws -> String? {
    guard let commit = try revision(object) else { return nil }
    if advertisedObjects.contains(object) { return commit }
    guard object == commit else { return nil }
    let refs = try ProcessRunner.isolatedGit(
      ["for-each-ref", "--contains=" + commit, "--count=1", "--format=%(objectname)"],
      in: repository)
    guard refs.exitCode == 0, refs.validUTF8 else {
      throw CoreError.invalidState("cannot verify Git commit reachability: " + object)
    }
    if !refs.stdout.isEmpty { return commit }
    if let head = catalog.references["HEAD"] {
      let ancestor = try ProcessRunner.isolatedGit(
        ["merge-base", "--is-ancestor", commit, head], in: repository)
      if ancestor.exitCode == 0 { return commit }
      guard ancestor.exitCode == 1 else {
        throw CoreError.invalidState("cannot verify Git ancestry from HEAD: " + object)
      }
    }
    return nil
  }

  /// A peeled tag can still name a tree or blob. Batch type checks for newly selected IDs.
  func validateCommits(_ ids: Set<String>, in workspace: URL) throws {
    guard !ids.isEmpty else { return }
    let file = workspace.appendingPathComponent("selected-commits")
    let ordered = ids.sorted()
    try Data((ordered.joined(separator: "\n") + "\n").utf8).write(to: file)
    let input = try FileHandle(forReadingFrom: file)
    defer { try? input.close() }
    let args = ["cat-file", "--batch-check=%(objectname) %(objecttype)"]
    let output = try ProcessRunner.isolatedGit(args, in: repository, input: input)
    let records = output.stdout.split(separator: "\n")
    guard output.exitCode == 0, output.validUTF8, records.count == ids.count else {
      throw CoreError.invalidState("cannot verify selected Git commits")
    }
    for (id, record) in zip(ordered, records) where record != "\(id) commit" {
      throw CoreError.invalidState("Git selection is not a commit: " + id)
    }
  }

  func revision(_ expression: String) throws -> String? {
    try Self.revision(expression, in: repository)
  }

  static func revision(_ expression: String, in repository: URL) throws -> String? {
    let args = [
      "rev-parse", "--quiet", "--verify", "--end-of-options", expression + "^{commit}",
    ]
    let output = try ProcessRunner.isolatedGit(args, in: repository)
    if output.exitCode == 1 { return nil }
    guard output.exitCode == 0, output.validUTF8,
      SourceCache.isObjectID(output.stdout.trimmingCharacters(in: .newlines))
    else {
      throw GitError(
        operation: .resolveRevision(revision: expression), source: repository.path,
        stderr: output.stderr, command: ["git"] + args, exitCode: output.exitCode)
    }
    return output.stdout.trimmingCharacters(in: .newlines)
  }
}
