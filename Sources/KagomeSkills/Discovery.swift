import Foundation
import KagomeCore
import Yams

public struct Skill: Codable, Equatable, Sendable {
  public var name: String
  public var description: String
  public var path: String
  public var skillFile: String
  public var pluginName: String?

  public init(
    name: String, description: String, path: String, skillFile: String, pluginName: String? = nil
  ) {
    self.name = name
    self.description = description
    self.path = path
    self.skillFile = skillFile
    self.pluginName = pluginName
  }
}

package typealias SkillMemberSelection = @Sendable (_ name: String?, _ directory: String) -> Bool

struct DiscoveryOptions: Sendable {
  var includeInternal: Bool
  var fullDepth: Bool
  var strict = false
  var selecting: SkillMemberSelection?

  init(includeInternal: Bool = false, fullDepth: Bool = false) {
    self.includeInternal = includeInternal
    self.fullDepth = fullDepth
  }
}

enum Discovery {
  private static let skipDirectories = Set([
    "node_modules", ".git", "dist", "build", "__pycache__", "__pypackages__",
  ])

  static func parseSkill(at skillFile: URL, includeInternal: Bool = false, strict: Bool = false)
    throws -> Skill?
  {
    let content = try FileSystem.withAccessErrors(at: skillFile) {
      try String(contentsOf: skillFile, encoding: .utf8)
    }
    return try parseSkill(content, at: skillFile, includeInternal: includeInternal, strict: strict)
  }

