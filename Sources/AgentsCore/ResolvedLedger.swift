import Foundation

/// Version 1 of the scope's single resolved file. Arrays preserve contribution and render order.
public struct ResolvedLedger: Codable, Equatable, Sendable {
  public var version = 1
  public var sources: [String: LedgerSource] = [:]
  public var sourceUses: [LedgerSourceUse] = []
  public var components: [String: LedgerComponent] = [:]
  public var occurrences: [LedgerOccurrence] = []
  public var groups: [LedgerGroup] = []
  public var resources: [String: LedgerResource] = [:]
  public var deployments: [LedgerDeployment] = []
  public var lowerings: [LockedLowering] = []
  /// Local regional evidence; nil grants no occurrence or container creation rights.
  package var nativeAuthorities: [LedgerNativeAuthority]?
  /// Digest-keyed non-secret bytes. These are authoritative; materializations are disposable.
  public var contentObjects: [String: Data] = [:]
  /// Nil represents a scope without installed marketplace packages.
  public var marketplacePackages: [MarketplacePin]?
  /// Exact releases and contributions for roots authored with marketplace requirements.
  public var marketplaceGraph: MarketplaceGraph?
  package var pendingDeployment: MarketplacePendingDeploymentRecord?

  /// A reviewed resolution awaiting explicit deployment. The ledger otherwise records deployed state.
  public var pendingMarketplaceDeployment: MarketplacePendingDeployment? { pendingDeployment?.info }

  private enum CodingKeys: String, CodingKey {
    case version, sources, sourceUses, components, occurrences, groups, resources, deployments
    case lowerings, nativeAuthorities, contentObjects, marketplacePackages, marketplaceGraph
    case pendingDeployment = "pendingMarketplaceDeployment"
  }

  public init() {}
}

public struct MarketplacePendingDeployment: Codable, Equatable, Sendable {
  public let digest: String
  /// Nil when the resolution removes the last marketplace root.
  public let graph: MarketplaceGraph?
}

package struct MarketplacePendingDeploymentRecord: Codable, Equatable, Sendable {
  private indirect enum Snapshot: Equatable, Sendable {
    case ledger(ResolvedLedger)
  }

  private let snapshot: Snapshot
  private let sharedObjects: [String]
  private let deployedDigest: String
  package let digest: String
  package let declarationDigest: String

  package var info: MarketplacePendingDeployment {
    .init(digest: digest, graph: storedLedger.marketplaceGraph)
  }

  var storedLedger: ResolvedLedger {
    switch snapshot {
    case .ledger(let ledger): ledger
    }
  }

  package init(
    ledger: ResolvedLedger, deployed: ResolvedLedger, declarationDigest: String
  ) throws {
    var stored = ledger
    sharedObjects = ledger.contentObjects.keys.filter { deployed.contentObjects[$0] != nil }
      .sorted()
    for id in sharedObjects { stored.contentObjects.removeValue(forKey: id) }
    snapshot = .ledger(stored)
    deployedDigest = try Self.digest(of: deployed)
    digest = try ResolvedLedgerCodec.digest(ledger)
    self.declarationDigest = declarationDigest
  }

  private enum CodingKeys: String, CodingKey {
    case ledger, sharedObjects, deployedDigest, digest, declarationDigest
  }

  package init(from decoder: any Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    snapshot = .ledger(try fields.decode(ResolvedLedger.self, forKey: .ledger))
    sharedObjects = try fields.decode([String].self, forKey: .sharedObjects)
    deployedDigest = try fields.decode(String.self, forKey: .deployedDigest)
    digest = try fields.decode(String.self, forKey: .digest)
    declarationDigest = try fields.decode(String.self, forKey: .declarationDigest)
  }

  package func encode(to encoder: any Encoder) throws {
    var fields = encoder.container(keyedBy: CodingKeys.self)
    try fields.encode(storedLedger, forKey: .ledger)
    try fields.encode(sharedObjects, forKey: .sharedObjects)
    try fields.encode(deployedDigest, forKey: .deployedDigest)
    try fields.encode(digest, forKey: .digest)
    try fields.encode(declarationDigest, forKey: .declarationDigest)
  }

  package func desired(in deployed: ResolvedLedger) throws -> ResolvedLedger {
    var ledger = storedLedger
    for id in sharedObjects {
      guard ledger.contentObjects[id] == nil, let bytes = deployed.contentObjects[id] else {
        throw CoreError.invalidState("invalid shared object in pending marketplace deployment")
      }
      ledger.contentObjects[id] = bytes
    }
    return ledger
  }

  func validate(in deployed: ResolvedLedger) throws {
    let ledger = try desired(in: deployed)
    guard ledger.pendingDeployment == nil, ledger.nativeAuthorities == nil,
      try deployedDigest == Self.digest(of: deployed),
      try ResolvedLedgerCodec.digest(ledger) == digest
    else { throw CoreError.invalidState("invalid pending marketplace deployment") }
    try StateValidation.digest(declarationDigest)
    try ledger.validate()
  }

  private static func digest(of deployed: ResolvedLedger) throws -> String {
    var deployed = deployed
    deployed.pendingDeployment = nil
    return try ResolvedLedgerCodec.digest(deployed)
  }
}

