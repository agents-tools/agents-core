import Foundation
import KagomeCore

public enum HostPluginDrift: String, Codable, Sendable {
  case current, missing, enablement, content, unsupported, unverified
}

public enum HostPluginOutcome: String, Codable, Sendable {
  case installed, updated, enabled, disabled, uninstalled, unchanged, unsupported, cliUnavailable,
    authRequired,
    timeout,
    failed

  public var isSuccess: Bool {
    switch self {
    case .installed, .updated, .enabled, .disabled, .uninstalled, .unchanged: true
    case .unsupported, .cliUnavailable, .authRequired, .timeout, .failed: false
    }
  }
}

public struct HostPluginStatus: Codable, Equatable, Sendable {
  public let agent: AgentID
  public let scope: InstallScope
  public let claudeScope: ClaudePluginScope?
  public let name: String
  public let pluginId: String?
  public let desiredEnabled: Bool?
  public let installed: Bool?
  public let explicitEnabled: Bool?
  public let effectiveEnabled: Bool?
  public let locations: [URL]
  public let drift: HostPluginDrift
  public let diagnostic: String?
}

public struct HostPluginConfigurationChange: Codable, Equatable, Sendable {
  public let file: URL
  public let key: [String]
  public let before: HostPluginConfigurationValue?
  public let after: HostPluginConfigurationValue
}

/// The value or operation for one plugin-owned setting in a sync plan.
public enum HostPluginConfigurationValue: Codable, Equatable, Sendable {
  case boolean(Bool)
  case string(String)
  case remove
  case strings([String])
  case appendPath(String)
}

public struct HostPluginFileChange: Codable, Equatable, Sendable {
  public enum Action: String, Codable, Equatable, Sendable {
    case copy, remove
  }

  public let action: Action
  public let source: URL?
  public let destination: URL

  public init(action: Action, source: URL? = nil, destination: URL) {
    self.action = action
    self.source = source
    self.destination = destination
  }
}

public struct HostPluginPreview: Codable, Equatable, Sendable {
  public let status: HostPluginStatus
  /// Each array starts with the executable, followed by its arguments.
  public let commands: [[String]]
  public let configurationChanges: [HostPluginConfigurationChange]
  public let fileChanges: [HostPluginFileChange]

  public init(
    status: HostPluginStatus, commands: [[String]],
    configurationChanges: [HostPluginConfigurationChange], fileChanges: [HostPluginFileChange] = []
  ) {
    self.status = status
    self.commands = commands
    self.configurationChanges = configurationChanges
    self.fileChanges = fileChanges
  }

  private enum CodingKeys: String, CodingKey {
    case status, commands, configurationChanges, fileChanges
  }

  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      status: try values.decode(HostPluginStatus.self, forKey: .status),
      commands: try values.decode([[String]].self, forKey: .commands),
      configurationChanges: try values.decode(
        [HostPluginConfigurationChange].self, forKey: .configurationChanges),
      fileChanges: try values.decodeIfPresent([HostPluginFileChange].self, forKey: .fileChanges)
        ?? [])
  }
}

public struct HostPluginSyncResult: Codable, Equatable, Sendable {
  public let preview: HostPluginPreview
  public let status: HostPluginStatus
  /// Nil for a dry run.
  public let outcome: HostPluginOutcome?
  public let commandsRun: [[String]]
  public let diagnostic: String?
}

public enum HostPluginCommandResult: Equatable, Sendable {
  case success, cliUnavailable, authRequired, timeout, failed
}

public protocol HostPluginCommandRunner: Sendable {
  func run(argv: [String], environment: RuntimeEnvironment) async -> HostPluginCommandResult
}

public enum HostPluginDeclarationAction: String, Codable, Equatable, Sendable {
  case added, updated, removed, unchanged
}

public enum HostPluginRemoveCleanup: String, Codable, Equatable, Sendable {
  case unmanage, disable, uninstall
}

