import AgentsCore
import AgentsSkills
import Foundation
import NativeDocuments

public struct SkillGovernanceCheck: Codable, Equatable, Sendable {
  public let id: String
  public let status: DoctorCheckStatus
  public let agent: AgentID
  public let message: String
  public let path: String?
  public let relatedPath: String?
  public let collision: SkillPluginCollision?
}

public enum SkillPluginCollision: String, Codable, Sendable {
  case sameTarget, divergentTarget, basenameOverlap
}

public struct SkillListingBudget: Codable, Equatable, Sendable {
  public let agent: AgentID
  public let skills: Int
  public let utf8Bytes: Int
  public let advisoryThreshold: Int
  public let estimate: String
}

public struct SkillGovernanceReport: Codable, Equatable, Sendable {
  public let checks: [SkillGovernanceCheck]
  public let hostPlugins: [HostPluginStatus]
  public let skillBudgets: [SkillListingBudget]?
  public let recoveryPending: Bool
}

/// Read-only governance for a runtime root. No local or remote CLI is used as an authority.
public enum SkillGovernance {
  public static func inspect(
    scope: InstallScope = .project, agents: [AgentID]? = nil,
    environment: RuntimeEnvironment = .init(), pure: Bool = false
  ) throws -> SkillGovernanceReport {
    let store = StateStore(scope: scope, environment: environment)
    let ledger = try store.withReadLock(
      onPendingRecovery: { nil },
      {
        try Optional(store.readLedger())
      })
    guard let ledger else {
      return .init(checks: [], hostPlugins: [], skillBudgets: nil, recoveryPending: true)
    }
    let hostPlugins: [HostPluginStatus]
    do {
      hostPlugins = try HostPluginExecutor.inspect(
        scope: scope, agents: agents, environment: environment, includeUnmanaged: false, pure: pure)
    } catch CoreError.recoveryPending {
      return .init(checks: [], hostPlugins: [], skillBudgets: nil, recoveryPending: true)
    }

    var checks: [SkillGovernanceCheck] = []
    var budgets: [SkillListingBudget] = []
    let selected = Set(agents ?? AgentID.allCases)
    for status in hostPlugins where status.drift != .current {
      checks.append(
        check(
          "host-plugin-" + status.drift.rawValue, agent: status.agent,
          message: status.diagnostic ?? pluginDriftMessage(status),
          path: status.locations.first?.path))
    }
    if scope == .user {
      checks += try sharedUserSkills(ledger: ledger, selected: selected, environment: environment)
    }

    let includeInternal = environment.environment["INSTALL_INTERNAL_SKILLS"] == "1"
    let locations = HostPluginLocations(environment: environment)
    for agent in AgentID.allCases where selected.contains(agent) {
      let standalone = try standaloneSkills(
        agent: agent, environment: environment, includeInternal: includeInternal)
      let plugins: [PluginSkill]
      do {
        plugins = try pluginSkills(
          agent: agent, locations: locations, includeInternal: includeInternal)
      } catch {
        // The inventory provides no reliable effective enablement for this host.
        if !checks.contains(where: { $0.agent == agent && $0.id == "host-plugin-unverified" }) {
          checks.append(
            check(
              "host-plugin-unverified", agent: agent,
              message: "Host plugin inventory could not be read."))
        }
        continue
      }
      checks += collisions(agent: agent, standalone: standalone, plugins: plugins)
      if let estimate = budget(
        agent: agent, standalone: standalone, plugins: plugins, environment: environment)
      {
        budgets.append(estimate)
        if estimate.utf8Bytes > estimate.advisoryThreshold {
          checks.append(
            check(
              "skill-listing-budget", agent: agent,
              message:
                "\(agent.displayName) skill listing estimate is \(estimate.utf8Bytes) UTF-8 bytes, above the advisory threshold of \(estimate.advisoryThreshold)."
            ))
        }
      }
    }
    return .init(
      checks: checks, hostPlugins: hostPlugins, skillBudgets: budgets.isEmpty ? nil : budgets,
      recoveryPending: false)
  }

  private static func pluginDriftMessage(_ status: HostPluginStatus) -> String {
    let plugin = "Host plugin '\(status.name)'"
    switch status.drift {
    case .current: return "\(plugin) matches its declaration."
    case .missing: return "\(plugin) is not installed."
    case .enablement:
      return "\(plugin) should be \(status.desiredEnabled == true ? "enabled" : "disabled")."
    case .content: return "\(plugin) does not match its declared bundle."
    case .unsupported: return "\(plugin) is not supported in this scope."
    case .unverified: return "\(plugin) could not be verified."
    }
  }

  private static func check(
    _ id: String, agent: AgentID, message: String, path: String? = nil,
    relatedPath: String? = nil, collision: SkillPluginCollision? = nil
  ) -> SkillGovernanceCheck {
    .init(
      id: id, status: .warning, agent: agent, message: message, path: path,
      relatedPath: relatedPath, collision: collision)
  }

