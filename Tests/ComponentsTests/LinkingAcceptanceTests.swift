import Components
import Foundation
import KagomeCore
import KagomeManifest
import KagomeSkills
import StateTestSupport
import Testing

@Suite("Component linking acceptance")
struct LinkingAcceptanceTests {
  @Test("A later transitive constraint selects an older feasible Git version")
  func laterTransitiveConstraintBacktracks() throws {
    let fixture = try LinkingFixture()
    defer { fixture.remove() }

    let repository = try fixture.gitRepository("a")
    try fixture.write(
      repository, "facet.yaml",
      manifest(
        """
        exports: ["server"]
        groups: {"server": {"components": [{"kind": "mcpServer", "name": "server", "transport": {"kind": "stdio", "executable": "server-v1"}, "agents": ["codex"]}]}}
        """))
    let older = try fixture.commit(repository, tag: "1.0.0")
    try fixture.write(
      repository, "facet.yaml",
      manifest(
        """
        exports: ["server"]
        groups: {"server": {"components": [{"kind": "mcpServer", "name": "server", "transport": {"kind": "stdio", "executable": "server-v2"}, "agents": ["codex"]}]}}
        """))
    _ = try fixture.commit(repository, tag: "2.0.0")

    let bridge = fixture.root.appendingPathComponent("bridge", isDirectory: true)
    try fixture.write(
      bridge, "facet.yaml",
      manifest(
        """
        exports: ["bridge"]
        sources: {"a": {"path": "../a", "requirement": {"exact": "1.0.0"}}}
        groups: {"bridge": {"uses": [{"source": "a", "group": "server"}]}}
        """))
    let document = try fixture.document(
      manifest(
        """
        sources: {"a": {"path": "../a", "requirement": {"from": "1.0.0"}}, "bridge": {"path": "../bridge"}}
        uses: [{"source": "a", "group": "server"}, {"source": "bridge", "group": "bridge"}]
        """))

    let graph = try fixture.link(document)
    let selected = try #require(graph.selections.values.first { $0.revision == older })
    #expect(selected.version == "1.0.0")
    #expect(graph.references.map(\.group) == ["server", "bridge", "server"])
    #expect(graph.references[2].parent == graph.references[1].occurrence)
    #expect(
      graph.constraints.filter { $0.source == graph.references[0].snapshot.source }.count == 2)
    let server = try #require(graph.components.first { $0.key.name == "server" })
    let servers = graph.components.filter { $0.key == server.key }
    let serverOrigins = servers.flatMap(\.origins)
    #expect(servers.allSatisfy { $0.snapshot.revision == older })
    #expect(servers.allSatisfy { $0.recipients == [.codex] })
    #expect(serverOrigins.count == 2)
    #expect(Set(serverOrigins.map(\.occurrence)).count == 2)
    #expect(serverOrigins.map(\.provenance.referenceChain).allSatisfy { !$0.isEmpty })
  }

  @Test("Diamond references preserve occurrences, producer targeting and ownership")
  func diamondOccurrencesAndTargeting() throws {
    let fixture = try LinkingFixture()
    defer { fixture.remove() }

    let producer = fixture.root.appendingPathComponent("producer", isDirectory: true)
    try fixture.write(
      producer, "facet.yaml",
      manifest(
        """
        defaultAgents: ["claude-code", "codex"]
        exports: ["left", "right"]
        components: [{"kind": "mcpServer", "name": "root-only", "transport": {"kind": "stdio", "executable": "root-only"}}]
        groups: {"leaf": {"components": [{"kind": "mcpServer", "name": "leaf-server", "transport": {"kind": "stdio", "executable": "leaf"}}, {"kind": "mcpServer", "name": "empty-server", "transport": {"kind": "stdio", "executable": "empty"}, "condition": {"agents": []}}], "condition": {"agents": ["codex"], "scopes": ["project"]}}, "left": {"uses": [{"group": "leaf"}]}, "right": {"uses": [{"group": "leaf"}]}}
        """))
    let document = try fixture.document(
      manifest(
        """
        defaultAgents: ["cursor"]
        sources: {"producer": {"path": "../producer"}}
        uses: [{"source": "producer", "group": "left"}, {"source": "producer", "group": "right"}, {"source": "producer", "group": "left"}]
        """))

    let graph = try fixture.link(document)
    #expect(graph.references.map(\.group) == ["left", "leaf", "right", "leaf", "left", "leaf"])
    #expect(graph.references[1].parent == graph.references[0].occurrence)
    #expect(graph.references[3].parent == graph.references[2].occurrence)
    #expect(graph.references[5].parent == graph.references[4].occurrence)
    #expect(!graph.components.contains { $0.key.name == "root-only" })
    let leaf = try #require(graph.components.first { $0.key.name == "leaf-server" })
    let leaves = graph.components.filter { $0.key == leaf.key }
    let leafOrigins = leaves.flatMap(\.origins)
    #expect(leaves.allSatisfy { $0.recipients == [.codex] })
    #expect(leaves.allSatisfy { $0.snapshot == leaf.snapshot })
    #expect(leafOrigins.count == 3)
    #expect(Set(leafOrigins.map(\.occurrence)).count == 3)
    #expect(leafOrigins.allSatisfy { $0.provenance.referenceChain.count == 2 })
    let empty = try #require(graph.components.first { $0.key.name == "empty-server" })
    #expect(graph.components.filter { $0.key == empty.key }.allSatisfy { $0.recipients.isEmpty })
    do {
      try graph.requireEditable(leaf.key)
      Issue.record("An imported child must not be editable in the consumer declaration")
    } catch let error as LinkError {
      guard case .notEditableHere(let key, let provenance) = error else {
        Issue.record("Expected notEditableHere, got \(error)")
        return
      }
      #expect(key == leaf.key)
      #expect(provenance.relativePath.hasSuffix("facet.yaml"))
      #expect(!provenance.referenceChain.isEmpty)
    }
  }

  @Test("Protected impact follows actual pins and ignores unrelated root skills")
  func protectedImpactAndStablePreparation() throws {
    let fixture = try LinkingFixture()
    defer { fixture.remove() }

    let repository = try fixture.gitRepository("shared")
    let producer = manifest(
      """
      exports: ["server", "empty"]
      groups: {"server": {"components": [{"kind": "mcpServer", "name": "shared-server", "transport": {"kind": "stdio", "executable": "shared"}, "agents": ["codex"]}]}, "empty": {}}
      """)
    try fixture.write(repository, "facet.yaml", producer)
    let older = try fixture.commit(repository, tag: "1.0.0")
    try fixture.write(repository, "revision-marker", "second snapshot\n")
    let newer = try fixture.commit(repository, tag: "2.0.0")
    let skills = fixture.root.appendingPathComponent("skills", isDirectory: true)
    try fixture.write(
      skills, "draft/SKILL.md",
      "---\nname: draft\ndescription: A local draft.\n---\n\n# Draft\n")

    func root(version: String, includeSkill: Bool, includeEmpty: Bool) -> String {
      let component =
        includeSkill
        ? "{\"kind\": \"skills\", \"source\": \"drafts\", \"select\": [\"draft\"], \"mode\": \"edit\", \"agents\": [\"codex\"]}"
        : ""
      let extra = includeEmpty ? #", {group: empty, source: shared}"# : ""
      return manifest(
        """
        sources: {shared: {path: ../shared, requirement: {exact: "\(version)"}}, drafts: {path: ../skills}}
        components: [\(component)]
        uses: [{group: server, source: shared}\(extra)]
        """)
    }

    let initial = try fixture.document(
      root(version: "1.0.0", includeSkill: false, includeEmpty: false))
    let withSkill = try fixture.document(
      root(version: "1.0.0", includeSkill: true, includeEmpty: false))
    let bookkeeping = try fixture.document(
      root(version: "1.0.0", includeSkill: true, includeEmpty: true))
    let changedPin = try fixture.document(
      root(version: "2.0.0", includeSkill: true, includeEmpty: false))

    let beforeFiles = try fixture.inventory()
    let first = try fixture.link(initial)
    let skillGraph = try fixture.link(withSkill)
    let repeated = try fixture.link(withSkill)
    let bookkeepingGraph = try fixture.link(bookkeeping)
    let changed = try fixture.link(changedPin)
    #expect(skillGraph == repeated)
    #expect(try fixture.inventory() == beforeFiles)
    #expect(skillGraph.protectedChanges(from: first, allowing: [.skills]).isEmpty)
    #expect(bookkeepingGraph.protectedChanges(from: skillGraph, allowing: [.skills]).isEmpty)

    let server = try #require(skillGraph.components.first { $0.key.name == "shared-server" })
    #expect(server.snapshot.revision == older)
    #expect(changed.components.first { $0.key == server.key }?.snapshot.revision == newer)
    #expect(changed.protectedChanges(from: skillGraph, allowing: [.skills]).contains(server.key))
    #expect(skillGraph.protectedPins(allowing: [.skills]).values.contains { $0.revision == older })

    let draft = try #require(skillGraph.components.first { $0.key.name == "draft" })
    guard case .skill(let skill, let mode, _) = draft.payload else {
      Issue.record("Expected the live skill payload")
      return
    }
    #expect(mode == .edit)
    #expect(skill.livePath == skills.appendingPathComponent("draft").path)
    try fixture.write(
      skills, "draft/SKILL.md",
      "---\nname: draft\ndescription: A changed local draft.\n---\n\n# Draft\n")
    let edited = try fixture.link(withSkill)
    let editedDraft = try #require(edited.components.first { $0.key.name == "draft" })
    guard case .skill(let editedSkill, _, _) = editedDraft.payload else {
      Issue.record("Expected the edited live skill payload")
      return
    }
    #expect(editedSkill.livePath == skill.livePath)
    #expect(editedSkill.hash != skill.hash)
  }
}

