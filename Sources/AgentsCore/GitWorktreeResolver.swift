import Foundation

/// A verified primary checkout and the checkout whose index governs local writes.
public struct GitWorktreeResolver: Sendable {
  public struct Remote: Equatable, Sendable {
    public let name: String
    public let identity: String
  }

  public let checkoutRoot: URL
  public let primaryRoot: URL
  public let remotes: [Remote]

  public init(checkoutRoot: URL) throws {
    let directory = try DirectoryHandle(at: checkoutRoot.resolvingSymlinksInPath())
    let root = try Self.canonical(directory)
    guard let marker = try directory.info(".git") else { throw Self.invalid }
    let primary: URL
    let admin: URL
    switch marker.st_mode & S_IFMT {
    case S_IFDIR:
      primary = root
      admin = root.appendingPathComponent(".git")
    case S_IFREG:
      let link = try Self.line(".git", in: directory)
      guard link.hasPrefix("gitdir: ") else { throw Self.invalid }
      let metadata = try Self.directory(String(link.dropFirst(8)), relativeTo: root)
      admin = try Self.canonical(metadata)
      let common = try Self.directory(Self.line("commondir", in: metadata), relativeTo: admin)
      let shared = try Self.canonical(common)
      guard shared.lastPathComponent == ".git",
        admin.deletingLastPathComponent().path.utf8.elementsEqual(
          shared.appendingPathComponent("worktrees").path.utf8)
      else { throw Self.invalid }
      let backlink = try Self.line("gitdir", in: metadata)
      guard backlink.hasSuffix("/.git") else { throw Self.invalid }
      let owner = try Self.directory(String(backlink.dropLast(5)), relativeTo: admin)
      guard try owner.objectIdentity == directory.objectIdentity,
        let current = try owner.info(".git"), DirectoryHandle.sameGeneration(marker, current)
      else { throw Self.invalid }
      primary = shared.deletingLastPathComponent()
    default: throw Self.invalid
    }
    let shared = primary.appendingPathComponent(".git")
    try Self.verify(root, admin: admin, shared: shared)
    if root.path != primary.path { try Self.verify(primary, admin: shared, shared: shared) }
    self.checkoutRoot = root
    primaryRoot = primary
    remotes = try Self.readRemotes(root)
  }

  private static func canonical(_ directory: DirectoryHandle) throws -> URL {
    guard let path = PathSafety.realPath(directory.url.path) else { throw invalid }
    let url = URL(fileURLWithPath: path, isDirectory: true)
    guard try DirectoryHandle(at: url).objectIdentity == directory.objectIdentity else {
      throw invalid
    }
    return url
  }

  private static var invalid: CoreError {
    .unsafePath("Cannot verify a non-bare Git checkout and reciprocal worktree metadata.")
  }

  private static func line(_ name: String, in directory: DirectoryHandle) throws -> String {
    guard
      case .regular(_, _, let bytes) = try directory.observeRegularFile(name, maximumBytes: 16_384),
      var value = String(data: bytes, encoding: .utf8)
    else { throw Self.invalid }
    if value.last?.isNewline == true { value.removeLast() }
    guard !value.isEmpty, !value.contains(where: \.isNewline), !value.utf8.contains(0) else {
      throw Self.invalid
    }
    return value
  }

  private static func directory(_ path: String, relativeTo base: URL) throws -> DirectoryHandle {
    guard !path.isEmpty else { throw Self.invalid }
    var current = try DirectoryHandle(at: path.hasPrefix("/") ? URL(fileURLWithPath: "/") : base)
    for part in path.utf8.split(separator: 47) {
      let name = String(decoding: part, as: UTF8.self)
      if name == "." { continue }
      current =
        try name == ".."
        ? DirectoryHandle(at: current.url.deletingLastPathComponent()) : current.child(name)
    }
    return current
  }

  private static func git(_ args: [String], in root: URL, allowingMissing: Bool = false) throws
    -> String?
  {
    let result = try ProcessRunner.isolatedGit(
      ["-c", "core.fsmonitor=false", "--no-optional-locks", "--literal-pathspecs"] + args, in: root)
    if allowingMissing && result.exitCode == 1 { return nil }
    guard result.exitCode == 0, result.validUTF8 else { throw Self.invalid }
    return result.stdout
  }

  private static func verify(_ root: URL, admin: URL, shared: URL) throws {
    let values = try git(
      [
        "rev-parse", "--path-format=absolute", "--show-toplevel",
        "--absolute-git-dir", "--git-common-dir", "--is-bare-repository",
      ], in: root)
    let expected = [root.path, admin.path, shared.path, "false", ""].joined(separator: "\n")
    guard values?.utf8.elementsEqual(expected.utf8) == true else { throw Self.invalid }
  }

  private static func readRemotes(_ root: URL) throws -> [Remote] {
    guard
      let rows = try git(
        ["config", "--null", "--get-regexp", "^remote\\..*\\.url$"],
        in: root, allowingMissing: true)
    else { return [] }
    var remotes: [Remote] = []
    for row in rows.split(separator: "\0") {
      let pair = row.split(separator: "\n", maxSplits: 1)
      guard pair.count == 2 else { continue }
      var url = String(pair[1])
      if !url.contains("://"), let colon = url.firstIndex(of: ":"), !url[..<colon].contains("/") {
        url = "ssh://" + url[..<colon] + "/" + url[url.index(after: colon)...]
      }
      guard url.contains("://"), let parts = URLComponents(string: url),
        ["ssh", "https", "http", "git"].contains(parts.scheme?.lowercased() ?? ""),
        let identity = try? SourceDeclaration(kind: .git, location: url).transportIdentity(),
        identity.split(separator: "/").count >= 3
      else { continue }
      remotes.append(Remote(name: String(pair[0].dropFirst(7).dropLast(4)), identity: identity))
    }
    return remotes.sorted { ($0.name, $0.identity) < ($1.name, $1.identity) }
  }

