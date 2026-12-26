import Foundation
import KagomeCore

final class InstructionSources {
  /// The lock's source for a project's own instructions, which are read live and never pinned.
  static let own = "."
  /// The project's own instructions container, relative to the project root.
  static let ownContainer = ".agents/instructions"
  static let containers = ["instructions", ".agents/instructions"]

  let store: StateStore
  private var ownUnits: [InstructionUnit]?

  init(store: StateStore) {
    self.store = store
  }

  /// The project's own instructions, read from the working tree as it is.
  func own() throws -> [InstructionUnit] {
    if let ownUnits { return ownUnits }
    guard store.scope == .project else {
      throw CoreError.invalidState("own instructions exist only in project scope")
    }
    let project = store.environment.projectDirectory.resolvingSymlinksInPath()
    let directory = project.appendingPathComponent(Self.ownContainer)
    let units = try Self.unique(
      Self.files(in: directory, tree: project).map { name, file in
        let section = try Instructions.validateSource(FileSystem.read(at: file), id: name)
        return InstructionUnit(
          record: LockedSection(
            name: name, source: Self.own,
            path: PathSafety.relativePath(file.path, to: project.path), hash: section.hash),
          section: section)
      })
    ownUnits = units
    return units
  }

  /// One of the project's own instructions, read from the working tree as it is. Other files in
  /// the container are not read, so an unfinished draft affects only operations that list them.
  func own(named name: String) throws -> InstructionUnit {
    guard store.scope == .project else {
      throw CoreError.invalidState("own instructions exist only in project scope")
    }
    let project = store.environment.projectDirectory.resolvingSymlinksInPath()
    let path = Self.ownContainer + "/" + name + ".md"
    let file = project.appendingPathComponent(path)
    guard Declaration.isInstructionName(name), FileManager.default.fileExists(atPath: file.path)
    else { throw CoreError.notFound("own instructions file: \(name)") }
    try Self.requireNoLinks(file, below: project)
    let section = try Instructions.validateSource(FileSystem.read(at: file), id: name)
    return InstructionUnit(
      record: LockedSection(name: name, source: Self.own, path: path, hash: section.hash),
      section: section)
  }

  /// `alias:name` for a declared source, or nil for a bare name of the project's own instructions.
  static func split(_ reference: String) -> (alias: String, name: String)? {
    guard let colon = reference.firstIndex(of: ":") else { return nil }
    return (String(reference[..<colon]), String(reference[reference.index(after: colon)...]))
  }

  static func identity(_ record: LockedSection) -> String { record.source + ":" + record.name }

  static func contained(_ file: URL, in root: URL) throws {
    guard PathSafety.isContained(file, in: root)
    else {
      throw CoreError.unsafePath("instruction path escapes its root")
    }
  }

  /// Rejects a symbolic link at `url` or at any directory between `tree` and it.
  static func requireNoLinks(_ url: URL, below tree: URL) throws {
    var cursor = tree
    for component in PathSafety.relativePath(url.path, to: tree.path).split(separator: "/") {
      cursor.appendPathComponent(String(component))
      if (try? FileManager.default.destinationOfSymbolicLink(atPath: cursor.path)) != nil {
        throw CoreError.invalidSource(
          "instructions containers hold no symbolic links: \(PathSafety.relativePath(cursor.path, to: tree.path))"
        )
      }
    }
  }

  /// The `.md` files below a container, by name, except the target names `AGENTS.md` and
  /// `GEMINI.md`, which a project may generate there. Symbolic links and invalid names are errors.
  static func files(in directory: URL, tree: URL) throws -> [(String, URL)] {
    guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
    try contained(directory, in: tree)
    try requireNoLinks(directory, below: tree)
    var result: [(String, URL)] = []
    func walk(_ directory: URL, prefix: String) throws {
      let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]
      for entry in try FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: keys
      ).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
        let values = try entry.resourceValues(forKeys: Set(keys))
        let component = entry.lastPathComponent
        if values.isSymbolicLink == true {
          throw CoreError.invalidSource(
            "instructions containers hold no symbolic links: \(prefix + component)")
        }
        if values.isDirectory == true {
          try walk(entry, prefix: prefix + component + "/")
        } else if values.isRegularFile == true, entry.pathExtension == "md",
          !["AGENTS.md", "GEMINI.md"].contains(component)
        {
          let name = prefix + entry.deletingPathExtension().lastPathComponent
          guard Declaration.isInstructionName(name) else {
            throw CoreError.invalidSource(
              "instruction names use lowercase letters, digits and hyphens: \(name)")
          }
          result.append((name, entry))
        }
      }
    }
    try walk(directory, prefix: "")
    return result
  }

  private static func unique(_ units: [InstructionUnit]) throws -> [InstructionUnit] {
    var names = Set<String>()
    for unit in units where !names.insert(unit.record.name).inserted {
      throw CoreError.invalidSource("duplicate instruction name: \(unit.record.name)")
    }
    return units.sorted { $0.record.name < $1.record.name }
  }
}
