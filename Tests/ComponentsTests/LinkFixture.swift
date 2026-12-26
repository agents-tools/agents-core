import Foundation
import KagomeCore
import KagomeManifest
import StateTestSupport
import Testing

@testable import Components

final class LinkFixture {
  let root: URL
  let project: URL
  let home: URL
  let fakeGit: FakeGitSourceBackend?
  var environment: RuntimeEnvironment {
    var environment = RuntimeEnvironment(
      projectDirectory: project, homeDirectory: home, environment: [:])
    environment.gitSourceOverride = fakeGit
    return environment
  }
  var store: StateStore { StateStore(scope: .project, environment: environment) }

  init(realGit: Bool = false) throws {
    fakeGit = realGit ? nil : FakeGitSourceBackend()
    root = try FixtureDirectory.path(prefix: "component-tests-")
    project = root.appendingPathComponent("project")
    home = root.appendingPathComponent("home")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
  }

  deinit {
    do { try FileManager.default.removeItem(at: root) } catch { Issue.record(error) }
  }

  func write(_ text: String, to path: String, base: URL? = nil) throws {
    let file = (base ?? root).appendingPathComponent(path)
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: file)
  }

  func manifest(_ expression: String, at directory: URL) throws {
    try write(Self.text(expression), to: "facet.yaml", base: directory)
  }

  static func text(_ expression: String) -> String {
    expression + "\n"
  }

  func document(_ expression: String) throws -> DeclarationDocument {
    try DeclarationDocument(
      bytes: Array(Self.text(expression).utf8), identity: DocumentIdentity("consumer/facet.yaml"))
  }

  func link(
    _ expression: String, preserving pins: [String: SourceRevision] = [:],
    directPins: [ComponentKey: SourceRevision] = [:], limits: LinkBudget.Limits = .init()
  ) throws -> LinkedComponents {
    try ComponentLinker.withLinkedComponents(
      document: document(expression), store: store,
      platform: .macOS, preserving: pins, directPins: directPins, budget: LinkBudget(limits: limits)
    ) { graph, _ in graph }
  }

  @discardableResult
  func git(_ directory: URL, _ arguments: [String]) throws -> String {
    try FixtureGit.run(directory, arguments)
  }

  func initialize(_ directory: URL) throws {
    if fakeGit == nil { try FixtureGit.initialize(directory) }
  }

  @discardableResult
  func commit(_ directory: URL, tag: String? = nil) throws -> String {
    if let fakeGit { return try fakeGit.commit(directory, tag: tag) }
    try initialize(directory)
    try git(directory, ["add", "."])
    try git(directory, ["-c", "commit.gpgsign=false", "commit", "-m", "fixture"])
    if let tag { try git(directory, ["tag", tag]) }
    return try git(directory, ["rev-parse", "HEAD"])
  }

  func head(_ directory: URL) throws -> String {
    if let fakeGit { return try fakeGit.head(directory) }
    return try git(directory, ["rev-parse", "HEAD"])
  }

  func tag(_ name: String, at directory: URL) throws {
    if let fakeGit {
      try fakeGit.tag(name, at: directory)
    } else {
      try git(directory, ["tag", name])
    }
  }

  func skill(_ name: String, at directory: URL, restrictions: String = "") throws {
    try write(
      "---\nname: \(name)\ndescription: Fixture skill\n\(restrictions)---\nBody\n",
      to: "skills/\(name)/SKILL.md", base: directory)
  }

  func instruction(_ name: String, at directory: URL, own: Bool = true, restrictions: String = "")
    throws
  {
    try write(
      "---\ndescription: Fixture section\n\(restrictions)---\n# \(name)\nBody\n",
      to: (own ? ".agents/instructions/" : "instructions/") + name + ".md", base: directory)
  }
}
