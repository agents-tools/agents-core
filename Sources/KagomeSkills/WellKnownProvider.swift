import Foundation
import KagomeCore
import Yams

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

struct WellKnownRemoteSkill: Equatable, Sendable {
  var installName: String
  var description: String
  var sourceURL: URL
  var digest: String?
  var files: [String: Data]
  var executableFlags: [String: Bool]
  var artifact: LockedArtifact
  var payloads: [String: Data]

  init(
    installName: String, description: String, sourceURL: URL, digest: String? = nil,
    files: [String: Data], artifact: LockedArtifact? = nil, payloads: [String: Data] = [:],
    executableFlags: [String: Bool] = [:]
  ) {
    self.installName = installName
    self.description = description
    self.sourceURL = sourceURL
    self.digest = digest
    self.files = files
    self.executableFlags = executableFlags
    self.artifact =
      artifact
      ?? LockedArtifact(type: .skillMD, url: sourceURL.absoluteString, digest: digest ?? "")
    self.payloads =
      payloads.isEmpty && digest != nil ? [digest!: files["SKILL.md"] ?? Data()] : payloads
  }
}

struct WellKnownProvider: Sendable {
  private static let maxArchiveFiles = 1000
  private static let maxArchiveUnpackedBytes = 50 * 1024 * 1024

  var fetch: @Sendable (URL) throws -> Data
  private let sourceAccess: SourceAccessConfiguration
  private let sourcePolicy: EffectiveSourcePolicy
  private let temporaryBase: URL
  private let requireOrigin: (@Sendable (SourceOrigin) throws -> Void)?

  init(
    sourcePolicy: EffectiveSourcePolicy = .init(),
    sourceAccess: SourceAccessConfiguration = .init(),
    temporaryBase: URL = FileManager.default.temporaryDirectory,
    fetch: @escaping @Sendable (URL) throws -> Data = { url in try Data(contentsOf: url) }
  ) {
    self.fetch = fetch
    self.sourcePolicy = sourcePolicy
    self.sourceAccess = sourceAccess
    self.temporaryBase = temporaryBase
    requireOrigin = nil
  }

  static func guarded(
    sourcePolicy: EffectiveSourcePolicy, sourceAccess: SourceAccessConfiguration,
    requireOrigin: @escaping @Sendable (SourceOrigin) throws -> Void
  ) -> Self {
    Self(
      guardedSourcePolicy: sourcePolicy, sourceAccess: sourceAccess, requireOrigin: requireOrigin)
  }

  private init(
    guardedSourcePolicy: EffectiveSourcePolicy, sourceAccess: SourceAccessConfiguration,
    requireOrigin: @escaping @Sendable (SourceOrigin) throws -> Void
  ) {
    fetch = { url in try Data(contentsOf: url) }
    sourcePolicy = guardedSourcePolicy
    self.sourceAccess = sourceAccess
    temporaryBase = FileManager.default.temporaryDirectory
    self.requireOrigin = requireOrigin
  }

  private func read(_ url: URL) throws -> Data {
    try sourceAccess.requireDirectHTTP(url, policy: sourcePolicy)
    if sourcePolicy.isConfigured || requireOrigin != nil {
      return try PolicyHTTPRead.fetch(url, policy: sourcePolicy, requireOrigin: requireOrigin)
    }
    return try fetch(url)
  }

  func indexURLCandidates(for rawURL: String) throws -> [(
    index: URL, base: URL, wellKnownPath: String
  )] {
    guard let url = URL(string: rawURL), let scheme = url.scheme, let host = url.host else {
      throw CoreError.invalidSource("invalid well-known URL: \(rawURL)")
    }
    let basePath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let pathPrefix = basePath.isEmpty ? "" : "/" + basePath
    let root = "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
    let paths = [".well-known/agent-skills", ".well-known/skills"]
    var candidates: [(URL, URL, String)] = []
    for wellKnownPath in paths {
      candidates.append(
        (
          URL(string: "\(root)\(pathPrefix)/\(wellKnownPath)/index.json")!,
          URL(string: "\(root)\(pathPrefix)")!,
          wellKnownPath
        ))
      if !pathPrefix.isEmpty {
        candidates.append(
          (
            URL(string: "\(root)/\(wellKnownPath)/index.json")!,
            URL(string: root)!,
            wellKnownPath
          ))
      }
    }
    return candidates
  }