  private static func sharedUserSkills(
    ledger: ResolvedLedger, selected: Set<AgentID>, environment: RuntimeEnvironment
  ) throws -> [SkillGovernanceCheck] {
    guard !selected.isEmpty else { return [] }
    let shared = AgentRegistry.canonicalSkillsDirectory(scope: .user, environment: environment)
    let sharedPath = shared.standardizedFileURL.path
    let scanningAgents = Set(
      AgentID.allCases.filter { agent in
        AgentRegistry.nativeUserScanDirectories(for: agent, environment: environment)
          .contains { $0.standardizedFileURL.path == sharedPath }
      })
    let scanner = AgentID.allCases.first { selected.contains($0) && scanningAgents.contains($0) }
    let privateRoots = AgentID.allCases.map { agent in
      let root = AgentRegistry.userSkillsDirectory(for: agent, environment: environment)
      let physical = PathSafety.realPath(root.path).map { URL(fileURLWithPath: $0) }
      return (agent: agent, logical: root, physical: physical)
    }
    let managed = Dictionary(
      grouping: ledger.deployments.filter { $0.route == "agents/skill" }, by: \.target.path)
    return try HostPluginDocuments.directory(shared, includingHidden: true).compactMap { entry in
      let owner: (AgentID, URL)?
      if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: entry.path) {
        let lexical =
          (destination.hasPrefix("/")
          ? URL(fileURLWithPath: destination) : shared.appendingPathComponent(destination))
          .standardizedFileURL
        if let root = privateRoots.first(where: {
          PathSafety.isLexicallyContained(lexical, in: $0.logical)
        }) {
          owner = (root.agent, lexical)
        } else {
          let target =
            PathSafety.realPath(entry.path).map { URL(fileURLWithPath: $0) }
            ?? resolvingExistingPrefix(of: lexical)
          // File URL standardization can rewrite existing and missing paths differently.
          let components = target.pathComponents
          owner = privateRoots.first { root in
            root.physical.map { components.starts(with: $0.pathComponents) } ?? false
          }.map { ($0.agent, target) }
        }
      } else {
        var isDirectory: ObjCBool = false
        guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
          FileManager.default.fileExists(
            atPath: entry.appendingPathComponent("SKILL.md").path, isDirectory: &isDirectory),
          !isDirectory.boolValue
        else { return nil }
        owner = nil
      }

      let agent: AgentID
      if let (host, _) = owner, selected.contains(host) {
        agent = host
      } else if let scanner {
        let recipients = Set((managed[entry.lastPathComponent] ?? []).flatMap(\.recipients))
          .intersection(selected).intersection(scanningAgents)
        agent = owner == nil && recipients.count == 1 ? (recipients.first ?? scanner) : scanner
      } else {
        return nil
      }
      return check(
        "shared-user-skill", agent: agent,
        message:
          "Multiple hosts scan ~/.agents/skills/\(entry.lastPathComponent) and may load this skill. Remove the entry or move the skill to the intended host's private skills directory.",
        path: shared.appendingPathComponent(entry.lastPathComponent).path,
        relatedPath: owner?.1.path)
    }
  }

  private static func resolvingExistingPrefix(of url: URL) -> URL {
    var prefix = url
    var remaining: [String] = []
    while true {
      if let resolved = PathSafety.realPath(prefix.path) {
        return remaining.reversed().reduce(URL(fileURLWithPath: resolved)) {
          $0.appendingPathComponent($1)
        }
      }
      let parent = prefix.deletingLastPathComponent()
      guard parent.path != prefix.path else { return url }
      remaining.append(prefix.lastPathComponent)
      prefix = parent
    }
  }

  private struct LocatedSkill {
    let skill: Skill
    let physical: String
  }

  private struct PluginSkill {
    let content: LocatedSkill
    let namespace: String
    let root: URL
    let opaqueClaudeRoot: Bool

    func name(for agent: AgentID) -> String {
      if agent == .antigravity || agent == .claudeCode {
        return namespace + ":" + content.skill.name
      }
      return content.skill.name
    }
  }

  private static func standaloneSkills(
    agent: AgentID, environment: RuntimeEnvironment, includeInternal: Bool
  ) throws -> [LocatedSkill] {
    let project = AgentRegistry.projectScanDirectories(for: agent, environment: environment)
    let user = AgentRegistry.nativeUserScanDirectories(for: agent, environment: environment)
    let roots = agent == .claudeCode ? user + project : project + user
    var visited = Set<String>()
    var result: [LocatedSkill] = []
    for root in roots {
      for skill in try SkillOperations.governanceSkills(in: root, includeInternal: includeInternal)
      {
        guard let physical = PathSafety.realPath(skill.skillFile), visited.insert(physical).inserted
        else { continue }
        result.append(.init(skill: skill, physical: physical))
      }
    }
    return result
  }

  private static func pluginSkills(
    agent: AgentID, locations: HostPluginLocations, includeInternal: Bool
  ) throws -> [PluginSkill] {
    let inventory = try locations.inventory(
      agent: agent, scope: agent == .cursor ? .user : .project)
    var bundles: [(namespace: String, root: URL, opaqueClaude: Bool)] = []
    if agent == .claudeCode {
      let environment = locations.environment
      let roots =
        AgentRegistry.nativeUserScanDirectories(for: agent, environment: environment)
        + AgentRegistry.projectScanDirectories(for: agent, environment: environment)
      for root in roots {
        for bundle in try HostPluginDocuments.directory(root) {
          guard
            (try? bundle.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
              || FileManager.default.fileExists(
                atPath: bundle.appendingPathComponent(".claude-plugin").path)
          else { continue }
          guard
            let manifest = try HostPluginDocuments.read(
              bundle.appendingPathComponent(".claude-plugin/plugin.json"))
          else { continue }
          let name = try manifest.hostValue(["name"])?.hostString ?? bundle.lastPathComponent
          bundles.append((name, bundle, true))
        }
      }
    }
    for plugin in inventory.plugins.values.sorted(by: { $0.id < $1.id })
    where plugin.effective == true {
      if let location = plugin.claudeDirectoryBundle ?? plugin.locations.first {
        bundles.append((plugin.name, location, false))
      }
    }
    var seen = Set<String>()
    var result: [PluginSkill] = []
    for bundle in bundles {
      let manifest: NativeDocument?
      switch agent {
      case .claudeCode:
        manifest = try HostPluginDocuments.read(
          bundle.root.appendingPathComponent(".claude-plugin/plugin.json"))
      case .cursor:
        manifest = try HostPluginLocations.cursorManifest(at: bundle.root)
      default:
        manifest = nil
      }
      let value = try manifest?.hostValue(["skills"])
      let custom = try value?.hostString.map { [$0] } ?? HostPluginDocuments.strings(value)
      var skills =
        agent == .cursor && value != nil
        ? []
        : try SkillOperations.governanceSkills(
          in: bundle.root.appendingPathComponent("skills"), includeInternal: includeInternal)
      for path in custom {
        let root = try PathSafety.resolvedChild(base: bundle.root, subpath: path)
        if let skill = try SkillOperations.parseGovernanceSkill(
          at: root, includeInternal: includeInternal)
        {
          skills.append(skill)
        } else {
          skills += try SkillOperations.governanceSkills(in: root, includeInternal: includeInternal)
        }
      }
      for skill in skills {
        guard let physical = PathSafety.realPath(skill.skillFile),
          seen.insert(physical + "\0" + bundle.namespace).inserted
        else { continue }
        result.append(
          .init(
            content: .init(skill: skill, physical: physical), namespace: bundle.namespace,
            root: bundle.root, opaqueClaudeRoot: bundle.opaqueClaude))
      }
    }
    return result
  }

  private static func collisions(
    agent: AgentID, standalone: [LocatedSkill], plugins: [PluginSkill]
  ) -> [SkillGovernanceCheck] {
    let names = Dictionary(grouping: standalone, by: { $0.skill.name })
    var checks: [SkillGovernanceCheck] = []
    for plugin in plugins {
      let name = plugin.name(for: agent)
      let base = plugin.content.skill.name
      let exact = (names[name] ?? []).map { ($0, true) }
      let overlaps = agent == .antigravity ? (names[base] ?? []).map { ($0, false) } : []
      for (skill, matches) in exact + overlaps {
        if plugin.opaqueClaudeRoot,
          PathSafety.isContained(URL(fileURLWithPath: skill.skill.path), in: plugin.root)
        {
          continue
        }
        let collision: SkillPluginCollision =
          matches
          ? (skill.physical == plugin.content.physical ? .sameTarget : .divergentTarget)
          : .basenameOverlap
        let detail: String
        switch collision {
        case .sameTarget: detail = "register the same skill file twice"
        case .divergentTarget: detail = "register different skill files under the same name"
        case .basenameOverlap: detail = "share a basename with distinct Antigravity skill names"
        }
        checks.append(
          check(
            "plugin-skill-" + collision.rawValue, agent: agent,
            message: "Standalone skill '\(skill.skill.name)' and plugin skill '\(name)' \(detail).",
            path: skill.skill.skillFile, relatedPath: plugin.content.skill.skillFile,
            collision: collision))
      }
    }
    return checks
  }

  private static func budget(
    agent: AgentID, standalone: [LocatedSkill], plugins: [PluginSkill],
    environment: RuntimeEnvironment
  ) -> SkillListingBudget? {
    var names = Set<String>()
    var bytes = 0
    let listing =
      standalone.map { ($0.skill.name, $0.skill.description) }
      + plugins.map { ($0.name(for: agent), $0.content.skill.description) }
    for (name, description) in listing where names.insert(name).inserted {
      bytes += name.utf8.count + description.utf8.count
    }
    guard !names.isEmpty else { return nil }
    let override =
      agent == .claudeCode
      ? environment.environment["SLASH_COMMAND_TOOL_CHAR_BUDGET"].flatMap(Int.init) : nil
    let threshold = override.flatMap { $0 >= 0 ? $0 : nil } ?? 8_000
    return .init(
      agent: agent, skills: names.count, utf8Bytes: bytes, advisoryThreshold: threshold,
      estimate:
        "Estimated UTF-8 bytes of skill names and descriptions, excluding host built-ins and per-skill framing."
    )
  }
}
