import CPlatform
import Foundation

/// Scope-owned state locations. The journal and permanent lock share one durable state root.
public struct StateStore: Sendable {
  public let scope: InstallScope
  public let environment: RuntimeEnvironment

  public init(scope: InstallScope, environment: RuntimeEnvironment = RuntimeEnvironment()) {
    self.scope = scope
    paths = environment.layout
    self.environment = environment
  }

  public var projectAgentsDirectory: URL {
    environment.projectDirectory.appendingPathComponent(".agents")
  }
  public var configDirectory: URL {
    scope == .project ? environment.projectDirectory : paths.configDirectory
  }
  public var metadataDirectory: URL { scope == .project ? projectAgentsDirectory : configDirectory }
  public var stateDirectory: URL {
    scope == .project ? environment.projectStateDirectory : paths.stateDirectory
  }
  public var deploymentDirectory: URL {
    scope == .project
      ? stateDirectory.appendingPathComponent("deployed") : paths.deploymentDirectory
  }
  public var packagesDirectory: URL {
    scope == .project ? stateDirectory.appendingPathComponent("packages") : paths.packagesDirectory
  }
  public var cacheDirectory: URL {
    scope == .project ? stateDirectory.appendingPathComponent("cache") : paths.cacheDirectory
  }
  package let paths: KagomePaths
  package var authoredDirectory: URL {
    scope == .project ? projectAgentsDirectory : paths.authoredDirectory
  }

  package func physical(_ url: URL) -> URL {
    let base = scope == .project ? environment.projectDirectory : environment.homeDirectory
    guard url.path == base.path || url.path.hasPrefix(base.path + "/") else {
      // Leave every user-controlled component for DirectoryHandle's no-follow walk.
      guard let first = url.pathComponents.dropFirst().first, platform_system_alias(first) else {
        return url
      }
      return URL(fileURLWithPath: "/private" + url.path, isDirectory: url.hasDirectoryPath)
    }
    let root = base.resolvingSymlinksInPath()
    return url.path == base.path
      ? root
      : root.appendingPathComponent(
        String(url.path.dropFirst(base.path.count + 1)), isDirectory: url.hasDirectoryPath)
  }
  var physicalDirectory: URL { physical(stateDirectory) }
  public var declarationURL: URL {
    configDirectory.appendingPathComponent(Self.declarationFileName)
  }
  public var localDeclarationURL: URL {
    configDirectory.appendingPathComponent(Self.localDeclarationFileName)
  }
  public var resolvedURL: URL { configDirectory.appendingPathComponent(Self.resolvedFileName) }
  public var installedStateURL: URL { stateDirectory.appendingPathComponent("installed.json") }
  package static func isArchiveRecoveryKey(_ key: String) -> Bool {
    PrivateSourceRecovery.isKey(key)
  }
  package var archiveRecoveryDirectory: URL { PrivateSourceRecovery.root(environment: environment) }

  package func readCheckoutState(prepared: StatePrecondition? = nil) throws -> CheckoutState? {
    let data: Data?
    if let prepared {
      data = try prepared.bytes(for: installedStateURL)
    } else {
      data = try existingData(installedStateURL)
    }
    guard let data else { return nil }
    do { return try CheckoutState.decode(data) } catch {
      throw CoreError.invalidState("invalid installed.json: \(error)")
    }
  }

  package static let declarationFileName = "facet.yaml"
  package static let localDeclarationFileName = "facet.local.yaml"
  package static let resolvedFileName = "facet.lock"
  /// The scope files a state transaction may replace.
  package static let marketplaceDirectoryFileName = "marketplaces.yaml"
  package static let sourcePolicyFileName = "policy.yaml"
  /// A committed ledger without its declaration is an orphaned generation.
  package func declarationBytes(prepared: StatePrecondition? = nil) throws -> Data? {
    func bytes(_ url: URL) throws -> Data? {
      try prepared.map { try $0.bytes(for: url) } ?? existingData(url)
    }
    if let declaration = try bytes(declarationURL) { return declaration }
    guard try bytes(resolvedURL) == nil else {
      throw CoreError.missingDeclaration(declarationURL.path)
    }
    return nil
  }

