import AgentsCore
import Foundation

/// A validated byte-preserving migration. Preview never opens a writer or recovers state.
public struct ManifestMigration: Sendable {
  public let bytes: [UInt8]
  public let changes: Int

  public static func migrate(
    scope: InstallScope = .project, environment: RuntimeEnvironment = .init(), dryRun: Bool = true
  ) throws -> Self {
    let store = StateStore(scope: scope, environment: environment)
    func prepare(_ baseline: StatePrecondition) throws -> Self {
      guard let data = try store.declarationBytes(prepared: baseline) else {
        throw CoreError.notFound(store.declarationURL.path)
      }
      return try preview(
        bytes: Array(data), identity: .init(store.declarationURL.path),
        scope: scope, environment: environment)
    }
    let candidate = try store.withReadLock { try prepare(StatePrecondition(store: store)) }
    if dryRun || candidate.changes == 0 { return candidate }
    return try store.withLock(createIfMissing: false) {
      let baseline = try StatePrecondition(store: store)
      let result = try prepare(baseline)
      guard candidate.bytes == result.bytes else {
        throw CoreError.invalidState(
          "agents.yaml changed during migration. Run agents manifest migrate again.")
      }
      let transaction = FileTransaction(store: store)
      try store.stageDeclaration(
        .init(bytes: Data(result.bytes)), in: transaction, prepared: baseline)
      try transaction.commit()
      return result
    }
  }

  public static func preview(
    bytes: [UInt8], identity: DocumentIdentity, scope: InstallScope = .project,
    environment: RuntimeEnvironment = .init()
  ) throws -> Self {
    let source = SourceText(bytes, identity: identity)
    let root = try YAMLParser.parse(source).root
    var edits: [(Range<Int>, String)] = []
    var claude: [YAMLNode] = []
    var changes = 0
    for node in root.pluginCandidates {
      guard let key = node.pairs?.first(where: { $0.key.text == "kind" })?.key,
        let kind = node.field("kind"), let migration = node.pluginMigration
      else { continue }
      func replace(_ scalar: YAMLNode, with text: String) {
        let quote = source.spelling(scalar.range).prefix(1)
        let quoted = quote == "'" || quote == "\""
        edits.append((scalar.range, quoted ? "\(quote)\(text)\(quote)" : text))
      }
      if kind.text == "hostPlugin" { replace(kind, with: "plugin") }
      if let mode = node.field("mode") {
        guard mode.text == "native", kind.text == "plugin",
          let recipients = node.field("agents")?.items, !recipients.isEmpty,
          recipients.allSatisfy({ recipient in
            recipient.text == "claude-code"
              || (scope == .user && ["cursor", "gemini-cli"].contains(recipient.text ?? ""))
          })
        else {
          throw source.failure(
            "manifest.migration", "Select a supported host and scope or use mode: components.",
            mode.range.lowerBound)
        }
        if recipients.contains(where: { $0.text == "claude-code" }) { claude.append(node) }
        replace(mode, with: migration)
      } else {
        let offset = key.range.lowerBound
        let newline =
          bytes.firstIndex(of: 10).map { $0 > 0 && bytes[$0 - 1] == 13 } == true ? "\r\n" : "\n"
        let separator =
          node.flow
          ? ", " : newline + String(repeating: " ", count: source.span(key.range).column - 1)
        edits.append((offset..<offset, "mode: " + migration + separator))
      }
      changes += 1
    }
    var result: [UInt8] = []
    var start = 0
    for (range, value) in edits.sorted(by: { $0.0.lowerBound < $1.0.lowerBound }) {
      result += bytes[start..<range.lowerBound]
      result += value.utf8
      start = range.upperBound
    }
    result += bytes[start...]
    let document = try DeclarationDocument(
      bytes: result, identity: identity, role: scope == .user ? .user : .repository)
    let declaration = try ManifestProjection.declaration(of: document, environment: environment)
    for node in claude {
      guard
        try verifiedClaudeMapping(
          node, declaration: declaration, scope: scope, environment: environment)
      else {
        throw source.failure(
          "manifest.migration",
          "Standalone Claude bundle has no verified marketplace mapping. Add a matching .claude-plugin/marketplace.json entry or choose mode: components before running agents manifest migrate.",
          node.range.lowerBound)
      }
    }
    return Self(bytes: result, changes: changes)
  }

  private static func verifiedClaudeMapping(
    _ node: YAMLNode, declaration: Declaration, scope: InstallScope, environment: RuntimeEnvironment
  ) throws -> Bool {
    guard let alias = node.field("source")?.text, let path = node.field("path")?.text else {
      return false
    }
    let root: URL
    let source = declaration.sources[alias]
    if alias == "." {
      root =
        scope == .project
        ? environment.projectDirectory
        : StateStore(scope: scope, environment: environment).directory
    } else {
      guard let source, source.kind == .local, source.requirement == nil else { return false }
      root = source.localURL(environment: environment)
    }
    let discovery = try PathSafety.resolvedChild(base: root, subpath: source?.path ?? ".")
    let bundle = try PathSafety.resolvedChild(base: discovery, subpath: path)
    func json(_ url: URL) throws -> [String: Any]? {
      guard
        let data = try TargetPrecondition.readingFile(
          url, maximumFileBytes: ManifestLimits.Input.bytes
        ).bytes
      else { return nil }
      return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
    guard let physical = PathSafety.realPath(bundle.path),
      let base = PathSafety.realPath(root.path),
      PathSafety.isContained(physical, in: base),
      let name = try json(bundle.appendingPathComponent(".claude-plugin/plugin.json"))?["name"]
        as? String,
      name == node.field("name")?.text
    else { return false }
    for directory in [discovery, root] {
      guard
        let catalog = try json(directory.appendingPathComponent(".claude-plugin/marketplace.json")),
        let market = catalog["name"] as? String, !market.isEmpty,
        let entries = catalog["plugins"] as? [[String: Any]]
      else { continue }
      let prefix = (catalog["metadata"] as? [String: Any])?["pluginRoot"] as? String
      let parent = try PathSafety.resolvedChild(base: directory, subpath: prefix ?? ".")
      let matches = try entries.filter { entry in
        let local = entry["source"] as? [String: String]
        guard
          let relative = entry["source"] as? String
            ?? (local?["source"] == "local" ? local?["path"] : nil)
        else { return false }
        return try PathSafety.realPath(
          PathSafety.resolvedChild(base: parent, subpath: relative).path) == physical
      }
      if !matches.isEmpty { return matches.count == 1 && matches[0]["name"] as? String == name }
    }
    return false
  }
}

extension YAMLNode {
  fileprivate func field(_ name: String) -> YAMLNode? {
    pairs?.first { $0.key.text == name }?.value
  }

  var pluginCandidates: [YAMLNode] {
    (field("components")?.items ?? [])
      + (field("profiles")?.pairs ?? []).flatMap {
        $0.value.field("components")?.items ?? []
      }
      + (field("groups")?.pairs ?? []).flatMap {
        $0.value.field("components")?.items ?? []
      }
  }

  var pluginMigration: String? {
    switch field("kind")?.text {
    case "hostPlugin": return "host"
    case "plugin":
      if field("mode")?.text == "native" { return "host" }
      if field("mode") == nil, field("source") != nil, field("path") != nil { return "components" }
      return nil
    default: return nil
    }
  }
}
