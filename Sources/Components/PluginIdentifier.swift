import Foundation

enum PluginIdentifier {
  static func valid(_ id: String, for surface: NativeClientSurface) -> Bool {
    guard !id.isEmpty, id != ".", id != "..", !id.contains("/"), !id.contains("\\"),
      !id.utf8.contains(0)
    else { return false }
    switch surface {
    case .claudeCode: return validClaudeName(id)
    case .cursorEditor: return id.wholeMatch(of: /^[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?$/) != nil
    case .geminiCLI: return id.wholeMatch(of: /^[a-zA-Z0-9-]+$/) != nil
    default: return false
    }
  }

  static func validClaudeName(_ name: String) -> Bool {
    !name.isEmpty
      && name.unicodeScalars.allSatisfy {
        !CharacterSet.whitespacesAndNewlines.contains($0)
          && !"@:/\\".unicodeScalars.contains($0) && $0.properties.generalCategory != .control
          && ![0x61C, 0x200E, 0x200F].contains($0.value)
          && !(0x202A...0x202E).contains($0.value) && !(0x2066...0x2069).contains($0.value)
      }
  }
}
