import AgentsCore
import Foundation
import NativeDocuments

enum HostPluginLayout {
  static func cursorManifest(_ resource: LedgerResource) throws -> String {
    for name in PluginManifestSelection.hostManifests(for: .cursor)
    where resource.entries.contains(where: { $0.path == name && $0.kind == .file }) { return name }
    throw CoreError.invalidState("Missing Cursor plugin manifest.")
  }

  static func render(_ lowering: LockedLowering, _ input: ComponentRenderInput) throws
    -> [ReplayedArtifact]
  {
    _ = try input.checkedNative([:])
    // "native" is accepted only when replaying pre-migration lockfiles.
    guard ["host", "native"].contains(input.fields["mode"]?.text ?? "") else {
      throw input.issue(["mode"], .invalid, "host registration requires a host plugin")
    }
    if input.request.scope == .project,
      [.antigravity, .cursorEditor].contains(input.request.surface)
    {
      let envelope = try project(input)
      var artifacts = try input.emitted(lowering, envelope)
      if try copyID(input) != nil, let id = input.record.resources.first,
        let root = input.resources[id]
      {
        artifacts.append(.init(name: lowering.id + "/bundle", kind: .tree, tree: root))
      }
      return artifacts
    }
    let route: NativeComponentRoute
    let manifest: String
    switch input.request.surface {
    case .claudeCode:
      route = .claudeSkillPlugin
      manifest = ".claude-plugin/plugin.json"
    case .geminiCLI where input.request.scope == .user:
      route = .geminiExtension
      manifest = "gemini-extension.json"
    case .cursorEditor where input.request.scope == .user:
      route = .cursorLocalPlugin
      guard let resource = input.record.resources.first.flatMap({ input.ledger.resources[$0] })
      else { throw input.issue(["path"], .invalid, "Cursor user plugins require a bundle.") }
      manifest = try cursorManifest(resource)
    default:
      throw input.issue(
        ["scope"], .unverified,
        "native container registration/loading is not established for this surface/scope")
    }
    let name = try input.bundleID ?? input.filename()
    guard input.record.resources.count == 1, let id = input.record.resources.first,
      let record = input.ledger.resources[id], let root = input.resources[id],
      let entry = record.entries.first(where: { $0.path == manifest }), entry.kind == .file,
      let size = entry.byteCount, size <= input.limits.resourceBytes
    else {
      throw input.issue(
        ["path"], .invalid, "frozen native plugin requires its exact container manifest")
    }
    if input.request.surface == .geminiCLI,
      record.entries.contains(where: {
        [".gemini-extension-install.json", ".env"].contains($0.path)
      })
    {
      throw input.issue(
        ["path"], .invalid, "runtime-local extension metadata/settings cannot be vendor resources")
    }
    try input.budget.allocate(size, stage: "native plugin manifest")
    try input.budget.step(size)
    let bytes = try Data(contentsOf: PathSafety.resolvedChild(base: root, subpath: manifest))
    let document = try NativeDocument(bytes: bytes, format: .json, budget: input.budget)
    guard bytes.count == size,
      case .object(let manifestFields) = try document.read(.init(keys: []))?.value
    else {
      throw input.issue(["path"], .invalid, "native plugin manifest is not an exact JSON object")
    }
    if input.request.surface == .geminiCLI {
      for (key, value) in manifestFields {
        guard ["name", "version"].contains(key) else {
          throw input.issue(
            ["manifest", key], .unverified,
            "this native manifest field's registration/path semantics are not captured by the fixed profile"
          )
        }
        guard case .string(let text) = value, !text.utf8.contains(0) else {
          throw input.issue(["manifest", key], .invalid, "native metadata must be a string")
        }
      }
    } else {
      try NativePluginFieldsV1(input: input, resource: record, root: root).validate(manifestFields)
    }
    guard try document.read(.init(keys: ["name"]))?.value == .string(name) else {
      throw input.issue(
        ["name"], .invalid, "native manifest name does not match the frozen component")
    }
    if input.request.surface == .geminiCLI {
      guard name.range(of: #"^[a-zA-Z0-9-]+$"#, options: .regularExpression) != nil else {
        throw input.issue(
          ["name"], .invalid, "native extension name requires alphanumeric characters and hyphens")
      }
      guard case .string(let version) = manifestFields["version"], !version.isEmpty else {
        throw input.issue(
          ["manifest", "version"], .invalid, "native extension requires a version string")
      }
    }
    let envelope = input.envelope(
      route: route, path: name, selection: "nativePlugin",
      value: .init(object: ["resource": .init(id), "manifest": .init(manifest)]))
    return try input.emitted(lowering, envelope)
      + [.init(name: lowering.id + "/bundle", kind: .tree, tree: root)]
  }
}

extension HostPluginLayout {
  static func copyID(_ input: ComponentRenderInput) throws -> String? {
    guard input.request.surface == .antigravity, !input.record.resources.isEmpty,
      let path = input.fields["path"]?.text
    else { return nil }
    if input.fields["source"]?.text == ".", input.record.source == input.record.declaringSource,
      let origin = input.ledger.sources[input.record.source]?.location,
      origin.root == "project", origin.path == "."
    {
      return nil
    }
    let id = (path as NSString).lastPathComponent
    return id == "." ? try input.filename() : id
  }

