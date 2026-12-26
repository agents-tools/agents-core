import Foundation

/// Registered agent instruction destinations shared by lifecycle planning and journal validation.
package enum InstructionLocations {
  package enum Rule: String, CaseIterable {
    case antigravity = "agents/antigravity-rule"
    case cursor = "agents/cursor-rule"

    package var agent: AgentID { self == .antigravity ? .antigravity : .cursor }
    private var fileExtension: String { self == .antigravity ? "md" : "mdc" }

    package func root(in scope: InstallScope) -> String {
      "instructions-" + agent.rawValue + (scope == .project ? "-project" : "")
    }

    package init?(root: String, scope: InstallScope) {
      guard let rule = Self.allCases.first(where: { $0.root(in: scope) == root }) else {
        return nil
      }
      self = rule
    }

    func authority(_ environment: RuntimeEnvironment, scope: InstallScope) -> NativeRootAuthority {
      switch (self, scope) {
      case (.antigravity, .project):
        .init(loader: environment.projectDirectory, descendants: [".agents", "rules"])
      case (.antigravity, .user):
        .init(loader: environment.homeDirectory, descendants: [".gemini", "config", "rules"])
      case (.cursor, _):
        // Cursor traverses ancestors, so the home rule directory serves projects under HOME.
        // Changes to those rules take effect in a new or reloaded Cursor session.
        .init(
          loader: scope == .project ? environment.projectDirectory : environment.homeDirectory,
          descendants: [".cursor", "rules"])
      }
    }

    package func isLeaf(_ name: String, legacy: Bool = false) -> Bool {
      if legacy, self != .antigravity { return false }
      let pattern =
        legacy
        ? #"^memex-[a-z0-9][a-z0-9_-]{0,159}\.md\z"#
        : #"^agents-[a-z0-9_-]{1,60}-[a-f0-9]{64}\."# + fileExtension + #"\z"#
      return name.range(of: pattern, options: .regularExpression) != nil
    }

    package func generatedLeaf(source: String, path: String) throws -> String {
      let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
      let stem = String(
        name.lowercased().utf8.map {
          (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
            ? Character(UnicodeScalar($0)) : "-"
        }.prefix(60))
      let digest = try ResolvedLedgerCodec.digest([source, path])
      return "agents-\(stem)-\(digest.dropFirst(7)).\(fileExtension)"
    }

    func admits(_ name: String, scope: InstallScope) -> Bool {
      isLeaf(name) || (self == .antigravity && scope == .user && isLeaf(name, legacy: true))
    }

    package func file(_ leaf: String, store: StateStore, legacy: Bool = false) throws -> URL {
      guard isLeaf(leaf, legacy: legacy), !legacy || (self == .antigravity && store.scope == .user)
      else { throw CoreError.unsafePath("unregistered \(agent.displayName) rule: \(leaf)") }
      return try authority(store.environment, scope: store.scope).physicalDirectory()
        .appendingPathComponent(leaf)
    }
  }

  package static func isInstructionFormat(_ format: String) -> Bool {
    format == "agents/instructions" || format == "agents/claude-import"
      || Rule(rawValue: format) != nil
  }

  package static let projectPaths = [
    "AGENTS.md", "GEMINI.md", "CLAUDE.md", ".claude/CLAUDE.md", "CLAUDE.local.md",
  ]

  /// Whether a project-relative path is a root instruction file, or a generated `AGENTS.md` or
  /// `GEMINI.md` in a project directory outside any `.git` and `.agents/.facet`.
  package static func isProjectTarget(_ relative: String) -> Bool {
    if projectPaths.contains(relative) { return true }
    let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count >= 2, let name = parts.last, ["AGENTS.md", "GEMINI.md"].contains(name)
    else { return false }
    let directories = parts.dropLast()
    return directories.allSatisfy {
      !$0.isEmpty && $0 != "." && $0 != ".." && $0 != ".git" && !$0.contains("\\")
        && !$0.contains("\0")
    } && !directories.starts(with: [".agents", ".facet"])
  }

  package static func file(
    for agent: AgentID, scope: InstallScope, environment: RuntimeEnvironment
  ) -> URL? {
    guard agent != .antigravity, agent != .cursor || scope == .project else { return nil }
    if scope == .project {
      return environment.projectDirectory.appendingPathComponent(
        agent == .geminiCLI ? "GEMINI.md" : "AGENTS.md")
    }
    let directory = AgentRegistry.userSkillsDirectory(for: agent, environment: environment)
      .deletingLastPathComponent()
    let name = agent == .claudeCode ? "CLAUDE.md" : agent == .geminiCLI ? "GEMINI.md" : "AGENTS.md"
    return directory.appendingPathComponent(name)
  }

  package static func physical(_ file: URL) -> URL {
    file.deletingLastPathComponent().resolvingSymlinksInPath()
      .appendingPathComponent(file.lastPathComponent).standardizedFileURL
  }

  package static func key(for file: URL, store: StateStore) -> String {
    let base =
      (store.scope == .project
      ? store.environment.projectDirectory : store.environment.homeDirectory)
      .resolvingSymlinksInPath()
    if PathSafety.isContained(file, in: base) {
      return (store.scope == .user ? "~/" : "") + PathSafety.relativePath(file.path, to: base.path)
    }
    return file.path
  }

  package static func file(for key: String, store: StateStore) throws -> URL {
    let name = (key as NSString).lastPathComponent
    for rule in Rule.allCases where rule.isLeaf(name) {
      let directory = try rule.authority(store.environment, scope: store.scope)
        .plannedPhysicalDirectory
      if key == self.key(for: directory.appendingPathComponent(name), store: store) {
        return try rule.file(name, store: store)
      }
    }
    let file: URL
    if key.hasPrefix("/") {
      guard store.scope == .user else { throw CoreError.unsafePath("absolute project target") }
      file = URL(fileURLWithPath: key)
    } else if key.hasPrefix("~/"), store.scope == .user {
      file = try PathSafety.resolvedChild(
        base: store.environment.homeDirectory.resolvingSymlinksInPath(),
        subpath: String(key.dropFirst(2)))
    } else if store.scope == .project {
      file = try PathSafety.resolvedChild(
        base: store.environment.projectDirectory.resolvingSymlinksInPath(), subpath: key)
    } else {
      throw CoreError.unsafePath("user instruction target must be home-relative or absolute")
    }
    let allowed: [URL]
    if store.scope == .project {
      guard isProjectTarget(key) else {
        throw CoreError.unsafePath("unregistered instruction target: \(key)")
      }
      allowed = [store.environment.projectDirectory.appendingPathComponent(key)]
    } else {
      allowed = AgentID.allCases.compactMap {
        self.file(for: $0, scope: .user, environment: store.environment)
      }
    }
    guard allowed.map(physical).contains(file.standardizedFileURL) else {
      throw CoreError.unsafePath("unregistered instruction target: \(key)")
    }
    return file.standardizedFileURL
  }
}

extension InstructionLocations {
  package static func clientFiles(
    for agent: AgentID, scope: InstallScope, environment: RuntimeEnvironment
  ) -> [(String, URL)] {
    var result =
      file(for: agent, scope: scope, environment: environment).map {
        [("instructions.fixed", $0)]
      } ?? []
    if let rule = Rule.allCases.first(where: { $0.agent == agent }) {
      result.append(
        ("instructions.rules", rule.authority(environment, scope: scope).logicalDirectory))
    }
    if agent == .claudeCode && scope == .project {
      result += projectPaths.filter { $0.contains("CLAUDE") }.map {
        ("instructions." + $0, environment.projectDirectory.appendingPathComponent($0))
      }
    }
    return result
  }
}
