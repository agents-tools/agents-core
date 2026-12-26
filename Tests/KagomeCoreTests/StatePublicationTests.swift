import CPlatform
import Foundation
import KagomeManifest
import StateTestSupport
import Testing

@testable import KagomeCore

/// Domain operations whose single journal creates the declaration with the state beside it.
/// Killing them or their recovery at any recorded point leaves either no scope state or the
/// complete new generation, with declaration, lock and targets in agreement.
@Suite("State operation publication")
struct StatePublicationTests {
  @Test(.functionalFileSystem, arguments: StateOperationFault.publications)
  func killedOperationRecoversOneGeneration(_ fault: StateOperationFault) throws {
    try verify(fault)
  }

  @Test(
    .enabled(if: ProcessInfo.processInfo.environment["AGENTS_PUBLICATION_MATRIX"] == "full"))
  func fullStatePublicationMatrix() async throws {
    for recovery in [false, true] {
      let faults = try StateOperationDiagnostic.record(recovery: recovery)
      try await withThrowingTaskGroup(of: Void.self) { group in
        for (_, operation) in Dictionary(grouping: faults, by: \.operation) {
          group.addTask {
            for fault in operation { try verify(fault) }
          }
        }
        try await group.waitForAll()
      }
    }
  }

  @Test func strictStatePublicationRecoversAfterProcessDeath() throws {
    try #require(DirectoryHandle.usesStrictSynchronization)
    try verify(
      .init(operation: .freshSkillAdd, point: TransactionCheckpoint.publication(1, .created).name))
  }

  private func verify(_ fault: StateOperationFault) throws {
    let fixture = try StateOperationFixture(fault.operation)
    if let seed = fault.seed { try fixture.killAtCheckpoint(fault.operation.command, at: seed) }
    try fixture.killAtCheckpoint(
      fault.seed == nil ? fault.operation.command : "publication-recover", at: fault.point)
    try fixture.recover()
    try fixture.check(committed: fault.committed)
  }

  /// A writer waiting for the scope lock prepares from the generation the holder committed, so
  /// neither declaration change is lost.
}

enum StateOperation: String, CaseIterable, Sendable {
  /// A first skill add creates the declaration, the lock and an installation target.
  case freshSkillAdd

  var command: String { "skill-add" }

  /// Journal entries in request order; the declaration is created by entry `declaration`.
  var entries: Int { 3 }
  var declaration: Int { 1 }

  /// Recovery starts from sealed staging, a published declaration, every applied entry, the
  /// committed marker and terminal disposal.
  var recoverySeeds: [RecoverySeed] {
    [
      RecoverySeed(point: TransactionCheckpoint.progress(entries - 1, .ready).name),
      RecoverySeed(
        point: TransactionCheckpoint.publication(declaration, .created).name, renamed: true),
      RecoverySeed(
        point: TransactionCheckpoint.progress(entries - 1, .applied).name, renamed: true),
      RecoverySeed(
        point: TransactionCheckpoint.persisted(.committed, .terminal, .renamed).name,
        committed: true),
      RecoverySeed(point: TransactionCheckpoint.disposalIntent.name, committed: true),
    ]
  }

  func requiredRecoveryPoints(from seed: RecoverySeed) -> Set<String> {
    var points = [
      TransactionCheckpoint.journalSynced.name, TransactionCheckpoint.journalRemoved.name,
    ]
    if !seed.committed {
      points.append(TransactionCheckpoint.persisted(.rolledBack, .terminal, .renamed).name)
    }
    if seed.renamed {
      points.append(TransactionCheckpoint.restoration(declaration, .withdrawn).name)
    }
    return Set(points)
  }
}

struct StateOperationFault: Sendable, CustomTestStringConvertible {
  let operation: StateOperation
  let point: String
  var committed = false
  var seed: String?
  var testDescription: String {
    "\(operation.rawValue), \(seed.map { "from \($0), " } ?? "")\(point)"
  }
  static let publications: [Self] = [
    .init(operation: .freshSkillAdd, point: TransactionCheckpoint.publication(1, .created).name),
    .init(
      operation: .freshSkillAdd,
      point: TransactionCheckpoint.persisted(.committed, .terminal, .renamed).name, committed: true),
  ]
}

private enum StateOperationDiagnostic {
  /// Every recovery seed, the first durable intent, the last synced publication, container
  /// and disposal.
  private static func representativePublication(_ operation: StateOperation) -> Set<String> {
    let points =
      operation.recoverySeeds.map(\.point) + [
        TransactionCheckpoint.progress(0, .publishing).name,
        TransactionCheckpoint.publication(operation.entries - 1, .synced).name,
        TransactionCheckpoint.phase(.committed).name,
        TransactionCheckpoint.containerRemoved(0).name,
      ]
    return Set(points)
  }

