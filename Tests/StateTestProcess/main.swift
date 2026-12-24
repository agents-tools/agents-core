import AgentsCore
import AgentsInstructions
import AgentsManifest
import AgentsSkills
import AgentsUpdates
import CPlatform
import Foundation
import StateTestSupport
import Synchronization

var arguments = CommandLine.arguments
let functionalSync = arguments.dropFirst().first == "--functional-sync"
if functionalSync { arguments.remove(at: 1) }
let positionalArguments = arguments
// Keep the entry point synchronous so commands that close standard streams do not start
// background concurrency threads before inspecting or duplicating low descriptors.
if functionalSync {
  try DirectoryHandle.withFunctionalSynchronization {
    try run(positionalArguments, functionalSync: true)
  }
} else {
  precondition(DirectoryHandle.usesStrictSynchronization)
  try run(positionalArguments, functionalSync: false)
}

private final class AsyncOutcome: Sendable {
  private let storage = Mutex<Result<Void, any Error>?>(nil)
  private let done = DispatchSemaphore(value: 0)

  func finish(_ result: Result<Void, any Error>) {
    storage.withLock { $0 = result }
    done.signal()
  }

  func wait() throws {
    done.wait()
    try storage.withLock { $0 }!.get()
  }
}

private func runAsync(
  functionalSync: Bool, _ body: @escaping @Sendable () async throws -> Void
) throws {
  let outcome = AsyncOutcome()
  Task.detached {
    do {
      if functionalSync {
        try await DirectoryHandle.withFunctionalSynchronization(body)
      } else {
        try await body()
      }
      outcome.finish(.success(()))
    } catch {
      outcome.finish(.failure(error))
    }
  }
  try outcome.wait()
}

