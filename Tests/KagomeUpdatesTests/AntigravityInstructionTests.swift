import Foundation
import KagomeCore
import KagomeInstructions
import KagomeManifest
import KagomeUpdates
import StateTestSupport
import Testing

@Suite(.functionalFileSystem)
struct AntigravityInstructionTests {
  private let ruleDirectory = ".gemini/config/rules"
  private let memexPath = ".agents/instructions/general/managed.md"

  @Test func installsOnlySelectedGlobalRulesAndRestoresLockedReferenceBytes() throws {
    let f = try UpdateFixture(scope: .user)
    try f.write(
      """
      ---
      description: A separate rule.
      ---

      # Modular

      @[Shared](../includes/shared.md)
      """, to: f.repo.appendingPathComponent("instructions/modular.md"))
    let includes = f.repo.appendingPathComponent("includes")
    try f.write(
      "---\ndescription: Included frontmatter.\n---\nLocked @[body](body.txt).",
      to: includes.appendingPathComponent("shared.md"))
    let body = includes.appendingPathComponent("body.txt")
    try f.write("nested content. Notify @reviewer and open @guide.md or `@./code.md`", to: body)
    try f.commit()
    try f.write(
      """
      version: 1
      sources:
        fixture: {path: \(f.repo.path.debugDescription)}
      components:
        - kind: instructions
          agents: [codex, gemini-cli, antigravity]
          sections:
            - {source: fixture, name: rules, condition: {agents: [codex, gemini-cli]}}
            - {source: fixture, name: modular, condition: {agents: [antigravity]}}
      """, to: f.store.declarationURL)
    let rules = f.environment.homeDirectory.appendingPathComponent(ruleDirectory)
    let personal = rules.appendingPathComponent("handwritten.md")
    try f.write("Handwritten rule", to: personal)
    let preview = try f.preview()
    let rule = try #require(preview.instructions.targets.first { $0.afterAgents == [.antigravity] })
    #expect(rule.url.deletingLastPathComponent().path == rules.path)
    #expect(preview.instructions.advisories.contains { $0.contains("20,000-token") })
    #expect(preview.instructions.conflicts.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: rule.url.path))
    let output = try #require(rule.after)
    let text = String(decoding: output, as: UTF8.self)
    #expect(text.hasPrefix("---\ntrigger: always_on\n"))
    #expect(text.contains("Locked nested content."))
    #expect(text.contains("Notify @reviewer and open @guide.md or `@./code.md`"))
    #expect(!text.contains("Included frontmatter"))
    #expect(!text.contains("# Rules"))
    try apply(f, preview: preview)
    let legacy = try f.bytes(f.instruction(.geminiCLI))
    #expect(String(decoding: legacy, as: UTF8.self).contains("# Rules"))
    #expect(!String(decoding: legacy, as: UTF8.self).contains("# Modular"))
    #expect(try f.bytes(personal) == Data("Handwritten rule".utf8))
    #expect(!(try f.preview()).hasChanges)
    let lock = try f.store.loadLedger()
    let deployment = try #require(lock.deployments.first { $0.recipients == [.antigravity] })
    let owner = try #require(deployment.owners.first.flatMap { lock.components[$0] })
    #expect(deployment.owners.count == 1)
    #expect(deployment.expectedHash == "sha256:" + FileHash.sha256Hex(data: output))
    #expect(owner.revision == (try f.head()))
    #expect(owner.resources.count == 3)
    #expect(
      owner.resources.allSatisfy { id in
        lock.resources[id]?.kind == .git
          && lock.resources[id]?.entries.allSatisfy { $0.object == nil } == true
      })

