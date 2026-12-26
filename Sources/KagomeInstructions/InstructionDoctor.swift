import Foundation
import KagomeCore
import KagomeManifest

extension InstructionOperations {
  /// Audits disk, state and upstream refs without fetching objects, creating locks or recovering transactions.
  /// Supply Codex's effective settings to include trusted project, profile or policy overrides.
  /// Without them, discovery uses top-level user configuration and defaults.
  public static func doctor(
    scope: InstallScope = .project, environment: RuntimeEnvironment = RuntimeEnvironment(),
    codexConfiguration: CodexInstructionConfiguration? = nil
  ) throws -> InstructionDoctorReport {
    let store = StateStore(scope: scope, environment: environment)
    let other = try otherScope(for: store)
    return try store.withReadLock(
      onPendingRecovery: {
        recoveryReport(
          store: store, recovery: FileTransaction.recoveryDiagnostic(store: store), other: other)
      },
      {
        try doctor(
          store: store, declaration: store.readDeclaration(), ledger: store.readLedger(),
          checkout: store.readCheckoutState(), hasLock: store.ledgerBytes(limits: .standard) != nil,
          other: other, codexConfiguration: codexConfiguration)
      })
  }

  package struct OtherScope {
    let sections: [LockedSection]?
    let diagnostics: [InstructionDiagnostic]
  }

  private static func pendingRecovery(
    _ store: StateStore, _ recovery: TransactionRecoveryDiagnostic
  ) -> InstructionDiagnostic {
    InstructionDiagnostic(
      kind: recovery.requiresOwner ? .unresolvedTransaction : .pendingRecovery,
      message: recovery.message, path: store.stateDirectory)
  }

  package static func otherScope(for store: StateStore) throws -> OtherScope {
    let other = StateStore(
      scope: store.scope == .project ? .user : .project, environment: store.environment)
    return try other.withReadLock(
      onPendingRecovery: {
        OtherScope(
          sections: nil,
          diagnostics: [pendingRecovery(other, FileTransaction.recoveryDiagnostic(store: other))])
      },
      {
        _ = try other.readDeclaration()
        return OtherScope(sections: try other.readResolved().instructions.sections, diagnostics: [])
      })
  }

  package static func recoveryReport(
    store: StateStore, recovery: TransactionRecoveryDiagnostic, other: OtherScope
  ) -> InstructionDoctorReport {
    InstructionDoctorReport(
      root: store.scope == .project
        ? store.environment.projectDirectory : store.environment.homeDirectory,
      diagnostics: other.diagnostics + [pendingRecovery(store, recovery)])
  }