  private static func project(_ input: ComponentRenderInput) throws -> LedgerValue {
    guard input.fields["mode"]?.text == "host", let enabled = input.fields["enabled"]?.boolean
    else {
      throw input.issue(["mode"], .invalid, "Expected a host plugin.")
    }
    let pluginID = input.fields["pluginId"]?.text
    if input.request.surface == .cursorEditor {
      let id = pluginID ?? input.record.name
      let parts = id.split(separator: "@", omittingEmptySubsequences: false)
      guard (1...2).contains(parts.count),
        parts.allSatisfy({
          !$0.isEmpty && $0 != "." && $0 != ".." && !$0.hasPrefix("-")
            && !$0.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "\\" })
        })
      else { throw input.issue(["pluginId"], .invalid, "Invalid Cursor plugin ID.") }
      var fields: [String: LedgerValue] = ["enabled": .init(boolean: enabled)]
      if pluginID == nil {
        guard let source = input.ledger.sources[input.record.source], source.kind == .git,
          let url = source.transport, (try? SourceOrigin.git(url)) != nil,
          URLComponents(string: url)?.password == nil,
          let commit = input.record.revision, commit == source.revision,
          [40, 64].contains(commit.utf8.count), commit.allSatisfy(\.isHexDigit),
          let resource = input.record.resources.first.flatMap({ input.ledger.resources[$0] })
        else {
          throw input.issue(
            ["source"], .invalid,
            "Cursor project plugins require a Git source or pluginId. Use --scope user for local bundles."
          )
        }
        fields["gitUrl"] = .init(url)
        fields["gitRef"] = .init(commit)
        if resource.path != "." { fields["gitPath"] = .init(resource.path) }
      }
      return input.envelope(
        route: .cursorSettings, keys: ["plugins", parts.reversed().joined(separator: "/")],
        selection: "cursorPlugin", value: .init(object: fields))
    }
    guard pluginID == nil, let path = input.fields["path"]?.text else {
      throw input.issue(
        ["pluginId"], .unsupported,
        "Antigravity project plugins require source + path. Use --scope user for pluginId.")
    }
    let copy = try copyID(input)
    let id = copy ?? (path as NSString).lastPathComponent
    guard !id.isEmpty, id != ".", id != "..", !id.hasPrefix("-") else {
      throw input.issue(["path"], .invalid, "Invalid Antigravity plugin directory.")
    }
    let relative =
      try copy.map { HostPluginConfigurationRoute.antigravityLocalPluginsPath + "/" + $0 }
      ?? PathSafety.sanitizeSubpath(path)
    var fields: [String: LedgerValue] = ["path": .init(relative)]
    if !enabled { fields["exclude"] = .init(id) }
    if let copy {
      guard let resource = input.record.resources.first.flatMap({ input.ledger.resources[$0] }),
        let manifest = resource.entries.first(where: {
          PluginManifestSelection.hostManifests(for: .antigravity).contains($0.path)
            && $0.kind == .file
        })
      else { throw input.issue(["path"], .invalid, "Missing Antigravity plugin manifest.") }
      fields["directory"] = .init(copy)
      fields["manifest"] = .init(manifest.path)
    }
    return input.envelope(
      route: .antigravityPlugins, selection: "registration", value: .init(object: fields))
  }

  static func projectContribution(
    _ lowering: LockedLowering, _ input: ComponentRenderInput,
    artifacts: [ReplayedArtifact]
  ) throws -> NativeComponentContribution {
    let envelope = try project(input)
    guard artifacts.first?.values == envelope, artifacts.first?.name == lowering.id,
      artifacts.first?.kind == .ownedValues,
      try artifacts.map({ try $0.digest(limits: input.limits) }) == lowering.artifacts,
      let fields = envelope.object?["value"]?.object
    else {
      throw CoreError.invalidState("invalid sealed project registration")
    }
    var outputs: [NativeComponentOutput] = []
    if input.request.surface == .cursorEditor, let key = envelope.object?["keys"]?.array?.last?.text
    {
      outputs.append(
        .init(
          route: .cursorSettings,
          content: .member(
            .cursorPlugin(key),
            .init(
              envelope: envelope, bindings: [], resourcePlacements: [],
              requiresProgramConversion: false,
              manifestProjection: false))))
    } else if let path = fields["path"]?.text {
      outputs.append(
        .init(
          route: .antigravityPlugins,
          content: .registration(path: path, excluded: fields["exclude"]?.text)))
      if let directory = fields["directory"]?.text, let manifest = fields["manifest"]?.text,
        let resource = input.record.resources.first
      {
        guard artifacts.count == 2, artifacts[1].name == lowering.id + "/bundle",
          artifacts[1].kind == .tree
        else {
          throw CoreError.invalidState("missing sealed Antigravity bundle")
        }
        outputs.append(
          .init(
            route: .antigravityLocalPlugin,
            content: .nativePlugin(directory: directory, resource: resource, manifest: manifest)))
      }
    }
    guard outputs.count == artifacts.count else {
      throw CoreError.invalidState("invalid plugin output count")
    }
    return .init(
      format: lowering.format, request: input.request, component: input.component, kind: .plugin,
      name: input.record.name, occurrences: input.occurrences,
      recipients: [input.request.surface.agent],
      knownReaders: [input.request.surface.agent],
      resources: input.ledger.resources.filter { lowering.resources.contains($0.key) },
      outputs: outputs)
  }
}
