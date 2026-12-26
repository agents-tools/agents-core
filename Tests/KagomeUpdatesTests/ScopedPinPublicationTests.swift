import Foundation
import KagomeUpdates
import StateTestSupport
import Testing

@testable import KagomeCore

@Suite("Scoped pin publication", .functionalFileSystem)
struct ScopedPinPublicationTests {
  @Test(arguments: [
    TransactionCheckpoint.copy(
      0, .init(path: TransactionSlot.staged.name(0), step: .directoryCreated)
    ).name,
    TransactionCheckpoint.copy(
      0, .init(path: TransactionSlot.staged.name(0) + "/instructions.md", step: .entryCopied)
    ).name,
    TransactionCheckpoint.progress(0, .ready).name,
    TransactionCheckpoint.publication(0, .created).name,
    TransactionCheckpoint.persisted(.committed, .terminal, .renamed).name,
  ])
  func interruptedRestoreRecoversAndRetries(_ checkpoint: String) throws {
    let fixture = try UpdateFixture(source: .realGit)
    let source = fixture.repo
    let payload = Data("pinned content".utf8)
    try payload.write(to: source.appendingPathComponent("instructions.md"))
    try fixture.commit()
    let revision = try fixture.git(["rev-parse", "HEAD"])
    let environment = fixture.environment
    let store = fixture.store
    let sourceID = try SourceDeclaration(kind: .local, location: source.path).identity(
      environment: environment)
    let destination = SourceCache(store: store).materializedURL(
      sourceID: sourceID, revision: revision)
    var ledger = ResolvedLedger()
    ledger.sources["source"] = .init(
      kind: .local, location: .init(kind: .absolute, path: source.path), revision: revision)
    ledger.resources["resource"] = .init(
      kind: .git, source: "source", path: "instructions.md",
      hash: "sha256:" + FileHash.sha256Hex(data: payload),
      entries: [.init(path: ".", kind: .file, executable: false, byteCount: payload.count)])
    try store.save(declaration: Declaration(), ledger: ledger)
    let original = try Data(contentsOf: store.resolvedURL)
    let child = try launch(fixture, command: "cache-git", argument: checkpoint)
    defer { terminate(child) }
    try waitFor("ready", fixture: fixture, child: child)
    terminate(child)
    #expect(throws: CoreError.transactionRecovered(store.stateDirectory.path)) {
      try store.withLock {}
    }
    try UpdateOperations.withPreparedUpdate(.restore(), environment: environment) {
      _ = try $0.apply()
    }
    #expect(try Data(contentsOf: destination.appendingPathComponent("instructions.md")) == payload)
    #expect(try Data(contentsOf: store.resolvedURL) == original)
  }
}

extension ScopedPinPublicationTests {
  @Test func combinedShrinksLegacyPinAndRestoresOnlyMissingPin() throws {
    let fixture = try UpdateFixture(source: .realGit)
    try fixture.install(mode: .link, agents: [.codex])
    let revision = try fixture.git(["rev-parse", "HEAD"])
    let source = SourceDeclaration(kind: .local, location: fixture.repo.path)
    let identity = try source.identity(environment: fixture.environment)
    let root = SourceCache(store: fixture.store).materializedURL(
      sourceID: identity, revision: revision)
    let ledger = try FileSnapshot.read(at: fixture.store.resolvedURL)
    let target = try FileSnapshot.read(at: fixture.target())
    var limits = LedgerLimits.standard
    limits.resourceBytes = 128 * 1024
    let preview = try FileSnapshot.$captureLimits.withValue(limits) {
      let old = root.appendingPathComponent("legacy-large")
      try Data([0]).write(to: old)
      let file = try FileHandle(forWritingTo: old)
      try file.truncate(atOffset: UInt64(limits.resourceBytes) + 1)
      try file.close()
      let filtered = try UpdateOperations.preview(
        .update(.init(kinds: [.instructions])), environment: fixture.environment)
      #expect(!filtered.hasChanges)
      #expect(FileManager.default.fileExists(atPath: old.path))
      let preview = try fixture.preview()
      #expect(preview.hasChanges)
      var points: [String] = []
      try UpdateOperations.withPreparedUpdate(
        environment: fixture.environment, checkpoint: { points.append($0) },
        { _ = try $0.apply(ifUnchangedFrom: preview.displayedFingerprint) })
      #expect(!FileManager.default.fileExists(atPath: old.path))
      #expect(try FileSnapshot.read(at: fixture.store.resolvedURL) == ledger)
      #expect(try FileSnapshot.read(at: fixture.target()) == target)
      #expect(points.filter { $0.hasPrefix("entry.") && $0.hasSuffix(".ready") }.count == 1)
      #expect(!points.contains { $0.contains("objects.synced") })
      return preview
    }
    let healthy = try fixture.preview()
    #expect(!healthy.hasChanges)
    #expect(healthy.displayedFingerprint != preview.displayedFingerprint)

    try FileManager.default.removeItem(at: root)
    let missing = ExecutionIntent.restore(offline: true)
    let restore = try UpdateOperations.preview(missing, environment: fixture.environment)
    #expect(restore.hasChanges)
    try UpdateOperations.withPreparedUpdate(missing, environment: fixture.environment) {
      _ = try $0.apply(ifUnchangedFrom: restore.displayedFingerprint)
    }
    #expect(try FileSnapshot.read(at: fixture.store.resolvedURL) == ledger)
    #expect(try FileSnapshot.read(at: fixture.target()) == target)
    #expect(!(try UpdateOperations.preview(missing, environment: fixture.environment)).hasChanges)
  }

