import Foundation
import KagomeCore
import NativeDocuments

enum HostPluginDocuments {
  static let maximumBytes = 8 * 1024 * 1024

  static func read(_ url: URL, format: NativeDocumentFormat = .json) throws -> NativeDocument? {
    let file = try TargetPrecondition.readingFile(url, maximumFileBytes: maximumBytes)
    return try file.bytes.map { try parse($0, format: format) }
  }

  static func parse(_ bytes: Data, format: NativeDocumentFormat) throws -> NativeDocument {
    try NativeDocument(
      bytes: bytes, format: format,
      budget: .init(
        limits: .init(
          storage: maximumBytes * 16, work: maximumBytes * 32, nodes: maximumBytes * 6, depth: 64,
          uninterruptedBytes: maximumBytes)))
  }

  static func directory(_ url: URL, includingHidden: Bool = false) throws -> [URL] {
    do {
      return try FileManager.default.contentsOfDirectory(
        at: url, includingPropertiesForKeys: [.isDirectoryKey],
        options: includingHidden ? [] : [.skipsHiddenFiles]
      ).sorted { $0.lastPathComponent.utf8.lexicographicallyPrecedes($1.lastPathComponent.utf8) }
    } catch let error as CocoaError
      where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code)
    {
      return []
    }
  }

  static func boolean(_ value: NativeValue?) throws -> Bool? {
    guard let value else { return nil }
    guard case .boolean(let result) = value else {
      throw CoreError.invalidState("host plugin enablement has an invalid value")
    }
    return result
  }

  static func safeID(_ value: String) -> Bool {
    !value.isEmpty && !value.hasPrefix("-") && value != "." && value != ".."
      && !value.contains(where: { $0.isWhitespace || $0.isNewline })
      && !value.contains("/") && !value.contains("\\") && !value.contains("\0")
  }

  static func claudeCommit(_ value: String?, length: Int = 40) -> String? {
    guard let value, value.utf8.count == length,
      value.utf8.allSatisfy({
        (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
      })
    else { return nil }
    return value.lowercased()
  }

  static func fields(_ value: NativeValue?) throws -> [String: NativeValue] {
    guard let value else { return [:] }
    guard case .object(let fields) = value else {
      throw CoreError.invalidState("host plugin document has an invalid object")
    }
    return fields
  }

  static func list(_ value: NativeValue?) throws -> [NativeValue] {
    guard let value else { return [] }
    guard case .array(let list) = value else {
      throw CoreError.invalidState("host plugin document has an invalid array")
    }
    return list
  }

  static func strings(_ value: NativeValue?) throws -> [String] {
    try list(value).map { value in
      guard let text = value.hostString else {
        throw CoreError.invalidState("host plugin document has an invalid string array")
      }
      return text
    }
  }
}

extension NativeValue {
  var hostString: String? {
    if case .string(let value) = self { return value }
    return nil
  }

  var pluginVersion: String? {
    guard let version = hostString?.trimmingCharacters(in: .whitespacesAndNewlines),
      !version.isEmpty
    else { return nil }
    return version
  }
}

extension NativeDocument {
  func hostValue(_ keys: [String]) throws -> NativeValue? {
    guard let observation = try read(.init(keys: keys)) else { return nil }
    guard let value = observation.value else {
      throw CoreError.invalidState("host plugin document could not be projected")
    }
    return value
  }
}

extension CoreError {
  var isRecoveryPending: Bool {
    if case .recoveryPending = self { return true }
    return false
  }
}