public struct LedgerSource: Codable, Equatable, Sendable {
  public var kind: SourceKind
  public var transport: String?
  public var location: LedgerLocation?
  public var revision: String
  public var version: String?
  public var container: String?
  public var namespace: String?
  public var archive: SourceArchiveEvidence?
  /// Sources recorded by the content-addressed producer for an imported bundle member.
  public var bundleSources: [PortableSourceEvidence]?
  package var bundlePackageName: String?

  public init(
    kind: SourceKind, transport: String? = nil, location: LedgerLocation? = nil, revision: String,
    version: String? = nil, container: String? = nil, namespace: String? = nil,
    bundleSources: [PortableSourceEvidence]? = nil, archive: SourceArchiveEvidence? = nil
  ) {
    self.kind = kind
    self.transport = transport
    self.location = location
    self.revision = revision
    self.version = version
    self.container = container
    self.namespace = namespace
    self.archive = archive
    self.bundleSources = bundleSources
    bundlePackageName = nil
  }
}

public struct LedgerSourceUse: Codable, Equatable, Sendable {
  public var source: String
  public var root: String
  public var requirement: SourceRequirement?
  package var organizationRequirements: [SourceRequirement]?

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.source == rhs.source && lhs.root == rhs.root
      && ledgerRequirementsEqual(lhs.requirement, rhs.requirement)
      && lhs.organizationRequirements == rhs.organizationRequirements
  }

  public init(source: String, root: String, requirement: SourceRequirement? = nil) {
    self.source = source
    self.root = root
    self.requirement = requirement
    organizationRequirements = nil
  }

  package init(
    source: String, root: String, requirement: SourceRequirement?,
    organizationRequirements: [SourceRequirement]?
  ) {
    self.init(source: source, root: root, requirement: requirement)
    self.organizationRequirements = organizationRequirements
  }
}

/// Physical URLs are supplied by the caller. Absolute authored locations retain their meaning.
public struct LedgerLocation: Codable, Equatable, Hashable, Sendable {
  public enum Kind: String, Codable, Sendable { case registered, authoringRelative, absolute }
  public var kind: Kind
  public var root: String?
  public var path: String

  /// Compares authored coordinates while preserving the filesystem meaning of links and "..".
  package func authoredPath(roots: [String: URL]) throws -> String {
    let spelling = Self.authoredSpelling(path)
    try Self(kind: kind, root: root, path: spelling).validate()
    if kind == .absolute { return spelling }
    guard let root, let directory = roots[root] else {
      throw CoreError.invalidState("missing registered ledger root")
    }
    return Self.authoredSpelling(directory.path + "/" + spelling)
  }

