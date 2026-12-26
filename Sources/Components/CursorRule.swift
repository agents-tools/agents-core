import Foundation
import KagomeCore
import KagomeInstructions

enum CursorRule {
  static func render(_ unit: Data, path: String, leaf: String, scope: InstallScope) throws -> Data {
    let section = try Instructions.validateSource(unit, id: path, allowRestrictions: true)
    let paths = scope == .project ? section.paths : []
    var header = ["---", "alwaysApply: " + (paths.isEmpty ? "true" : "false")]
    if !paths.isEmpty {
      // Cursor parses block-list items, not YAML flow arrays or escaped scalars.
      header.append("globs:")
      for path in paths {
        guard !path.contains("---"),
          !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
          !path.contains(where: \.isNewline),
          let scalar = quoted(path)
        else {
          throw CoreError.invalidState("Cursor rule \(leaf): cannot represent path '\(path)'")
        }
        header.append("  - " + scalar)
      }
    }
    let description = section.description.components(
      separatedBy: .whitespacesAndNewlines.union(.controlCharacters)
    ).filter { !$0.isEmpty }.joined(separator: " ").replacingOccurrences(of: "---", with: "—")
    if !description.isEmpty {
      let scalar =
        quoted(description)
        ?? "'" + description.replacingOccurrences(of: "'", with: "’") + "'"
      header.append("description: " + scalar)
    }
    header += ["---", "", InstructionCompatibility.cursorMarker(leaf), "", section.content, ""]
    return Data(header.joined(separator: "\n").utf8)
  }

  private static func quoted(_ scalar: String) -> String? {
    if !scalar.contains("\""), !scalar.contains("\\") { return "\"" + scalar + "\"" }
    if !scalar.contains("'") { return "'" + scalar + "'" }
    return nil
  }
}