  func fetchAllSkills(from rawURL: String, names: [String]? = nil, exclude: [String] = []) throws
    -> [WellKnownRemoteSkill]
  {
    if let direct = try fetchDirectSkillMD(from: rawURL) {
      return [direct]
    }
    var lastError: Error?
    for candidate in try indexURLCandidates(for: rawURL) {
      let index: WellKnownIndex
      do {
        index = try JSONDecoder().decode(WellKnownIndex.self, from: read(candidate.index))
      } catch let error as OrganizationPolicyFailure {
        throw error
      } catch let error as SourcePolicyFailure {
        throw error
      } catch is UnrecordedSourceRedirect {
        throw UnrecordedSourceRedirect()
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        lastError = error
        continue
      }
      return try normalize(
        index: index, indexURL: candidate.index, baseURL: candidate.base,
        wellKnownPath: candidate.wellKnownPath, names: names, exclude: exclude)
    }
    if let lastError {
      throw lastError
    }
    return []
  }

  private func fetchDirectSkillMD(from rawURL: String) throws -> WellKnownRemoteSkill? {
    guard let url = URL(string: rawURL), url.path.lowercased().hasSuffix("skill.md") else {
      return nil
    }
    let data = try read(url)
    let text = String(data: data, encoding: .utf8) ?? ""
    let metadata = try parseFrontmatter(text)
    let fallbackName = url.deletingLastPathComponent().lastPathComponent
    let name = metadata.name ?? PathSafety.sanitizeName(fallbackName)
    let description = metadata.description ?? "Well-known skill"
    return WellKnownRemoteSkill(
      installName: PathSafety.sanitizeName(name),
      description: TextSanitizer.sanitizeMetadata(description),
      sourceURL: url,
      digest: "sha256:" + FileHash.sha256Hex(data: data),
      files: ["SKILL.md": data]
    )
  }

  private func normalize(
    index: WellKnownIndex, indexURL: URL, baseURL: URL, wellKnownPath: String, names: [String]?,
    exclude: [String]
  )
    throws -> [WellKnownRemoteSkill]
  {
    switch index {
    case .v1(let entries):
      return try entries.filter { (names?.contains($0.name) ?? true) && !exclude.contains($0.name) }
        .map { entry in
          var files: [String: Data] = [:]
          var records: [ArtifactFile] = []
          var payloads: [String: Data] = [:]
          for file in entry.files {
            let safe = try PathSafety.sanitizeSubpath(file)
            let fileURL =
              baseURL
              .appendingPathComponent(wellKnownPath)
              .appendingPathComponent(entry.name)
              .appendingPathComponent(safe)
            let data = try read(fileURL)
            files[safe] = data
            let digest = "sha256:" + FileHash.sha256Hex(data: data)
            records.append(ArtifactFile(url: fileURL.absoluteString, path: safe, digest: digest))
            payloads[digest] = data
          }
          return WellKnownRemoteSkill(
            installName: entry.name,
            description: entry.description,
            sourceURL: baseURL.appendingPathComponent(wellKnownPath).appendingPathComponent(
              entry.name
            ).appendingPathComponent("SKILL.md"),
            files: files,
            artifact: LockedArtifact(
              type: .files, url: indexURL.absoluteString,
              digest: try LockedArtifact.filesDigest(records), files: records),
            payloads: payloads
          )
        }
    case .v2(let entries):
      return try entries.filter { (names?.contains($0.name) ?? true) && !exclude.contains($0.name) }
        .map { entry in
          guard let artifactURL = URL(string: entry.url, relativeTo: indexURL)?.absoluteURL else {
            throw CoreError.invalidSource("invalid artifact URL: \(entry.url)")
          }
          let data = try read(artifactURL)
          try verifyDigest(data: data, expected: entry.digest)
          let files: [String: Data]
          let executableFlags: [String: Bool]
          switch entry.type {
          case "skill-md":
            files = ["SKILL.md": data]
            executableFlags = [:]
          case "archive":
            let unpacked = try unpackArchive(data, artifactURL: artifactURL)
            files = unpacked.files
            executableFlags = unpacked.executableFlags
          default:
            throw CoreError.invalidSource("unsupported well-known artifact type: \(entry.type)")
          }
          return WellKnownRemoteSkill(
            installName: entry.name,
            description: entry.description,
            sourceURL: artifactURL,
            digest: entry.digest,
            files: files,
            artifact: LockedArtifact(
              type: entry.type == "archive" ? .archive : .skillMD, url: artifactURL.absoluteString,
              digest: entry.digest),
            payloads: [entry.digest: data], executableFlags: executableFlags
          )
        }
    }
  }