  package func appendingAuthoredPath(_ relative: String) -> Self {
    guard relative != "." else { return self }
    return .init(kind: kind, root: root, path: Self.authoredSpelling(path + "/" + relative))
  }

  private static func authoredSpelling(_ path: String) -> String {
    let parts = path.utf8.split(separator: 47).filter { !$0.elementsEqual(".".utf8) }
    let spelling = parts.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "/")
    if path.utf8.first == 47 { return "/" + spelling }
    return spelling.isEmpty ? "." : spelling
  }

  package func resolve(roots: [String: URL]) throws -> URL {
    try validate()
    if kind == .absolute { return URL(fileURLWithPath: path) }
    guard let root, let directory = roots[root] else {
      throw CoreError.invalidState("missing registered ledger root")
    }
    if kind == .authoringRelative {
      return directory.appendingPathComponent(path).standardizedFileURL
    }
    return try PathSafety.resolvedChild(base: directory, subpath: path)
  }

  package func validate() throws {
    switch kind {
    case .absolute:
      guard root == nil, path.hasPrefix("/"), !path.contains("\0"), !path.contains("\\") else {
        throw CoreError.invalidState("invalid absolute ledger location")
      }
    case .authoringRelative:
      guard let root, !root.isEmpty, !path.isEmpty, !path.hasPrefix("/"),
        !path.hasPrefix("~"), !path.contains("\0"), !path.contains("\\"),
        path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty })
      else {
        throw CoreError.invalidState("invalid authoring-relative location")
      }
    case .registered:
      guard let root, !root.isEmpty else { throw CoreError.invalidState("missing ledger root") }
      try ledgerPath(path)
    }
  }

  public init(kind: Kind, root: String? = nil, path: String) {
    self.kind = kind
    self.root = root
    self.path = path
  }

  package var ledgerValue: LedgerValue {
    var fields: [String: LedgerValue] = ["kind": .init(kind.rawValue), "path": .init(path)]
    fields["root"] = root.map { .init($0) }
    return .init(object: fields)
  }

  package init(ledgerValue value: LedgerValue) throws {
    try value.validate()
    guard let fields = value.object,
      Set(fields.keys).isSubset(of: ["kind", "root", "path"]),
      let kind = fields["kind"], kind.kind == .string,
      let parsed = kind.text.flatMap(Kind.init(rawValue:)),
      let path = fields["path"], path.kind == .string, let text = path.text,
      fields["root"] == nil || fields["root"]?.kind == .string
    else { throw CoreError.invalidState("invalid ledger location payload") }
    self.init(kind: parsed, root: fields["root"]?.text, path: text)
    try validate()
  }

  /// Consumer operations read current bytes only after validating lexical and real containment.
  /// Frozen replay consumes resource records and never calls this operation.
  package func readContainedFile(roots: [String: URL]) throws -> Data {
    guard kind == .registered, let root, let base = roots[root] else {
      throw CoreError.invalidState("current file needs a registered root")
    }
    let file = try resolve(roots: roots)
    guard
      PathSafety.isContained(
        file.resolvingSymlinksInPath(), in: base.resolvingSymlinksInPath())
    else { throw CoreError.unsafePath("current file escapes its registered root") }
    return try FileSystem.read(at: file)
  }
}

/// A closed tagged value vocabulary, independent of Swift's synthesized enum representation.
public struct LedgerValue: Codable, Equatable, Sendable {
  public enum Kind: String, Codable, Sendable {
    case string, integer, decimal, boolean, null, array, object, literal, environment, secret
  }
  public var kind: Kind
  public var text: String?
  public var integer: Int?
  public var boolean: Bool?
  public var array: [LedgerValue]?
  public var object: [String: LedgerValue]?

