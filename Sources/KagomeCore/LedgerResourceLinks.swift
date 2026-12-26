import Foundation

extension LedgerResources {
  /// Validates the graph in the coordinates used by materialization, before any writes.
  /// Supporting entries extend ownership to the source root; otherwise the selected tree is root.
  package static func validatedEntries(_ resource: LedgerResource) throws -> [String: LedgerEntry] {
    var entries: [String: LedgerEntry] = [:]
    for entry in resource.support {
      try ledgerPath(entry.path)
      guard entries.updateValue(entry, forKey: entry.path) == nil else {
        throw CoreError.invalidState("conflicting resource support")
      }
    }
    var selected = "."
    if !resource.support.isEmpty, resource.path != "." {
      let parts = resource.path.utf8.split(separator: 47).map {
        String(decoding: $0, as: UTF8.self)
      }
      let parent = try walkResourcePath(parts.dropLast().joined(separator: "/")) { path in
        if let entry = entries[path] { return entry }
        let directory = LedgerEntry(path: path, kind: .directory, executable: false)
        entries[path] = directory
        return directory
      }
      selected = parent == "." ? parts.last! : parent + "/" + parts.last!
    }
    if !resource.support.isEmpty, entries["."] == nil {
      entries["."] = .init(path: ".", kind: .directory, executable: false)
    }
    for var entry in resource.entries {
      if selected != "." {
        entry.path = entry.path == "." ? selected : selected + "/" + entry.path
      }
      try ledgerPath(entry.path)
      guard entries[entry.path] == nil || entries[entry.path] == entry else {
        throw CoreError.invalidState("conflicting resource support")
      }
      entries[entry.path] = entry
    }
    for path in entries.keys where path != "." {
      guard entries["."]?.kind == .directory,
        ancestors(of: path).allSatisfy({ entries[$0]?.kind == .directory })
      else { throw CoreError.invalidState("resource ancestor is not a directory") }
    }
    for entry in entries.values where entry.kind == .symlink {
      guard entry.path != "." else {
        throw CoreError.invalidState("resource root link escapes tree")
      }
      _ = try walkResourcePath(entry.path) { entries[$0] }
    }
    return entries
  }

  /// Locked support graphs already use source-root coordinates.
  static func pinEntries(_ resource: LedgerResource) throws -> [LedgerEntry] {
    let entries = try validatedEntries(resource).values
    guard resource.support.isEmpty, resource.path != "." else { return Array(entries) }
    return entries.map { entry in
      var positioned = entry
      positioned.path = entry.path == "." ? resource.path : resource.path + "/" + entry.path
      return positioned
    }
  }

  static func ancestors(of path: String) -> [String] {
    let bytes = path.utf8
    return bytes.indices.compactMap { index in
      bytes[index] == 47 ? String(decoding: bytes[..<index], as: UTF8.self) : nil
    }
  }

  static func walkResourcePath(
    _ spelling: String, lookup: (String) throws -> LedgerEntry?,
    visit: (LedgerEntry, Bool) throws -> Void = { _, _ in }
  ) throws -> String {
    enum Step {
      case part(String)
      case finish(String)
    }
    func parts(_ spelling: String) -> [Step] {
      spelling.utf8.split(separator: 47).reversed().map {
        .part(String(decoding: $0, as: UTF8.self))
      }
    }
    var pending = parts(spelling)
    var path: [String] = []
    var active = Set<String>()
    var directory = true
    var hops = 0
    while let step = pending.popLast() {
      switch step {
      case .finish(let link):
        active.remove(link)
      case .part(let part):
        guard directory else {
          throw CoreError.invalidState("resource link traverses non-directory")
        }
        if part == "." { continue }
        if part == ".." {
          guard path.popLast() != nil else {
            throw CoreError.invalidState("resource link escapes tree")
          }
          continue
        }
        let candidate = (path + [part]).joined(separator: "/")
        guard let entry = try lookup(candidate) else {
          throw CoreError.invalidState("resource link has missing support: " + candidate)
        }
        try visit(entry, !active.isEmpty)
        if entry.kind == .symlink {
          guard active.insert(candidate).inserted, hops < 32 else {
            throw CoreError.invalidState("resource link cycle")
          }
          guard let link = entry.link, !link.isEmpty, !link.hasPrefix("/"), !link.contains("\0"),
            !link.contains("\\")
          else { throw CoreError.invalidState("invalid resource link") }
          hops += 1
          pending.append(.finish(candidate))
          if link.utf8.last == 47 { pending.append(.part(".")) }
          pending += parts(link)
        } else {
          path.append(part)
          directory = entry.kind == .directory
        }
      }
    }
    return path.isEmpty ? "." : path.joined(separator: "/")
  }
}