  static func record(recovery: Bool) throws -> [StateOperationFault] {
    var cases: [StateOperationFault] = []
    let commitMarker = TransactionCheckpoint.persisted(.committed, .terminal, .renamed).name
    for operation in StateOperation.allCases {
      let seeds: [RecoverySeed?] = recovery ? operation.recoverySeeds.map { $0 } : [nil]
      for seed in seeds {
        let fixture = try StateOperationFixture(operation)
        if let seed { try fixture.killAtCheckpoint(operation.command, at: seed.point) }
        let command = recovery ? "publication-recover" : operation.command
        let child = try fixture.launch(command, at: "never")
        defer { terminateProcess(child) }
        try ProcessWait.exit(child, root: fixture.root)
        guard child.terminationStatus == 0 else {
          throw CoreError.invalidState("checkpoint recorder exited \(child.terminationStatus)")
        }
        if recovery {
          let result = try String(
            contentsOf: fixture.root.appendingPathComponent("recovery-result"), encoding: .utf8)
          guard result == "recovered" else {
            throw CoreError.invalidState("checkpoint recovery recorder failed: " + result)
          }
        }
        let trace = try fixture.trace(child)
        guard !trace.isEmpty, Set(trace).count == trace.count else {
          throw CoreError.invalidState("checkpoint names are empty or repeated")
        }
        let required =
          seed.map(operation.requiredRecoveryPoints(from:))
          ?? representativePublication(operation)
        if !required.isSubset(of: trace) {
          throw CoreError.invalidState(
            "representative points were not recorded: \(required.subtracting(trace).sorted())")
        }
        var committed = seed?.committed ?? false
        for point in trace {
          if point == commitMarker { committed = true }
          cases.append(
            StateOperationFault(
              operation: operation, point: point, committed: committed, seed: seed?.point))
        }

      }
    }
    return cases
  }
}

final class StateOperationFixture {
  let operation: StateOperation
  let root: URL
  let source: URL
  let store: StateStore
  let target: URL

  init(_ operation: StateOperation) throws {
    self.operation = operation
    root = try temporaryDirectory()
    source = root.appendingPathComponent("source")
    store = StateStore(
      scope: .project,
      environment: RuntimeEnvironment(
        projectDirectory: root, homeDirectory: root.appendingPathComponent("home"),
        environment: ["CLAUDE_CONFIG_DIR": root.appendingPathComponent("configured-claude").path]
      ))
    target = AgentRegistry.installSkillsDirectory(
      for: .codex, scope: .project, environment: store.environment
    ).appendingPathComponent("demo")
    do {
      let skill = source.appendingPathComponent("skills/demo")
      try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
      try Data("---\nname: demo\ndescription: Fixture skill.\n---\nBody\n".utf8).write(
        to: skill.appendingPathComponent("SKILL.md"))
      try initGitRepo(source)
    } catch {
      removeTemporaryDirectory(root)
      throw error
    }
  }

  deinit { removeTemporaryDirectory(root) }

  func launch(_ command: String, at point: String) throws -> Process {
    try stateTestProcess(
      root: root, arguments: [command, point],
      functionalSync: !DirectoryHandle.usesStrictSynchronization)
  }

  func pause(_ command: String, at point: String) throws -> Process {
    let marker = root.appendingPathComponent(
      command == "publication-recover" ? "recovery-ready" : "ready")
    try? FileManager.default.removeItem(at: marker)
    let child = try launch(command, at: point)
    do {
      try ProcessWait.marker(marker, child: child, root: root)
      try ProcessWait.stopped(child, root: root)
      #expect(try String(contentsOf: marker, encoding: .utf8) == point)
      let visible = store.stateDirectory.appendingPathComponent("transaction.json")
      if FileManager.default.fileExists(atPath: visible.path) {
        #expect(
          try Data(contentsOf: visible)
            == Data(contentsOf: root.appendingPathComponent("last-journal")))
      }
      return child
    } catch {
      terminateProcess(child)
      throw error
    }
  }

  func killAtCheckpoint(_ command: String, at point: String) throws {
    let child = try pause(command, at: point)
    try ProcessWait.terminate(child)
    #expect(child.terminationReason == .uncaughtSignal)
    #expect(child.terminationStatus == SIGKILL)
  }

  func trace(_ child: Process) throws -> [String] {
    try String(
      contentsOf: root.appendingPathComponent("checkpoint-\(child.processIdentifier).log"),
      encoding: .utf8
    ).split(separator: "\n").map(String.init)
  }

  /// Recovers as the next writer would; repeating it finds nothing left to recover.
  func recover() throws {
    do { try store.withLock {} } catch CoreError.transactionRecovered {}
    try store.withLock {}
  }

  func check(committed: Bool) throws {
    #expect(try store.openDirectoryIfPresent()?.info(TransactionJournal.fileName) == nil)
    #expect(try store.openDirectoryIfPresent()?.info("git-refs.pending") == nil)
    let declaration = try store.loadDeclaration()
    let lock = try store.loadResolved()
    let present = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
    guard committed else {
      for url in [store.declarationURL, store.resolvedURL] {
        #expect(!present(url))
      }
      #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: target.path)) == nil)
      #expect(declaration == Declaration())
      return
    }
    let id = try SourceDeclaration(kind: .local, location: source.path).identity(
      environment: store.environment)
    #expect(declaration.sources.keys.sorted() == ["source"])
    #expect(try declaration.sources["source"]?.identity(environment: store.environment) == id)
    switch operation {
    case .freshSkillAdd:
      #expect(
        (try declaration.skills) == [
          "source": SkillDeclaration(select: .names(["demo"]), agents: [.codex], mode: .edit)
        ])
      #expect(lock.skills["demo"]?.source == id)
      #expect(lock.skills["demo"]?.installs == ["codex": .edit])
      #expect(lock.sources[id] == LockedSource(kind: .local))
      #expect(
        target.resolvingSymlinksInPath().path
          == source.appendingPathComponent("skills/demo").resolvingSymlinksInPath().path)
    }
    let parents = [store.stateDirectory, target.deletingLastPathComponent()]
    for parent in parents where present(parent) {
      #expect(
        try !FileManager.default.contentsOfDirectory(atPath: parent.path).contains {
          $0.hasPrefix(".agents-")
        })
    }
  }
}
