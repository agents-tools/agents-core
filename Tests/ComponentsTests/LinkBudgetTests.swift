import Foundation
import KagomeCore
import KagomeManifest
import StateTestSupport
import Testing

@testable import Components

@Suite("Observable component bounds", .functionalFileSystem)
struct LinkBudgetTests {
  @Test func cancellationInterruptsCounterAdmission() async {
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try LinkBudget().step()
    }
    await #expect(throws: CancellationError.self) { try await task.value }
  }

  @Test func standardCounterBoundaries() throws {
    let steps = LinkBudget()
    try steps.step(1_000_000)
    #expect(throws: LinkError.self) { try steps.step() }

    let snapshots = LinkBudget()
    for index in 0..<255 {
      try snapshots.snapshot(.init(source: String(index), revision: "live"))
    }
    let frozen = SourceSnapshotID(source: "0", revision: "commit")
    try snapshots.snapshot(frozen)
    try snapshots.snapshot(frozen)
    #expect(throws: LinkError.self) {
      try snapshots.snapshot(.init(source: "255", revision: "live"))
    }

    let manifests = LinkBudget()
    try manifests.manifest(frozen, path: "one", bytes: 16_777_216)
    try manifests.manifest(frozen, path: "one", bytes: 16_777_216)
    #expect(throws: LinkError.self) {
      try manifests.manifest(frozen, path: "two", bytes: 1)
    }

    let contributions = LinkBudget()
    for _ in 0..<10_000 { try contributions.contribution(chain: 1) }
    #expect(throws: LinkError.self) {
      try contributions.contribution(chain: 1)
    }

    try LinkBudget().enterReference(active: 63)
    #expect(throws: LinkError.self) {
      try LinkBudget().enterReference(active: 64)
    }
  }

  @Test func repeatedExportsShareExpandedManifestValueLimits() throws {
    let fixture = try LinkFixture()
    let producer = fixture.root.appendingPathComponent("expanded-values")
    try fixture.initialize(producer)
    let prompt = String(repeating: "p", count: 400)
    try fixture.manifest(
      """
      version: 1
      exports: ["g"]
      groups: {"g": {"components": [{"kind": "command", "name": "review", "description": "Review", "prompt": "\(prompt)"}]}}
      """, at: producer)
    try fixture.commit(producer)
    func expression(_ count: Int) -> String {
      let uses = Array(repeating: "{group: g, source: p}", count: count)
        .joined(separator: ",")
      return
        "version: 1\nsources: {\"p\": {\"path\": \"\(producer.path)\"}}\nuses: [\(uses)]\n"
    }
    #expect(
      try fixture.link(expression(2), limits: .init(expandedManifestStringBytes: 1_100)).components
        .count == 2)
    do {
      _ = try fixture.link(expression(3), limits: .init(expandedManifestStringBytes: 1_100))
      Issue.record("expected aggregate expanded-value limit")
    } catch LinkError.budget(let name) {
      #expect(name == "expanded manifest values")
    }
  }

  @Test func repeatedContributionsReachLimitAndRejectOverflow() throws {
    let fixture = try LinkFixture()
    let source = fixture.root.appendingPathComponent("skills-source")
    for index in 0..<2 {
      try fixture.skill("skill-\(index)", at: source)
    }
    let selection = "{kind: skills, source: p, mode: edit}"
    let selections = Array(repeating: selection, count: 2)
    let extra = "{kind: skills, source: p, mode: edit, select: [skill-0]}"
    func expression(_ selections: [String]) -> String {
      """
      version: 1
      sources: {p: {path: "\(source.path)"}}
      components: [\(selections.joined(separator: ","))]
      """
    }

    #expect(
      try fixture.link(expression(selections), limits: .init(contributions: 4)).components.count
        == 4)
    do {
      _ = try fixture.link(expression(selections + [extra]), limits: .init(contributions: 4))
      Issue.record("expected occurrence limit")
    } catch LinkError.budget(let name) {
      #expect(name == "contribution occurrences")
    }
  }

  @Test func oversizedProducerManifestFailsBeforeParsing() throws {
    let fixture = try LinkFixture()
    let producer = fixture.root.appendingPathComponent("producer")
    try fixture.write(
      String(repeating: " ", count: 2_097_153), to: "facet.yaml", base: producer)
    do {
      _ = try fixture.link(
        "version: 1\nsources: {\"p\": {\"path\": \"\(producer.path)\"}}\nuses: [{\"source\": \"p\", \"group\": \"g\"}]\n"
      )
      Issue.record("expected input limit")
    } catch LinkError.budget(let name) { #expect(name == "manifest input bytes") }
  }
}