  static func parseSkill(
    _ content: String, at skillFile: URL, includeInternal: Bool, strict: Bool,
    selecting: SkillMemberSelection? = nil, diagnosticPath: String? = nil
  ) throws -> Skill? {
    let directory = skillFile.deletingLastPathComponent()
    let path = diagnosticPath ?? skillFile.lastPathComponent
    let data: [String: Any]
    do {
      data = try parseFrontmatter(content)
    } catch {
      if strict, selecting?(nil, directory.lastPathComponent) ?? true {
        throw CoreError.invalidSource("\(path): malformed front matter: \(error)")
      }
      return nil
    }
    let name = (data["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    let validate =
      strict
      && (selecting?(name.map(TextSanitizer.sanitizeMetadata), directory.lastPathComponent) ?? true)
    if validate {
      _ = try producerCondition(data, file: skillFile, content: content, diagnosticPath: path)
    }
    guard let name,
      let description = data["description"] as? String,
      !description.isEmpty
    else {
      if validate { throw CoreError.invalidSource("\(path) requires name and description") }
      return nil
    }

    if let metadata = data["metadata"] as? [String: Any],
      metadata["internal"] as? Bool == true,
      !includeInternal
    {
      return nil
    }

    return Skill(
      name: TextSanitizer.sanitizeMetadata(name),
      description: TextSanitizer.sanitizeMetadata(description),
      path: directory.path,
      skillFile: skillFile.path
    )
  }

  static func discover(
    in base: URL, subpath: String? = nil, options: DiscoveryOptions = DiscoveryOptions(),
    snapshot: SourceSnapshot? = nil
  ) throws -> [Skill] {
    let searchRoot =
      try subpath.map { try PathSafety.resolvedChild(base: base, subpath: $0) } ?? base
    let plugins = try pluginSkills(base: searchRoot, snapshot: snapshot)
    let projectInstalledSkillNames = projectInstalledAgentSkillNames(base: searchRoot)
    var skills: [Skill] = []
    var seen = Set<String>()

    @discardableResult
    func addSkillDirectory(_ directory: URL) throws -> Bool {
      let skillFile = directory.appendingPathComponent("SKILL.md")
      guard FileManager.default.fileExists(atPath: skillFile.path) else { return false }
      let parsed: Skill?
      if options.strict {
        let path = PathSafety.relativePath(skillFile.path, to: base.path)
        let bytes = try FileSystem.read(at: skillFile)
        guard let content = String(data: bytes, encoding: .utf8) else {
          if options.selecting?(nil, directory.lastPathComponent) ?? true {
            throw CoreError.invalidSource("\(path) must be UTF-8")
          }
          return false
        }
        parsed = try parseSkill(
          content, at: skillFile, includeInternal: options.includeInternal, strict: true,
          selecting: options.selecting, diagnosticPath: path)
      } else {
        parsed = try parseSkill(at: skillFile, includeInternal: options.includeInternal)
      }
      guard var skill = parsed else { return false }
      let key = skill.name.lowercased()
      guard !seen.contains(key) else { return true }
      if isProjectInstalledAgentSkill(directory, base: searchRoot),
        projectInstalledSkillNames.contains(PathSafety.sanitizeName(skill.name))
      {
        return false
      }
      skill.pluginName = plugins.groups[directory.standardizedFileURL.path]
      skills.append(skill)
      seen.insert(key)
      return true
    }

    try addSkillDirectory(searchRoot)
    if !skills.isEmpty, !options.fullDepth {
      return skills
    }

    var priorityDirectories = [
      searchRoot,
      searchRoot.appendingPathComponent("skills"),
      searchRoot.appendingPathComponent("skills/.curated"),
      searchRoot.appendingPathComponent("skills/.experimental"),
      searchRoot.appendingPathComponent("skills/.system"),
      searchRoot.appendingPathComponent(".agents/skills"),
      searchRoot.appendingPathComponent(".claude/skills"),
      searchRoot.appendingPathComponent(".codex/skills"),
      searchRoot.appendingPathComponent(".opencode/skills"),
    ]
    priorityDirectories.append(contentsOf: plugins.directories)

    for directory in priorityDirectories {
      let candidates =
        directory.standardizedFileURL.path == searchRoot.standardizedFileURL.path
        ? directSkillDirectories(directory)
        : boundedSkillContainerDirectories(directory)
      for candidate in candidates {
        try addSkillDirectory(candidate)
      }
    }

    if skills.isEmpty || options.fullDepth {
      for directory in recursiveSkillDirectories(under: searchRoot) {
        try addSkillDirectory(directory)
      }
    }

    return skills
  }

  static func filter(_ skills: [Skill], names: [String]) -> [Skill] {
    guard !names.isEmpty else { return [] }
    let wanted = Set(names.map { $0.lowercased() })
    return skills.filter {
      wanted.contains($0.name.lowercased())
        || wanted.contains(PathSafety.sanitizeName($0.name))
        || wanted.contains(URL(fileURLWithPath: $0.path).lastPathComponent.lowercased())
    }
  }

  static func producerCondition(
    _ data: [String: Any], file: URL, content: String, diagnosticPath: String? = nil
  ) throws -> DeclarationCondition {
    var result = DeclarationCondition()
    let lines = content.components(separatedBy: "\n")
    for key in ["agents", "platforms", "scopes"] {
      guard let raw = data[key] else { continue }
      let line = (lines.firstIndex { $0.hasPrefix(key + ":") } ?? 0) + 1
      do {
        guard let values = raw as? [String] else {
          throw CoreError.invalidSource("producer '\(key)' must be a string list")
        }
        result = result.intersecting(try .restrictions([key: values]))
      } catch {
        throw CoreError.invalidSource(
          "\(diagnosticPath ?? file.lastPathComponent):\(line): \(error)")
      }
    }
    return result
  }

  static func parseFrontmatter(_ raw: String) throws -> [String: Any] {
    guard raw.hasPrefix("---") else { return [:] }
    let pattern = #"^---\r?\n([\s\S]*?)\r?\n---\r?\n?"#
    guard let regex = try? NSRegularExpression(pattern: pattern),
      let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
      let range = Range(match.range(at: 1), in: raw)
    else {
      return [:]
    }
    let yaml = TextSanitizer.stripTerminalEscapes(String(raw[range]))
    return (try Yams.load(yaml: yaml) as? [String: Any]) ?? [:]
  }

  private static func recursiveSkillDirectories(under root: URL) -> [URL] {
    guard
      let enumerator = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsPackageDescendants]
      )
    else {
      return []
    }

    var directories: [URL] = []
    for case let url as URL in enumerator {
      if skipDirectories.contains(url.lastPathComponent) {
        enumerator.skipDescendants()
        continue
      }
      guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
        continue
      }
      if FileManager.default.fileExists(atPath: url.appendingPathComponent("SKILL.md").path) {
        directories.append(url)
      }
    }
    return directories
  }

  private static func boundedSkillContainerDirectories(_ container: URL) -> [URL] {
    guard
      let entries = try? FileManager.default.contentsOfDirectory(
        at: container,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsPackageDescendants])
    else {
      return []
    }

    var directories: [URL] = []
    for entry in entries.sorted(by: { $0.path < $1.path }) {
      guard isDirectory(entry), !skipDirectories.contains(entry.lastPathComponent) else {
        continue
      }
      if FileManager.default.fileExists(atPath: entry.appendingPathComponent("SKILL.md").path) {
        directories.append(entry)
        continue
      }
      guard
        let nested = try? FileManager.default.contentsOfDirectory(
          at: entry,
          includingPropertiesForKeys: [.isDirectoryKey],
          options: [.skipsPackageDescendants])
      else {
        continue
      }
      for child in nested.sorted(by: { $0.path < $1.path })
      where isDirectory(child) && !skipDirectories.contains(child.lastPathComponent)
        && FileManager.default.fileExists(atPath: child.appendingPathComponent("SKILL.md").path)
      {
        directories.append(child)
      }
    }
    return directories
  }

  private static func directSkillDirectories(_ container: URL) -> [URL] {
    guard
      let entries = try? FileManager.default.contentsOfDirectory(
        at: container,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsPackageDescendants])
    else {
      return []
    }
    return entries.sorted(by: { $0.path < $1.path }).filter {
      isDirectory($0) && !skipDirectories.contains($0.lastPathComponent)
        && FileManager.default.fileExists(atPath: $0.appendingPathComponent("SKILL.md").path)
    }
  }

  private static func isDirectory(_ url: URL) -> Bool {
    (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
  }

  private static func pluginSkills(base: URL, snapshot: SourceSnapshot?) throws
    -> (directories: [URL], groups: [String: String])
  {
    var directories: [URL] = []
    var groups: [String: String] = [:]
    let decoder = JSONDecoder()
    let maximumManifestBytes = 16 * 1024 * 1024

    func metadataBytes(_ path: String) throws -> Data? {
      let candidate = base.appendingPathComponent(path)
      let source: URL
      if let snapshot {
        // Discovery already expanded this subtree. Only an on-disk entry can supply metadata.
        var info = stat()
        if lstat(candidate.path, &info) != 0, errno == ENOENT || errno == ENOTDIR {
          return nil
        }
        source = try snapshot.discoveryResource(path, recursive: false, optional: true)
        guard FileManager.default.fileExists(atPath: source.path) else { return nil }
      } else {
        source = candidate
      }
      let file = source.resolvingSymlinksInPath()
      guard !isDirectory(file) else { return nil }
      let input = try TargetPrecondition.readingFile(file, maximumFileBytes: maximumManifestBytes)
      return input.bytes
    }

    func add(_ root: URL, name: String?, skills: [String], prefer: Bool = false) {
      for path in skills where path.hasPrefix("./") {
        let skill = root.appendingPathComponent(path).standardizedFileURL
        guard PathSafety.isContained(skill, in: base) else { continue }
        directories.append(skill.deletingLastPathComponent())
        if let name, prefer || groups[skill.path] == nil { groups[skill.path] = name }
      }
      directories.append(root.appendingPathComponent("skills"))
    }

    for path in [".claude-plugin/marketplace.json", ".agents/plugins/marketplace.json"] {
      guard let data = try metadataBytes(path),
        let manifest = try? decoder.decode(MarketplaceManifest.self, from: data)
      else { continue }
      let root = manifest.metadata?.pluginRoot
      guard root == nil || root?.hasPrefix("./") == true else { continue }
      for plugin in manifest.plugins ?? [] {
        let local =
          path == ".agents/plugins/marketplace.json" ? plugin.sourceObject?.localPath : nil
        guard plugin.sourceObject == nil || local != nil else { continue }
        let source = plugin.source ?? local
        guard isAllowedMarketplaceSource(source, pluginRoot: root) else { continue }
        let directory = base.appendingPathComponent(root ?? ".")
          .appendingPathComponent(source ?? ".").standardizedFileURL
        guard PathSafety.isContained(directory, in: base) else { continue }
        add(directory, name: plugin.name, skills: plugin.skills ?? [])
      }
    }

    for path in [".claude-plugin/plugin.json", "plugin.json"] {
      guard let data = try metadataBytes(path),
        let manifest = try? decoder.decode(PluginManifest.self, from: data),
        path != "plugin.json" || manifest.schema == AgentPluginManifest.schema
      else { continue }
      add(base, name: manifest.name, skills: manifest.skills ?? [], prefer: path != "plugin.json")
    }

    return (directories, groups)
  }

  private static func isAllowedMarketplaceSource(_ source: String?, pluginRoot: String?) -> Bool {
    guard let source else { return true }
    if source.hasPrefix("./") {
      return true
    }
    return pluginRoot?.hasPrefix("./") == true && !source.hasPrefix("/") && !source.contains("..")
  }

  private static func isProjectInstalledAgentSkill(_ directory: URL, base: URL) -> Bool {
    PathSafety.isContained(
      directory,
      in: base.appendingPathComponent(".agents/skills").standardizedFileURL)
  }

  private static func projectInstalledAgentSkillNames(base: URL) -> Set<String> {
    let environment = RuntimeEnvironment(projectDirectory: base)
    // Source-owned resolved state is only a hint for excluding installed copies.
    let lock = try? StateStore(scope: .project, environment: environment).readResolved()
    return Set(lock?.skills.keys.map { $0 } ?? [])
  }
}

private struct MarketplaceManifest: Decodable {
  var metadata: Metadata?
  var plugins: [PluginEntry]?

  struct Metadata: Decodable {
    var pluginRoot: String?
  }
}

private struct PluginEntry: Decodable {
  var source: String?
  var sourceObject: SourceObject?
  var skills: [String]?
  var name: String?

  enum CodingKeys: String, CodingKey {
    case source
    case skills
    case name
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    source = try? container.decode(String.self, forKey: .source)
    sourceObject = try? container.decode(SourceObject.self, forKey: .source)
    skills = try? container.decode([String].self, forKey: .skills)
    name = try? container.decode(String.self, forKey: .name)
  }

  struct SourceObject: Decodable {
    var source: String?
    var repo: String?
    var path: String?

    var localPath: String? { source == "local" ? path : nil }
  }
}

private struct PluginManifest: Decodable {
  var schema: String?
  enum CodingKeys: String, CodingKey {
    case schema = "$schema"
    case skills, name
  }

  var skills: [String]?
  var name: String?
}
