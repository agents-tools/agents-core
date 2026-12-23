import AgentsCore
import Foundation
import NativeDocuments

struct CursorPluginGitSource: Hashable, Sendable {
  let url: String
  let path: String?
  let ref: String?

  init(source: SourceDeclaration, path: String) throws {
    let candidate = source.gitURL
    guard (try? SourceOrigin.git(candidate)) != nil,
      URLComponents(string: candidate)?.password == nil
    else { throw CoreError.unsupported(Self.projectLocal) }
    url = candidate
    let relative = try [source.path ?? ".", path].map(PathSafety.sanitizeSubpath)
      .filter { $0 != "." }.joined(separator: "/")
    self.path = relative.isEmpty ? nil : relative
    guard case .revision(let commit) = source.requirement, SourceCache.isObjectID(commit) else {
      throw CoreError.unsupported("Cursor project registration requires a frozen Git commit.")
    }
    ref = commit
  }

  static let projectLocal =
    "Cursor project settings only accept catalog IDs or remote Git repositories; use user scope for local bundles."
}

extension HostPluginLocations {
  static func cursorSettingsKey(for id: String) -> String? {
    let parts = id.split(separator: "@", omittingEmptySubsequences: false).map(String.init)
    guard (1...2).contains(parts.count), parts.allSatisfy(HostPluginDocuments.safeID) else {
      return nil
    }
    return parts.reversed().joined(separator: "/")
  }

  private var cursorPlugins: URL {
    environment.homeDirectory.appendingPathComponent(".cursor/plugins")
  }

  var cursorSettings: URL { project.appendingPathComponent(".cursor/settings.json") }
  static let cursorSettingsFormat: NativeDocumentFormat = .jsonc(trailingCommas: true)

  static func cursorManifest(at bundle: URL) throws -> NativeDocument? {
    guard let root = PathSafety.realPath(bundle.path) else { return nil }
    for path in [".cursor-plugin/plugin.json", ".claude-plugin/plugin.json", "plugin.json"] {
      let file = bundle.appendingPathComponent(path)
      guard let physical = PathSafety.realPath(file.path),
        PathSafety.isContained(physical, in: root)
      else { continue }
      if let manifest = try HostPluginDocuments.read(URL(fileURLWithPath: physical)) {
        _ = try HostPluginDocuments.fields(manifest.hostValue([]))
        return manifest
      }
    }
    return nil
  }

  func cursorInventory(_ scope: InstallScope) throws -> HostPluginInventory {
    var inventory = HostPluginInventory()
    if scope == .project {
      let document = try HostPluginDocuments.read(cursorSettings, format: Self.cursorSettingsFormat)
      for (key, value) in try HostPluginDocuments.fields(document?.hostValue(["plugins"])) {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        let id = parts.reversed().joined(separator: "@")
        guard Self.cursorSettingsKey(for: id) == key else { continue }
        let enabled = try HostPluginDocuments.boolean(HostPluginDocuments.fields(value)["enabled"])
        inventory.plugins[id] = .init(
          id: id, name: id, installed: nil, explicit: enabled, effective: enabled)
      }
      return inventory
    }

    func bundleName(_ bundle: URL) -> String? {
      guard
        (try? bundle.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]))
          .map({ $0.isDirectory == true && $0.isSymbolicLink != true }) == true,
        let manifest = try? Self.cursorManifest(at: bundle)
      else { return nil }
      return (try? manifest.hostValue(["name"])?.hostString) ?? bundle.lastPathComponent
    }

    for bundle in try HostPluginDocuments.directory(cursorPlugins.appendingPathComponent("local")) {
      guard let name = bundleName(bundle) else { continue }
      let id = bundle.lastPathComponent
      inventory.plugins[id] = .init(
        id: id, name: name, installed: true, effective: true, locations: [bundle])
    }

    let cache = cursorPlugins.appendingPathComponent("cache")
    func children(_ directory: URL) throws -> [URL] {
      try HostPluginDocuments.directory(directory).filter {
        let values = try $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values.isDirectory == true && values.isSymbolicLink != true
      }
    }
    func record(_ id: String, bundles: [URL]) {
      guard let first = bundles.first, let name = bundleName(first),
        inventory.plugins[id]?.effective != true
      else { return }
      inventory.plugins[id] = .init(
        id: id, name: name, installed: true, locations: bundles)
    }
    for market in try children(cache) {
      if bundleName(market) != nil {
        record(market.lastPathComponent, bundles: [market])
        continue
      }
      for plugin in try children(market) {
        let id = plugin.lastPathComponent + "@" + market.lastPathComponent
        let bundles =
          try bundleName(plugin) != nil
          ? [plugin]
          : children(plugin).filter {
            bundleName($0) != nil
          }
        record(id, bundles: bundles)
      }
    }
    return inventory
  }
}