  package static func doctor(
    store: StateStore, declaration: Declaration, ledger: ResolvedLedger,
    checkout: CheckoutState?, hasLock: Bool, other: OtherScope,
    codexConfiguration: CodexInstructionConfiguration? = nil
  ) throws -> InstructionDoctorReport {
    let scope = store.scope
    let environment = store.environment
    let root = scope == .project ? environment.projectDirectory : environment.homeDirectory
    let otherSections = other.sections
    let roots = store.ledgerRoots(recordedIn: ledger)
    let lock = try ledger.domainProjection(roots: roots)
    let deployments = try Dictionary(
      ledger.deployments.filter { InstructionLocations.isInstructionFormat($0.route) }.map {
        (try ledger.instructionTargetKey($0.target, roots: roots), $0)
      }, uniquingKeysWith: { _, latest in latest })
    var diagnostics = other.diagnostics
    func report(_ kind: InstructionDiagnostic.Kind, _ message: String, _ path: URL? = nil) {
      diagnostics.append(InstructionDiagnostic(kind: kind, message: message, path: path))
    }
    if !hasLock,
      declaration.components.contains(where: {
        if case .instructions(let s) = $0 {
          !s.sectionReferences.isEmpty || !s.prompts.isEmpty
        } else {
          false
        }
      })
    {
      report(
        .missingLock, "Instruction declaration has no lock; update can reconstruct it.",
        store.resolvedURL)
    }
    if hasLock, let checkout {
      let applied = checkout.appliedLedger
      let appliedRoots = store.ledgerRoots(recordedIn: applied)
      for prior in applied.deployments
      where InstructionLocations.isInstructionFormat(prior.route) {
        let key = try applied.instructionTargetKey(prior.target, roots: appliedRoots)
        guard deployments[key] == nil else { continue }
        let file = InstructionLocations.physical(try prior.target.resolve(roots: appliedRoots))
        if let code = InstructionCompatibility.retiredStatus(prior, at: file, state: checkout) {
          report(.drift, code, file)
        }
      }
    }
    let targets = InstructionTargets(store: store)
    let policy = try SourcePolicySnapshot(store: store)
    let inputs = try InstructionDoctor.auditInputs(
      ledger, roots: roots, store: store, sourcePolicy: policy.effective)
    diagnostics += inputs.diagnostics
    var changedOwnPaths = Set<String>()
    if scope == .project {
      let project = environment.projectDirectory.resolvingSymlinksInPath()
      let records =
        lock.instructions.sections + lock.instructions.chatgpt.values.flatMap(\.sections)
      var seen = Set<String>()
      for record in records
      where record.source == InstructionSources.own && seen.insert(record.path).inserted {
        let file = project.appendingPathComponent(record.path)
        let current = try FileSystem.readUnlessDenied(at: file)
        if current.map(Instructions.hash) != record.hash {
          changedOwnPaths.insert(record.path)
          report(
            .ownChanged,
            "Own instructions file changed since the lock; run 'facet update': \(record.name)",
            file)
        }
      }
    }
    // Targets already reported as unreadable; the Codex chain must not report them again.
    var unreadableTargets = Set<String>()
    for (key, target) in lock.instructions.targets.sorted(by: { $0.key < $1.key }) {
      do {
        let file = try InstructionLocations.file(for: key, store: store)
        let deployment = deployments[key]
        if let rule = deployment.flatMap({ InstructionLocations.Rule(rawValue: $0.route) }) {
          let agent = rule.agent.displayName
          if let bytes = try InstructionTargets.read(file) {
            if !InstructionCompatibility.ownsRule(
              rule, bytes, leaf: file.lastPathComponent, scope: store.scope)
            {
              report(.foreignTarget, "\(agent) rule has lost its ownership marker.", file)
            } else if Instructions.hash(bytes) != target.blockHash {
              report(.drift, "\(agent) rule differs from its lock.", file)
            }
          } else {
            report(.missingTarget, "Managed \(agent) rule is missing.", file)
          }
          continue
        }
        let bytes: Data?
        do {
          bytes = try InstructionTargets.read(file)
        } catch {
          unreadableTargets.insert(file.resolvingSymlinksInPath().path)
          throw error
        }
        if target.import != nil {
          switch try Instructions.detectDrift(
            in: bytes ?? Data(), lockedBlockHash: target.blockHash)
          {
          case .clean: break
          case .missing: report(.missingTarget, "Claude import block is missing.", file)
          case .drifted: report(.drift, "Claude import block differs from its lock.", file)
          }
          continue
        }
        if let bytes, !Instructions.isOwned(bytes) {
          report(.foreignTarget, "Target file was not generated by agents.", file)
        } else if let bytes, Instructions.hash(bytes) != target.blockHash {
          report(.drift, "Generated instructions differ from their lock.", file)
        } else if bytes == nil {
          report(.missingTarget, "Generated instructions file is missing.", file)
        }
        if let deployment, deployment.route == "agents/instructions" {
          let components = deployment.owners.compactMap { ledger.components[$0] }
          let healthy = components.allSatisfy { component in
            component.resources.allSatisfy { inputs.bytes[$0] != nil }
              && !component.resources.contains { id in
                guard let resource = ledger.resources[id],
                  let source = ledger.sources[resource.source]
                else { return false }
                return source.revision == "live" && source.location?.root == "project"
                  && changedOwnPaths.contains(resource.path)
              }
          }
          if healthy {
            var seen = Set<String>()
            let sections = try components.compactMap { component -> InstructionSection? in
              guard let id = component.resources.first, seen.insert(id).inserted,
                let bytes = inputs.bytes[id], let resource = ledger.resources[id]
              else { return nil }
              return try Instructions.validateSource(
                bytes, id: resource.path, allowRestrictions: true)
            }
            if !sections.isEmpty {
              let text = try Instructions.render(sections)
              for problem in targets.linkProblems(in: text, file: file, key: key) {
                report(.invalidLink, "Link '\(problem.destination)' \(problem.reason).", file)
              }
            }
          }
        }
      } catch {
        report(.invalidTarget, "\(key): \(error)")
      }
    }
    if let otherSections {
      let duplicates = Instructions.sectionsInBothScopes(
        user: (scope == .user ? lock.instructions.sections : otherSections).map(
          InstructionSources.identity),
        project: (scope == .project ? lock.instructions.sections : otherSections).map(
          InstructionSources.identity))
      for id in duplicates {
        report(.duplicateScope, "Section is installed at both scopes: \(id)")
      }
    }
    let selections = declaration.components.compactMap {
      component -> InstructionsDeclaration? in
      if case .instructions(let selection) = component { selection } else { nil }
    }
    let declaredAgents =
      selections.isEmpty
      ? declaration.defaultAgents
      : selections.flatMap { $0.agents ?? declaration.defaultAgents }
    let agents = Set(lock.instructions.targets.values.flatMap(\.agents)).union(declaredAgents)
    let claudeTargets = lock.instructions.targets.filter {
      $0.value.import == nil && $0.value.agents.contains(.claudeCode)
    }.keys.sorted()
    if scope == .project, !claudeTargets.isEmpty {
      do {
        let rootFiles = try targets.claudeFiles()
        if claudeTargets.contains("AGENTS.md"),
          case .needsImport(let path) = try ClaudeForwarding.classify(rootFiles)
        {
          report(
            .claudeForwarding, "Claude file does not forward to the project's AGENTS.md.",
            environment.projectDirectory.appendingPathComponent(path.rawValue))
        }
        // Claude Code reads a nested AGENTS.md only while no Claude file exists at the project
        // root or in its own directory, unless that directory's Claude file imports it.
        for key in claudeTargets where key != "AGENTS.md" {
          let directory = (key as NSString).deletingLastPathComponent
          let folder = environment.projectDirectory.appendingPathComponent(directory)
          let files = try targets.claudeFiles(in: folder)
          if case .needsImport(let path) = try ClaudeForwarding.classify(files) {
            report(
              .claudeForwarding,
              "Claude Code reads this file instead of \(key); import AGENTS.md from it.",
              folder.appendingPathComponent(path.rawValue))
          } else if files.isEmpty, let hiding = rootFiles.first {
            report(
              .claudeForwarding,
              "Claude Code does not read \(key) while \(hiding.path.rawValue) exists at the project root; add a Claude file in \(directory) that imports AGENTS.md.",
              folder.appendingPathComponent("AGENTS.md"))
          }
        }
      } catch { report(.claudeForwarding, "Cannot inspect Claude forwarding: \(error)") }
      let userClaude = InstructionLocations.file(
        for: .claudeCode, scope: .user, environment: environment)?.resolvingSymlinksInPath()
      for directory in InstructionDoctor.ancestors(of: environment.projectDirectory)
      where otherSections != nil {
        for path in ClaudeInstructionPath.allCases {
          let file = directory.appendingPathComponent(path.rawValue)
          if file.resolvingSymlinksInPath() != userClaude,
            FileManager.default.fileExists(atPath: file.path)
          {
            report(
              .claudeAncestor,
              "Ancestor Claude file can hide project AGENTS.md; it is outside this scope.", file
            )
          }
        }
      }
    }
    if agents.contains(.codex), scope == .user || otherSections != nil {
      diagnostics += InstructionDoctor.codex(
        scope: scope, environment: environment, lock: lock, configuration: codexConfiguration,
        reportedUnreadable: unreadableTargets)
    }
    diagnostics += InstructionSourceDiagnostics.inspect(
      store: store, declaration: declaration, ledger: ledger, roots: roots,
      sourcePolicy: policy.effective,
      bundledSources: try ledger.bundledSourceIdentities(in: store, roots: roots))
    return InstructionDoctorReport(
      root: root,
      diagnostics: diagnostics)
  }