  func restore(_ artifact: LockedArtifact, cache: SourceCache) throws -> (
    files: [String: Data], payloads: [String: Data]
  ) {
    try artifact.validate()
    var payloads: [String: Data] = [:]
    func download(_ url: String, digest: String) throws -> Data {
      guard let destination = URL(string: url) else { throw SourceAccessError.invalidRepository }
      try sourceAccess.requireDirectHTTP(destination, policy: sourcePolicy)
      try cache.store.environment.sourceAccess.requireDirectHTTP(destination)
      let cached = try cache.artifactURL(digest: digest)
      let data =
        FileManager.default.fileExists(atPath: cached.path)
        ? try FileSystem.read(at: cached) : try read(destination)
      try verifyDigest(data: data, expected: digest)
      payloads[digest] = data
      return data
    }
    switch artifact.type {
    case .skillMD:
      let data = try download(artifact.url, digest: artifact.digest)
      return (["SKILL.md": data], payloads)
    case .archive:
      let data = try download(artifact.url, digest: artifact.digest)
      return (try unpackArchive(data, artifactURL: URL(string: artifact.url)!).files, payloads)
    case .files:
      let records = artifact.files ?? []
      guard try LockedArtifact.filesDigest(records) == artifact.digest else {
        throw CoreError.invalidState("files artifact digest mismatch")
      }
      var files: [String: Data] = [:]
      for record in records { files[record.path] = try download(record.url, digest: record.digest) }
      return (files, payloads)
    }
  }

  private func verifyDigest(data: Data, expected: String) throws {
    guard expected.hasPrefix("sha256:") else {
      throw CoreError.invalidSource("unsupported digest format: \(expected)")
    }
    let actual = "sha256:" + FileHash.sha256Hex(data: data)
    guard actual == expected else {
      throw CoreError.invalidSource("well-known digest mismatch")
    }
  }

  private func parseFrontmatter(_ raw: String) throws -> (name: String?, description: String?) {
    guard raw.hasPrefix("---") else {
      return (nil, nil)
    }
    let pattern = #"^---\r?\n([\s\S]*?)\r?\n---\r?\n?"#
    guard let regex = try? NSRegularExpression(pattern: pattern),
      let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
      let range = Range(match.range(at: 1), in: raw)
    else {
      return (nil, nil)
    }
    let yaml = TextSanitizer.stripTerminalEscapes(String(raw[range]))
    let data = (try? Yams.load(yaml: yaml) as? [String: Any]) ?? [:]
    return (
      (data["name"] as? String).map(TextSanitizer.sanitizeMetadata),
      (data["description"] as? String).map(TextSanitizer.sanitizeMetadata)
    )
  }

  private func unpackArchive(_ data: Data, artifactURL: URL) throws -> (
    files: [String: Data], executableFlags: [String: Bool]
  ) {
    let zip = artifactURL.path.lowercased().hasSuffix(".zip") || data.starts(with: [0x50, 0x4b])
    return try FileSystem.withDisposableWorkspace(
      prefix: "agents-artifact-", temporaryBase: temporaryBase
    ) { tempRoot in
      let archive = tempRoot.appendingPathComponent(zip ? "artifact.zip" : "artifact.tar.gz")
      let extract = tempRoot.appendingPathComponent("extract")
      try FileSystem.createDirectory(at: extract, durable: false)
      try FileSystem.write(data, to: archive, durable: false)
      return try zip ? unpackZip(archive, into: extract) : unpackTarGz(archive, into: extract)
    }
  }

  private func unpackTarGz(_ archive: URL, into extract: URL) throws -> (
    files: [String: Data], executableFlags: [String: Bool]
  ) {
    let verboseListing = try ProcessRunner.run(
      "/usr/bin/env", arguments: ["tar", "-tvzf", archive.path]
    ).stdout
      .split(separator: "\n")
      .map(String.init)
      .filter { !$0.isEmpty }
    for line in verboseListing {
      guard let type = line.first, type == "-" || type == "d" else {
        throw CoreError.invalidSource("well-known archive contains unsupported entry type")
      }
    }

    let listing = try ProcessRunner.run("/usr/bin/env", arguments: ["tar", "-tzf", archive.path])
      .stdout
      .split(separator: "\n")
      .map(String.init)
      .filter { !$0.isEmpty && $0 != "." && $0 != "./" }
    guard listing.count <= Self.maxArchiveFiles else {
      throw CoreError.invalidSource("well-known archive has too many files")
    }
    for path in listing {
      _ = try PathSafety.sanitizeSubpath(path)
    }

    try ProcessRunner.run(
      "/usr/bin/env", arguments: ["tar", "-xzf", archive.path, "-C", extract.path])
    return try collectExtractedFiles(from: extract)
  }