    try f.write("new upstream bytes", to: body)
    try f.commit()
    try FileManager.default.removeItem(at: rule.url)
    #expect(try doctor(f).diagnostics.contains { $0.kind == .missingTarget && $0.path == rule.url })
    let restored = try InstructionOperations.installResolvedReport(
      scope: .user, environment: f.environment)
    #expect(restored.targets.contains { $0.target == rule.target && $0.changed })
    #expect(try f.bytes(rule.url) == output)
    #expect(try f.bytes(f.instruction(.geminiCLI)) == legacy)
    let inspection = try UpdateOperations.inspect(scope: .user, environment: f.environment)
    #expect(
      inspection.deployments.contains { $0.location.path == rule.url.path && $0.status == .current }
    )
    let mapping = InstructionOperations.export(projectRoots: [], environment: f.environment)
    #expect(
      mapping[0].targets.first { $0.target == rule.target }?.sections.map(\.name) == ["modular"])
    try (output + Data("Changed contents.\n".utf8)).write(to: rule.url)
    #expect(try doctor(f).diagnostics.contains { $0.kind == .drift && $0.path == rule.url })
  }

  @Test func adoptsExactMemexBytesAndRejectsStalePreview() throws {
    let f = try UpdateFixture(scope: .user, source: .empty)
    let legacy = try seedMemex(f)
    let before = try f.bytes(legacy)
    let initial = try f.preview()
    #expect(initial.instructions.conflicts.isEmpty)
    #expect(
      initial.instructions.targets.contains {
        $0.url == legacy && $0.before == before && $0.after == nil
      })
    let rule = try #require(initial.instructions.targets.first { $0.afterAgents == [.antigravity] })
    // Replacement with the same bytes changes the file generation.
    try before.write(to: legacy, options: .atomic)
    #expect(throws: UpdateApplyError.self) { try apply(f, preview: initial) }
    #expect(try f.bytes(legacy) == before)
    #expect(!FileManager.default.fileExists(atPath: rule.url.path))

    try apply(f, preview: f.preview())
    #expect(!FileManager.default.fileExists(atPath: legacy.path))
    #expect(try f.bytes(rule.url) == rule.after)
    #expect(!(try f.preview()).hasChanges)
    let removed = try InstructionOperations.remove(
      names: ["general/managed"], scope: .user, environment: f.environment)
    let removal = try #require(removed.targets.first { $0.target == rule.target })
    #expect(removal.beforeAgents == [.antigravity] && removal.afterAgents.isEmpty)
    #expect(removal.after == nil && removal.changed && !removal.foreign && removal.drift == .clean)
    #expect(!FileManager.default.fileExists(atPath: rule.url.path))
  }

  @Test func interruptedMemexMigrationRollsBackBothFilesAndLock() throws {
    let f = try UpdateFixture(scope: .user, source: .empty)
    let legacy = try seedMemex(f)
    let preview = try f.preview()
    let rule = try #require(preview.instructions.targets.first { $0.afterAgents == [.antigravity] })
    let legacyBytes = try f.bytes(legacy)
    let lock = try f.bytes(f.store.resolvedURL)
    var interrupted = false
    let result = UpdateOperations.perform(
      scope: .user, environment: f.environment,
      checkpoint: { step in
        if step.contains(".applied"), FileManager.default.fileExists(atPath: rule.url.path),
          !FileManager.default.fileExists(atPath: legacy.path)
        {
          interrupted = true
          throw CoreError.invalidState("fixture interrupted after moving the Memex rule")
        }
      }, { try $0.apply(ifUnchangedFrom: preview.displayedFingerprint) })
    #expect(interrupted)
    #expect(result.disposition == .rolledBack)
    #expect(!result.recovery.pending)
    #expect(try f.bytes(legacy) == legacyBytes)
    #expect(try f.bytes(f.store.resolvedURL) == lock)
    #expect(!FileManager.default.fileExists(atPath: rule.url.path))
  }

  @Test func refusesMemexMismatchAndDestinationCollisionEvenWithReplace() throws {
    let f = try UpdateFixture(scope: .user, source: .empty)
    let legacy = try seedMemex(f)
    let altered = try f.bytes(legacy) + Data("Personal edits\n".utf8)
    try altered.write(to: legacy)
    let preview = try f.preview()
    let rule = try #require(preview.instructions.targets.first { $0.afterAgents == [.antigravity] })
    #expect(preview.instructions.conflicts.contains { $0.contains(legacy.lastPathComponent) })
    #expect(throws: UpdateApplyError.self) { try apply(f, preview: preview) }
    #expect(try f.bytes(legacy) == altered)
    #expect(!FileManager.default.fileExists(atPath: rule.url.path))

    try FileManager.default.removeItem(at: legacy)
    try f.write("Handwritten collision", to: rule.url)
    let replace = ExecutionIntent.update(
      .init(kinds: [.instructions]), options: .init(replace: true))
    let collision = try UpdateOperations.preview(replace, scope: .user, environment: f.environment)
    #expect(collision.instructions.targets.first?.foreign == true)
    #expect(collision.instructions.conflicts.contains { $0.contains(rule.url.lastPathComponent) })
    #expect(throws: UpdateApplyError.self) { try apply(f, request: replace, preview: collision) }
    #expect(try f.bytes(rule.url) == Data("Handwritten collision".utf8))
  }

  @Test func refusesSymlinkedRulesDirectory() throws {
    let f = try UpdateFixture(scope: .user, source: .local)
    try declare(f, name: "rules")
    let outside = f.root.appendingPathComponent("outside-rules")
    let rules = f.environment.homeDirectory.appendingPathComponent(ruleDirectory)
    for directory in [outside, rules.deletingLastPathComponent()] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    try FileManager.default.createSymbolicLink(at: rules, withDestinationURL: outside)
    let before = try f.bytes(f.store.resolvedURL)
    #expect(throws: (any Error).self) { try f.preview() }
    #expect(try f.bytes(f.store.resolvedURL) == before)
    #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
  }

  @Test func projectRulesRequireOptInAndUseNativeGlobs() throws {
    let f = try UpdateFixture()
    let source = f.repo.appendingPathComponent("instructions/rules.md")
    try f.write(
      """
      ---
      description: Scoped rules.
      paths: ["Sources/**/*.swift", "Tests/*.swift"]
      ---
      # Rule

      Project rules.
      """, to: source)
    try f.commit()
    try declare(f, name: "rules", agents: nil)
    #expect(
      try f.preview().instructions.targets.allSatisfy { !$0.afterAgents.contains(.antigravity) })

    try declare(f, name: "rules")
    let native = f.root.appendingPathComponent(".agents/rules")
    let handwritten = native.appendingPathComponent("handwritten.md")
    try f.write("# Handwritten rule\n", to: handwritten)
    let preview = try f.preview()
    let rule = try #require(preview.instructions.targets.first { $0.afterAgents == [.antigravity] })
    let installed = rule.url
    #expect(installed.deletingLastPathComponent().path == native.resolvingSymlinksInPath().path)
    #expect(!FileManager.default.fileExists(atPath: installed.path))
    try UpdateOperations.withPreparedUpdate(environment: f.environment) {
      _ = try $0.apply(ifUnchangedFrom: preview.displayedFingerprint)
    }
    let expected = try f.bytes(installed)
    let text = String(decoding: expected, as: UTF8.self)
    #expect(text.contains(#"globs: "Sources/**/*.swift, Tests/*.swift""#))
    #expect(text.contains("trigger: glob"))
    #expect(
      !FileManager.default.fileExists(atPath: f.root.appendingPathComponent("AGENTS.md").path))
    try FileManager.default.removeItem(at: installed)
    _ = try UpdateOperations.restore(environment: f.environment)
    #expect(try f.bytes(installed) == expected)
    _ = try InstructionOperations.remove(
      names: ["rules"], agents: [.antigravity], environment: f.environment)
    #expect(!FileManager.default.fileExists(atPath: installed.path))
    #expect(try f.bytes(handwritten) == Data("# Handwritten rule\n".utf8))
  }

  @Test func addPreservesSiblingRecipientsAndSeparatesSameNamedSections() throws {
    let f = try UpdateFixture(scope: .user, source: .local)
    try declare(f, name: "rules", agents: [.codex, .geminiCLI])
    _ = try f.apply()
    let before = try f.bytes(f.instruction(.codex))
    let second = try UpdateFixture(source: .local)
    let firstAdd = try InstructionOperations.add(
      InstructionAddOptions(
        source: f.repo.path, names: ["rules"], agents: [.antigravity, .codex],
        scope: .user, environment: f.environment))
    let firstRule = try #require(
      firstAdd.result?.targets.first { $0.afterAgents == [.antigravity] })
    #expect(try doctor(f).diagnostics.allSatisfy { $0.kind != .invalidTarget })
    let secondAdd = try InstructionOperations.add(
      InstructionAddOptions(
        source: second.repo.path, alias: "second", names: ["rules"],
        agents: [.antigravity], scope: .user, environment: f.environment))
    let secondRules = try #require(
      secondAdd.result?.targets.filter { $0.afterAgents == [.antigravity] })
    #expect(secondRules.count == 2)
    #expect(Set(secondRules.map(\.target)).count == 2)
    #expect(secondRules.contains { $0.target == firstRule.target && !$0.changed })
    #expect(try f.bytes(f.instruction(.codex)) == before)
    #expect(try f.bytes(f.instruction(.geminiCLI)) == before)
  }

  @Test func addingExplicitAliasPreservesBothDiscoveryRootsAndLegacyTarget() throws {
    let f = try UpdateFixture(scope: .user)
    for root in ["first", "second"] {
      try f.write(
        "---\ndescription: Review.\n---\n# Review\n\n\(root) instructions.\n",
        to: f.repo.appendingPathComponent(root + "/instructions/review.md"))
    }
    try f.commit()
    let a = SourceDeclaration(kind: .local, location: f.repo.path, path: "first")
    let b = SourceDeclaration(kind: .local, location: f.repo.path, path: "second")
    let sameRoot = SourceDeclaration(kind: .local, location: f.repo.path, path: "./first")
    #expect(throws: CoreError.self) {
      try Declaration(sources: ["a": a, "duplicate": sameRoot]).validate(environment: f.environment)
    }
    try f.store.save(
      declaration: Declaration(
        sources: ["a": a, "b": b],
        instructions: .init(agents: [.codex], sections: ["a:review"])),
      ledger: ResolvedLedger())
    _ = try f.apply()
    let codex = try f.bytes(f.instruction(.codex))
    for source in ["b", f.repo.path + "@path:second"] {
      let addition = try InstructionOperations.add(
        .init(
          source: source, names: ["review"], agents: [.antigravity],
          scope: .user, environment: f.environment))
      let rule = try #require(addition.result?.targets.first { $0.afterAgents == [.antigravity] })
      #expect(
        String(decoding: try #require(rule.after), as: UTF8.self).contains("second instructions."))
      #expect(try f.bytes(f.instruction(.codex)) == codex)
      let declaration = try f.store.loadDeclaration()
      #expect(
        declaration.sources["a"]?.path == "first" && declaration.sources["b"]?.path == "second")
      let references = declaration.components.flatMap { component -> [String] in
        guard case .instructions(let instructions) = component else { return [] }
        return instructions.sectionReferences.map(\.reference)
      }
      #expect(references == ["a:review", "b:review"])
    }
  }

  private func declare(
    _ f: UpdateFixture, name: String, agents: [AgentID]? = [.antigravity], subpath: String? = nil
  ) throws {
    try f.store.save(
      declaration: Declaration(
        sources: ["fixture": SourceDeclaration(kind: .local, location: f.repo.path, path: subpath)],
        instructions: InstructionsDeclaration(agents: agents, sections: ["fixture:" + name])),
      ledger: ResolvedLedger())
  }

  private func seedMemex(_ f: UpdateFixture) throws -> URL {
    try f.write(
      "---\ndescription: Managed.\n---\n\n# Managed\n\nPinned contents.\n",
      to: f.repo.appendingPathComponent(memexPath))
    try f.commit()
    let revision = try f.head()
    let legacy = f.environment.homeDirectory.appendingPathComponent(
      ruleDirectory + "/memex-managed.md")
    try f.write(
      """
      ---
      trigger: always_on
      description: "Managed."
      ---

      <!-- Generated from Memex \(memexPath) at \(revision); temporary standalone installation. -->

      # Managed

      Pinned contents.

      """, to: legacy)
    try declare(f, name: "general/managed", subpath: ".agents")
    return legacy
  }

  private func doctor(_ f: UpdateFixture) throws -> InstructionDoctorReport {
    try InstructionOperations.doctor(scope: .user, environment: f.environment)
  }

  private func apply(
    _ f: UpdateFixture, request: ExecutionIntent = .update(), preview: CombinedUpdateReport
  ) throws {
    _ = try UpdateOperations.withPreparedUpdate(request, scope: .user, environment: f.environment) {
      try $0.apply(ifUnchangedFrom: preview.displayedFingerprint)
    }
  }
}

