import AgentsCore
import AgentsManifest
import Components
import Foundation

/// A scope operation and the write permissions granted by its caller.
public enum ExecutionIntent: Sendable {
  case update(ExecutionSelection = .init(), options: UpdateOptions = .init())
  case restore(ExecutionFilter = .init(), offline: Bool = false, options: UpdateOptions = .init())
  case edit(DeclarationEditIntent, options: UpdateOptions = .init())
  case remove(ExecutionSelection, options: UpdateOptions = .init())
  case marketplace(MarketplaceIntent, options: UpdateOptions = .init())

  public var options: UpdateOptions {
    get {
      switch self {
      case .update(_, let value), .restore(_, _, let value), .edit(_, let value),
        .remove(_, let value), .marketplace(_, let value):
        value
      }
    }
    set {
      switch self {
      case .update(let selection, _): self = .update(selection, options: newValue)
      case .restore(let filter, let offline, _):
        self = .restore(filter, offline: offline, options: newValue)
      case .edit(let edit, _): self = .edit(edit, options: newValue)
      case .remove(let selection, _): self = .remove(selection, options: newValue)
      case .marketplace(let action, _): self = .marketplace(action, options: newValue)
      }
    }
  }

  public var selections: [ComponentSelection] {
    switch self {
    case .update(let selection, _), .remove(let selection, _): selection.selections
    default: []
    }
  }

  var filter: ExecutionFilter {
    switch self {
    case .update(let selection, _), .remove(let selection, _): selection.filter
    case .restore(let filter, _, _): filter
    case .edit(let edit, _): edit.filter
    case .marketplace: .init()
    }
  }

  var hostRemovals: [HostPluginRemoval] {
    if case .edit(let edit, _) = self { return edit.hostRemovals }
    return []
  }

  var discovery: ComponentDiscovery? {
    if case .edit(let edit, _) = self, case .discovery(let value) = edit.payload { return value }
    if case .discovery(let value) = marketplace?.packageChange?.input { return value }
    return nil
  }

  var marketplace: MarketplaceIntent.Action? {
    guard case .marketplace(let intent, _) = self else { return nil }
    return intent.action
  }

  var bundleInstallation: BundleInstallation? {
    if case .edit(let edit, _) = self, case .bundle(let bundle) = edit.payload { return bundle }
    if case .graph(_, let bundle, _) = marketplace { return bundle }
    if case .bundle(let bundle) = marketplace?.packageChange?.input { return bundle }
    return nil
  }

  var deployPendingMarketplace: Bool {
    if case .deployPending = marketplace { return true }
    return false
  }

  var restoring: Bool {
    if case .restore = self { return true }
    return deployPendingMarketplace
  }

  var restoresOffline: Bool {
    if options.offlineHostSync { return true }
    if case .restore(_, let offline, _) = self { return offline }
    return deployPendingMarketplace
  }

  enum Operation: String {
    case update, restore, edit, remove
    case deployPending = "marketplace-frozen-deploy"
  }

  var operation: Operation {
    switch self {
    case .update: .update
    case .restore: .restore
    case .edit: .edit
    case .remove: .remove
    case .marketplace(let intent, _):
      switch intent.action {
      case .deployPending: .deployPending
      case .package(let change): if case .existing = change.input { .update } else { .edit }
      case .graph: .update
      }
    }
  }
}

public struct UpdateOptions: Sendable {
  public var pure: Bool
  var offlineHostSync = false
  public var replace: Bool
  public var changingAccess: Bool
  /// By default only full updates and restores prune obsolete deployments.
  public var pruneObsolete: Bool?

  public init(
    replace: Bool = false, changingAccess: Bool = false, pruneObsolete: Bool? = nil,
    pure: Bool = false
  ) {
    self.pure = pure
    self.replace = replace
    self.changingAccess = changingAccess
    self.pruneObsolete = pruneObsolete
  }
}

public struct ExecutionFilter: Sendable {
  var hostPluginsOnly = false
  var hostTargets: Set<HostPluginIdentity>?
  var excludedHosts: Set<HostPluginIdentity> = []
  var hostTargetIDs: Set<String> = []

  static func hostPlugins(names: [String], agents: [AgentID]?, targetIDs: Set<String> = []) -> Self
  {
    var filter = Self(kinds: [.plugin], names: names, agents: agents)
    filter.hostPluginsOnly = true
    filter.hostTargetIDs = targetIDs
    return filter
  }