  @Test func filteredInstructionUpdateAcceptsEditedRootSkill() throws {
    let fixture = try UpdateFixture(source: .realGit)
    let live = fixture.root.appendingPathComponent("live")
    let skill = live.appendingPathComponent("SKILL.md")
    try fixture.write("---\nname: live\ndescription: live\n---\n\nold\n", to: skill)
    let declaration = Declaration(
      sources: [
        "skills": .init(kind: .local, location: live.path),
        "rules": .init(kind: .local, location: fixture.repo.path),
      ],
      skills: ["skills": .init(select: .all, agents: [.codex], mode: .edit)],
      instructions: .init(agents: [.codex], sections: ["rules:rules"]))
    try fixture.store.save(declaration: declaration, ledger: .init())
    _ = try fixture.apply()
    let target = AgentRegistry.installSkillsDirectory(
      for: .codex, scope: .project, environment: fixture.environment
    ).appendingPathComponent("live")
    let installed = try FileSnapshot.read(at: target)
    try fixture.write("---\nname: live\ndescription: live\n---\n\nnew\n", to: skill)
    try fixture.advance()
    let request = ExecutionIntent.update(.init(kinds: [.instructions]))
    let preview = try UpdateOperations.preview(request, environment: fixture.environment)
    try UpdateOperations.withPreparedUpdate(request, environment: fixture.environment) {
      _ = try $0.apply(ifUnchangedFrom: preview.displayedFingerprint)
    }
    #expect(try FileSnapshot.read(at: target) == installed)
    #expect(
      try String(contentsOf: target.appendingPathComponent("SKILL.md"), encoding: .utf8).contains(
        "new"))
  }
}