  public init(_ text: String, kind: Kind = .string) {
    self.kind = kind
    self.text = text
  }
  public init(integer: Int) {
    kind = .integer
    self.integer = integer
  }
  public init(boolean: Bool) {
    kind = .boolean
    self.boolean = boolean
  }
  public init(array: [LedgerValue]) {
    kind = .array
    self.array = array
  }
  public init(object: [String: LedgerValue]) {
    kind = .object
    self.object = object
  }
  public init() { kind = .null }

  package func validate() throws {
    let fields = [text != nil, integer != nil, boolean != nil, array != nil, object != nil]
    let expected: Int?
    switch kind {
    case .string, .decimal, .literal, .environment, .secret: expected = 0
    case .integer: expected = 1
    case .boolean: expected = 2
    case .array: expected = 3
    case .object: expected = 4
    case .null: expected = nil
    }
    guard fields.enumerated().allSatisfy({ $0.element == ($0.offset == expected) }) else {
      throw CoreError.invalidState("invalid tagged ledger value")
    }
    for value in array ?? [] { try value.validate() }
    for value in object?.values ?? [String: LedgerValue]().values { try value.validate() }
  }
}

public struct LedgerCondition: Codable, Equatable, Sendable {
  public var agents: [AgentID]?
  public var scopes: [InstallScope]?
  public var platforms: [String]?

  public init(_ condition: DeclarationCondition) {
    agents = condition.agents
    scopes = condition.scopes
    platforms = condition.platforms?.map(\.rawValue)
  }
}

public struct LedgerComponent: Codable, Equatable, Sendable {
  public var declaringSource: String
  public var source: String
  public var root: String
  public var group: String?
  public var containerRoot: String?
  public var kind: String
  public var name: String
  public var revision: String?
  public var version: String?
  public var mcpRegistry: MCPRegistryEvidence?
  public var payload: LedgerValue
  public var conditions: [LedgerCondition]
  public var recipients: [AgentID]
  public var chatGPT: Bool
  public var resources: [String]

  public init(
    declaringSource: String, source: String, root: String, group: String? = nil,
    containerRoot: String? = nil, kind: String,
    name: String, revision: String? = nil, version: String? = nil, payload: LedgerValue,
    conditions: [LedgerCondition], recipients: [AgentID], chatGPT: Bool, resources: [String],
    mcpRegistry: MCPRegistryEvidence? = nil
  ) {
    self.source = source
    self.root = root
    self.declaringSource = declaringSource
    self.group = group
    self.containerRoot = containerRoot
    self.kind = kind
    self.name = name
    self.revision = revision
    self.version = version
    self.mcpRegistry = mcpRegistry
    self.payload = payload
    self.conditions = conditions
    self.recipients = recipients
    self.chatGPT = chatGPT
    self.resources = resources
  }
}

public struct LedgerOccurrence: Codable, Equatable, Sendable {
  public var declaringSource: String
  public var manifestPath: String
  public var id: Int
  public var component: String
  public var reference: Int?
  public var dependencies: [String]
  public var condition: LedgerCondition
  public var recipients: [AgentID]
  public var consumerEditable: Bool
  package var pluginMember: LedgerPluginMember?
  package var input: LedgerInputProvenance?
  package var pluginExpansion: LedgerPluginExpansion?

  public init(
    declaringSource: String, manifestPath: String, id: Int, component: String,
    reference: Int? = nil, dependencies: [String], condition: LedgerCondition,
    recipients: [AgentID], consumerEditable: Bool
  ) {
    self.init(
      declaringSource: declaringSource, manifestPath: manifestPath, id: id, component: component,
      reference: reference, dependencies: dependencies, condition: condition,
      recipients: recipients, consumerEditable: consumerEditable, pluginMember: nil,
      input: nil, pluginExpansion: nil)
  }