  /// Audits explicit project roots independently. An unreadable scope becomes a diagnostic;
  /// no project is repaired and no source cache is populated.
  public static func doctor(
    projectRoots: [URL], environment: RuntimeEnvironment = RuntimeEnvironment(),
    codexConfiguration: ((URL) throws -> CodexInstructionConfiguration)? = nil
  ) -> [InstructionDoctorReport] {
    var seen = Set<String>()
    return projectRoots.compactMap { root in
      let root = root.standardizedFileURL
      guard seen.insert(root.path).inserted else { return nil }
      var runtime = environment
      runtime.projectDirectory = root
      do {
        return try doctor(
          scope: .project, environment: runtime, codexConfiguration: codexConfiguration?(root))
      } catch {
        return InstructionDoctorReport(
          root: root,
          diagnostics: [
            InstructionDiagnostic(
              kind: .stateUnavailable, message: String(describing: error), path: root)
          ])
      }
    }
  }
}

private enum InstructionDoctor {
  static func auditInputs(
    _ ledger: ResolvedLedger, roots: [String: URL], store: StateStore,
    sourcePolicy: EffectiveSourcePolicy
  ) throws -> (bytes: [String: Data], diagnostics: [InstructionDiagnostic]) {
    let components = ledger.components.values.filter { $0.kind == "instructions" }
    let ids = Set(components.flatMap(\.resources))
    let units = Dictionary(grouping: components.filter { !$0.resources.isEmpty }) {
      $0.resources[0]
    }
    let pins = try LedgerGitPin.collect(ledger, roots: roots, ids: ids)
    let pinByResource = Dictionary(
      uniqueKeysWithValues: pins.values.flatMap { pin in
        pin.resources.keys.map { ($0, pin) }
      })
    let cache = SourceCache(store: store, sourcePolicy: sourcePolicy)
    return try SourceResolutionSession.withTemporaryRead(store: store, sourcePolicy: sourcePolicy) {
      session in
      var inputs: [String: Data] = [:]
      var diagnostics: [InstructionDiagnostic] = []
      var support: [RetentionReferences.Git: Result<URL, any Error>] = [:]
      for id in ids.sorted() {
        guard let resource = ledger.resources[id] else { continue }
        let identity = try ledger.sourceIdentity(resource.source, roots: roots)
        let source = try ledger.rootSource(resource.source)
        var path: URL?
        do {
          let bytes: Data
          if let pin = pinByResource[id] {
            let destination = cache.materializedURL(
              sourceID: pin.key.source, revision: pin.key.revision)
            path = try PathSafety.resolvedChild(base: destination, subpath: resource.path)
            guard
              let tree = try cache.existingPinnedTree(
                sourceID: pin.key.source, revision: pin.key.revision)
            else { throw CoreError.notFound("materialized instruction input") }
            var canonical: URL?
            if resource.support.contains(where: { $0.kind == .file }) {
              if support[pin.key] == nil {
                support[pin.key] = Result { try session.lockedGitTree(pin, offline: true) }
              }
              canonical = try support[pin.key]!.get()
            }
            try pin.verify(resource, in: tree, authenticatingSupportFrom: canonical)
            bytes = try FileSystem.read(at: pin.file(resource, in: tree))
          } else if let archive = source.archive, resource.kind == .archive,
            let transport = source.transport
          {
            let tree = cache.archiveTree(transport: transport, evidence: archive)
            let file = try PathSafety.resolvedChild(base: tree, subpath: resource.path)
            path = file
            try InstructionSnapshotReader.requireNoLinks(
              file,
              in: .init(
                snapshot: .init(source: identity, revision: source.revision),
                pin: nil, root: tree))
            bytes = try FileSystem.read(at: file)
          } else {
            guard
              let object = resource.entries.first(where: { $0.path == "." && $0.kind == .file })?
                .object,
              let content = ledger.contentObjects[object]
            else { throw CoreError.invalidState("missing locked instruction content") }
            bytes = content
          }
          guard Instructions.hash(bytes) == resource.hash else {
            throw CoreError.invalidState("locked instruction digest mismatch")
          }
          if let records = units[id] {
            let section = try Instructions.validateSource(
              bytes, id: resource.path, allowRestrictions: true)
            guard
              records.allSatisfy({
                ($0.payload.object?["sourceHash"]?.text ?? resource.hash) == section.hash
              })
            else { throw CoreError.invalidState("locked instruction section digest mismatch") }
          }
          inputs[id] = bytes
        } catch {
          diagnostics.append(
            .init(
              kind: .stateUnavailable,
              message:
                "Cannot verify locked instruction input \(identity) at \(source.revision)/\(resource.path): \(error)",
              path: path))
        }
      }
      let appends = try Set(
        components.compactMap {
          try $0.payload.object?["localAppend"].map(LedgerLocation.init(ledgerValue:))
        })
      for appendix in appends.sorted(by: { ($0.root ?? "", $0.path) < ($1.root ?? "", $1.path) }) {
        let path = try appendix.resolve(roots: roots)
        do {
          _ = try appendix.readContainedFile(roots: roots)
        } catch {
          diagnostics.append(
            .init(
              kind: .stateUnavailable,
              message: "Cannot read instruction appendix \(appendix.path): \(error)",
              path: path))
        }
      }
      return (inputs, diagnostics)
    }
  }

