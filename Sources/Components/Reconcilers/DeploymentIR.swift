import AgentsCore
import AgentsInstructions
import Foundation
import NativeDocuments

package struct AggregatedChange {
  package let deployment: LedgerDeployment
  package let url: URL
  package let before: Data?
  package let after: Data?
  package let changed: Bool
  package let native: Bool
  package var retired = false
  package var instructionForeign: Bool? = nil
  package var afterLink: URL? = nil
  package var accessChange: PrivateAccessChange? = nil
  package var effectiveReaders: [AgentID] = []
  package var privateMaterialization = false
  package var requiredBindings: [String] = []
  package var memberAccessChanges: [PrivateTreeAccessChange] = []
  package var symbolicBefore: LedgerValue? = nil
  package var symbolicAfter: LedgerValue? = nil
  package var configurationBefore: String? = nil
  package var configurationAfter: String? = nil
}

/// Each physical destination is reconciled once, including all of its retired owners.
enum DeploymentUnit {
  case skill(FileDeployment)
  case instruction(FileDeployment)
  case rule(InstructionLocations.Rule, FileDeployment)
  case document(NativeDocumentUnit)
  case container(NativeContainerUnit)
}

struct FileDeployment {
  struct Rendering {
    let artifact: ReplayedArtifact
    let lowering: LockedLowering
    let archive: Bool
  }

  let url: URL
  let capture: TargetPrecondition
  let deployment: LedgerDeployment
  let old: [LedgerDeployment]
  let rendering: Rendering?
}

enum NativeDocumentUnit {
  case shared(NativeOutputs, current: [MCPDeployment], prior: [MCPDeployment])
  case ignore(NativeOutputs)
  case file(NativeOutputs)
}

enum NativeContainerUnit {
  case generated(
    path: String, current: GeneratedPluginDeployment?, prior: GeneratedPluginDeployment?)
  case bundle(NativeOutputs)
}

struct MCPDeployment {
  let lowering: LockedLowering
  let contribution: NativeMCPContribution
  let target: MaterializationTarget
}

struct GeneratedPluginDeployment {
  let lowering: LockedLowering
  let contribution: NativeGeneratedPluginContribution
  let target: MaterializationTarget
}

struct ComponentOutputEntry {
  let lowering: LockedLowering
  let contribution: NativeComponentContribution
  let output: NativeComponentOutput
  let target: MaterializationTarget
  let index: Int
  var id: String { lowering.id + ":" + String(index) }
}

struct NativeOutputs {
  let path: String
  let next: [ComponentOutputEntry]
  let old: [ComponentOutputEntry]
  let priorDeployments: [LedgerDeployment]

  var readers: [AgentID] {
    get throws {
      var physicalReaders = Set((next + old).flatMap { $0.contribution.knownReaders })
      for entry in next + old {
        physicalReaders.formUnion(
          try DeploymentConstruction.route(entry.output, request: entry.contribution.request)
            .knownReaders)
      }
      return physicalReaders.sorted { $0.rawValue < $1.rawValue }
    }
  }
}