extension ScopedPinPublicationTests {
  @Test(arguments: [false, true])
  func frozenDeploymentAuthenticatesRetainedPathsBeforeGrowingThePin(_ tampered: Bool) throws {
    let f = try UpdateFixture(source: .realGit)
    let candidate = try UpdateFixture(source: .realGit)
    try f.write(
      "---\ndescription: Additional instructions.\n---\n\n# More\n\nFrozen pin growth content.\n",
      to: f.repo.appendingPathComponent("instructions/more.md"))
    try f.commit()
    try f.install(mode: .link, agents: [.codex])
    let source = SourceDeclaration(kind: .local, location: f.repo.path)
    let desired = Declaration(
      sources: ["fixture": source],
      skills: ["fixture": .init(select: .all, agents: [.codex], mode: .link)],
      instructions: .init(agents: [.codex], sections: ["fixture:more"]))
    try candidate.store.save(declaration: desired, ledger: ResolvedLedger())
    _ = try candidate.apply()
    var deployed = try f.store.loadLedger()
    try f.store.save(declaration: desired, ledger: deployed)
    let declaration = try f.bytes(f.store.declarationURL)
    deployed.pendingDeployment = try MarketplacePendingDeploymentRecord(
      ledger: candidate.store.loadLedger(), deployed: deployed,
      declarationDigest: "sha256:" + FileHash.sha256Hex(data: declaration))
    try f.store.save(declaration: desired, ledger: deployed)
    let revision = try f.git(["rev-parse", "HEAD"])
    let pin = SourceCache(store: f.store).materializedURL(
      sourceID: try source.identity(environment: f.environment), revision: revision)
    let oldPath = pin.appendingPathComponent("skills/demo/SKILL.md")
    let newPath = pin.appendingPathComponent("instructions/more.md")
    #expect(!FileManager.default.fileExists(atPath: newPath.path))
    if tampered {
      try f.write("outside edit", to: oldPath)
      let lock = try f.bytes(f.store.resolvedURL)
      do {
        _ = try MarketplaceOperations.previewFrozenDeployment(environment: f.environment)
        Issue.record("Accepted changed retained skill bytes")
      } catch let error as CoreError {
        #expect(error.description.contains("skills/demo"))
      }
      #expect(try f.bytes(oldPath) == Data("outside edit".utf8))
      #expect(try f.bytes(f.store.resolvedURL) == lock)
      #expect(!FileManager.default.fileExists(atPath: newPath.path))
    } else {
      let original = try f.bytes(oldPath)
      let preview = try MarketplaceOperations.previewFrozenDeployment(environment: f.environment)
      _ = try MarketplaceOperations.deployFrozen(preview)
      #expect(try f.bytes(oldPath) == original)
      #expect(
        try f.bytes(newPath) == f.bytes(f.repo.appendingPathComponent("instructions/more.md")))
      let active = try f.store.loadLedger()
      #expect(active.pendingDeployment == nil)
      #expect(
        active.resources.values.contains { $0.kind == .git && $0.path == "instructions/more.md" })
    }
  }

  @Test func internalSymlinkKeepsLegacySupportShapeInWarmAndColdRestore() throws {
    let f = try UpdateFixture(source: .realGit)
    let folder = f.repo.appendingPathComponent("skills/demo")
    try f.write("reference", to: folder.appendingPathComponent("README.md"))
    try FileManager.default.createSymbolicLink(
      atPath: folder.appendingPathComponent("guide").path, withDestinationPath: "README.md")
    try f.commit()
    try f.install(mode: .link, agents: [.codex])
    let ledger = try f.store.loadLedger()
    let resource = try #require(ledger.resources.values.first { $0.path == "skills/demo" })
    #expect(resource.support.isEmpty)
    #expect(resource.entries.contains { $0.path == "guide" && $0.link == "README.md" })
    let request = ExecutionIntent.restore(offline: true)
    #expect(!(try UpdateOperations.preview(request, environment: f.environment)).hasChanges)
    let source = SourceDeclaration(kind: .local, location: f.repo.path)
    let pin = SourceCache(store: f.store).materializedURL(
      sourceID: try source.identity(environment: f.environment),
      revision: try f.git(["rev-parse", "HEAD"]))
    try FileManager.default.removeItem(at: pin)
    try UpdateOperations.withPreparedUpdate(request, environment: f.environment) {
      _ = try $0.apply()
    }
    #expect(try f.bytes(f.target().appendingPathComponent("guide")) == Data("reference".utf8))
    #expect(try f.store.loadLedger() == ledger)
  }

  @Test func coldReplayRejectsUncoveredRefDependentSupport() throws {
    let f = try UpdateFixture(source: .realGit)
    let relative = "shared/banner.txt"
    try f.write(
      "$Format:%<(64,trunc)%(describe:tags=true)$\n", to: f.repo.appendingPathComponent(relative))
    try f.write(relative + " export-subst\n", to: f.repo.appendingPathComponent(".gitattributes"))
    try FileManager.default.createSymbolicLink(
      atPath: f.repo.appendingPathComponent("skills/demo/banner").path,
      withDestinationPath: "../../" + relative)
    try f.commit()
    try f.git(["tag", "historical"])
    let revision = try f.git(["rev-parse", "HEAD"])
    let archive = f.root.appendingPathComponent("historical.tar")
    try f.git(["archive", "--format=tar", "--output=" + archive.path, revision])
    let tree = f.root.appendingPathComponent("historical")
    try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: false)
    _ = try ProcessRunner.run("/usr/bin/tar", arguments: ["-xf", archive.path, "-C", tree.path])
    let captured = try LedgerResources.capture(
      tree.appendingPathComponent("skills/demo"), embed: false, limits: .standard, sourceRoot: tree)
    #expect(
      captured.support.contains { $0.path == relative && $0.kind == .file && $0.object == nil })
    var ledger = ResolvedLedger()
    ledger.sources["source"] = .init(
      kind: .local, location: .init(kind: .absolute, path: f.repo.path), revision: revision)
    ledger.resources["skill"] = .init(
      kind: .git, source: "source", path: "skills/demo", hash: captured.hash,
      entries: captured.entries, support: captured.support)
    try f.store.save(declaration: Declaration(), ledger: ledger)
    let request = ExecutionIntent.restore(offline: true)
    do {
      _ = try UpdateOperations.preview(request, environment: f.environment)
      Issue.record("Accepted ref-dependent support with only coordinate evidence")
    } catch let error as UnverifiableGitArchive {
      #expect(error.path == relative && error.revision == revision)
    }
    let historic = try f.bytes(tree.appendingPathComponent(relative))
    #expect(String(decoding: historic, as: UTF8.self).contains("historical"))
    ledger.resources["covering-file"] = .init(
      kind: .git, source: "source", path: relative,
      hash: "sha256:" + FileHash.sha256Hex(data: historic),
      entries: [.init(path: ".", kind: .file, executable: false, byteCount: historic.count)])
    try f.store.save(declaration: Declaration(), ledger: ledger)
    try UpdateOperations.withPreparedUpdate(request, environment: f.environment) {
      _ = try $0.apply()
    }
    let source = SourceDeclaration(kind: .local, location: f.repo.path)
    let pin = SourceCache(store: f.store).materializedURL(
      sourceID: try source.identity(environment: f.environment), revision: revision)
    let retained = pin.appendingPathComponent(relative)
    #expect(try f.bytes(retained) == historic)
    #expect(!(try UpdateOperations.preview(request, environment: f.environment)).hasChanges)
    var edited = historic
    edited[edited.startIndex] ^= 1
    try edited.write(to: retained)
    #expect {
      try UpdateOperations.preview(request, environment: f.environment)
    } throws: { error in
      String(describing: error).contains("locked resource content or execute bits changed")
    }
  }

  @Test func historicalArchiveMustMatchTheLockedHash() throws {
    let fixture = try UpdateFixture(source: .realGit)
    let relative = "legacy.txt"
    try fixture.write(
      "$Format:%(describe:tags=true)$\n", to: fixture.repo.appendingPathComponent(relative))
    try fixture.write(
      "legacy.txt export-subst\n", to: fixture.repo.appendingPathComponent(".gitattributes"))
    try fixture.commit()
    try fixture.git(["tag", "-a", "legacy-release", "-m", "legacy"])
    let revision = try fixture.git(["rev-parse", "HEAD"])
    let archive = fixture.root.appendingPathComponent("legacy.tar")
    try fixture.git(["archive", "--format=tar", "--output=" + archive.path, revision])
    let extracted = fixture.root.appendingPathComponent("historical")
    try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: false)
    _ = try ProcessRunner.run(
      "/usr/bin/tar", arguments: ["-xf", archive.path, "-C", extracted.path])
    let bytes = try Data(contentsOf: extracted.appendingPathComponent(relative))
    #expect(String(decoding: bytes, as: UTF8.self).contains("legacy-release"))
    var ledger = ResolvedLedger()
    ledger.sources["source"] = .init(
      kind: .local, location: .init(kind: .absolute, path: fixture.repo.path), revision: revision)
    ledger.resources["legacy"] = .init(
      kind: .git, source: "source", path: relative,
      hash: "sha256:" + FileHash.sha256Hex(data: bytes),
      entries: [.init(path: ".", kind: .file, executable: false, byteCount: bytes.count)])
    try fixture.store.save(declaration: Declaration(), ledger: ledger)
    try fixture.git(["tag", "-d", "legacy-release"])
    let request = ExecutionIntent.restore(offline: true)
    #expect(throws: CoreError.self) {
      try UpdateOperations.preview(request, environment: fixture.environment)
    }
    try fixture.git(["tag", "-a", "legacy-release", "-m", "legacy"])
    try UpdateOperations.withPreparedUpdate(request, environment: fixture.environment) {
      _ = try $0.apply()
    }
    let source = SourceDeclaration(kind: .local, location: fixture.repo.path)
    let identity = try source.identity(environment: fixture.environment)
    let pin = SourceCache(store: fixture.store).materializedURL(
      sourceID: identity, revision: revision)
    #expect(try Data(contentsOf: pin.appendingPathComponent(relative)) == bytes)
  }
}