  static func ancestors(of root: URL) -> [URL] {
    var result: [URL] = []
    var cursor = root.resolvingSymlinksInPath()
    while cursor.path != "/" {
      cursor.deleteLastPathComponent()
      result.append(cursor)
    }
    return result
  }

  /// `reportedUnreadable` holds resolved paths the caller already reported as unreadable.
  static func codex(
    scope: InstallScope, environment: RuntimeEnvironment, lock: ResolvedState,
    configuration supplied: CodexInstructionConfiguration?,
    reportedUnreadable: Set<String> = []
  ) -> [InstructionDiagnostic] {
    var result: [InstructionDiagnostic] = []
    let user = InstructionLocations.file(for: .codex, scope: .user, environment: environment)!
    let config = user.deletingLastPathComponent().appendingPathComponent("config.toml")
    var configuration = supplied ?? CodexInstructionConfiguration()
    do {
      if supplied == nil, FileManager.default.fileExists(atPath: config.path) {
        configuration = try CodexInstructionConfiguration(FileSystem.read(at: config))
      }
    } catch {
      result.append(
        InstructionDiagnostic(
          kind: .invalidConfiguration,
          message: "Cannot read instruction discovery configuration: \(error)",
          path: config))
    }
    let store = StateStore(scope: scope, environment: environment)
    func managed(_ file: URL) -> Bool {
      lock.instructions.targets.contains { key, value in
        value.agents.contains(.codex)
          && (try? InstructionLocations.file(for: key, store: store))
            == InstructionLocations.physical(file)
      } || content(file).map(Instructions.isGenerated) == true
    }
    var unreadable = reportedUnreadable
    func content(_ file: URL) -> Data? {
      var isDirectory: ObjCBool = false
      guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory),
        !isDirectory.boolValue
      else { return nil }
      do {
        return try FileSystem.readUnlessDenied(at: file) ?? Data()
      } catch {
        // The chain visits a file once per leaf and once for ownership; report it once.
        if unreadable.insert(file.resolvingSymlinksInPath().path).inserted {
          result.append(
            InstructionDiagnostic(
              kind: .invalidTarget, message: "Cannot read instructions: \(error)", path: file))
        }
        return Data()
      }
    }
    func blank(_ data: Data) -> Bool {
      String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    // The user file is loaded separately, without a size limit; only an override can hide it.
    if scope == .user {
      let override = user.deletingLastPathComponent().appendingPathComponent("AGENTS.override.md")
      if let data = content(override), !blank(data), managed(user) {
        result.append(
          InstructionDiagnostic(
            kind: .codexOverride, message: "AGENTS.override.md hides a managed AGENTS.md.",
            path: override))
      }
      return result
    }
    // A project chain runs from the nearest root marker down to the working directory. The first
    // regular file per directory wins, even an empty one; whitespace-only files add nothing.
    let project = environment.projectDirectory.resolvingSymlinksInPath()
    var leaves = [project]
    for key in lock.instructions.targets.keys where key.hasSuffix("/AGENTS.md") {
      if let file = try? InstructionLocations.file(for: key, store: store) {
        leaves.append(file.deletingLastPathComponent())
      }
    }
    var hidden = Set<String>()
    for leaf in leaves {
      let candidates = [leaf] + ancestors(of: leaf)
      let root = candidates.firstIndex { directory in
        configuration.rootMarkers.contains {
          FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
      }
      let chain = root.map { Array(candidates[...$0].reversed()) } ?? [leaf]
      var loaded: [(URL, Int)] = []
      for directory in chain {
        let names = ["AGENTS.override.md", "AGENTS.md"] + configuration.fallbackNames
        guard
          let (file, data) = names.lazy.compactMap({ name -> (URL, Data)? in
            let file = directory.appendingPathComponent(name)
            return content(file).map { (file, $0) }
          }).first
        else { continue }
        if file.lastPathComponent == "AGENTS.override.md",
          managed(directory.appendingPathComponent("AGENTS.md")),
          hidden.insert(file.path).inserted
        {
          result.append(
            InstructionDiagnostic(
              kind: .codexOverride, message: "AGENTS.override.md hides a managed AGENTS.md.",
              path: file))
        }
        if !blank(data) { loaded.append((file, data.count)) }
      }
      let bytes = loaded.reduce(0) { $0 + $1.1 }
      if bytes > configuration.maxBytes {
        result.append(
          InstructionDiagnostic(
            kind: .codexSize,
            message:
              "Codex project instructions are \(bytes) bytes, exceeding project_doc_max_bytes (\(configuration.maxBytes)): \(loaded.map { $0.0.path }.joined(separator: ", "))",
            path: leaf))
      }
    }
    return result
  }
}