/// Resolves aliases before grouping lowerings, so a shared document has a single preimage.
package final class DeploymentIR {
  private let plan: ReconcileCoordinator
  private var store: StateStore { plan.store }
  private var physicalPaths: [NativeTargetIdentity: String] = [:]

  init(plan: ReconcileCoordinator) {
    self.plan = plan
  }

  func units(
    candidate: ResolvedLedger, previous: ResolvedLedger, artifacts: [String: ReplayedArtifact],
    priorArtifacts: [String: ReplayedArtifact]
  ) throws -> [DeploymentUnit] {
    let ledger = plan.ledger
    var units: [DeploymentUnit] = []
    let affectedPaths = try Set(
      previous.deployments.filter { try plan.selected($0, in: previous) }.map {
        try plan.installationURL($0).path
      }
        + ledger.deployments.filter { try plan.selected($0, in: ledger) }.map {
          try plan.installationURL($0).path
        })
    let previousByPath = try Dictionary(
      grouping: previous.deployments.filter {
        try affectedPaths.contains(plan.installationURL($0).path)
      }
    ) { try plan.installationURL($0).path }
    let byPath = try Dictionary(
      grouping: ledger.deployments.filter {
        try affectedPaths.contains(plan.installationURL($0).path)
      }
    ) { try plan.installationURL($0).path }

    func servers(_ graph: ResolvedLedger) throws -> [String: [MCPDeployment]] {
      var result: [String: [MCPDeployment]] = [:]
      for lowering in graph.lowerings where lowering.format.hasSuffix("-mcp@1") {
        let contribution = try MCPLayoutV1.contribution(lowering, ledger: graph)
        let route = try DeploymentConstruction.physicalRoute(
          DeploymentConstruction.route(contribution), ledger: previous, store: store)
        let target = try store.nativeTarget(for: route)
        result[try physicalPath(route), default: []].append(
          .init(lowering: lowering, contribution: contribution, target: target))
      }
      return result
    }
    let currentServers = try servers(ledger)
    let oldServers = try servers(previous)
    let currentComponents = try componentOutputs(ledger, artifacts: artifacts, routing: previous)
    let oldComponents = try componentOutputs(previous, artifacts: priorArtifacts, routing: previous)
    let generated = try generatedEntries(ledger, artifacts)
    let oldGenerated = try generatedEntries(previous, priorArtifacts)
    let generatedPaths = Set(generated.keys).union(oldGenerated.keys)
    let documents = Set(currentComponents.keys).union(oldComponents.keys)
      .union(currentServers.keys).union(oldServers.keys)
    guard generatedPaths.isDisjoint(with: documents) else {
      throw CoreError.invalidState("generated native container overlaps another native target")
    }
    for path in generatedPaths.sorted() {
      units.append(
        .container(.generated(path: path, current: generated[path], prior: oldGenerated[path])))
    }
    for path in documents.sorted() {
      let outputs = NativeOutputs(
        path: path, next: currentComponents[path] ?? [], old: oldComponents[path] ?? [],
        priorDeployments: previousByPath[path] ?? [])
      let current = currentServers[path] ?? []
      let prior = oldServers[path] ?? []
      let hasServers = !current.isEmpty || !prior.isEmpty
      let content = (outputs.next.first ?? outputs.old.first)?.output.content
      switch content {
      case .file, .nativePlugin, .generatedLSPPlugin:
        guard !hasServers else {
          throw CoreError.invalidState("whole native object overlaps a shared document")
        }
        if case .file = content {
          units.append(.document(.file(outputs)))
        } else {
          units.append(.container(.bundle(outputs)))
        }
      case .ignore:
        guard !hasServers else {
          throw CoreError.invalidState("ignore block overlaps a structured document")
        }
        units.append(.document(.ignore(outputs)))
      default:
        units.append(.document(.shared(outputs, current: current, prior: prior)))
      }
    }
    let files = Set(byPath.keys).union(previousByPath.keys).subtracting(documents)
      .subtracting(generatedPaths)
    for path in files.sorted() {
      let url = URL(fileURLWithPath: path)
      let capture = try TargetPrecondition(url).capturingPublicationAccess()
      plan.targets[path] = capture
      let old = previousByPath[path] ?? []
      let next = byPath[path] ?? []
      if !next.isEmpty,
        !candidate.deployments.contains(where: {
          (try? plan.installationURL($0).path) == path
        })
      {
        continue
      }
      guard let deployment = next.first ?? old.first else { continue }
      let file = FileDeployment(
        url: url, capture: capture, deployment: deployment, old: old,
        rendering: try rendering(next, at: url, ledger: ledger, artifacts: artifacts))
      if deployment.route == "agents/skill@1" {
        units.append(.skill(file))
      } else if let rule = InstructionLocations.Rule(rawValue: deployment.route) {
        units.append(.rule(rule, file))
      } else {
        units.append(.instruction(file))
      }
    }
    return units
  }

  private func rendering(
    _ next: [LedgerDeployment], at url: URL, ledger: ResolvedLedger,
    artifacts: [String: ReplayedArtifact]
  ) throws -> FileDeployment.Rendering? {
    let entries = try next.map {
      deployment -> (artifact: ReplayedArtifact, lowering: LockedLowering) in
      guard
        let lowering = ledger.lowerings.first(where: { $0.deployments.contains(deployment.id) }),
        let name = lowering.artifacts.first?.name, let artifact = artifacts[name]
      else { throw CoreError.invalidState("deployment has no rendered artifact") }
      return (artifact, lowering)
    }
    guard let first = entries.first else { return nil }
    let digest = try first.artifact.digest(limits: .standard).hash
    guard
      try entries.dropFirst().allSatisfy({
        try $0.artifact.digest(limits: .standard).hash == digest
          && $0.artifact.kind == first.artifact.kind
          && $0.lowering.layout.object?["mode"] == first.lowering.layout.object?["mode"]
      })
    else {
      throw CoreError.invalidState("incompatible contributions share a physical target")
    }
    let archive = entries.contains { entry in
      entry.lowering.resources.contains { ledger.resources[$0]?.kind == .archive }
    }
    if archive {
      let access = try ArchiveDeploymentAccess(at: url)
      plan.archiveDestinations[url.path] = access
      if let members = try access.memberAccessFingerprint() { plan.fingerprints.append(members) }
    }
    return .init(artifact: first.artifact, lowering: first.lowering, archive: archive)
  }

  private func physicalPath(_ requested: NativeTargetRoute) throws -> String {
    let route = try DeploymentConstruction.physicalRoute(
      requested, ledger: plan.ledger, store: store)
    let target = try store.nativeTarget(for: route)
    guard let identity = try store.nativeTargetIdentity(for: route) else { return target.url.path }
    if let path = physicalPaths[identity] {
      if path != target.url.path {
        plan.resourceEvidence.append(try TargetPrecondition(target.url))
      }
      return path
    }
    physicalPaths[identity] = target.url.path
    return target.url.path
  }

  private func componentOutputs(
    _ selected: ResolvedLedger, artifacts: [String: ReplayedArtifact], routing: ResolvedLedger
  ) throws -> [String: [ComponentOutputEntry]] {
    var result: [String: [ComponentOutputEntry]] = [:]
    for lowering in selected.lowerings where lowering.format.hasSuffix("-components@1") {
      let contribution = try NativeComponentLayoutsV1.contribution(
        lowering, ledger: selected,
        artifacts: try lowering.artifacts.map { digest in
          guard let artifact = artifacts[digest.name] else {
            throw CoreError.invalidState("missing sealed native output")
          }
          return artifact
        }, limits: .standard)
      for (index, output) in contribution.outputs.enumerated() {
        let route = try DeploymentConstruction.physicalRoute(
          DeploymentConstruction.route(output, request: contribution.request),
          ledger: selected.deployments.contains(where: { $0.route.hasPrefix("agents/opencode-") })
            ? selected : routing, store: store)
        let target = try store.nativeTarget(for: route)
        result[try physicalPath(route), default: []].append(
          .init(
            lowering: lowering, contribution: contribution,
            output: output, target: target, index: index))
      }
    }
    return result
  }

  private func generatedEntries(_ selected: ResolvedLedger, _ outputs: [String: ReplayedArtifact])
    throws
    -> [String: GeneratedPluginDeployment]
  {
    var result: [String: GeneratedPluginDeployment] = [:]
    for lowering in selected.lowerings where lowering.format.hasSuffix("-generated-plugin@1") {
      let contribution = try NativeGeneratedPluginContribution.decode(
        lowering, ledger: selected,
        artifacts: lowering.artifacts.map {
          guard let output = outputs[$0.name] else {
            throw CoreError.invalidState("missing generated native artifact")
          }
          return output
        }, limits: .standard)
      let route = try DeploymentConstruction.generatedRoute(lowering, ledger: selected)
      let target = try store.nativeTarget(for: route)
      let path = try physicalPath(route)
      guard result[path] == nil else {
        throw CoreError.invalidState("overlapping generated native containers")
      }
      result[path] = .init(lowering: lowering, contribution: contribution, target: target)
    }
    return result
  }

  static func componentValue(
    _ value: NativeComponentValue, values: RuntimeBindingValues?,
    selected: ResolvedLedger, store: StateStore, roots: [String: URL], symbolicVariant: Int = 0
  ) throws -> NativeValue {
    var environment = store.environment
    var symbolic: [String: Data] = [:]
    if values == nil {
      // Preview converts the typed program without reading runtime values.
      for placement in value.bindings {
        switch placement.binding {
        case .secret(let name):
          symbolic[name] = Data(
            ("agents-symbolic-secret-" + String(symbolicVariant) + "-"
              + FileHash.sha256Hex(data: Data(name.utf8))).utf8)
        case .environment(let name):
          environment.environment[name] =
            "agents-symbolic-environment-" + String(symbolicVariant) + "-"
            + FileHash.sha256Hex(data: Data(name.utf8))
        case .literal: break
        }
      }
    }
    let paths = try selected.resources.keys.reduce(into: [String: String]()) {
      $0[$1] = try selected.resourceDestination($1, store: store, roots: roots).path
    }
    return try value.stagedValue(
      bindings: values ?? RuntimeBindingValues(symbolic), environment: environment,
      resourcePaths: paths,
      budget: DeploymentIR.nativeBudget(),
      codexCommandShell: .posix, cursorCommandShell: .posix)
  }

  /// Renders a selected symbolic value with the native JSON serializer, without physical input.
  package static func configurationPreview(_ value: NativeValue) throws -> String {
    func document(_ bytes: Data) throws -> NativeDocument {
      try NativeDocument(
        bytes: bytes, format: .json,
        budget: DeploymentIR.nativeBudget())
    }
    let region = NativeRegion(keys: ["selected"])
    let bytes = try document(Data("{}".utf8)).prepare([
      .put(region: region, expected: .absent, value: value)
    ]).bytes
    guard let range = try document(bytes).read(region)?.valueRange else {
      throw CoreError.invalidState("selected configuration has no rendered range")
    }
    return String(decoding: bytes.subdata(in: range), as: UTF8.self)
  }

  package static func generatedResourceBase(
    _ placement: NativeGeneratedPluginContribution.ResourcePlacement,
    resource: LedgerResource
  ) -> String {
    resource.support.isEmpty
      ? placement.path
      : "resources/" + placement.resource.replacingOccurrences(of: "sha256:", with: "")
  }

  package static func generatedResourcePath(
    _ placement: NativeGeneratedPluginContribution.ResourcePlacement,
    resource: LedgerResource
  ) -> String {
    resource.support.isEmpty
      ? placement.path : generatedResourceBase(placement, resource: resource) + "/" + resource.path
  }

  static func nativeBudget() -> NativeDocumentBudget {
    NativeDocumentBudget(
      limits: .init(
        storage: LedgerLimits.standard.resourceBytes,
        work: LedgerLimits.standard.encodedBytes, nodes: LedgerLimits.standard.nodes,
        depth: LedgerLimits.standard.depth, uninterruptedBytes: LedgerLimits.standard.keyBytes))
  }

  /// A root bundle can retire only the path installed at this settings key by this checkout.
  package static func ownsCursorGitPath(
    _ path: String, plugin: String, store: StateStore, applied: ResolvedLedger?
  ) throws
    -> Bool
  {
    let applied = try applied ?? store.readCheckoutState()?.appliedLedger ?? store.readLedger()
    let keys: [LedgerNativePathStep] = [.key("plugins"), .key(plugin), .key("gitPath")]
    guard
      let authority = applied.nativeAuthorities?.first(where: {
        $0.targetRoute == NativeTargetRoute.cursorSettingsProject.rawValue
      }), let region = authority.regions.first(where: { $0.path == keys })
    else { return false }
    return applied.deployments.contains { deployment in
      region.deployments.contains(deployment.id)
        && deployment.owners.contains { id in
          guard let resource = applied.components[id]?.resources.first else { return false }
          return applied.resources[resource]?.path == path
        }
    }
  }

  package static func nativeExposure(
    _ deployment: LedgerDeployment, ledger: ResolvedLedger, store: StateStore,
    roots admittedRoots: [String: URL]? = nil
  ) throws -> (readers: [AgentID]?, sensitive: Bool) {
    guard
      deployment.ownership == .ownedValues || deployment.route.hasSuffix("-components@1")
        || deployment.route.hasSuffix("-generated-plugin@1")
    else {
      return (nil, false)
    }
    let roots = admittedRoots ?? store.ledgerRoots
    let path = try deployment.target.resolve(roots: roots).path
    var identities = Set<NativeTargetIdentity>()
    for route in try DeploymentConstruction.routes(ledger) {
      let target = try store.nativeTarget(for: route)
      if target.url.path == path, let identity = try store.nativeTargetIdentity(for: route) {
        identities.insert(identity)
      }
    }
    func matches(_ route: NativeTargetRoute, _ target: MaterializationTarget) throws -> Bool {
      if target.url.path == path { return true }
      return try store.nativeTargetIdentity(for: route).map(identities.contains) ?? false
    }
    var readers = Set<AgentID>()
    var sensitive = false
    for lowering in ledger.lowerings where lowering.format.hasSuffix("-mcp@1") {
      let c = try MCPLayoutV1.contribution(lowering, ledger: ledger)
      let target = try store.nativeTarget(
        for: DeploymentConstruction.physicalRoute(
          DeploymentConstruction.route(c), ledger: ledger, store: store))
      if target.url.path == path {
        readers.formUnion(c.descriptor.knownReaders)
        sensitive =
          try sensitive || c.bindings.contains(where: { !$0.reference })
          || store.materializationReceipt(for: target) != nil
      }
    }
    func hasBinding(_ value: LedgerValue) -> Bool {
      value.kind == .secret || value.kind == .environment
        || (value.array ?? []).contains(where: hasBinding)
        || (value.object?.values ?? [:].values).contains(where: hasBinding)
    }
    for lowering in ledger.lowerings where lowering.format.hasSuffix("-components@1") {
      let input = try NativeComponentLayoutsV1.input(lowering, ledger: ledger, limits: .standard)
      var selected = ledger
      selected.lowerings = [lowering]
      for route in try DeploymentConstruction.routes(selected) {
        let target = try store.nativeTarget(for: route)
        if try matches(route, target) {
          readers.formUnion(
            CapabilityRegistry.componentReaders(
              input.request, kind: DeclaredComponentKind(rawValue: input.record.kind)!))
          readers.formUnion(route.knownReaders)
          sensitive =
            try sensitive || hasBinding(input.record.payload)
            || store.materializationReceipt(for: target) != nil
        }
      }
    }
    for lowering in ledger.lowerings where lowering.format.hasSuffix("-generated-plugin@1") {
      let route = try DeploymentConstruction.generatedRoute(lowering, ledger: ledger)
      let target = try store.nativeTarget(for: route)
      if try matches(route, target) {
        readers.formUnion(route.knownReaders)
        if let surface = lowering.layout.object?["surface"]?.text.flatMap(
          NativeClientSurface.init(rawValue:)),
          let scope = lowering.layout.object?["scope"]?.text.flatMap(InstallScope.init(rawValue:))
        {
          for id in lowering.inputs {
            if let component = ledger.components[id],
              let kind = DeclaredComponentKind(rawValue: component.kind)
            {
              readers.formUnion(
                CapabilityRegistry.componentReaders(
                  .init(surface: surface, scope: scope), kind: kind))
              sensitive = sensitive || hasBinding(component.payload)
            }
          }
        }
        sensitive = try sensitive || store.materializationReceipt(for: target) != nil
      }
    }
    return (readers.isEmpty ? nil : readers.sorted { $0.rawValue < $1.rawValue }, sensitive)
  }
}