private func manifest(_ fields: String) -> String {
  "version: 1\n" + fields + "\n"
}

private struct LinkingFixture {
  let root: URL
  let project: URL
  let home: URL
  let git = FakeGitSourceBackend()

  init() throws {
    root = try FixtureDirectory.path(prefix: "linking-acceptance-")
    project = root.appendingPathComponent("project", isDirectory: true)
    home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
  }

  func remove() {
    try? FileManager.default.removeItem(at: root)
  }

  func write(_ directory: URL, _ path: String, _ contents: String) throws {
    let file = directory.appendingPathComponent(path)
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(contents.utf8).write(to: file)
  }

  func document(_ text: String) throws -> DeclarationDocument {
    try DeclarationDocument(
      bytes: Array(text.utf8), identity: DocumentIdentity("consumer/facet.yaml"))
  }

  func link(_ document: DeclarationDocument) throws -> LinkedComponents {
    var environment = RuntimeEnvironment(
      projectDirectory: project, homeDirectory: home, environment: ["HOME": home.path])
    environment.gitSourceOverride = git
    let store = StateStore(scope: .project, environment: environment)
    return try ComponentLinker.withLinkedComponents(
      document: document, store: store, platform: .macOS
    ) { graph, _ in graph }
  }

  func gitRepository(_ name: String) throws -> URL {
    let directory = root.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }

  func commit(_ repository: URL, tag: String) throws -> String {
    try git.commit(repository, tag: tag)
  }

  func inventory() throws -> [String: Data] {
    let manager = FileManager.default
    guard
      let enumerator = manager.enumerator(
        at: project, includingPropertiesForKeys: [.isRegularFileKey], options: [])
    else { throw FixtureError.inventory }
    var files: [String: Data] = [:]
    for case let url as URL in enumerator {
      let values = try url.resourceValues(forKeys: [.isRegularFileKey])
      if values.isRegularFile == true {
        files[String(url.path.dropFirst(project.path.count + 1))] = try Data(contentsOf: url)
      } else {
        files[String(url.path.dropFirst(project.path.count + 1)) + "/"] = Data()
      }
    }
    return files
  }
}

private enum FixtureError: Error {
  case inventory
}
