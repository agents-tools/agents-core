import Foundation
import Synchronization

/// Settings edits use the native file's coordination and journal. Vendor commands run separately.
package enum HostPluginConfigurationRoute {
  case codex, antigravityProject, cursorProject

  package static let antigravityLocalPluginsPath =
    ".agents/" + NativeTargetRoute.antigravityLocalPluginsDirectory

  package struct AntigravityBundleCopy: Sendable {
    package let id: String
    package let source: URL
    package let hash: String
    package let executableFlags: [String: Bool]

    package init(id: String, source: URL, hash: String, executableFlags: [String: Bool]) {
      self.id = id
      self.source = source
      self.hash = hash
      self.executableFlags = executableFlags
    }
  }

  package struct AntigravityBundleRemoval: Sendable {
    package let id: String
    package let source: URL

    package init(id: String, source: URL) {
      self.id = id
      self.source = source
    }

    package func evidence(at destination: URL, store: StateStore) throws
      -> (bundle: TargetPrecondition, source: TargetPrecondition?)
    {
      try HostPluginConfigurationRoute.antigravityProject.requireProjectAuthority(
        destination, store: store)
      try HostPluginConfigurationRoute.validateAntigravityBundleSpelling(id: id, at: destination)
      try HostPluginConfigurationRoute.validateAntigravityBundleOverlap(
        source: source, project: store.environment.projectDirectory, destination: destination)
      let bundle = try TargetPrecondition(destination)
      guard bundle.exists else { return (bundle, nil) }

      let sourceEvidence = try TargetPrecondition(source)
      guard bundle.snapshot?.identity.isDirectory == true,
        try HostPluginConfigurationRoute.antigravityBundleHasManagedModes(at: destination),
        try HostPluginBundleTree.measure(DirectoryHandle(at: destination)).digest
          == HostPluginBundleTree.canonicalDigest(at: source)
      else {
        throw CoreError.unsupported(
          "The local Antigravity bundle is not an unchanged managed copy of the external source.")
      }
      try PathSafety.validateCopyLinks(destination)
      try bundle.validate()
      try sourceEvidence.validate()
      return (bundle, sourceEvidence)
    }
  }

  private static func antigravityBundleRoute(id: String) throws -> NativeTargetRoute {
    try .named(.antigravityLocalPlugin, scope: .project, name: id)
  }

  package static func plannedAntigravityBundleURL(id: String, store: StateStore) throws -> URL {
    try store.nativeTarget(for: antigravityBundleRoute(id: id)).url
  }

  package static func validateAntigravityBundleSpelling(id: String, at url: URL) throws {
    let parent = try DirectoryAccessEvidence.captureOpening(at: url.deletingLastPathComponent())
    guard let directory = parent.handle, try directory.info(id) != nil else { return }
    guard try directory.names().contains(where: { $0.utf8.elementsEqual(id.utf8) }) else {
      throw CoreError.unsupported(
        "Antigravity plugin ID '\(id)' aliases an existing local bundle with a different spelling.")
    }
  }

  package static func validateAntigravityBundleOverlap(
    source: URL, project: URL, destination: URL
  ) throws {
    guard let sourcePath = PathSafety.realPath(source.path),
      let projectPath = PathSafety.realPath(project.path)
    else { throw CoreError.notFound("Antigravity project or plugin bundle") }
    let target = PathSafety.realPath(destination.path) ?? destination.path
    guard !PathSafety.isContained(projectPath, in: sourcePath),
      !PathSafety.isContained(target, in: sourcePath),
      !PathSafety.isContained(sourcePath, in: target)
    else {
      throw CoreError.unsupported(
        "The external Antigravity bundle overlaps the project or its local copy destination.")
    }
  }

  package static func antigravityBundleHasManagedModes(at url: URL) throws -> Bool {
    func matches(_ entry: stat, named name: String, in parent: DirectoryHandle) throws -> Bool {
      switch entry.st_mode & S_IFMT {
      case S_IFREG: return [0o444, 0o555].contains(entry.st_mode & 0o7777)
      case S_IFLNK: return true
      case S_IFDIR:
        guard entry.st_mode & 0o7777 == 0o755 else { return false }
        let directory = try parent.child(name, matching: entry)
        for name in try directory.names() where !BundleTreeFilter.metadata(name) {
          guard let child = try directory.info(name) else { throw CoreError.notFound(name) }
          guard try matches(child, named: name, in: directory) else { return false }
        }
        return true
      default: throw CoreError.invalidState("unsupported Antigravity bundle entry: " + name)
      }
    }

    let parent = try DirectoryHandle(at: url.deletingLastPathComponent())
    let name = url.lastPathComponent
    guard let root = try parent.info(name), root.st_mode & S_IFMT == S_IFDIR else {
      throw CoreError.unsafePath("The local Antigravity bundle destination is not a directory.")
    }
    return try matches(root, named: name, in: parent)
  }

  private final class CommandDescriptors: Sendable {
    let values: Mutex<[Int32]>
    init(_ descriptors: [Int32]) { values = Mutex(descriptors) }
  }

  @TaskLocal private static var commandDescriptors: CommandDescriptors?

  /// Borrow the descriptors during spawn, including when a runner delegates work to a child task.
  package static func withCodexCommandDescriptors<Result>(
    _ body: ([Int32]) throws -> Result
  ) rethrows -> Result {
    guard let commandDescriptors else { return try body([]) }
    return try commandDescriptors.values.withLock { try body($0) }
  }

  private func route(_ scope: InstallScope) -> NativeTargetRoute {
    switch self {
    case .codex: return scope == .user ? .codexMCPUser : .codexMCPProject
    case .antigravityProject: return .antigravityPluginsProject
    case .cursorProject: return .cursorSettingsProject
    }
  }

  private func requireScope(_ store: StateStore) throws {
    let route = route(store.scope)
    guard route.permits(store.scope) else {
      throw CoreError.unsupported("Plugin settings route requires project scope.")
    }
    guard store.scope == .project else { return }
    let file = try route.physicalDirectory(store.environment).appendingPathComponent(route.basename)
    try requireProjectAuthority(file, store: store)
  }

  private func requireProjectAuthority(_ file: URL, store: StateStore) throws {
    guard store.scope == .project else { return }
    let project = store.environment.projectDirectory.resolvingSymlinksInPath()
    guard PathSafety.isContained(file, in: project),
      try NativeTargetRoute.userRoute(at: file, environment: store.environment) == nil
    else {
      throw CoreError.unsupported(
        "The project plugin settings resolve outside project authority. Use user scope for user settings."
      )
    }
  }

  private func checkedTarget(
    _ store: StateStore, forMutation: Bool, expected: URL? = nil
  ) throws -> MaterializationTarget {
    try requireScope(store)
    let target = try store.nativeTarget(for: route(store.scope))
    try requireProjectAuthority(target.url, store: store)
    if let expected, !expected.path.utf8.elementsEqual(target.url.path.utf8) {
      throw CoreError.invalidState(
        "Codex settings location changed while acquiring the host command lock")
    }
    if self == .codex, try store.hasMaterializationReceipt(for: target) {
      do {
        let live = try TargetPrecondition(target.url)
        guard live.exists, try store.materializationReceipt(for: target) != nil else {
          throw CoreError.invalidState("private settings or their receipt are missing")
        }
        try live.validate()
      } catch {
        throw CoreError.unsupported(
          "A private MCP materialization receipt for \(store.scope.rawValue)-scope Codex settings no longer matches the live file. Reconcile the managed MCP settings and receipt before retrying host plugin sync."
        )
      }
      if forMutation {
        throw CoreError.unsupported(
          "Codex settings contain a private MCP materialization. Reconcile it before syncing host plugins."
        )
      }
    }
    return target
  }

  package func validateScope(store: StateStore) throws {
    try requireScope(store)
  }

  package func checkReceipt(store: StateStore, forMutation: Bool) throws {
    try store.withReadLock(footprint: [route(store.scope)]) {
      try checkAdmittedReceipt(store: store, forMutation: forMutation)
    }
  }

  package func checkAdmittedReceipt(store: StateStore, forMutation: Bool) throws {
    _ = try checkedTarget(store, forMutation: forMutation)
  }

  /// Keep the same physical lock as a settings transaction through vendor readback.
  package static func withClaudeLocalCommandLock<Result>(
    store: StateStore, _ command: () async throws -> Result
  ) async throws -> Result {
    guard store.scope == .project, !TransactionLockContext.isHeld else {
      throw CoreError.invalidState("Claude local commands require an unlocked project scope")
    }
    let route = NativeTargetRoute.claudeSettingsLocal
    let resource = try SharedResource(store: store, route: route, create: true)
    guard let metadata = resource.metadata else {
      throw CoreError.invalidState("Missing Claude settings coordination directory")
    }
    try metadata.ensurePrivateFile("lock")
    let url = metadata.url.appendingPathComponent("lock")
    let lock: FileLock.CoordinationDescriptor
    while true {
      try Task.checkCancellation()
      do {
        lock = try FileLock.acquireCoordinationDescriptor(at: url, writable: true) { _ in
          throw CoordinationReadmission.required
        }
        break
      } catch CoordinationReadmission.required {
        try await Task.sleep(for: .milliseconds(20))
      }
    }
    defer { try? lock.finish() }
    try resource.bindLock(lock.descriptor)
    try resource.inspect(journal: nil, scope: "")
    guard try route.physicalDirectory(store.environment).path == resource.parent.url.path else {
      throw CoreError.unsafePath("Claude local settings root changed")
    }
    let descriptors = CommandDescriptors([lock.descriptor])
    defer { descriptors.values.withLock { $0.removeAll() } }
    try Task.checkCancellation()
    return try await $commandDescriptors.withValue(descriptors) {
      try await command()
    }
  }

  package static func withCodexCommandLocks<Result>(
    stores: [StateStore], _ command: () async throws -> Result
  ) async throws -> Result {
    guard !TransactionLockContext.isHeld else {
      throw CoreError.invalidState("host commands require an unlocked StateStore")
    }
    let settings = try stores.map { store in
      try Self.codex.requireScope(store)
      let route = Self.codex.route(store.scope)
      return (
        store, route,
        try route.physicalDirectory(store.environment).appendingPathComponent(route.basename)
      )
    }
    let targets = Set(settings.map { $0.2 }).sorted {
      $0.path.utf8.lexicographicallyPrecedes($1.path.utf8)
    }
    let locks = try await CodexHostCommandLock.acquireForHost(targets)
    defer { for lock in locks { lock.release() } }
    try Task.checkCancellation()
    for (store, route, expected) in settings {
      try store.withReadLock(footprint: [route]) {
        _ = try Self.codex.checkedTarget(store, forMutation: true, expected: expected)
      }
    }
    try Task.checkCancellation()
    let descriptors = CommandDescriptors(locks.map(\.fileDescriptor))
    // An inherited task-local binding can live past this scope. Clear it before closing the FDs.
    defer { descriptors.values.withLock { $0.removeAll() } }
    return try await $commandDescriptors.withValue(descriptors) {
      try await command()
    }
  }

  package func edit(
    store: StateStore, maximumFileBytes: Int,
    antigravityCopy: AntigravityBundleCopy? = nil,
    declarationEvidence: TargetPrecondition? = nil,
    checkpoint: @escaping (String) throws -> Void = { _ in },
    transform: (Data?) throws -> Data?
  ) throws {
    try requireScope(store)
    let bundleID = antigravityCopy?.id
    guard bundleID == nil || self == .antigravityProject else {
      throw CoreError.unsupported("Local bundle changes require Antigravity project settings.")
    }
    let bundleRoute = try bundleID.map { try Self.antigravityBundleRoute(id: $0) }
    var footprint: Set<NativeTargetRoute> = [route(store.scope)]
    if let bundleRoute { footprint.insert(bundleRoute) }
    try store.withLock(footprint: footprint) {
      if let declarationEvidence {
        try Task.checkCancellation()
        try declarationEvidence.validate()
      }
      let target = try checkedTarget(store, forMutation: true)
      let before = try TargetPrecondition.readingFile(
        target.url, maximumFileBytes: maximumFileBytes)
      let transaction = FileTransaction(store: store, checkpoint: checkpoint)
      if let declarationEvidence { transaction.requireUnchanged(since: declarationEvidence) }
      let after = try transform(before.bytes)
      if let antigravityCopy, let bundleRoute {
        let bundle = try store.nativeTarget(for: bundleRoute)
        try requireProjectAuthority(bundle.url, store: store)
        let beforeBundle = try TargetPrecondition(bundle.url)
        try Self.validateAntigravityBundleSpelling(id: antigravityCopy.id, at: bundle.url)
        try Self.validateAntigravityBundleOverlap(
          source: antigravityCopy.source, project: store.environment.projectDirectory,
          destination: bundle.url)
        try transaction.replace(
          bundle.url, with: .copy(antigravityCopy.source),
          expectedHash: antigravityCopy.hash, executableFlags: antigravityCopy.executableFlags,
          expecting: beforeBundle)
      }
      if let after, after != before.bytes {
        try transaction.replace(target.url, with: .data(after), expecting: before.evidence)
      } else if antigravityCopy != nil {
        transaction.requireUnchanged(since: before.evidence)
      } else {
        return
      }
      if declarationEvidence != nil { try Task.checkCancellation() }
      try transaction.commit()
    }
  }
}
