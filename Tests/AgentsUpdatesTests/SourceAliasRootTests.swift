import AgentsCore
import AgentsInstructions
import AgentsManifest
import AgentsSkills
import AgentsUpdates
import Foundation
import StateTestSupport
import Testing

@Suite("Source alias discovery roots on add", .functionalFileSystem)
struct SourceAliasRootTests {
  enum Operation: CaseIterable {
    case instruction, skill

    func add(
      _ source: String, alias: String? = nil, path: String? = nil, in fixture: UpdateFixture
    ) throws {
      switch self {
      case .instruction:
        let result = try InstructionOperations.add(
          .init(
            source: source, alias: alias, names: ["rules"], agents: [.codex],
            scope: fixture.store.scope, path: path, environment: fixture.environment))
        #expect(result.result != nil)
      case .skill:
        let result = try SkillOperations.add(
          .init(
            source: source, alias: alias, agents: [.codex], skillNames: ["demo"],
            scope: fixture.store.scope, mode: .copy, path: path, environment: fixture.environment))
        #expect(result.installed.map(\.skill) == ["demo"])
      }
    }

    func addWithoutNames(in fixture: UpdateFixture, all: Bool = false) throws -> [String] {
      switch self {
      case .instruction:
        let result = try InstructionOperations.add(
          .init(
            source: "shared@path:nested", all: all, agents: [.codex], scope: fixture.store.scope,
            environment: fixture.environment))
        #expect(result.result == nil)
        return result.available.map(\.record.name).sorted()
      case .skill:
        let result = try SkillOperations.add(
          .init(
            source: "shared@path:nested", agents: [.codex], scope: fixture.store.scope,
            mode: .copy, all: all, environment: fixture.environment))
        #expect(result.installed.isEmpty)
        return result.availableSkills.map(\.name).sorted()
      }
    }
  }

  static let references = [
    "host":
      "components: [{kind: plugin, mode: host, name: review, source: shared, path: review, agents: [codex]}]",
    "skills": "components: [{kind: skills, source: shared, select: [demo]}]",
    "instructions": "components: [{kind: instructions, sections: [{name: rules, source: shared}]}]",
    "chatgpt":
      "components: [{kind: instructions, chatgpt: {review: {sections: [{name: rules, source: shared}]}}}]",
    "watch": "watch: [shared]",
    "plugin":
      "components: [{kind: plugin, mode: components, name: review, source: shared, path: review}]",
    "executable":
      "components: [{kind: mcpServer, name: server, transport: {kind: stdio, executable: ./server, executableSource: shared}}]",
    "workingDirectory":
      "components: [{kind: hook, name: start, event: sessionStart, run: {executable: tool, workingDirectory: {path: dir, source: shared}}}]",
    "lspServer":
      "components: [{kind: lspServer, name: language, run: {executable: ./server, executableSource: shared}, languages: {'.ext': lang}}]",
    "subagent":
      "components: [{kind: subagent, name: review, description: Review, prompt: {file: {path: rules.md, source: shared}}}]",
    "command":
      "components: [{kind: command, name: review, description: Review, prompt: {file: {path: rules.md, source: shared}}}]",
    "group": "groups: {review: {components: [{kind: skills, source: shared, select: [demo]}]}}",
    "groupUse": "groups: {review: {uses: [{group: imported, source: shared}]}}",
    "use": "uses: [{group: imported, source: shared}]",
  ]