  public let kinds: Set<DeclaredComponentKind>?
  public let names: [String]
  /// Removal subtracts these recipients for skills and native components and replaces them for instructions.
  public let agents: [AgentID]?

  public init(
    kinds: Set<DeclaredComponentKind>? = nil, names: [String] = [], agents: [AgentID]? = nil
  ) {
    self.kinds = kinds
    self.names = names
    self.agents = agents
  }
}

/// Only updates and removals accept generation-bound component selections.
public struct ExecutionSelection: Sendable {
  public let filter: ExecutionFilter
  public let selections: [ComponentSelection]

  init(filter: ExecutionFilter) {
    self.filter = filter
    selections = []
  }

  public init(
    kinds: Set<DeclaredComponentKind>? = nil, names: [String] = [], agents: [AgentID]? = nil
  ) {
    filter = .init(kinds: kinds, names: names, agents: agents)
    selections = []
  }

  public init(
    selections: [ComponentSelection], kinds: Set<DeclaredComponentKind>? = nil,
    agents: [AgentID]? = nil
  ) {
    filter = .init(kinds: kinds, agents: agents)
    self.selections = selections
  }
}

/// An edit owns its input and any evidence required to publish it.
public struct DeclarationEditIntent: Sendable {
  enum Payload: Sendable {
    case edits([ManifestEdit], digest: String?)
    case yaml([UInt8], digest: String)
    case declaration(Declaration, digest: String?)
    case discovery(ComponentDiscovery)
    case automaticSkill(Declaration, digest: String, source: String, name: String)
    case instructions(Declaration, digest: String, InstructionAddition)
    case bundle(BundleInstallation)
  }

  let payload: Payload
  let filter: ExecutionFilter
  var hostRemovals: [HostPluginRemoval] = []

  public static func edits(
    _ edits: [ManifestEdit], expectedDeclarationDigest: String? = nil,
    filter: ExecutionFilter = .init()
  ) -> Self {
    .init(payload: .edits(edits, digest: expectedDeclarationDigest), filter: filter)
  }

  /// Preserves the exact UTF-8 bytes. Use "absent" for a new declaration.
  public static func yaml(
    _ bytes: Data, expectedDeclarationDigest: String,
    filter: ExecutionFilter = .init()
  ) -> Self {
    .init(
      payload: .yaml(
        Array(bytes.prefix(ManifestLimits.Input.bytes + 1)), digest: expectedDeclarationDigest),
      filter: filter)
  }

  public static func declaration(
    _ declaration: Declaration, expectedDeclarationDigest: String? = nil,
    filter: ExecutionFilter = .init()
  ) -> Self {
    .init(payload: .declaration(declaration, digest: expectedDeclarationDigest), filter: filter)
  }
}

/// Created by marketplace operations after resolving or verifying a package.
public struct MarketplaceIntent: Sendable {
  enum Action: Sendable {
    case package(MarketplaceChange)
    case graph(
      MarketplaceGraphChange, installation: BundleInstallation, frozenProducers: [String: URL])
    case deployPending

    var graphChange: MarketplaceGraphChange? {
      if case .graph(let change, _, _) = self { return change }
      return nil
    }

    var packageChange: MarketplaceChange? {
      if case .package(let change) = self { return change }
      return nil
    }
  }
  let action: Action
}

/// Logical identities are resolved under the scope lock, never supplied by a caller.
struct ResolvedSelection {
  var kinds: Set<DeclaredComponentKind>?
  var names: [String]
  let agents: [AgentID]?
  let hostAgents: Set<AgentID>?
  var selectedIdentities: Set<String>?

  init(_ intent: ExecutionIntent) {
    let filter = intent.filter
    kinds = filter.kinds
    names = filter.names
    agents = filter.agents
    hostAgents = filter.hostPluginsOnly ? Set(filter.agents ?? AgentID.allCases) : nil
    selectedIdentities = intent.discovery?.addition?.selectedIdentities
  }

  var isFiltered: Bool {
    kinds != nil || !names.isEmpty || selectedIdentities != nil || agents != nil
  }

  func shouldPrune(_ intent: ExecutionIntent) -> Bool {
    if let prune = intent.options.pruneObsolete { return prune }
    switch intent.operation {
    case .update, .restore: return !isFiltered && intent.selections.isEmpty
    case .edit, .remove, .deployPending: return false
    }
  }
}