extension LinkBudgetTests {
  @Test func distinctLiveSnapshotLimitCountsReusedViewsOnce() throws {
    let fixture = try LinkFixture()
    var sources: [String] = []
    var selections: [String] = []
    for index in 0..<3 {
      let source = fixture.root.appendingPathComponent("live\(index)")
      try fixture.skill("s\(index)", at: source)
      sources.append("\"s\(index)\": {\"path\": \"\(source.path)\"}")
      selections.append(
        "{\"kind\": \"skills\", \"source\": \"s\(index)\", \"select\": [\"s\(index)\"], \"mode\": \"edit\"}"
      )
    }
    func expression(_ count: Int, repeated: Bool = false) -> String {
      let selected = Array(selections.prefix(count))
      let components = repeated ? selected + selected : selected
      return
        "version: 1\nsources: {\(sources.prefix(count).joined(separator: ","))}\ncomponents: [\(components.joined(separator: ","))]\n"
    }
    #expect(try fixture.link(expression(2), limits: .init(snapshots: 2)).sourceSnapshots.count == 2)
    #expect(
      try fixture.link(expression(2, repeated: true), limits: .init(snapshots: 2)).components.count
        == 4)
    do {
      _ = try fixture.link(expression(3), limits: .init(snapshots: 2))
      Issue.record("expected live snapshot limit")
    } catch LinkError.budget(let name) { #expect(name == "distinct snapshots") }
  }

