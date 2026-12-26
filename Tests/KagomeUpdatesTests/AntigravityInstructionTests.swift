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
    let gemini = try f.bytes(f.instruction(.geminiCLI))
    #expect(String(decoding: gemini, as: UTF8.self).contains("# Rules"))
    #expect(!String(decoding: gemini, as: UTF8.self).contains("# Modular"))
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
    #expect(try f.bytes(f.instruction(.geminiCLI)) == gemini)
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

  @Test func refusesDestinationCollisionEvenWithReplace() throws {
    let f = try UpdateFixture(scope: .user, source: .local)
    try declare(f, name: "rules")
    let preview = try f.preview()
    let rule = try #require(preview.instructions.targets.first { $0.afterAgents == [.antigravity] })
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

  @Test func addingExplicitAliasPreservesBothDiscoveryRootsAndCodexTarget() throws {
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
    _ f: UpdateFixture, name: String, agents: [AgentID]? = [.antigravity]
  ) throws {
    try f.store.save(
      declaration: Declaration(
        sources: ["fixture": SourceDeclaration(kind: .local, location: f.repo.path)],
        instructions: InstructionsDeclaration(agents: agents, sections: ["fixture:" + name])),
      ledger: ResolvedLedger())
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

  @Test func filteredPrivateHookRecreationPreservesRuleAndRefreshesAuthority() throws {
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
    let original = try f.store.loadLedger()
    let rule = try #require(original.deployments.first { $0.recipients == [.antigravity] })
    let ruleURL = try rule.target.resolve(roots: f.store.ledgerRoots)
    let ruleBytes = try f.bytes(ruleURL)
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
    #expect(recreated.resources == original.resources)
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
  func filteredUpdateChecksTheProtectedContributionToSharedOutput(_ alterRule: Bool) throws {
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
      let updated = try f.store.loadLedger()
      let protectedInput = try #require(
        updated.resources.values.first {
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
}
