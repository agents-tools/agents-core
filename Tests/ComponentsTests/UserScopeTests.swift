import Components
import Foundation
import KagomeCore
import StateTestSupport
import Testing

@Suite("User package linking", .functionalFileSystem)
struct UserScopeTests {
  @Test func packageResourcesAndSelfSkillsUseStateRootWithStableProvenance() throws {
    let fixture = try LinkFixture()
    let store = StateStore(scope: .user, environment: fixture.environment)
    for (directory, value) in [
      (fixture.project, "project shadow"), (fixture.home, "home shadow"),
      (store.configDirectory, "package content"),
    ] {
      try fixture.write(value, to: "prompt.md", base: directory)
      try fixture.write(value, to: "tools/run", base: directory)
      try fixture.skill(value.replacingOccurrences(of: " ", with: "-"), at: directory)
    }
    let document = try fixture.document(
      """
      version: 1
      defaultAgents: ["codex"]
      components: [{"kind": "command", "name": "review", "description": "Review", "prompt": {"file": {"path": "prompt.md"}}}, {"kind": "hook", "name": "run", "event": "afterTool", "run": {"executable": "tools/run"}}, {"kind": "skills", "source": ".", "mode": "edit"}]
      """)
    func link() throws -> LinkedComponents {
      try ComponentLinker.withLinkedComponents(document: document, store: store, platform: .macOS) {
        graph, session in
        #expect(graph.components.map(\.key.name) == ["review", "run", "package-content"])
        for component in graph.components {
          #expect(component.recipients == [.codex])
          let provenance = try #require(component.origins.first?.provenance)
          #expect(provenance.sourceIdentity == "local:" + store.configDirectory.path)
          #expect(provenance.relativePath == "facet.yaml")
        }
        for component in graph.components.prefix(2) {
          let resource = try #require(component.resources.first)
          let file = try session.resource(snapshot: resource.snapshot, path: resource.path)
          #expect(try String(contentsOf: file, encoding: .utf8) == "package content")
          #expect(resource.snapshot.source == "local:" + store.configDirectory.path)
        }
        guard case .skill(let skill, .edit, _) = graph.components[2].payload else {
          Issue.record("expected live self-package skill")
          return graph
        }
        #expect(
          skill.livePath
            == store.configDirectory.appendingPathComponent("skills/package-content").path)
        return graph
      }
    }
    #expect(try link() == link())
  }

  @Test func namedSourcesKeepDeclaringEnvironmentAndPromptAppendUsesHome() throws {
    let fixture = try LinkFixture()
    let store = StateStore(scope: .user, environment: fixture.environment)
    let source = fixture.project.appendingPathComponent("rules")
    try fixture.initialize(source)
    try fixture.instruction("rules", at: source, own: false, restrictions: "scopes: [\"user\"]\n")
    try fixture.commit(source)
    for directory in [fixture.home, store.configDirectory] {
      try fixture.instruction("shadow", at: directory.appendingPathComponent("rules"), own: false)
    }
    for (directory, value) in [
      (fixture.project, "project append shadow"), (store.configDirectory, "package append shadow"),
      (fixture.home, "home append"),
    ] {
      try fixture.write(value, to: "append.md", base: directory)
    }
    let document = try fixture.document(
      """
      version: 1
      sources: {"rules": {"path": "rules"}}
      components: [{"kind": "instructions", "sections": [{"name": "rules", "source": "rules"}], "chatgpt": {"p": {"sections": [{"name": "rules", "source": "rules"}], "append": "append.md"}}}]
      """)
    try ComponentLinker.withLinkedComponents(document: document, store: store, platform: .macOS) {
      graph, _ in
      #expect(graph.components.map(\.key.name) == ["rules", "rules"])
      #expect(graph.components[0].snapshot.source == "local:" + source.path)
      #expect(graph.components[1].chatGPT)
      #expect(graph.components[1].resources.count == 1)
      let append = try #require(graph.components[1].localAppend)
      #expect(append == LedgerLocation(kind: .registered, root: "home", path: "append.md"))
      #expect(
        try append.readContainedFile(roots: ["home": fixture.home]) == Data("home append".utf8))
      #expect(
        !graph.components[1].origins[0].dependencies.contains {
          $0.source == "local:" + fixture.home.path
        })
      #expect(graph.components[1].origins[0].provenance.relativePath == "facet.yaml")
    }
  }

  @Test func rootOwnSectionsRequireNamedSourcesAndProducerOwnSectionsRemainValid() throws {
    let fixture = try LinkFixture()
    let store = StateStore(scope: .user, environment: fixture.environment)
    for directory in [fixture.project, fixture.home, store.configDirectory] {
      try fixture.instruction("rules", at: directory)
    }
    for section in ["{name: rules}", "{\"name\": \"rules\", \"source\": \".\"}"] {
      for selection in [
        "{\"kind\": \"instructions\", \"sections\": [\(section)]}",
        "{\"kind\": \"instructions\", \"chatgpt\": {\"p\": {\"sections\": [\(section)]}}}",
      ] {
        do {
          _ = try ComponentLinker.withLinkedComponents(
            document: fixture.document("version: 1\ncomponents: [\(selection)]\n"),
            store: store, platform: .macOS
          ) { _, _ in Issue.record("expected named-source requirement") }
        } catch LinkError.invalid(let message, let spans) {
          #expect(message == "root user instructions require a named source")
          #expect(!spans.isEmpty)
        }
      }
    }
    let producer = fixture.project.appendingPathComponent("producer")
    try fixture.initialize(producer)
    try fixture.instruction("producer", at: producer)
    try fixture.write("producer append", to: "append.md", base: producer)
    try fixture.write("package append shadow", to: "append.md", base: store.configDirectory)
    try fixture.write("home append", to: "append.md", base: fixture.home)
    try fixture.manifest(
      """
      version: 1
      defaultAgents: ["claude-code"]
      exports: ["g"]
      groups: {"g": {"components": [{"kind": "instructions", "sections": [{"name": "producer"}], "chatgpt": {"p": {"sections": [{"name": "producer"}], "append": "append.md"}}}]}}
      """, at: producer)
    let pin = try fixture.commit(producer)
    try ComponentLinker.withLinkedComponents(
      document: fixture.document(
        "version: 1\nsources: {\"p\": {\"path\": \"producer\"}}\nuses: [{\"source\": \"p\", \"group\": \"g\"}]\n"
      ), store: store, platform: .macOS
    ) { graph, session in
      let component = try #require(graph.components.first)
      #expect(component.key.name == "producer")
      #expect(component.snapshot.revision == pin)
      #expect(component.recipients == [.claudeCode])
      #expect(component.origins[0].provenance.sourceIdentity == "local:" + producer.path)
      #expect(component.origins[0].provenance.relativePath == "facet.yaml")
      #expect(!component.origins[0].consumerEditable)
      let prompt = try #require(graph.components.last)
      #expect(prompt.chatGPT)
      #expect(prompt.snapshot == component.snapshot)
      #expect(prompt.origins[0].provenance == component.origins[0].provenance)
      let append = try #require(prompt.resources.last)
      let file = try session.resource(snapshot: append.snapshot, path: append.path)
      #expect(try String(contentsOf: file, encoding: .utf8) == "producer append")
      #expect(append.snapshot.source == "local:" + producer.path)
      #expect(append.snapshot.revision == pin)
      #expect(prompt.localAppend == nil)
    }
  }
}
