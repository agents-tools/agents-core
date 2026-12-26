import Foundation
import KagomeCore

package enum SkillLinkAudit {
  package struct Finding {
    package let agent: AgentID
    package let url: URL
    package let id: String
    package let evidence: TargetPrecondition
    package let isPrunable: Bool
  }

  package static func paths(_ ledger: ResolvedLedger, store: StateStore) throws -> Set<String> {
    let roots = store.ledgerRoots(recordedIn: ledger)
    return try Set(
      ledger.deployments.map {
        SkillLifecycle.physicalTarget(try $0.target.resolve(roots: roots)).path
      })
  }

  package static func scan(
    store: StateStore, ledgers: [ResolvedLedger], declaration: Declaration,
    agents: [AgentID]? = nil
  ) throws -> [Finding] {
    let initialized =
      try store.existingData(store.declarationURL) != nil
      || store.ledgerBytes(limits: .standard) != nil
    var excluded = Set<String>()
    for ledger in ledgers { excluded.formUnion(try paths(ledger, store: store)) }
    let sources = declaration.sources.values.filter { $0.kind == .local }.map {
      $0.localURL(environment: store.environment).resolvingSymlinksInPath()
    }
    var visited = Set<String>()
    var findings = [Finding]()
    for agent in (agents ?? AgentRegistry.skillAgents).sorted(by: { $0.rawValue < $1.rawValue }) {
      let root = AgentRegistry.installSkillsDirectory(
        for: agent, scope: store.scope, environment: store.environment
      ).resolvingSymlinksInPath()
      guard visited.insert(root.path).inserted else { continue }
      let manager = FileManager.default
      var info = stat()
      guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
      for name in try manager.contentsOfDirectory(atPath: root.path).sorted() {
        let url = root.appendingPathComponent(name)
        guard !excluded.contains(url.path), lstat(url.path, &info) == 0,
          info.st_mode & S_IFMT == S_IFLNK
        else { continue }
        let evidence = try TargetPrecondition(url)
        guard evidence.isSymbolicLink else { continue }
        let spelling = try manager.destinationOfSymbolicLink(atPath: url.path)
        let destination = URL(
          fileURLWithPath: spelling, relativeTo: url.deletingLastPathComponent()
        ).standardizedFileURL
        let broken = !manager.fileExists(atPath: url.path)
        let managed =
          initialized && managedDestination(destination, in: store)
          && PathSafety.matchesSymbolicLink(at: url, destination: destination)
        let id: String
        if managed {
          id = broken ? "stale-broken-link" : "stale-link"
        } else if broken {
          id = "unmanaged-broken-link"
        } else if initialized
          && sources.contains(where: { PathSafety.isContained(destination, in: $0) })
        {
          id = "ambiguous-link"
        } else {
          continue
        }
        try evidence.validate()
        findings.append(
          .init(
            agent: agent, url: url, id: id, evidence: evidence,
            isPrunable: managed && name == PathSafety.sanitizeName(name)))
      }
    }
    return findings.sorted { $0.url.path < $1.url.path }
  }

  private static func managedDestination(_ url: URL, in store: StateStore) -> Bool {
    func suffix(_ root: URL) -> [String] {
      let prefix = root.standardizedFileURL.pathComponents
      let parts = url.pathComponents
      guard parts.starts(with: prefix),
        url.resolvingSymlinksInPath().pathComponents.starts(with: prefix)
      else { return [] }
      return Array(parts.dropFirst(prefix.count))
    }
    let state = store.physical(store.authoredDirectory)
    let logical = store.deploymentDirectory
    let physical = store.physical(logical)
    let canonical = KagomePaths.canonicalProspectivePath(logical)
    let roots = [logical, physical, URL(fileURLWithPath: canonical, isDirectory: true)]
    if let root = roots.first(where: { PathSafety.isLexicallyContained(url, in: $0) }),
      PathSafety.isContained(KagomePaths.canonicalProspectivePath(url), in: canonical)
    {
      let cache = url.pathComponents.dropFirst(root.pathComponents.count)
      if cache.count >= 3, cache.first == "materialized" { return true }
      if cache.first == "artifact-content", let digest = cache.dropFirst().first,
        digest.utf8.count == 64, (try? StateValidation.digest("sha256:" + digest)) != nil
      {
        return true
      }
    }
    let recoveryRoot = store.archiveRecoveryDirectory
    let recovery = suffix(
      recoveryRoot.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(
        recoveryRoot.lastPathComponent))
    if recovery.count >= 2, recovery[1] == "tree", StateStore.isArchiveRecoveryKey(recovery[0]) {
      return true
    }
    let local = suffix(state.appendingPathComponent("skills"))
    return store.scope == .project && local.count == 1
      && local[0] == PathSafety.sanitizeName(local[0])
  }
}