extension AntigravityInstructionTests {
  @Test func doctorSeparatesNestedIncludeTamperingFromRuleDrift() throws {
    let f = try UpdateFixture(scope: .user, source: .realGit)
    try f.write(
      "---\ndescription: A rule.\n---\n\n# Rules\n\n@[first](../includes/first.md)\n",
      to: f.repo.appendingPathComponent("instructions/rules.md"))
    try f.write(
      "Nested @[body](body.txt)\n", to: f.repo.appendingPathComponent("includes/first.md"))
    try f.write("retained", to: f.repo.appendingPathComponent("includes/body.txt"))
    try f.commit()
    try declare(f, name: "rules")
    _ = try f.apply()
    let revision = try f.head()
    let identity = try SourceDeclaration(kind: .local, location: f.repo.path).identity(
      environment: f.environment)
    let tree = SourceCache(store: f.store).materializedURL(sourceID: identity, revision: revision)
    try f.write("tampered", to: tree.appendingPathComponent("includes/body.txt"))
    try f.write("producer edit", to: f.repo.appendingPathComponent("includes/body.txt"))
    let ledger = try f.store.loadLedger()
    let rule = try #require(ledger.deployments.first { $0.recipients == [.antigravity] })
    let destination = try rule.target.resolve(roots: f.store.ledgerRoots)
    try (f.bytes(destination) + Data("drift".utf8)).write(to: destination)
    let diagnostics = try doctor(f).diagnostics
    #expect(
      diagnostics.filter {
        $0.kind == .stateUnavailable && $0.message.contains("includes/body.txt")
      }.count == 1)
    #expect(
      diagnostics.contains {
        $0.kind == .uncommittedSource && $0.message.contains("includes/body.txt")
      })
    #expect(diagnostics.contains { $0.kind == .drift && $0.path == destination })
  }

  @Test(arguments: [false, true])
  func legacyRulePreservesFilteredLockAndCanRestoreWithoutGit(_ offline: Bool) throws {
    let f = try UpdateFixture(scope: .user)
    if offline {
      try f.write(
        "---\ndescription: Fixture.\n---\n\n# Rule\n\n@[body](../include/body.txt)\n",
        to: f.repo.appendingPathComponent("instructions/rules.md"))
      try f.write("pinned include", to: f.repo.appendingPathComponent("include/body.txt"))
      try f.commit()
    }
    try declare(f, name: "rules", agents: offline ? [.antigravity] : [.antigravity, .codex])
    _ = try f.apply()
    let source = try f.store.loadDeclaration()
    let git = try f.store.loadLedger()
    let legacy = try embeddedRuleLock(git, repository: f.repo)
    try f.store.save(declaration: source, ledger: legacy)
    let original = try f.bytes(f.store.resolvedURL)
    let fileNumber =
      try FileManager.default.attributesOfItem(atPath: f.store.resolvedURL.path)[.systemFileNumber]
      as? NSNumber
    for kind in [DeclaredComponentKind.skills, .instructions] {
      let request = ExecutionIntent.update(.init(kinds: [kind]))
      let preview = try UpdateOperations.preview(request, scope: .user, environment: f.environment)
      #expect(preview.hasChanges == (kind == .instructions))
      try apply(f, request: request, preview: preview)
      let applied = try f.store.readCheckoutState()?.appliedLedger
      #expect(applied == (kind == .instructions ? legacy : git))
      #expect(try f.bytes(f.store.resolvedURL) == original)
      #expect(
        try FileManager.default.attributesOfItem(atPath: f.store.resolvedURL.path)[
          .systemFileNumber] as? NSNumber == fileNumber)
    }
    let retained = try RetentionReferences(ledger: legacy, roots: f.store.ledgerRoots)
    #expect(retained.requiredGitObjects.isEmpty)
    #expect(retained.protectedGitRefs.count == 1)
    let rule = try #require(git.deployments.first { $0.recipients == [.antigravity] })
    let destination = try rule.target.resolve(roots: f.store.ledgerRoots)
    let expected = try f.bytes(destination)
    for directory in [f.repo, f.store.deploymentDirectory] {
      try FileManager.default.removeItem(at: directory)
    }
    try FileManager.default.removeItem(at: destination)
    if offline {
      _ = try UpdateOperations.restore(scope: .user, environment: f.environment, offline: true)
    } else {
      _ = try InstructionOperations.installResolvedReport(scope: .user, environment: f.environment)
    }
    #expect(try f.bytes(destination) == expected)
    #expect(try f.bytes(f.store.resolvedURL) == original)
    #expect(
      !FileManager.default.fileExists(
        atPath: f.store.cacheDirectory.appendingPathComponent("git/mirrors").path))
  }

  @Test func filteredPrivateHookRecreationPreservesLegacyRuleAndRefreshesAuthority() throws {
    struct Bindings: RuntimeBindingProvider {
      func value(for binding: String, environment: RuntimeEnvironment) throws -> Data {
        Data("filtered-private-hook-canary".utf8)
      }
    }

    let f = try UpdateFixture(scope: .user, source: .local)
    try declare(f, name: "rules")
    var declaration = try f.store.loadDeclaration()
    declaration.components.append(
      .hook(
        name: "check", event: .native("SessionStart"),
        run: .init(executable: "never-run", environment: ["TOKEN": .secret("token")]),
        agents: [.claudeCode]))
    try f.store.save(declaration: declaration, ledger: ResolvedLedger())
    func update(_ request: ExecutionIntent = .update()) throws {
      _ = try UpdateOperations.withPreparedUpdate(
        request, scope: .user, environment: f.environment, bindingProvider: Bindings()
      ) { try $0.apply() }
    }

    try update()
    let legacy = try embeddedRuleLock(f.store.loadLedger(), repository: f.repo)
    let rule = try #require(legacy.deployments.first { $0.recipients == [.antigravity] })
    let ruleURL = try rule.target.resolve(roots: f.store.ledgerRoots)
    let ruleBytes = try f.bytes(ruleURL)
    try f.store.save(declaration: declaration, ledger: legacy)
    let priorAuthority = try f.store.readCheckoutState()?.appliedLedger.nativeAuthorities
    let settings = try f.store.withLock(footprint: [.claudeSettingsUser]) {
      try f.store.nativeTarget(for: .claudeSettingsUser).url
    }
    try FileManager.default.removeItem(at: settings)

    let hookOnly = ExecutionIntent.update(.init(kinds: [.hook]))
    try update(hookOnly)
    let current = try UpdateOperations.inspect(scope: .user, environment: f.environment)
    let hook = try #require(current.components.first { $0.kind == .hook })
    let deployment = try #require(
      current.deployments.first { $0.ownerRecords.contains(hook.record) })
    #expect(deployment.status == .current)
    #expect(deployment.privateMaterialization)
    #expect(
      try String(contentsOf: settings, encoding: .utf8).contains("filtered-private-hook-canary"))
    let recreated = try f.store.loadLedger()
    #expect(recreated.resources == legacy.resources)
    #expect(recreated.deployments.contains(rule))
    #expect(try f.bytes(ruleURL) == ruleBytes)
    #expect(recreated.nativeAuthorities == nil)
    #expect(try f.store.readCheckoutState()?.appliedLedger.nativeAuthorities != priorAuthority)

    let lockBytes = try f.bytes(f.store.resolvedURL)
    func lockInode() throws -> NSNumber? {
      try FileManager.default.attributesOfItem(atPath: f.store.resolvedURL.path)[.systemFileNumber]
        as? NSNumber
    }
    let inode = try #require(try lockInode())
    try update(hookOnly)
    #expect(try f.bytes(f.store.resolvedURL) == lockBytes)
    #expect(try lockInode() == inode)

    _ = try UpdateOperations.withPreparedUpdate(
      .remove(.init(selections: [hook.selection])), scope: .user,
      environment: f.environment
    ) { try $0.apply() }
    let remaining = try UpdateOperations.inspect(scope: .user, environment: f.environment)
    #expect(!remaining.components.contains { $0.kind == .hook })
    #expect(try f.store.readCheckoutState()?.appliedLedger.nativeAuthorities == nil)
    let document = try #require(
      JSONSerialization.jsonObject(with: f.bytes(settings)) as? [String: Any])
    #expect(document["hooks"] == nil)
    #expect(try f.bytes(ruleURL) == ruleBytes)
  }

  @Test(arguments: [false, true])
  func filteredMigrationChecksTheProtectedContributionToSharedOutput(_ alterRule: Bool) throws {
    let f = try UpdateFixture(scope: .user)
    try f.write(
      "---\ndescription: Include fixture.\n---\n# Included rule\n\n@[body](../include/body.txt)\n",
      to: f.repo.appendingPathComponent("instructions/with-include.md"))
    try f.write("locked included body", to: f.repo.appendingPathComponent("include/body.txt"))
    try f.commit()
    let revision = try f.head()
    let identity = try SourceDeclaration(kind: .local, location: f.repo.path).identity(
      environment: f.environment)
    let pin = SourceCache(store: f.store).materializedURL(sourceID: identity, revision: revision)
    let team = f.root.appendingPathComponent("team")
    func writeTeam(_ text: String) throws {
      try f.write(
        "---\ndescription: Team instructions.\n---\n# Team\n\n\(text)\n",
        to: team.appendingPathComponent("instructions/guide.md"))
    }
    try writeTeam("Original team")
    let declaration = Declaration(
      sources: [
        "fixture": .init(kind: .local, location: f.repo.path),
        "team": .init(kind: .local, location: team.path),
      ],
      components: [
        .instructions(.init(agents: [.antigravity, .codex], sections: ["fixture:rules"])),
        .instructions(.init(agents: [.codex], sections: ["team:guide"])),
        .instructions(.init(agents: [.antigravity], sections: ["fixture:with-include"])),
      ])
    try f.store.save(declaration: declaration, ledger: ResolvedLedger())
    _ = try f.apply()
    let pinned = try f.store.loadLedger()
    let rules = try pinned.deployments.filter { $0.recipients == [.antigravity] }.map {
      let url = try $0.target.resolve(roots: f.store.ledgerRoots)
      return (url, try f.bytes(url))
    }
    #expect(rules.count == 2)
    #expect(
      rules.contains { String(decoding: $0.1, as: UTF8.self).contains("locked included body") })
    let legacy = try embeddedRuleLock(pinned, repository: f.repo)
    try f.store.save(declaration: declaration, ledger: legacy)
    try FileManager.default.removeItem(at: pin)
    try writeTeam("Edited team")
    let request: ExecutionIntent
    if alterRule {
      var edited = declaration
      edited.components[0] = .instructions(
        .init(agents: [.antigravity], sections: ["fixture:rules"]))
      request = .edit(.declaration(edited, filter: .init(kinds: [.instructions], names: ["guide"])))
      do {
        _ = try UpdateOperations.preview(request, scope: .user, environment: f.environment)
        Issue.record("Accepted a changed protected Antigravity contribution")
      } catch let error as CoreError {
        #expect(error.description.contains("requiresCombinedUpdate"))
      }
    } else {
      request = .update(.init(kinds: [.instructions], names: ["guide"]))
      let preview = try UpdateOperations.preview(request, scope: .user, environment: f.environment)
      #expect(preview.hasChanges)
      try apply(f, request: request, preview: preview)
      let output = String(decoding: try f.bytes(f.instruction(.codex)), as: UTF8.self)
      #expect(output.contains("Edited team") && output.contains("old"))
      let migrated = try f.store.loadLedger()
      let protectedInput = try #require(
        migrated.resources.values.first {
          $0.path == "instructions/rules.md"
        })
      #expect(protectedInput.kind == .git)
      #expect(
        FileManager.default.fileExists(atPath: pin.appendingPathComponent(protectedInput.path).path)
      )
      #expect(
        try f.bytes(pin.appendingPathComponent("include/body.txt"))
          == Data("locked included body".utf8))
      #expect(
        !((try doctor(f)).diagnostics.contains { $0.kind == .stateUnavailable || $0.kind == .drift })
      )
    }
    for (url, bytes) in rules { #expect(try f.bytes(url) == bytes) }
  }

  @Test func filteredMigrationPreservesProtectedSharedOutputs() throws {
    let f = try UpdateFixture(scope: .user)
    let extra = f.root.appendingPathComponent("extra")
    try f.write(
      "---\ndescription: Selected section.\n---\n\n# Extra section\n\nNew contribution.\n",
      to: extra.appendingPathComponent("instructions/extra.md"))
    var sections = InstructionsDeclaration()
    sections.sectionReferences = [
      .init(
        name: "rules", source: "fixture",
        recipients: [.local(.antigravity), .local(.codex), .chatGPTApp])
    ]
    let initial = Declaration(
      sources: [
        "fixture": .init(kind: .local, location: f.repo.path),
        "extra": .init(kind: .local, location: extra.path),
      ], instructions: sections)
    try f.store.save(declaration: initial, ledger: ResolvedLedger())
    let initialReport = try f.apply().report
    let initialCopy = try #require(
      initialReport.instructions.outputs.first { $0.recipient == .chatGPTApp })
    let pinned = try f.store.loadLedger()
    let rule = try #require(pinned.deployments.first { $0.recipients == [.antigravity] })
    let ruleURL = try rule.target.resolve(roots: f.store.ledgerRoots)
    let initialRule = try f.bytes(ruleURL)
    let legacy = try embeddedRuleLock(pinned, repository: f.repo)
    let native = try #require(legacy.lowerings.firstIndex { $0.format == "agents/instructions" })
    let deployment = try #require(
      legacy.deployments.firstIndex { legacy.lowerings[native].deployments.contains($0.id) })
    let copyIndex = try #require(
      legacy.lowerings.firstIndex { $0.format == LockedLowering.instructionCopyFormat })

    func rejects(_ ledger: ResolvedLedger, _ request: ExecutionIntent) throws {
      try f.store.save(declaration: initial, ledger: ledger)
      let before = try f.bytes(f.store.resolvedURL)
      #expect {
        try UpdateOperations.preview(request, scope: .user, environment: f.environment)
      } throws: { error in
        String(describing: error).contains("requiresCombinedUpdate")
      }
      #expect(try f.bytes(f.store.resolvedURL) == before)
    }

    var altered = legacy
    altered.lowerings[native].layout.object?["headingOffset"] = .init(integer: 1)
    try rejects(altered, .update(.init(kinds: [.skills])))
    altered = legacy
    altered.deployments[deployment].expectedHash = "sha256:" + String(repeating: "0", count: 64)
    try rejects(altered, .update(.init(kinds: [.skills])))

    sections.sectionReferences.append(
      .init(name: "extra", source: "extra", recipients: [.chatGPTApp]))
    func request(_ sections: InstructionsDeclaration) throws -> ExecutionIntent {
      var changed = initial
      try changed.setInstructions(sections)
      return .edit(.declaration(changed, filter: .init(kinds: [.instructions], names: ["extra"])))
    }
    let selected = try request(sections)
    altered = legacy
    altered.lowerings[copyIndex].layout.object?["headingOffset"] = .init(integer: 1)
    try rejects(altered, selected)
    sections.sectionReferences[0].recipients = [.local(.antigravity), .local(.codex)]
    try rejects(legacy, request(sections))

    let plan = try UpdateOperations.preview(selected, scope: .user, environment: f.environment)
    let copy = try #require(plan.instructions.outputs.first { $0.recipient == .chatGPTApp })
    let output = String(decoding: copy.content, as: UTF8.self)
    #expect(output.hasPrefix(String(decoding: initialCopy.content, as: UTF8.self)))
    #expect(output.contains("New contribution."))
    try apply(f, request: selected, preview: plan)
    let updated = try #require(
      f.store.loadLedger().lowerings.first { $0.format == LockedLowering.instructionCopyFormat })
    #expect(updated.inputs.count == 2 && updated.layout.object?["sectionCount"]?.integer == 2)
    #expect(try f.bytes(ruleURL) == initialRule)
  }

  @Test(arguments: [false, true])
  func marketplaceLockProvesLegacyRuleBeforeFreezing(_ alterRule: Bool) throws {
    let f = try UpdateFixture(scope: .user)
    try declare(f, name: "rules", agents: [.antigravity, .codex, .claudeCode])
    _ = try f.apply()
    var declaration = try f.store.loadDeclaration()
    let legacy = try embeddedRuleLock(f.store.loadLedger(), repository: f.repo)
    let protectedRule = try #require(legacy.deployments.first { $0.recipients == [.antigravity] })
    let ruleURL = try protectedRule.target.resolve(roots: f.store.ledgerRoots)
    let originalRule = try f.bytes(ruleURL)
    if alterRule {
      declaration.components[0] = .instructions(
        .init(agents: [.antigravity], sections: ["fixture:rules"]))
    }
    try f.store.save(declaration: declaration, ledger: legacy)

    let author = try UpdateFixture()
    try author.write(
      "---\ndescription: Team.\n---\n\n# Team\n\nTeam contribution.\n",
      to: author.repo.appendingPathComponent("instructions/rules.md"))
    try author.write(
      String(contentsOf: f.repo.appendingPathComponent("instructions/rules.md"), encoding: .utf8),
      to: author.repo.appendingPathComponent("skills/demo/rule-copy.md"))
    try author.commit()
    try author.store.save(
      declaration: Declaration(
        sources: ["fixture": .init(kind: .local, location: author.repo.path)],
        skills: ["fixture": .init(select: .all, agents: [.codex], mode: .copy)],
        instructions: .init(agents: [.codex, .claudeCode], sections: ["fixture:rules"])),
      ledger: ResolvedLedger())
    _ = try author.apply()
    let inventory = try UpdateOperations.inspect(environment: author.environment)
    let selections = inventory.components.filter { [.instructions, .skills].contains($0.kind) }
      .map(\.selection)
    let archive = try BundleOperations.export(
      .init(name: "team", version: "1.0.0"), selections: selections,
      scope: .project, environment: author.environment)
    let catalog = author.root.appendingPathComponent("catalog")
    try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: false)
    try MarketplaceOperations.publishBundle(archive, to: catalog)
    let origin = try MarketplaceOrigin(kind: .directory, location: catalog.path)
    let members = try BundleOperations.inspect(archive).components
    let root = try MarketplaceRoot(
      name: "team", catalog: origin, package: "team", requirement: .exact("1.0.0"),
      selections: try members.map {
        try .init(
          package: "team", member: $0.marketplaceKey,
          targets: $0.kind == .instructions ? [.codex, .claudeCode] : [.codex])
      })
    if alterRule {
      do {
        _ = try MarketplaceOperations.previewLockOnly(
          .install(root), scope: .user, environment: f.environment)
        Issue.record("Accepted a changed protected Antigravity contribution")
      } catch let error as CoreError {
        #expect(error.description.contains("requiresCombinedUpdate"))
      }
    } else {
      let before = try [.codex, .claudeCode].map { try f.bytes(f.instruction($0)) }
      let preview = try MarketplaceOperations.previewLockOnly(
        .install(root), scope: .user, environment: f.environment)
      try MarketplaceOperations.writeLockOnly(preview)
      let deployed = try f.store.loadLedger()
      let pending = try #require(deployed.pendingDeployment)
      let desired = try pending.desired(in: deployed)
      let shared = Set(legacy.contentObjects.keys).intersection(desired.contentObjects.keys)
      #expect(!shared.isEmpty)
      for digest in shared {
        #expect(desired.contentObjects[digest] == legacy.contentObjects[digest])
      }
      let deployment = try MarketplaceOperations.previewFrozenDeployment(
        scope: .user, environment: f.environment)
      _ = try MarketplaceOperations.deployFrozen(deployment)
      for (index, agent) in [AgentID.codex, .claudeCode].enumerated() {
        let output = try f.bytes(f.instruction(agent))
        #expect(output != before[index])
        let text = String(decoding: output, as: UTF8.self)
        #expect(text.contains("# Rules") && text.contains("# Team"))
      }
    }
    #expect(try f.bytes(ruleURL) == originalRule)
  }

  private func embeddedRuleLock(_ ledger: ResolvedLedger, repository: URL) throws -> ResolvedLedger
  {
    var legacy = ledger
    var inputs: [String: String] = [:]
    for (id, var resource) in ledger.resources where resource.kind == .git {
      let file = repository.appendingPathComponent(resource.path)
      let contents = try LedgerResources.capture(
        file, embed: true, limits: .standard, sourceRoot: repository)
      resource.kind = .embedded
      resource.entries = contents.entries
      resource.support = contents.support
      let old = try ResolvedLedgerCodec.digest(resource)
      inputs[id] = old
      legacy.resources[id] = nil
      legacy.resources[old] = resource
      legacy.contentObjects.merge(contents.objects) { known, _ in known }
    }
    var owners: [String: String] = [:]
    for (id, var component) in ledger.components {
      component.resources = component.resources.map { inputs[$0] ?? $0 }
      let old = try ResolvedLedgerCodec.digest(component)
      owners[id] = old
      legacy.components[id] = nil
      legacy.components[old] = component
    }
    for index in legacy.occurrences.indices {
      let owner = legacy.occurrences[index].component
      legacy.occurrences[index].component = owners[owner] ?? owner
    }
    for index in legacy.deployments.indices {
      legacy.deployments[index].owners = legacy.deployments[index].owners.map { owners[$0] ?? $0 }
    }
    for index in legacy.lowerings.indices {
      legacy.lowerings[index].inputs = legacy.lowerings[index].inputs.map { owners[$0] ?? $0 }
      legacy.lowerings[index].resources = legacy.lowerings[index].resources.map { inputs[$0] ?? $0 }
    }
    return legacy
  }
}