extension ScopedPinPublicationTests {
  @Test func liveDescendantVetoesBothPinGrowthAndRetirement() throws {
    let f = try UpdateFixture(source: .realGit)
    try f.write(
      "---\ndescription: Additional instructions.\n---\n\n# More\n",
      to: f.repo.appendingPathComponent("instructions/more.md"))
    try f.commit()
    try f.install(mode: .link, agents: [.codex])
    let committed = SourceDeclaration(kind: .local, location: f.repo.path)
    let identity = try committed.identity(environment: f.environment)
    let revision = try f.git(["rev-parse", "HEAD"])
    let pin = SourceCache(store: f.store).materializedURL(sourceID: identity, revision: revision)
    let editable = pin.appendingPathComponent("skills/demo")
    let live = SourceDeclaration(kind: .local, location: editable.path)
    func declaration(_ sections: [String]) -> Declaration {
      Declaration(
        sources: sections.isEmpty ? ["live": live] : ["fixture": committed, "live": live],
        skills: sections.isEmpty
          ? ["live": .init(select: .all, agents: [.claudeCode], mode: .edit)]
          : [
            "fixture": .init(select: .all, agents: [.codex], mode: .link),
            "live": .init(select: .all, agents: [.claudeCode], mode: .edit),
          ],
        instructions: .init(agents: [.codex], sections: sections))
    }
    let establish = ExecutionIntent.edit(.declaration(declaration(["fixture:rules"])))
    try UpdateOperations.withPreparedUpdate(establish, environment: f.environment) {
      _ = try $0.apply()
    }
    let pinnedBefore = try FileSnapshot.read(at: pin)
    let grow = ExecutionIntent.edit(.declaration(declaration(["fixture:rules", "fixture:more"])))
    do {
      _ = try UpdateOperations.preview(grow, environment: f.environment)
      Issue.record("A pin with an editable descendant was allowed to grow")
    } catch let error as CoreError {
      #expect(error.description.contains("overlaps live edit source"))
    }
    #expect(try FileSnapshot.read(at: pin) == pinnedBefore)
    let retire = ExecutionIntent.edit(.declaration(declaration([])))
    try UpdateOperations.withPreparedUpdate(retire, environment: f.environment) {
      _ = try $0.apply()
    }
    #expect(try FileSnapshot.read(at: pin) == pinnedBefore)
    #expect(
      FileManager.default.fileExists(atPath: editable.appendingPathComponent("SKILL.md").path))
  }
}