private func run(_ arguments: [String], functionalSync: Bool) throws {
  let root = URL(fileURLWithPath: arguments[1])
  if arguments[2] == "verify-checkout" {
    let tree = try GitWorktreeResolver(checkoutRoot: root)
    guard tree.checkoutRoot.path == PathSafety.realPath(root.path),
      tree.primaryRoot.path == tree.checkoutRoot.path
    else { exit(EXIT_FAILURE) }
    return
  }
  if arguments[2] == "codex-host-sync" {
    let environment = RuntimeEnvironment(
      projectDirectory: root.appendingPathComponent("project"),
      homeDirectory: root.appendingPathComponent("home"),
      environment: ["PATH": root.appendingPathComponent("bin").path])
    try runAsync(functionalSync: functionalSync) {
      let result = try await HostPluginExecutor.sync(apply: true, environment: environment)
      exit(result.first?.outcome == .installed ? EXIT_SUCCESS : EXIT_FAILURE)
    }
    exit(EXIT_FAILURE)
  }
  let scopeIndex = arguments.firstIndex(of: "--scope")
  let scope: InstallScope =
    scopeIndex.flatMap { InstallScope(rawValue: arguments[$0 + 1]) } ?? .project
  let sharedConfigIndex = arguments.firstIndex(of: "--shared-config")
  let sharedConfig =
    sharedConfigIndex.map { arguments[$0 + 1] }
    ?? root.appendingPathComponent("configured-claude").path
  let store = StateStore(
    scope: scope,
    environment: RuntimeEnvironment(
      projectDirectory: root,
      homeDirectory: root.appendingPathComponent("home"),
      environment: arguments.contains("--native-routes")
        ? [
          "CLAUDE_CONFIG_DIR": sharedConfig, "CODEX_HOME": sharedConfig,
          "OPENCODE_CONFIG_DIR": sharedConfig, "GEMINI_CLI_HOME": sharedConfig,
        ]
        : ["CLAUDE_CONFIG_DIR": sharedConfig]))
  if arguments[2] == "open-file-limit" {
    try openFileLimitProbe(arguments[3], root: root, store: store)
    exit(EXIT_SUCCESS)
  }
  if arguments[2] == "inspect-local-expression" {
    let source = SourceDeclaration(
      kind: .local, location: root.appendingPathComponent("producer").path,
      requirement: .revision(arguments[3]))
    let pin = try SourceCache(store: store).inspectRevision(source)
    try Data(pin.revision.utf8).write(to: root.appendingPathComponent("selected-revision"))
    exit(EXIT_SUCCESS)
  }
  let checkpointState = Mutex(
    (requested: arguments.count > 3 ? arguments[3] : "", seen: Set<String>()))
  let traceURL = root.appendingPathComponent(
    "checkpoint-\(ProcessInfo.processInfo.processIdentifier).log")
  FileManager.default.createFile(atPath: traceURL.path, contents: nil)
  let trace = try FileHandle(forWritingTo: traceURL)
  /// Names must be unique across the whole recorded process: a repeated name would make a kill
  /// point ambiguous, so the recorder fails the run. Each command runs one recorded operation.
  @Sendable func stop(_ point: String, marker: String = "ready") throws {
    let (repeated, shouldStop) = checkpointState.withLock { state in
      (
        !state.seen.insert(point).inserted,
        point == state.requested
          || (state.requested == "scope-contention" && point.hasPrefix("scope.")
            && FileLock.isContentionCheckpoint(point))
      )
    }
    try trace.write(contentsOf: Data((point + "\n").utf8))
    if repeated { fatalError("repeated checkpoint: \(point)") }
    // The last visible journal survives its own removal for the parent's assertions.
    if shouldStop || isScopeJournalPublicationCheckpoint(point) {
      let journal = store.directory.appendingPathComponent("transaction.json")
      do {
        let bytes = try Data(contentsOf: journal)
        try bytes.write(to: root.appendingPathComponent("last-journal"))
      } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      }
    }
    if shouldStop {
      try Data(point.utf8).write(to: root.appendingPathComponent(marker), options: .atomic)
      raise(SIGSTOP)
      // A resumed handshake may select the next stop once, rather than reading on every checkpoint.
      let next =
        (try? String(contentsOf: root.appendingPathComponent("stop-at"), encoding: .utf8)) ?? ""
      checkpointState.withLock { $0.requested = next }
    }
  }
  func recordScopeContention(marker: String) throws {
    let descriptor = open(
      store.directory.appendingPathComponent(".agents.lock").path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC
    )
    guard descriptor >= 0 else { throw CoreError.invalidState("cannot open scope lock to probe") }
    let result = platform_flock(descriptor, LOCK_SH | LOCK_NB)
    let error = errno
    close(descriptor)
    guard result == -1, error == EWOULDBLOCK else {
      throw CoreError.invalidState("writer did not hold the scope lock")
    }
    try Data("contended".utf8).write(to: root.appendingPathComponent(marker), options: .atomic)
  }
  @Sendable func signalContention() throws {
    let signal = try FileHandle(forWritingTo: root.appendingPathComponent("writer-contended"))
    defer { try? signal.close() }
    try signal.write(contentsOf: Data("contended\n".utf8))
  }
  if arguments[2].hasPrefix("acquisition-") {
    let environment = RuntimeEnvironment(
      projectDirectory: root.appendingPathComponent("project"),
      homeDirectory: root.appendingPathComponent("home"), environment: [:],
      acquisitionCacheRoot: root.appendingPathComponent("shared/cache"))
    let cache = AcquisitionCache(environment: environment)
    let key = String(repeating: "a", count: 64)
    switch arguments[2] {
    case "acquisition-publish":
      try cache.write(Data("fixture".utf8), store: .git, key: key, object: "test-commit")
    case "acquisition-read":
      let bytes = try cache.read(.git, key: key, maximumBytes: 1024) { value in
        try stop("leased")
        return value.data
      }
      precondition(bytes == Data("fixture".utf8))
    case "acquisition-clean":
      let result = try cache.apply(cache.preview(.clean), afterDetach: { try stop("detached") })
      precondition(result.isComplete)
    case "acquisition-private-install":
      var environment = environment
      environment.projectDirectory = root.appendingPathComponent(arguments[3])
      environment.credentialedGitHosts = ["127.0.0.1"]
      try FileManager.default.createDirectory(
        at: environment.projectDirectory, withIntermediateDirectories: true)
      let requirement: SourceRequirement =
        arguments.count > 6 ? .revision(arguments[6]) : .branch("main")
      let source = SourceDeclaration(kind: .git, location: arguments[4], requirement: requirement)
      let intent = Declaration(
        agents: [.codex], sources: ["fixture": source],
        skills: ["fixture": .init(select: .names(["fixture"]), mode: .link)])
      let expected = arguments[5] == "applied"
      let applied: Bool
      do {
        try UpdateOperations.withPreparedUpdate(
          .edit(.declaration(intent)), environment: environment
        ) { _ = try $0.apply() }
        applied = true
      } catch {
        if expected { throw error }
        applied = false
      }
      precondition(applied == expected)
    default:
      fatalError("unknown acquisition test operation")
    }
  } else if arguments[2] == "cache-git" {
    try UpdateOperations.withPreparedUpdate(
      .restore(), scope: scope, environment: store.environment,
      checkpoint: { try stop($0) }, { _ = try $0.apply() })
  } else if arguments[2] == "source-archive" {
    try sourceArchiveProbe(
      root: root, input: URL(fileURLWithPath: arguments[4]), checkpoint: { try stop($0) })
  } else if arguments[2].hasPrefix("ledger-") {
    try ledgerProbe(arguments[2], store: store)
  } else if arguments[2].hasPrefix("shared-") {
    try sharedMaterializationProbe(arguments[2], store: store, checkpoint: { try stop($0) })
  } else if arguments[2].hasPrefix("private-") {
    try privateMaterializationProbe(arguments[2], store: store, checkpoint: { try stop($0) })
  } else if arguments[2] == "git-environment" {
    let before = ProcessInfo.processInfo.environment
    let cache = SourceCache(store: store)
    let source = SourceDeclaration(
      kind: .local, location: root.appendingPathComponent("source").path)
    _ = try cache.resolve(source)
    _ = try cache.inspectRevision(source)
    _ = try cache.resolve(source)
    let helper = root.appendingPathComponent("ssh-helper")
    try Data(
      """
      #!/bin/sh
      printf 'protocol=https\\nhost=example.invalid\\n\\n' | \
        git -c credential.helper= \
        -c "credential.helper=!printf 'username=fixture\\npassword=fixture\\n'" credential fill >&2
      exit 1
      """.utf8
    ).write(to: helper)
    let quotedHelper = "'" + helper.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    do {
      try ProcessRunner.git(
        [
          "-c", "core.sshCommand=/bin/sh " + quotedHelper, "-c", "ssh.variant=ssh",
          "ls-remote", "--", "ssh://git@example.invalid/source.git",
        ], operation: .listRemoteReferences, source: "ssh://git@example.invalid/source.git")
      preconditionFailure("SSH helper must fail after reading credentials")
    } catch let error as GitError {
      precondition(error.stderr.contains("username=fixture\npassword=fixture"), error.description)
    }
    precondition(ProcessInfo.processInfo.environment == before)
  } else if arguments[2] == "locked-git" {
    close(STDOUT_FILENO)
    close(STDERR_FILENO)
    if arguments[4] == "all" { close(STDIN_FILENO) }
    try FileLock.withDescriptor(at: root.appendingPathComponent(arguments[3])) { descriptor in
      try Data(String(descriptor).utf8).write(to: root.appendingPathComponent("lock-descriptor"))
      try ProcessRunner.run(
        "/usr/bin/env",
        arguments: [
          "git", "-c", "gc.auto=0", "-c", "maintenance.auto=false",
          "-C", root.appendingPathComponent("repository").path,
          "update-ref", "--no-deref", "-d", "refs/agents-watch/" + arguments[5], arguments[5],
        ], inheritingLock: descriptor)
    }
  } else if arguments[2] == "lock-contender" {
    try FileLock.withLock(
      at: root.appendingPathComponent(arguments[3]),
      checkpoint: { if FileLock.isContentionCheckpoint($0) { try signalContention() } },
      { try Data().write(to: root.appendingPathComponent("lock-acquired")) })
  } else if arguments[2] == "closed-streams" {
    let mask = Int(arguments[3])!
    try FileLock.withDescriptor(at: root.appendingPathComponent("writer.lock")) { descriptor in
      for stream: Int32 in 0...2 where mask & (1 << stream) != 0 { close(stream) }
      let script = """
        if ($ARGV[0]) {
          my $byte;
          my $count = sysread(STDIN, $byte, 1);
          defined($count) && $count == 0 or die 'stdin must provide EOF';
        }
        print STDOUT 'out'; print STDERR 'err';
        """
      let output = try ProcessRunner.run(
        "/usr/bin/perl", arguments: ["-e", script, String(mask & 1)], inheritingLock: descriptor)
      try Data(output.stdout.utf8).write(to: root.appendingPathComponent("stdout"))
      try Data(output.stderr.utf8).write(to: root.appendingPathComponent("stderr"))
    }
  } else if arguments[2] == "automatic-add" {
    let result: String
    do {
      if arguments[3] == "skill" {
        _ = try SkillOperations.add(
          AddOptions(
            source: "source", agents: [.codex], mode: .copy, environment: store.environment))
      } else {
        _ = try InstructionOperations.add(
          InstructionAddOptions(source: "source", agents: [.codex], environment: store.environment))
      }
      result = "applied"
    } catch {
      result = String(describing: error)
    }
    try Data(result.utf8).write(to: root.appendingPathComponent("add-result"))
  } else if arguments[2] == "instruction-list" {
    let units = try InstructionOperations.list(
      source: SourceDeclaration(kind: .local, location: root.appendingPathComponent("source").path),
      environment: store.environment)
    try Data(units.map(\.record.name).joined(separator: "\n").utf8).write(
      to: root.appendingPathComponent("listing-finished"))
  } else if ["watch-subscribe", "watch-acknowledge"].contains(arguments[2]) {
    let watch = WatchOperations(
      discoverSkills: { _ in [] },
      fetchArtifacts: { _ in throw CoreError.unsupported("Git fixture") }, declarations: .manifest,
      checkpoint: { step in
        if step.hasPrefix("mirror."), FileLock.isContentionCheckpoint(step) {
          try signalContention()
        }
      })
    func acknowledge() throws {
      if arguments[2] == "watch-subscribe" {
        try watch.add(
          root.appendingPathComponent("source").path, alias: "source",
          environment: store.environment)
      } else {
        try watch.seen("source", revision: arguments[3], environment: store.environment)
      }
    }
    do { try acknowledge() } catch CoreError.transactionRecovered { try acknowledge() }
    try Data().write(to: root.appendingPathComponent("writer-finished"))
  } else if ["watch-add", "watch-seen", "watch-remove"].contains(arguments[2]) {
    let watch = WatchOperations(
      discoverSkills: { _ in [] },
      fetchArtifacts: { _ in throw CoreError.unsupported("Git fixture") }, declarations: .manifest,
      checkpoint: { try stop($0) })
    if arguments[2] == "watch-add" {
      try watch.add(
        root.appendingPathComponent("source").path, alias: "source", environment: store.environment)
    } else if arguments[2] == "watch-seen" {
      try watch.seen("source", environment: store.environment)
    } else {
      try watch.remove("source", environment: store.environment)
    }
  } else if ["skill-add", "contending-skill-add"].contains(arguments[2]) {
    if arguments[2] == "contending-skill-add" {
      try recordScopeContention(marker: "writer-contended")
    }
    _ = try SkillOperations.add(
      AddOptions(
        source: root.appendingPathComponent("source").path, agents: [.codex],
        skillNames: ["demo"], mode: .edit, environment: store.environment),
      checkpoint: { try stop($0) })
  } else if arguments[2] == "watch-add-artifact" {
    let bytes = Data("---\nname: demo\ndescription: Fixture skill.\n---\nBody\n".utf8)
    let digest = "sha256:" + FileHash.sha256Hex(data: bytes)
    let artifact = WatchArtifact(
      name: "demo",
      artifact: LockedArtifact(
        type: .skillMD, url: "https://watch.example.test/demo/SKILL.md", digest: digest),
      files: ["SKILL.md": bytes], payloads: [digest: bytes])
    let watch = WatchOperations(
      discoverSkills: { _ in [] }, fetchArtifacts: { _ in [artifact] }, declarations: .manifest,
      checkpoint: { try stop($0) })
    try watch.add("https://watch.example.test", alias: "site", environment: store.environment)
  } else if arguments[2] == "watch-recover" {
    do { try store.withLock(checkpoint: { try stop($0) }, {}) } catch CoreError.transactionRecovered
    {
    }
  } else if arguments[2] == "host-toggle-publication" {
    try HostPluginConfigurationRoute.codex.edit(
      store: store, maximumFileBytes: 4096, checkpoint: { try stop($0) },
      transform: { before in
        (before ?? Data()) + Data("[plugins.'demo@test']\nenabled = false\n".utf8)
      })
  } else if arguments[2] == "publication-recover" {
    let outcome = TransactionOutcome()
    let result: String
    do {
      try store.withLock(
        checkpoint: { try stop($0, marker: "recovery-ready") }, outcome: outcome, {})
      result = "clean"
    } catch CoreError.transactionRecovered { result = "recovered" } catch {
      result = "unresolved: \(error)"
    }
    try Data(result.utf8).write(to: root.appendingPathComponent("recovery-result"))
  } else if arguments[2] == "publication" {
    let outcome = TransactionOutcome()
    var failure = ""
    do {
      try store.withLock(outcome: outcome) {
        let transaction = FileTransaction(store: store, outcome: outcome) {
          try Data(String(describing: outcome.disposition).utf8).write(
            to: root.appendingPathComponent("stopped-outcome"))
          try stop($0)
        }
        try transaction.replace(
          root.appendingPathComponent("GEMINI.md"), with: .data(Data("auxiliary postimage".utf8)))
        let target =
          arguments[4] == "crossParentReplace"
          ? root.appendingPathComponent(".agents/skills/target")
          : root.appendingPathComponent("AGENTS.md")
        switch arguments[4] {
        case "directoryReplace":
          let source = root.appendingPathComponent("new")
          try transaction.replace(
            target, with: .copy(source), expectedHash: "sha256:" + FileHash.folderHash(source))
        case "directoryDelete": try transaction.delete(target)
        case "symlinkCreate":
          try transaction.replace(target, with: .link(root.appendingPathComponent("new")))
        default: try transaction.replace(target, with: .data(Data("postimage".utf8)))
        }
        try transaction.commit()
      }
    } catch { failure = String(describing: error) }
    try Data((String(describing: outcome.disposition) + "\n" + failure).utf8).write(
      to: root.appendingPathComponent("publication-result"))
  } else if arguments[2] == "recover" {
    if scope == .user {
      do {
        try store.withLock(checkpoint: { try stop($0, marker: "recovery-ready") }, {})
      } catch CoreError.transactionRecovered {}
    } else {
      try FileLock.withLock(at: store.directory.appendingPathComponent(".agents.lock")) {
        _ = try FileTransaction.recover(store: store) { try stop($0, marker: "recovery-ready") }
      }
    }
  } else if arguments[2] == "read" {
    try Data().write(to: root.appendingPathComponent("reader-started"))
    // The reader waits for the writer lock and reports, rather than replays, pending recovery.
    do { _ = try store.loadResolved() } catch CoreError.recoveryPending {}
    try Data().write(to: root.appendingPathComponent("reader-finished"))
  } else if arguments[2] == "lifecycle-crash" {
    let home = URL(fileURLWithPath: arguments[4])
    let admin = URL(fileURLWithPath: arguments[5])
    let environment = RuntimeEnvironment(
      projectDirectory: root, homeDirectory: home,
      environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"])
    let killAt = arguments[3]
    let request = ExecutionIntent.edit(.edits([.setDefaultAgents([.codex])]))
    try runAsync(functionalSync: functionalSync) {
      try await LifecycleOperations.$administratorDirectoryForTesting.withValue(admin) {
        let review = try UpdateOperations.previewLifecycle(
          request, intent: .install, environment: environment)
        let attempted = await LifecycleOperations.$transactionCheckpointForTesting.withValue({
          step in
          if step == killAt { _ = kill(getpid(), SIGKILL) }
        }) {
          await UpdateOperations.perform(review)
        }
        switch attempted {
        case .completed(let operation): _ = try operation.package.result.get()
        case .alreadyRunning: throw CoreError.invalidState("Synthetic review was already running.")
        }
        throw CoreError.invalidState("Synthetic crash checkpoint was not reached.")
      }
    }
  } else if arguments[2] == "combined-crash" {
    _ = try UpdateOperations.withPreparedUpdate(
      scope: scope, environment: store.environment,
      checkpoint: { step in
        if arguments[3] == "between-kinds", step.hasPrefix("entry.") && step.hasSuffix(".applied") {
          let journal =
            try JSONSerialization.jsonObject(
              with: Data(contentsOf: store.directory.appendingPathComponent("transaction.json")))
            as! [String: Any]
          let entries = journal["entries"] as! [[String: Any]]
          let firstInstruction = entries.firstIndex {
            ($0["path"] as! String).hasPrefix("instructions-")
          }!
          if step == "entry.\(firstInstruction - 1).applied" { try stop("between-kinds") }
        } else {
          try stop(step)
        }
      },
      { update in
        try stop("prepared")
        return try update.apply()
      })
  } else if arguments[2] == "combined-contender" {
    try recordScopeContention(marker: "contender-started")
    switch arguments[3] {
    case "skills":
      _ = try SkillOperations.updateInstalled(
        scope: scope, environment: store.environment, apply: true)
    case "instructions":
      _ = try InstructionOperations.updateInstalled(
        scope: scope, environment: store.environment, apply: true)
    case "watch":
      _ = try SkillOperations.watchOperations().remove(
        "fixture", scope: scope, environment: store.environment)
    case "preview": _ = try UpdateOperations.preview(scope: scope, environment: store.environment)
    default: _ = try store.loadResolved()
    }
    try Data().write(to: root.appendingPathComponent("contender-finished"))
  } else if arguments[2] == "pause" {
    try stop("paused")
  } else if arguments[2] == "unstopped-marker" {
    // The marker exists but the process never stops, as when it is killed before its self-stop.
    try Data().write(to: root.appendingPathComponent("ready"), options: .atomic)
    while true { sleep(1) }
  } else if arguments[2] == "create-scope" {
    try FileLock.withLock(
      at: store.directory.appendingPathComponent(".agents.lock"), checkpoint: { try stop($0) },
      {
        try Data().write(to: root.appendingPathComponent("lock-acquired"))
      })
  } else {
    let createdSkill =
      arguments[2] == "crash" && scope == .user
      ? try store.skillInstallationTarget(for: .claudeCode, named: "created") : nil
    try store.withLock(
      footprint: createdSkill?.footprint ?? [], installations: createdSkill.map { [$0] } ?? []
    ) {
      if arguments[2] == "cache-content" || arguments[2] == "cache-bytes" {
        let cache = SourceCache(store: store) { try stop($0) }
        let ledger = try store.readLedger()
        guard let resource = ledger.resources["resource"]
        else {
          throw CoreError.invalidState("missing fixture resource")
        }
        if arguments[2] == "cache-content", let artifact = resource.artifact {
          _ = try cache.materializeArtifact(
            root.appendingPathComponent("new"), digest: artifact.digest, hash: resource.hash)
        } else if arguments[2] == "cache-bytes", let artifact = resource.artifact {
          _ = try cache.storeArtifact(
            Data(contentsOf: root.appendingPathComponent("payload")), digest: artifact.digest)
        } else {
          throw CoreError.invalidState("missing fixture pin")
        }

      } else if arguments[2] == "inspection-transaction" {
        let transaction = FileTransaction(store: store) { try stop($0) }
        try transaction.replace(
          AgentRegistry.installSkillsDirectory(
            for: .codex, scope: scope, environment: store.environment
          ).appendingPathComponent("target"), with: .copy(root.appendingPathComponent("new")))
        try transaction.delete(
          InstructionLocations.file(for: .codex, scope: scope, environment: store.environment)!)
        try transaction.replace(
          InstructionLocations.file(for: .geminiCLI, scope: scope, environment: store.environment)!,
          with: .data(Data("New instructions\n".utf8)))
        try transaction.replace(
          store.declarationURL, with: .data(manifestText("defaultAgents: [\"cursor\"]\n")))
        try transaction.replace(
          store.resolvedURL,
          with: .data(try ResolvedLedgerCodec.encode(ResolvedLedger(), limits: .standard)))
        try transaction.commit()
      } else if arguments[2] == "watch-crash" {
        let baseline = try StatePrecondition(store: store)
        let previous = try store.readDeclaration(prepared: baseline)
        var declaration = previous
        declaration.watch = ["source"]
        let watch = WatchState(sources: [
          "local:/source": WatchSourceState(seen: .revision(String(repeating: "b", count: 40)))
        ])
        let transaction = FileTransaction(store: store) { try stop($0) }
        try store.stageDeclaration(
          store.planDeclaration(declaration, replacing: previous, prepared: baseline),
          in: transaction, prepared: baseline)
        try transaction.replace(store.watchURL, with: .data(StateStore.encode(watch)))
        try transaction.commit()
      } else if arguments[2] == "writer" {
        for index in 0..<5 {
          let baseline = try StatePrecondition(store: store)
          let previous = try store.readDeclaration(prepared: baseline)
          var declaration = previous
          declaration.sources["\(arguments[3])-\(index)"] = SourceDeclaration(
            kind: .local, location: root.appendingPathComponent("\(arguments[3])-\(index)").path)
          usleep(10_000)
          let transaction = FileTransaction(store: store)
          try store.stageDeclaration(
            store.planDeclaration(declaration, replacing: previous, prepared: baseline),
            in: transaction, prepared: baseline)
          try transaction.commit()
        }
      } else {
        let transaction = FileTransaction(store: store) { step in
          try stop(step)
        }
        try transaction.replace(
          AgentRegistry.installSkillsDirectory(
            for: .codex, scope: scope, environment: store.environment
          )
          .appendingPathComponent("target"), with: .copy(root.appendingPathComponent("new")))
        try transaction.replace(
          store.declarationURL, with: .data(manifestText("defaultAgents: [\"codex\"]\n")))
        var ledger = ResolvedLedger()
        ledger.sources["local:/new"] = LedgerSource(kind: .local, revision: "live")
        try transaction.replace(store.resolvedURL, with: .data(StateStore.encode(ledger)))
        try transaction.delete(
          store.cacheDirectory.appendingPathComponent("artifact-content/pruned"))
        if let createdSkill {
          try transaction.replaceSkill(
            createdSkill, with: .link(root.appendingPathComponent("new")))
        } else {
          try transaction.replace(
            AgentRegistry.installSkillsDirectory(
              for: .claudeCode, scope: scope, environment: store.environment
            ).appendingPathComponent("created"), with: .link(root.appendingPathComponent("new")))
        }
        try transaction.replace(
          InstructionLocations.file(for: .codex, scope: scope, environment: store.environment)!,
          with: .data(Data("new instructions".utf8)))
        try transaction.commit()
      }
    }

  }
}