  private func unpackZip(_ archive: URL, into extract: URL) throws -> (
    files: [String: Data], executableFlags: [String: Bool]
  ) {
    let verboseListing = try ProcessRunner.run(
      "/usr/bin/env", arguments: ["zipinfo", "-l", archive.path]
    ).stdout
      .split(separator: "\n")
      .map(String.init)
    for line in verboseListing where line.first == "-" || line.first == "d" || line.first == "l" {
      guard let type = line.first, type == "-" || type == "d" else {
        throw CoreError.invalidSource("well-known archive contains unsupported entry type")
      }
    }

    let listing = try ProcessRunner.run(
      "/usr/bin/env", arguments: ["unzip", "-Z", "-1", archive.path]
    ).stdout
      .split(separator: "\n")
      .map(String.init)
      .filter { !$0.isEmpty && $0 != "." && $0 != "./" }
    guard listing.count <= Self.maxArchiveFiles else {
      throw CoreError.invalidSource("well-known archive has too many files")
    }
    for path in listing {
      _ = try PathSafety.sanitizeSubpath(path)
    }

    try ProcessRunner.run(
      "/usr/bin/env", arguments: ["unzip", "-q", archive.path, "-d", extract.path])
    return try collectExtractedFiles(from: extract)
  }

  private func collectExtractedFiles(from extract: URL) throws -> (
    files: [String: Data], executableFlags: [String: Bool]
  ) {
    guard
      let enumerator = FileManager.default.enumerator(
        at: extract,
        includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
        options: [.skipsPackageDescendants]
      )
    else {
      return ([:], [:])
    }

    var totalBytes = 0
    var files: [String: Data] = [:]
    for case let url as URL in enumerator {
      guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
        continue
      }
      let relative = PathSafety.relativePath(url.path, to: extract.path)
      _ = try PathSafety.sanitizeSubpath(relative)
      let values = try url.resourceValues(forKeys: [.fileSizeKey])
      totalBytes += values.fileSize ?? 0
      guard totalBytes <= Self.maxArchiveUnpackedBytes else {
        throw CoreError.invalidSource("well-known archive exceeds unpacked size limit")
      }
      files[relative.hasPrefix("./") ? String(relative.dropFirst(2)) : relative] = try Data(
        contentsOf: url)
    }
    guard files.keys.contains(where: { $0.lowercased() == "skill.md" }) else {
      throw CoreError.invalidSource("well-known archive has no SKILL.md")
    }
    return (files, try FileHash.executableFlags(extract))
  }
}

private enum WellKnownIndex: Decodable {
  case v1([EntryV1])
  case v2([EntryV2])

  enum CodingKeys: String, CodingKey {
    case schema = "$schema"
    case skills
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let schema = try? container.decode(String.self, forKey: .schema)
    if schema == "https://schemas.agentskills.io/discovery/0.2.0/schema.json" {
      let entries = try container.decode([EntryV2].self, forKey: .skills)
      self = .v2(try entries.filterValid())
    } else if schema == nil {
      let entries = try container.decode([EntryV1].self, forKey: .skills)
      self = .v1(try entries.filterValid())
    } else {
      throw CoreError.invalidSource("unsupported well-known schema")
    }
  }
}

private struct EntryV1: Decodable {
  var name: String
  var description: String
  var files: [String]
}

private struct EntryV2: Decodable {
  var name: String
  var type: String
  var description: String
  var url: String
  var digest: String
}

extension Array where Element == EntryV1 {
  fileprivate func filterValid() throws -> [EntryV1] {
    try map { entry in
      guard isValidSkillName(entry.name), !entry.description.isEmpty, !entry.files.isEmpty else {
        throw CoreError.invalidSource("invalid legacy well-known skill entry")
      }
      guard entry.files.contains(where: { $0.lowercased() == "skill.md" }) else {
        throw CoreError.invalidSource("legacy well-known skill has no SKILL.md")
      }
      for file in entry.files {
        _ = try PathSafety.sanitizeSubpath(file)
      }
      return entry
    }
  }
}

extension Array where Element == EntryV2 {
  fileprivate func filterValid() throws -> [EntryV2] {
    try map { entry in
      guard isValidSkillName(entry.name), !entry.description.isEmpty, !entry.url.isEmpty,
        !entry.digest.isEmpty
      else {
        throw CoreError.invalidSource("invalid v0.2 well-known skill entry")
      }
      return entry
    }
  }
}

private func isValidSkillName(_ name: String) -> Bool {
  guard (1...64).contains(name.count) else { return false }
  guard name.range(of: #"^[a-z0-9-]+$"#, options: .regularExpression) != nil else { return false }
  return !name.hasPrefix("-") && !name.hasSuffix("-") && !name.contains("--")
}