  /// Reads the lock under a shared lock, without recovery or creating files.
  public func loadResolved() throws -> ResolvedState {
    try withReadLock {
      _ = try declarationBytes()
      return try readResolved()
    }
  }

  package func readResolved(prepared: StatePrecondition? = nil) throws -> ResolvedState {
    try readLedger(prepared: prepared).domainProjection(roots: ledgerRoots)
  }

  /// Publishes a planned declaration change in the transaction, expecting the prepared
  /// generation. Without a change the declaration stays unchanged.
  package func stageDeclaration(
    _ change: DeclarationChange?, in transaction: FileTransaction, prepared: StatePrecondition
  ) throws {
    guard let change else { return }
    try transaction.replace(
      declarationURL, with: .data(change.bytes),
      expecting: prepared.evidence(for: declarationURL))
  }

  package func withLock<T>(
    checkpoint: @escaping (String) throws -> Void = { _ in },
    outcome: TransactionOutcome? = nil, footprint: Set<NativeTargetRoute> = [],
    installations: [SkillInstallationTarget] = [],
    existingRoot: ExistingProjectRoot? = nil,
    beforeScopeLock: () throws -> Void = {},
    _ body: () throws -> T
  ) throws -> T {
    let root = try existingRoot?.open(for: self)
    return try withCoordination(
      routes: footprint, installations: installations, writable: true, checkpoint: checkpoint,
      existingRoot: existingRoot, projectRoot: root
    ) {
      try beforeScopeLock()
      return try withScopeLock(
        checkpoint: checkpoint, outcome: outcome, body)
    }
  }

  /// Low-level transactions can publish prevalidated bytes without loading a declaration.
  /// They still need the permanent scope lock and must stop at pending recovery.
  func withPublicationLock(_ body: () throws -> Void) throws {
    try withCoordination(routes: [], installations: [], writable: true) {
      let parent = try DirectoryHandle(at: physicalDirectory, create: true)
      try FileLock.withDescriptor(in: parent, name: "scope.lock") { descriptor in
        guard let context = TransactionLockContext.current(self) else {
          throw CoreError.invalidState("missing scope lock admission")
        }
        try context.bindScope(parent, descriptor: descriptor, durablyAdmitted: true)
        try verifyCoordinationAdmission()
        try body()
        try context.validateScope()
      }
    }
  }