extension ScopedPinPublicationTests {
  @Test func supportBytesCannotBeReplacedByAnEquallySizedFile() throws {
    let f = try UpdateFixture(source: .realGit)
    let link = f.repo.appendingPathComponent("skills/demo/run.sh")
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(
      atPath: link.path, withDestinationPath: "../../shared/run.sh")
    try f.write("valid\n", to: f.repo.appendingPathComponent("shared/run.sh"))
    try Data(repeating: 42, count: 4 * 1024 * 1024).write(
      to: f.repo.appendingPathComponent("shared/unrelated"))
    try f.commit()
    try f.install(mode: .link, agents: [.codex])
    let identity = try SourceDeclaration(kind: .local, location: f.repo.path)
      .identity(environment: f.environment)
    let revision = try f.git(["rev-parse", "HEAD"])
    let pin = SourceCache(store: f.store).materializedURL(sourceID: identity, revision: revision)
    let retained = pin.appendingPathComponent("shared/run.sh")
    #expect(
      !FileManager.default.fileExists(atPath: pin.appendingPathComponent("shared/unrelated").path))
    let mode =
      try FileManager.default.attributesOfItem(atPath: retained.path)[.posixPermissions]
      as? NSNumber
    try f.write("wrong\n", to: retained)
    #expect(
      try FileManager.default.attributesOfItem(atPath: retained.path)[.posixPermissions]
        as? NSNumber == mode)
    do {
      _ = try UpdateOperations.preview(
        .restore(offline: true), environment: f.environment)
      Issue.record("Replayed modified support bytes")
    } catch let error as CoreError {
      #expect(error.description.contains("shared/run.sh"))
    }
    #expect(try String(contentsOf: retained, encoding: .utf8) == "wrong\n")
  }
}