  @Test func distinctSnapshotLimitUsesSourceContent() throws {
    let fixture = try LinkFixture()
    var sources: [String] = []
    var uses: [String] = []
    for index in 0..<3 {
      let producer = fixture.root.appendingPathComponent("p\(index)")
      try fixture.manifest(
        "version: 1\nexports: [\"g\"]\ngroups: {\"g\": {}}\n", at: producer)
      sources.append("\"p\(index)\": {\"path\": \"\(producer.path)\"}")
      uses.append("{group: g, source: p\(index)}")
    }
    func expression(_ count: Int) -> String {
      "version: 1\nsources: {\(sources.prefix(count).joined(separator: ","))}\nuses: [\(uses.prefix(count).joined(separator: ","))]\n"
    }
    #expect(try fixture.link(expression(2), limits: .init(snapshots: 2)).references.count == 2)
    do {
      _ = try fixture.link(expression(3), limits: .init(snapshots: 2))
      Issue.record("expected snapshot limit")
    } catch LinkError.budget(let name) { #expect(name == "distinct snapshots") }
  }

  @Test func containedLiveSnapshotsShareTheDistinctViewBudget() throws {
    let fixture = try LinkFixture()
    var sources: [String] = []
    var uses: [String] = []
    for index in 0..<3 {
      let producer = fixture.root.appendingPathComponent("producer\(index)")
      try fixture.skill("s\(index)", at: producer)
      try fixture.manifest(
        "version: 1\nexports: [\"g\"]\ngroups: {\"g\": {\"components\": [{\"kind\": \"skills\", \"source\": \".\", \"select\": [\"s\(index)\"], \"mode\": \"edit\"}]}}\n",
        at: producer)
      sources.append("\"p\(index)\": {\"path\": \"\(producer.path)\"}")
      uses.append("{group: g, source: p\(index)}")
    }
    func expression(_ count: Int, repeated: Bool = false) -> String {
      let selected = Array(uses.prefix(count))
      let references = repeated ? selected + selected : selected
      return
        "version: 1\nsources: {\(sources.prefix(count).joined(separator: ","))}\nuses: [\(references.joined(separator: ","))]\n"
    }
    #expect(try fixture.link(expression(2), limits: .init(snapshots: 4)).sourceSnapshots.count == 4)
    #expect(
      try fixture.link(expression(2, repeated: true), limits: .init(snapshots: 4)).components.count
        == 4)
    do {
      _ = try fixture.link(expression(3), limits: .init(snapshots: 4))
      Issue.record("expected immutable and live views to share the snapshot limit")
    } catch LinkError.budget(let name) { #expect(name == "distinct snapshots") }
  }

  @Test func qualifiedReferenceDepthIsBounded() throws {
    let fixture = try LinkFixture()
    for count in [2, 3] {
      let producer = fixture.root.appendingPathComponent("depth\(count)")
      var directory = producer
      for index in 0..<count {
        let expression =
          index == count - 1
          ? "version: 1\nexports: [\"g\"]\ngroups: {\"g\": {\"components\": [{\"kind\": \"mcpServer\", \"name\": \"leaf\", \"transport\": {\"kind\": \"stdio\", \"executable\": \"never-run\"}}]}}\n"
          : "version: 1\nexports: [\"g\"]\nsources: {\"child\": {\"path\": \"child\"}}\ngroups: {\"g\": {\"uses\": [{\"source\": \"child\", \"group\": \"g\"}]}}\n"
        try fixture.manifest(expression, at: directory)
        directory.appendPathComponent("child")
      }
      let expression =
        "version: 1\nsources: {\"p\": {\"path\": \"\(producer.path)\"}}\nuses: [{\"source\": \"p\", \"group\": \"g\"}]\n"
      if count == 2 {
        #expect(
          try fixture.link(expression, limits: .init(activeReferences: 2)).components.map(
            \.key.name) == ["leaf"])
      } else {
        do {
          _ = try fixture.link(expression, limits: .init(activeReferences: 2))
          Issue.record("expected active-reference limit")
        } catch LinkError.budget(let name) { #expect(name == "active references") }
      }
    }
  }

  @Test func aggregateManifestBytesAreBoundedAcrossNamespaces() throws {
    let fixture = try LinkFixture()
    var sources: [String] = []
    var uses: [String] = []
    for index in 0..<3 {
      let producer = fixture.root.appendingPathComponent("p\(index)")
      let text = LinkFixture.text(
        "version: 1\nexports: [\"g\"]\ngroups: {\"g\": {}}\n")
      try fixture.write(
        text + "#" + String(repeating: "x", count: 120 - text.utf8.count - 1),
        to: "facet.yaml", base: producer)
      sources.append("\"p\(index)\": {\"path\": \"\(producer.path)\"}")
      uses.append("{group: g, source: p\(index)}")
    }
    func expression(_ count: Int) -> String {
      "version: 1\nsources: {\(sources.prefix(count).joined(separator: ","))}\nuses: [\(uses.prefix(count).joined(separator: ","))]\n"
    }
    let bytes = LinkFixture.text(expression(2)).utf8.count + 240
    let limits = LinkBudget.Limits(manifestBytes: bytes)
    #expect(try fixture.link(expression(2), limits: limits).references.count == 2)
    do {
      _ = try fixture.link(expression(3), limits: limits)
      Issue.record("expected aggregate manifest limit")
    } catch LinkError.budget(let name) { #expect(name == "aggregate manifest bytes") }
  }
}

extension LinkBudgetTests {
  @Test func repeatedReferenceProvenanceConsumesTotalWorkBudget() throws {
    let fixture = try LinkFixture()
    let groups = (0..<3).map { index in
      index == 2
        ? "\"g2\": {}"
        : "\"g\(index)\": {\"uses\": [{\"group\": \"g\(index + 1)\"}]}"
    }.joined(separator: ",")
    let uses = Array(repeating: "{group: g0}", count: 8).joined(separator: ",")
    do {
      _ = try fixture.link(
        "version: 1\ngroups: {\(groups)}\nuses: [\(uses)]\n", limits: .init(steps: 50))
      Issue.record("expected total-work bound for repeated provenance")
    } catch LinkError.budget(let name) { #expect(name == "resolution/evaluation steps") }
  }
}
