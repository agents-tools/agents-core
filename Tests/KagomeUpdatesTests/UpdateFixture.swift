import Foundation
import KagomeCore
import KagomeInstructions
import KagomeManifest
import KagomeSkills
import KagomeUpdates
import StateTestSupport
import Testing

final class UpdateFixture {
  let root: URL
  let repo: URL
  let environment: RuntimeEnvironment
  let store: StateStore
  let fakeGit: FakeGitSourceBackend?

  enum Source {
    case empty, local, git, realGit
  }

  init(
    scope: InstallScope = .project, source: Source = .git,
    sharingSourcesWith peer: FakeGitSourceBackend? = nil
  ) throws {
    fakeGit = source == .realGit ? nil : FakeGitSourceBackend(sharingSourcesWith: peer)
    root = try FixtureDirectory.path(prefix: "update-tests-")
    repo = root.appendingPathComponent("source")
    var environment = RuntimeEnvironment(
      projectDirectory: root, homeDirectory: root.appendingPathComponent("home"),
      environment: ["CLAUDE_CONFIG_DIR": root.appendingPathComponent("configured-claude").path])
    environment.gitSourceOverride = fakeGit
    self.environment = environment
    store = StateStore(scope: scope, environment: environment)
    do {
      for directory in [root, repo, environment.homeDirectory] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      }
      if source != .empty { try writeSource("old") }
      if source == .git || source == .realGit { try commit() }
    } catch {
      try? FileManager.default.removeItem(at: root)
      throw error
    }
  }

  deinit {
    do { try FileManager.default.removeItem(at: root) } catch { Issue.record(error) }
  }

  @discardableResult
  func git(_ args: [String]) throws -> String {
    try FixtureGit.initialize(repo)
    return try FixtureGit.run(repo, ["-c", "commit.gpgsign=false"] + args)
  }

  func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
  }

  func writeSource(_ text: String) throws {
    try write(
      "---\nname: demo\ndescription: fixture\n---\n\n\(text)\n",
      to: repo.appendingPathComponent("skills/demo/SKILL.md"))
    try write("#!/bin/sh\necho fixture\n", to: repo.appendingPathComponent("skills/demo/run.sh"))
    try write(
      "---\ndescription: Fixture instructions.\n---\n# Rules\n\n\(text)\n",
      to: repo.appendingPathComponent("instructions/rules.md"))
  }

  func commit() throws {
    if let fakeGit {
      try fakeGit.commit(repo)
    } else {
      try git(["add", "."])
      try git(["commit", "--allow-empty", "-m", "fixture"])
    }
  }

  func head(_ ref: String? = nil) throws -> String {
    if let fakeGit { return try fakeGit.head(repo, ref: ref) }
    return try git(["rev-parse", ref ?? "HEAD"])
  }

  func tag(_ name: String) throws {
    if let fakeGit {
      try fakeGit.tag(name, at: repo)
    } else {
      try git(["tag", name])
    }
  }

  func declare(mode: InstallMode = .copy, agents: [AgentID] = [.codex, .claudeCode]) throws {
    try store.save(
      declaration: Declaration(
        sources: ["fixture": SourceDeclaration(kind: .local, location: repo.path)],
        skills: ["fixture": SkillDeclaration(select: .all, agents: agents, mode: mode)],
        instructions: InstructionsDeclaration(
          agents: agents, sections: ["fixture:rules"],
          chatgpt: ["weekly": PromptDeclaration(sections: ["fixture:rules"])])),
      ledger: ResolvedLedger())
  }

  func install(mode: InstallMode = .copy, agents: [AgentID] = [.codex, .claudeCode]) throws {
    try declare(mode: mode, agents: agents)
    _ = try apply()
  }

  func advance() throws {
    try writeSource("new")
    try commit()
  }

  func target(_ agent: AgentID = .codex) -> URL {
    AgentRegistry.installSkillsDirectory(for: agent, scope: store.scope, environment: environment)
      .appendingPathComponent("demo")
  }

  func instruction(_ agent: AgentID = .codex) -> URL {
    InstructionLocations.file(for: agent, scope: store.scope, environment: environment)!
  }

  func apply() throws -> UpdateApplyResult {
    try UpdateOperations.withPreparedUpdate(scope: store.scope, environment: environment) {
      try $0.apply()
    }
  }

  func preview() throws -> CombinedUpdateReport {
    try UpdateOperations.preview(scope: store.scope, environment: environment)
  }

  func bytes(_ url: URL) throws -> Data { try Data(contentsOf: url) }

  func snapshot() throws -> [String: Data] {
    let files =
      [store.declarationURL, store.resolvedURL]
      + AgentRegistry.skillAgents.map { target($0).appendingPathComponent("SKILL.md") }
      + AgentID.allCases.compactMap {
        InstructionLocations.file(for: $0, scope: store.scope, environment: environment)
      }
    return Dictionary(
      files.compactMap { url in
        (try? bytes(url)).map { (url.path, $0) }
      }, uniquingKeysWith: { first, _ in first })
  }
}