  package func ignored(_ path: String) throws -> Bool {
    let output = try ProcessRunner.isolatedGit(
      ["-c", "core.fsmonitor=false", "check-ignore", "-q", "--", path], in: checkoutRoot)
    guard [0, 1].contains(output.exitCode) else { throw Self.invalid }
    return output.exitCode == 0
  }

  public func isTracked(_ relativePath: String) throws -> Bool {
    try Self.tracked(relativePath, in: checkoutRoot)
  }

  private static func tracked(_ path: String, in root: URL) throws -> Bool {
    guard !path.isEmpty, !path.utf8.contains(0),
      path.utf8.split(separator: 47, omittingEmptySubsequences: false).allSatisfy({
        !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8)
      })
    else { throw CoreError.unsafePath("Expected a checkout-relative target.") }
    return try git(["ls-files", "--error-unmatch", "--", path], in: root, allowingMissing: true)
      != nil
  }

  /// Resolve only the parent. A managed skill link belongs to the checkout even
  /// when its referent lives in a cache outside the worktree.
  package func relativeTarget(_ url: URL) throws -> String? {
    let name = url.lastPathComponent
    guard name != ".", name != ".." else { return nil }
    let parent = try PathSafety.resolvedDirectoryBoundary(url.deletingLastPathComponent())
    let target = parent.appendingPathComponent(name)
    let root = try PathSafety.resolvedDirectoryBoundary(checkoutRoot)
    guard target.path != root.path, PathSafety.isContained(target.path, in: root.path) else {
      return nil
    }
    return String(decoding: target.path.utf8.dropFirst(root.path.utf8.count + 1), as: UTF8.self)
  }

  public func requireUntrackedTarget(_ relativePath: String) throws {
    try requireUntrackedTarget(relativePath, ownedSkillLink: false)
  }

  package func requireUntrackedTarget(_ relativePath: String, ownedSkillLink: Bool) throws {
    try Self.requireUntracked(relativePath, in: checkoutRoot, ownedSkillLink: ownedSkillLink)
  }

  package func requireUntrackedPrimaryTarget(_ relativePath: String) throws {
    try Self.requireUntracked(relativePath, in: primaryRoot, ownedSkillLink: false)
  }

  private static func requireUntracked(_ relativePath: String, in root: URL, ownedSkillLink: Bool)
    throws
  {
    guard try !tracked(relativePath, in: root) else {
      throw CoreError.unsafePath(
        "Personal overlay cannot write a Git-tracked target: " + relativePath)
    }
    var parent = try DirectoryHandle(at: root)
    let parts = relativePath.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }
    for part in parts.dropLast() {
      guard let child = try parent.directory(part) else { return }
      parent = child
    }
    if !ownedSkillLink, let info = try parent.info(parts.last!), info.st_mode & S_IFMT == S_IFLNK {
      throw CoreError.unsafePath("Personal overlay target is a symbolic link: " + relativePath)
    }
  }

  public func localDeclarationBytes() throws -> Data? {
    let name = StateStore.localDeclarationFileName
    let path = ".agent/" + name
    func state(_ root: URL) throws -> DirectoryHandle? {
      try DirectoryHandle(at: root).directory(".agent")
    }
    if checkoutRoot.path != primaryRoot.path {
      guard try state(checkoutRoot)?.info(name) == nil else {
        throw CoreError.invalidState(
          "Linked worktree overlay conflicts with the primary checkout. Keep " + path
            + " only in the primary checkout.")
      }
      try requireUntrackedTarget(path)
    }
    guard try !Self.tracked(path, in: primaryRoot) else {
      throw CoreError.unsafePath("Git-tracked personal overlay is not trusted: " + path)
    }
    guard let directory = try state(primaryRoot) else { return nil }
    switch try directory.observeRegularFile(
      name, maximumBytes: 2 * 1024 * 1024, requireUnshared: true)
    {
    case .missing: return nil
    case .regular(_, _, let bytes): return bytes
    case .other: throw CoreError.unsafePath("Expected an unshared regular file at " + path)
    }
  }
}

package func claudeLocalSettingsRoot(for project: URL) throws -> URL {
  guard let marker = try DirectoryHandle(at: project).info(".git") else { return project }
  switch marker.st_mode & S_IFMT {
  case S_IFDIR: return project
  case S_IFREG: return try GitWorktreeResolver(checkoutRoot: project).primaryRoot
  default: throw CoreError.unsafePath("Cannot verify Claude local settings checkout.")
  }
}

package func hasExclusiveClaudeLocalOwnership(of project: URL) -> Bool {
  do {
    guard try claudeLocalSettingsRoot(for: project).path.utf8.elementsEqual(project.path.utf8)
    else { return false }
    let root = try DirectoryHandle(at: project)
    guard let git = try root.directory(".git"), let worktrees = try git.directory("worktrees")
    else {
      return true
    }
    return try worktrees.names().isEmpty
  } catch { return false }
}