  package init(
    declaringSource: String, manifestPath: String, id: Int, component: String,
    reference: Int? = nil, dependencies: [String], condition: LedgerCondition,
    recipients: [AgentID], consumerEditable: Bool, pluginMember: LedgerPluginMember?,
    input: LedgerInputProvenance?, pluginExpansion: LedgerPluginExpansion?
  ) {
    self.id = id
    self.declaringSource = declaringSource
    self.manifestPath = manifestPath
    self.component = component
    self.reference = reference
    self.dependencies = dependencies
    self.condition = condition
    self.recipients = recipients
    self.consumerEditable = consumerEditable
    self.pluginMember = pluginMember
    self.input = input
    self.pluginExpansion = pluginExpansion
  }
}

/// Native conversion provenance; diagnostic pointers never participate in logical identity.
package struct LedgerInputProvenance: Codable, Equatable, Sendable {
  package var format: String
  package var adapterVersion: String
  package var pointer: String?
  package init(format: String, adapterVersion: String, pointer: String? = nil) {
    self.format = format
    self.adapterVersion = adapterVersion
    self.pointer = pointer
  }
}

package struct LedgerPluginMember: Codable, Equatable, Sendable {
  package var parent: Int
  package var kind: String
  package var name: String
  package init(parent: Int, kind: String, name: String) {
    self.parent = parent
    self.kind = kind
    self.name = name
  }

  package static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.parent == rhs.parent && lhs.kind.utf8.elementsEqual(rhs.kind.utf8)
      && lhs.name.utf8.elementsEqual(rhs.name.utf8)
  }
}

/// Complete ordered direct-member closure, including a successfully expanded empty selection.
package struct LedgerPluginExpansion: Codable, Equatable, Sendable {
  package var source: String
  package var root: String
  package var containerRoot: String
  package var document: String
  package var input: LedgerInputProvenance
  package var children: [Int]
  package init(
    source: String, root: String, containerRoot: String, document: String,
    input: LedgerInputProvenance, children: [Int]
  ) {
    self.source = source
    self.root = root
    self.containerRoot = containerRoot
    self.document = document
    self.input = input
    self.children = children
  }

  package static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.source.utf8.elementsEqual(rhs.source.utf8) && lhs.root.utf8.elementsEqual(rhs.root.utf8)
      && lhs.containerRoot.utf8.elementsEqual(rhs.containerRoot.utf8)
      && lhs.document.utf8.elementsEqual(rhs.document.utf8)
      && lhs.input == rhs.input && lhs.children == rhs.children
  }
}

public struct LedgerGroup: Codable, Equatable, Sendable {
  public var id: Int
  public var parent: Int?
  public var source: String
  public var root: String
  public var name: String
  public var requirement: SourceRequirement?
  public var manifestHash: String
  public var children: [Int]

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.id == rhs.id && lhs.parent == rhs.parent && lhs.source == rhs.source && lhs.root == rhs.root
      && lhs.name == rhs.name && lhs.manifestHash == rhs.manifestHash
      && lhs.children == rhs.children && ledgerRequirementsEqual(lhs.requirement, rhs.requirement)
  }

  public init(
    id: Int, parent: Int? = nil, source: String, root: String, name: String,
    requirement: SourceRequirement? = nil, manifestHash: String, children: [Int]
  ) {
    self.id = id
    self.parent = parent
    self.source = source
    self.root = root
    self.name = name
    self.requirement = requirement
    self.manifestHash = manifestHash
    self.children = children
  }
}

public struct LedgerEntry: Codable, Equatable, Sendable {
  public enum Kind: String, Codable, Sendable { case file, directory, symlink }
  public var path: String
  public var kind: Kind
  public var object: String?
  public var link: String?
  public var executable: Bool
  public var byteCount: Int?

  public init(
    path: String, kind: Kind, object: String? = nil, link: String? = nil, executable: Bool,
    byteCount: Int? = nil
  ) {
    self.path = path
    self.kind = kind
    self.object = object
    self.link = link
    self.executable = executable
    self.byteCount = byteCount
  }
}

