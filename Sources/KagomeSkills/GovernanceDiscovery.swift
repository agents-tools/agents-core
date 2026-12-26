import Foundation

extension SkillOperations {
  /// Reads skill metadata under an explicitly selected host loader directory.
  package static func governanceSkills(
    in root: URL, includeInternal: Bool
  ) throws -> [Skill] {
    let children: [URL]
    do {
      children = try FileManager.default.contentsOfDirectory(
        at: root.resolvingSymlinksInPath(), includingPropertiesForKeys: nil,
        options: [.skipsHiddenFiles])
    } catch let error as CocoaError
      where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code)
    {
      return []
    }
    let ordered = children.sorted {
      $0.lastPathComponent.utf8.lexicographicallyPrecedes($1.lastPathComponent.utf8)
    }
    return try ordered.compactMap { url in
      try parseGovernanceSkill(
        at: root.appendingPathComponent(url.lastPathComponent), includeInternal: includeInternal)
    }
  }

  package static func parseGovernanceSkill(at root: URL, includeInternal: Bool) throws -> Skill? {
    let skill = root.appendingPathComponent("SKILL.md")
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: skill.path, isDirectory: &isDirectory),
      !isDirectory.boolValue
    else { return nil }
    return try Discovery.parseSkill(at: skill, includeInternal: includeInternal)
  }
}
