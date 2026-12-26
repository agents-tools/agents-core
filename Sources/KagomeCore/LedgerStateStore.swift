import Foundation

extension StateStore {
  /// Reads the complete committed ledger without resolution, recovery or persistent writes.
  public func loadLedger() throws -> ResolvedLedger {
    try loadLedger(limits: .standard)
  }

  /// Reads the single resolved ledger without recovery or persistent writes.
  package func loadLedger(limits: LedgerLimits) throws -> ResolvedLedger {
    try withReadLock {
      _ = try declarationBytes()
      return try readLedger(limits: limits)
    }
  }

  package func readLedger(
    prepared: StatePrecondition? = nil, limits: LedgerLimits = .standard
  ) throws -> ResolvedLedger {
    let bytes =
      try prepared.map { try $0.bytes(for: resolvedURL) }
      ?? ledgerBytes(limits: limits)
    guard let bytes else { return ResolvedLedger() }
    do { return try ResolvedLedgerCodec.decode(bytes, limits: limits) } catch let error
      as DecodingError
    { throw CoreError.invalidState("invalid resolved ledger: " + String(describing: error)) }
  }

  package var ledgerRoots: [String: URL] {
    ledgerRoots(recordedIn: try? readLedger())
  }

  /// Resolves roots using the committed ledger already read for this operation.
  /// These URLs locate content; transaction admission independently checks filesystem identity.
  package func ledgerRoots(recordedIn committed: ResolvedLedger?) -> [String: URL] {
    var roots = [
      "project": environment.projectDirectory, "home": environment.homeDirectory,
      "config": configDirectory, "state": stateDirectory, "deployment": deploymentDirectory,
      "packages": packagesDirectory,
    ]
    roots[NativeTargetRoute.projectRoot] = environment.projectDirectory.resolvingSymlinksInPath()
    roots[NativeTargetRoute.globalRoot] =
      environment.environment["CLAUDE_CONFIG_DIR"].flatMap {
        $0.isEmpty ? nil : URL(fileURLWithPath: $0)
      } ?? environment.homeDirectory
    roots[NativeTargetRoute.globalRoot] = roots[NativeTargetRoute.globalRoot]?
      .resolvingSymlinksInPath()
    for agent in AgentRegistry.skillAgents {
      roots[AgentRegistry.skillRootKey(for: agent, scope: scope)] =
        AgentRegistry.installSkillsDirectory(for: agent, scope: scope, environment: environment)
      if agent != .cursor,
        let file = InstructionLocations.file(for: agent, scope: scope, environment: environment)
      {
        roots["instructions-" + agent.rawValue] = file.deletingLastPathComponent()
      }
    }
    for rule in InstructionLocations.Rule.allCases {
      roots[rule.root(in: scope)] = rule.authority(environment, scope: scope).logicalDirectory
    }
    for route in NativeTargetRoute.allCases {
      roots[route.root] = try? route.logicalDirectory(environment).resolvingSymlinksInPath()
    }
    var namedRoutes: [String: NativeTargetRoute] = [:]
    for route in TransactionLockContext.current(self)?.requestedRoutes ?? []
    where route.isNamed && route.permits(scope) {
      namedRoutes[route.root] = route
    }
    if let committed {
      for deployment in committed.deployments {
        guard deployment.target.kind == .registered, let key = deployment.target.root,
          let route = NativeTargetRoute.targetRoute(key), route.isNamed,
          route.permits(scope), deployment.target.path.utf8.elementsEqual(route.basename.utf8),
          Set(deployment.recipients).isSubset(of: route.knownReaders)
        else { continue }
        namedRoutes[key] = route
      }
    }
    for (key, route) in namedRoutes {
      roots[key] = try? route.physicalDirectory(environment)
    }
    return roots
  }

  package func stageLedger(
    _ ledger: ResolvedLedger, limits: LedgerLimits, transaction: FileTransaction,
    prepared: StatePrecondition
  ) throws {
    if let bytes = try ResolvedLedgerCodec.replacement(
      ledger, existing: prepared.bytes(for: resolvedURL), limits: limits)
    {
      try transaction.replace(
        resolvedURL, with: .data(bytes), expecting: prepared.evidence(for: resolvedURL))
    }
  }

  package func ledgerBytes(limits: LedgerLimits) throws -> Data? {
    guard let directory = try openIfPresent(configDirectory),
      try directory.info(Self.resolvedFileName) != nil
    else { return nil }
    return try directory.read(Self.resolvedFileName, maximumBytes: limits.encodedBytes)
  }

  /// Ref cleanup consumes the committed closure after physical journal recovery.
  func retentionReferences(applied: ResolvedLedger?) throws -> RetentionReferences {
    let committed = try readLedger()
    let roots = ledgerRoots(recordedIn: committed).merging(
      ledgerRoots(recordedIn: applied), uniquingKeysWith: { first, _ in first })
    let retained = try RetentionReferences(ledger: committed, roots: roots, applied: applied)
    return retained
  }
}