public struct HostPluginAddRequest: Equatable, Sendable {
  public var selector: HostPluginSelector
  public var agents: [AgentID]
  public var name: String?
  public var enabled: Bool
  public var claudeScope: ClaudePluginScope?
  public var sync: Bool
  public var apply: Bool

  public init(
    selector: HostPluginSelector, agents: [AgentID], name: String? = nil, enabled: Bool = true,
    claudeScope: ClaudePluginScope? = nil, sync: Bool = true, apply: Bool = true
  ) {
    self.selector = selector
    self.agents = agents
    self.name = name
    self.enabled = enabled
    self.claudeScope = claudeScope
    self.sync = sync
    self.apply = apply
  }
}

public struct HostPluginAddResult: Equatable, Sendable {
  public internal(set) var editedPath: URL?
  public let declaration: HostPluginSpec
  public let declarationAction: HostPluginDeclarationAction
  public let applied: Bool
  public let synced: Bool
  public let expectedTargetCount: Int
  public let syncResults: [HostPluginSyncResult]
  public let diagnostic: String?

  public init(
    declaration: HostPluginSpec, declarationAction: HostPluginDeclarationAction,
    applied: Bool, synced: Bool, expectedTargetCount: Int, syncResults: [HostPluginSyncResult],
    diagnostic: String?
  ) {
    self.declaration = declaration
    self.declarationAction = declarationAction
    self.applied = applied
    self.synced = synced
    self.expectedTargetCount = expectedTargetCount
    self.syncResults = syncResults
    self.diagnostic = diagnostic
  }

  public var ok: Bool {
    guard applied else { return true }
    return diagnostic == nil
      && (!synced
        || (syncResults.count == expectedTargetCount
          && syncResults.allSatisfy { $0.outcome?.isSuccess == true }))
  }
}

public struct HostPluginRemoveRequest: Equatable, Sendable {
  public var target: String
  public var agents: [AgentID]?
  public var cleanup: HostPluginRemoveCleanup
  public var apply: Bool

  public init(
    target: String, agents: [AgentID]? = nil, cleanup: HostPluginRemoveCleanup = .unmanage,
    apply: Bool = true
  ) {
    self.target = target
    self.agents = agents
    self.cleanup = cleanup
    self.apply = apply
  }
}

public struct HostPluginRemoveResult: Equatable, Sendable {
  public internal(set) var editedPath: URL?
  public let declaration: HostPluginSpec
  public let removedAgents: [AgentID]
  public let remainingDeclaration: HostPluginSpec?
  public let declarationAction: HostPluginDeclarationAction
  public let cleanup: HostPluginRemoveCleanup
  public let applied: Bool
  public let expectedTargetCount: Int
  public let hostResults: [HostPluginSyncResult]
  public let diagnostic: String?

  public init(
    declaration: HostPluginSpec, removedAgents: [AgentID],
    remainingDeclaration: HostPluginSpec?, declarationAction: HostPluginDeclarationAction,
    cleanup: HostPluginRemoveCleanup, applied: Bool, expectedTargetCount: Int,
    hostResults: [HostPluginSyncResult], diagnostic: String?
  ) {
    self.declaration = declaration
    self.removedAgents = removedAgents
    self.remainingDeclaration = remainingDeclaration
    self.declarationAction = declarationAction
    self.cleanup = cleanup
    self.applied = applied
    self.expectedTargetCount = expectedTargetCount
    self.hostResults = hostResults
    self.diagnostic = diagnostic
  }

  public var ok: Bool {
    guard diagnostic == nil else { return false }
    if !applied {
      return hostResults.allSatisfy {
        $0.status.drift != .unsupported && $0.status.drift != .unverified
      }
    }
    return declarationAction != .unchanged && hostResults.count == expectedTargetCount
      && hostResults.allSatisfy { $0.outcome?.isSuccess == true }
  }
}