public struct LedgerResource: Codable, Equatable, Sendable {
  public enum Kind: String, Codable, Sendable { case git, archive, artifact, embedded, liveEdit }
  public var kind: Kind
  public var source: String
  public var path: String
  public var hash: String
  /// Single files use path "."; directory entries are relative to the selected resource.
  public var entries: [LedgerEntry]
  public var support: [LedgerEntry]
  public var artifact: LockedArtifact?
  public var location: LedgerLocation?

  public init(
    kind: Kind, source: String, path: String, hash: String, entries: [LedgerEntry],
    support: [LedgerEntry] = [], artifact: LockedArtifact? = nil, location: LedgerLocation? = nil
  ) {
    self.kind = kind
    self.source = source
    self.path = path
    self.hash = hash
    self.entries = entries
    self.support = support
    self.artifact = artifact
    self.location = location
  }
}

public struct LedgerDeployment: Codable, Equatable, Sendable {
  public enum Ownership: String, Codable, Sendable { case generated, importBlock, ownedValues }
  public var id: String
  public var target: LedgerLocation
  public var route: String
  public var owners: [String]
  public var recipients: [AgentID]
  public var ownership: Ownership
  public var expectedHash: String
  public var created: Bool
  public var importReference: String?
  public var headingOffset: Int?

  public init(
    id: String, target: LedgerLocation, route: String, owners: [String], recipients: [AgentID],
    ownership: Ownership, expectedHash: String, created: Bool, importReference: String? = nil,
    headingOffset: Int? = nil
  ) {
    self.id = id
    self.target = target
    self.route = route
    self.owners = owners
    self.recipients = recipients
    self.ownership = ownership
    self.expectedHash = expectedHash
    self.created = created
    self.importReference = importReference
    self.headingOffset = headingOffset
  }
}

/// Format identity fixes schema, ordering, paths, resource mappings and serialization semantics.
public struct LockedLowering: Codable, Equatable, Sendable {
  package static let instructionCopyFormat = "agents/instruction-copy"

  public var id: String
  public var format: String
  public var inputs: [String]
  public var resources: [String]
  public var deployments: [String]
  public var layout: LedgerValue
  public var platform: String
  public var artifacts: [LedgerArtifactDigest]

  package var instructionCopyRecipient: InstructionRecipient? {
    guard format == Self.instructionCopyFormat,
      let raw = layout.object?["recipient"]?.text,
      let recipient = InstructionRecipient(rawValue: raw), recipient.localAgent == nil
    else { return nil }
    return recipient
  }

  public init(
    id: String, format: String, inputs: [String], resources: [String], deployments: [String],
    layout: LedgerValue, platform: String, artifacts: [LedgerArtifactDigest]
  ) {
    self.id = id
    self.format = format
    self.inputs = inputs
    self.resources = resources
    self.deployments = deployments
    self.layout = layout
    self.platform = platform
    self.artifacts = artifacts
  }
}

public struct LedgerArtifactDigest: Codable, Equatable, Sendable {
  public enum Kind: String, Codable, Sendable { case file, tree, ownedValues, registration, link }
  public var name: String
  public var kind: Kind
  public var hash: String

  public init(name: String, kind: Kind, hash: String) {
    self.name = name
    self.kind = kind
    self.hash = hash
  }
}

package func ledgerPath(_ path: String) throws {
  guard !path.hasPrefix("/"), !path.hasPrefix("~"),
    try PathSafety.sanitizeSubpath(path) == path
  else {
    throw CoreError.invalidState("noncanonical ledger path")
  }
}

private func ledgerRequirementsEqual(_ lhs: SourceRequirement?, _ rhs: SourceRequirement?) -> Bool {
  switch (lhs, rhs) {
  case (nil, nil): true
  case (.some(let left), .some(let right)): left == right || left.declarationEquivalent(to: right)
  default: false
  }
}