  @Test(arguments: Operation.allCases, references.keys.sorted())
  func pathOptionRejectsChangesToReferencedAliases(_ operation: Operation, _ reference: String)
    throws
  {
    let fixture = try sourceFixture(reference: reference)
    let before = try fixture.snapshot()
    #expect(
      throws: CoreError.invalidSource(
        "source alias 'shared' is already used at '.' and cannot be changed to 'nested'. Declare a separate source alias for the new subpath."
      )
    ) {
      try operation.add("shared", path: "./nested/", in: fixture)
    }
    #expect(try fixture.snapshot() == before)
  }

  @Test(arguments: Operation.allCases, ["host", "skills", "instructions", "watch"])
  func pathSelectorRejectsChangesToReferencedAliases(_ operation: Operation, _ reference: String)
    throws
  {
    let fixture = try sourceFixture(reference: reference, priorPath: "./")
    let before = try fixture.snapshot()
    #expect(
      throws: CoreError.invalidSource(
        "source alias 'shared' is already used at '.' and cannot be changed to 'nested'. Declare a separate source alias for the new subpath."
      )
    ) {
      try operation.add("shared@path:nested", in: fixture)
    }
    #expect(try fixture.snapshot() == before)
  }

  @Test(arguments: Operation.allCases, [nil, "host", "skills", "instructions", "watch"])
  func aliasOptionRejectsARootCollision(_ operation: Operation, _ reference: String?) throws {
    let fixture = try sourceFixture(reference: reference)
    let before = try fixture.snapshot()
    #expect(throws: CoreError.invalidSource("source alias already refers to another source")) {
      try operation.add(fixture.repo.path + "@path:nested", alias: "shared", in: fixture)
    }
    #expect(try fixture.snapshot() == before)
  }

  @Test(arguments: Operation.allCases)
  func aliasOptionRejectsAnIdentityCollision(_ operation: Operation) throws {
    let fixture = try sourceFixture()
    let before = try fixture.snapshot()
    #expect(throws: CoreError.invalidSource("source alias already refers to another source")) {
      try operation.add(fixture.root.path, alias: "shared", in: fixture)
    }
    #expect(try fixture.snapshot() == before)
  }

  @Test(arguments: Operation.allCases, [nil, ".", "./"] as [String?])
  func equivalentRootsPreserveTheAuthoredPath(_ operation: Operation, _ priorPath: String?) throws {
    let fixture = try sourceFixture(reference: "host", priorPath: priorPath)
    _ = try fixture.apply()
    let original = try fixture.store.loadDeclaration().sources
    try operation.add("shared@path:./", in: fixture)
    #expect(try fixture.store.loadDeclaration().sources == original)
  }

  @Test(arguments: Operation.allCases)
  func aSeparateAliasKeepsTheHostPluginRoot(_ operation: Operation) throws {
    let fixture = try sourceFixture(reference: "host")
    _ = try fixture.apply()
    let original = try fixture.store.loadDeclaration()
    try operation.add("shared@path:nested", alias: "nested", in: fixture)
    let declaration = try fixture.store.loadDeclaration()
    #expect(declaration.sources["shared"] == original.sources["shared"])
    #expect(declaration.sources["nested"]?.path == "nested")
    #expect(declaration.components.first == original.components.first)
  }

  @Test(arguments: Operation.allCases)
  func anExplicitUnusedAliasCanChangeRoots(_ operation: Operation) throws {
    let fixture = try sourceFixture()
    try operation.add("shared@path:nested", in: fixture)
    let declaration = try fixture.store.loadDeclaration()
    #expect(declaration.sources.keys.sorted() == ["shared"])
    #expect(declaration.sources["shared"]?.path == "nested")
  }

  @Test func skillListingCanInspectAnotherRootWithoutChangingTheAlias() throws {
    let fixture = try sourceFixture(reference: "host")
    let before = try fixture.snapshot()
    let result = try SkillOperations.add(
      .init(
        source: "shared@path:nested", scope: fixture.store.scope, listOnly: true,
        environment: fixture.environment))
    #expect(result.availableSkills.map(\.description) == ["Nested skill"])
    #expect(result.installed.isEmpty)
    #expect(try fixture.snapshot() == before)
  }

  @Test func instructionListingCanInspectAnotherRootWithoutChangingTheAlias() throws {
    let fixture = try sourceFixture(reference: "host")
    let before = try fixture.snapshot()
    let result = try InstructionOperations.add(
      .init(
        source: "shared@path:nested", listOnly: true, scope: fixture.store.scope,
        environment: fixture.environment))
    #expect(result.available.map(\.record.name) == ["rules"])
    #expect(result.result == nil)
    #expect(try fixture.snapshot() == before)
  }

  @Test func instructionListingByLocationInheritsTheAliasRevision() throws {
    let (fixture, revision) = try pinnedSourceFixture()
    let before = try fixture.snapshot()
    func list(_ source: String) throws -> InstructionAddOutcome {
      try InstructionOperations.add(
        .init(
          source: source, listOnly: true, scope: fixture.store.scope,
          environment: fixture.environment))
    }

    let named = try list("shared")
    let located = try list(fixture.repo.path)
    #expect(named.available.map(\.record.revision) == [revision])
    #expect(located.available.map(\.record.revision) == [revision])
    #expect(located.available == named.available)
    #expect(named.result == nil && located.result == nil)
    #expect(try fixture.snapshot() == before)
  }

  @Test func skillListingByLocationInheritsTheAliasRevision() throws {
    let (fixture, revision) = try pinnedSourceFixture()
    let before = try fixture.snapshot()
    func list(_ source: String) throws -> AddOutcome {
      try SkillOperations.add(
        .init(
          source: source, scope: fixture.store.scope, listOnly: true,
          environment: fixture.environment
        ))
    }

    let named = try list("shared")
    let located = try list(fixture.repo.path + "@path:./")
    #expect(named.availableSkills.map(\.description) == ["fixture"])
    #expect(located.availableSkills == named.availableSkills)
    #expect(located.source.requirement == .revision(revision))
    #expect(located.source.path == "./")
    #expect(named.installed.isEmpty && located.installed.isEmpty)
    #expect(try fixture.snapshot() == before)
  }

  @Test(arguments: Operation.allCases)
  func unselectedSourcesWithMultipleItemsReturnChoices(_ operation: Operation) throws {
    let fixture = try sourceFixture(reference: "host")
    try fixture.write(
      "---\nname: extra\ndescription: Another skill\n---\n\nAnother skill\n",
      to: fixture.repo.appendingPathComponent("nested/skills/extra/SKILL.md"))
    try fixture.write(
      "---\ndescription: More rules\n---\n# More\n\nMore rules\n",
      to: fixture.repo.appendingPathComponent("nested/instructions/more.md"))
    let before = try fixture.snapshot()
    let expected = operation == .instruction ? ["more", "rules"] : ["demo", "extra"]
    #expect(try operation.addWithoutNames(in: fixture) == expected)
    #expect(try fixture.snapshot() == before)
  }

  @Test(arguments: Operation.allCases, [false, true])
  func singleItemAdditionsRejectChangesToTheReferencedAlias(_ operation: Operation, all: Bool)
    throws
  {
    let fixture = try sourceFixture(reference: "host")
    let before = try fixture.snapshot()
    #expect(
      throws: CoreError.invalidSource(
        "source alias 'shared' is already used at '.' and cannot be changed to 'nested'. Declare a separate source alias for the new subpath."
      )
    ) {
      _ = try operation.addWithoutNames(in: fixture, all: all)
    }
    #expect(try fixture.snapshot() == before)
  }

  private func pinnedSourceFixture() throws -> (UpdateFixture, String) {
    let fixture = try UpdateFixture(scope: .user, source: .realGit)
    let revision = try fixture.head()
    try fixture.store.save(
      declaration: Declaration(sources: [
        "shared": SourceDeclaration(
          kind: .local, location: fixture.repo.path, requirement: .revision(revision), path: "./")
      ]), ledger: ResolvedLedger())
    try fixture.writeSource("New instructions")
    try fixture.write(
      "---\nname: demo\ndescription: New skill\n---\n\nNew skill\n",
      to: fixture.repo.appendingPathComponent("skills/demo/SKILL.md"))
    try fixture.commit()
    return (fixture, revision)
  }

  private func sourceFixture(reference: String? = nil, priorPath: String? = nil) throws
    -> UpdateFixture
  {
    let fixture = try UpdateFixture(scope: .user, source: .local)
    try fixture.write(
      "---\nname: demo\ndescription: Nested skill\n---\n\nNested skill\n",
      to: fixture.repo.appendingPathComponent("nested/skills/demo/SKILL.md"))
    try fixture.write(
      "---\ndescription: Nested rules\n---\n# Rules\n\nNested rules\n",
      to: fixture.repo.appendingPathComponent("nested/instructions/rules.md"))
    try fixture.write("{}", to: fixture.repo.appendingPathComponent("review/plugin.json"))
    let subpath = priorPath.map { ", subpath: \"\($0)\"" } ?? ""
    let referenceYAML = try reference.map { name in try #require(Self.references[name]) } ?? ""
    try fixture.write(
      """
      # Preserve this comment and the authored source entry.
      version: 1
      sources: {shared: {path: "\(fixture.repo.path)"\(subpath)}}
      \(referenceYAML)
      """, to: fixture.store.declarationURL)
    return fixture
  }
}