  private func withScopeLock<T>(
    checkpoint: @escaping (String) throws -> Void = { _ in },
    outcome: TransactionOutcome? = nil,
    _ body: () throws -> T
  ) throws -> T {
    // Without a scope lock, journal or ref-cleanup marker, invalid or orphaned state stops the
    // operation before the scope lock exists. Otherwise recovery precedes these checks.
    if !["scope.lock", TransactionJournal.fileName, "transaction.new", "git-refs.pending"].contains(
      where: {
        FileManager.default.fileExists(atPath: stateDirectory.appendingPathComponent($0).path)
      })
    {
      _ = try declarationBytes()
      _ = try readLedger()
      _ = try readCheckoutState()
    }
    func locked(_ body: (Int32, DirectoryHandle) throws -> T) throws -> T {
      let parent: DirectoryHandle
      if let context = TransactionLockContext.current(self),
        let root = context.projectRootDirectory
      {
        try context.existingProjectRoot?.validate()
        let agents = try root.admitChild(".agents", depth: 1) { step in
          try checkpoint("scope." + FileLock.ancestryCheckpoint(step))
        }
        parent = try agents.admitChild(".facet", depth: 0) { step in
          try checkpoint("scope." + FileLock.ancestryCheckpoint(step))
        }
        try FileSystem.requireAccess(
          R_OK | W_OK | X_OK, at: parent.url, parent: parent.descriptor, name: ".")
        try context.existingProjectRoot?.validate()
      } else {
        parent = try DirectoryHandle(at: physicalDirectory, create: true) { step in
          try checkpoint("scope." + FileLock.ancestryCheckpoint(step))
        }
      }
      return try FileLock.withDescriptor(
        in: parent, name: "scope.lock", checkpoint: { try checkpoint("scope." + $0) },
        { try body($0, parent) })
    }
    return try locked { descriptor, admitted in
      guard let context = TransactionLockContext.current(self) else {
        throw CoreError.invalidState("missing scope lock admission")
      }
      try context.bindScope(admitted, descriptor: descriptor, durablyAdmitted: true)
      try outcome?.preserveScopeAncestry(in: context, at: physicalDirectory)
      try verifyCoordinationAdmission()
      let recovered = try FileTransaction.recover(
        store: self, outcome: outcome, checkpoint: checkpoint)
      let cache = SourceCache(store: self, checkpoint: checkpoint)
      let referencesRecovered = try cache.recoverGitReferences()
      let archiveRecovery = PrivateSourceRecovery(environment: environment)
      try archiveRecovery.reconcile(scope: self)
      if recovered || referencesRecovered {
        throw CoreError.transactionRecovered(stateDirectory.path)
      }
      let result: T
      do {
        result = try body()
        try context.validateScope()
      } catch {
        // A handled failure can finish rollback now. A killed process leaves the marker
        // for the next access, which must recover the journal before releasing any ref.
        do {
          _ = try FileTransaction.recover(store: self, outcome: outcome)
          _ = try SourceCache(store: self).recoverGitReferences()
          try archiveRecovery.reconcile(scope: self)
        } catch {
          outcome?.requireRecovery()
        }
        throw error
      }
      _ = try cache.recoverGitReferences()
      try context.validateScope()
      return result
    }
  }

  /// Only the supplied scope root may resolve through links; state and cache ancestry may not.
  func openDirectoryIfPresent() throws -> DirectoryHandle? {
    try openIfPresent(stateDirectory)
  }

  package func openIfPresent(_ url: URL) throws -> DirectoryHandle? {
    do {
      return try DirectoryHandle(at: physical(url), reportMissing: true)
    } catch CoreError.notFound { return nil }
  }

  /// Encodes `facet.lock` in the layout `StateJSON` describes.
  package static func encodeState<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try StateJSON.format(encoder.encode(value))
  }

  /// Encodes journals and content hashes. Its bytes feed recorded hashes, so its
  /// layout stays fixed.
  package static func encode<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var data = try encoder.encode(value)
    data.append(10)
    return data
  }

  package static func decode<T: Codable>(_ data: Data, as type: T.Type) throws -> T {
    try JSONKeys.validate(data)
    let value = try JSONDecoder().decode(type, from: data)
    try rejectDiscardedFields(
      JSONSerialization.jsonObject(with: data),
      encoded: JSONSerialization.jsonObject(with: encode(value)))
    return value
  }

  private static func rejectDiscardedFields(_ input: Any, encoded: Any) throws {
    if let input = input as? [String: Any], let encoded = encoded as? [String: Any] {
      for (key, value) in input where !(value is NSNull) {
        guard let counterpart = encoded[key] else {
          throw CoreError.invalidState("unknown state field: \(key)")
        }
        try rejectDiscardedFields(value, encoded: counterpart)
      }
    } else if let input = input as? [Any], let encoded = encoded as? [Any] {
      for (value, counterpart) in zip(input, encoded) {
        try rejectDiscardedFields(value, encoded: counterpart)
      }
    }
  }

  package func existingData(_ url: URL) throws -> Data? {
    let parent = url.deletingLastPathComponent()
    guard
      [configDirectory, stateDirectory, metadataDirectory].contains(where: {
        $0.path == parent.path
      })
    else { throw CoreError.unsafePath(url.path) }
    guard let directory = try openIfPresent(parent),
      let info = try directory.info(url.lastPathComponent)
    else { return nil }
    if url == installedStateURL {
      return try directory.read(
        url.lastPathComponent, matching: info, maximumBytes: LedgerLimits.standard.encodedBytes)
    }
    return try directory.read(url.lastPathComponent)
  }

}
