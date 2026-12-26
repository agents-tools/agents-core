import Foundation

public enum ProviderID: String, CaseIterable, Codable, Sendable {
  case agy
  case claude
  case codex

  public var displayName: String {
    switch self {
    case .agy: "Antigravity"
    case .claude: "Claude Code"
    case .codex: "Codex"
    }
  }

  private static let codexAuthOverride = #"cli_auth_credentials_store="file""#
  package static let nativeCodex = ["codex", "-c", codexAuthOverride]

  static func isolateCodex(_ command: [String], configuration: URL) -> [String] {
    guard let program = command.first, (program as NSString).lastPathComponent == "codex" else {
      return command
    }
    let overrides = [
      codexAuthOverride,
      "sqlite_home=" + tomlString(configuration.path),
      "log_dir=" + tomlString(configuration.appendingPathComponent("log").path),
    ]
    let keys: Set<Substring> = ["cli_auth_credentials_store", "sqlite_home", "log_dir"]
    func isProtected(_ value: String) -> Bool {
      guard let assignment = value.firstIndex(of: "=") else { return false }
      let key = value[..<assignment].trimmingCharacters(in: .whitespacesAndNewlines)
      return keys.contains(key[...])
    }

    var invocation = [program] + overrides.flatMap { ["-c", $0] }
    var index = 1
    while index < command.count {
      let argument = command[index]
      if argument == "--" {
        invocation.append(contentsOf: command[index...])
        break
      }
      if argument == "-c" || argument == "--config", index + 1 < command.count {
        let value = command[index + 1]
        if !isProtected(value) { invocation.append(contentsOf: [argument, value]) }
        index += 2
      } else {
        let attached =
          argument.hasPrefix("--config=")
          ? String(argument.dropFirst("--config=".count))
          : argument.hasPrefix("-c") ? String(argument.dropFirst(2)) : ""
        let value = attached.hasPrefix("=") ? String(attached.dropFirst()) : attached
        if !isProtected(value) { invocation.append(argument) }
        index += 1
      }
    }
    return invocation
  }

  private static func tomlString(_ value: String) -> String {
    var quoted = "\""
    for scalar in value.unicodeScalars {
      switch scalar.value {
      case 34, 92:
        quoted += "\\" + String(scalar)
      case 0...31, 127:
        quoted += String(format: "\\u%04X", scalar.value)
      default:
        quoted.unicodeScalars.append(scalar)
      }
    }
    return quoted + "\""
  }

  func configurationDirectory(in account: URL) -> URL {
    switch self {
    case .agy: account.appendingPathComponent(".gemini")
    case .claude: account.appendingPathComponent(".claude")
    case .codex: account.appendingPathComponent(".codex")
    }
  }

  public static func claudeKeychainService(for configurationDirectory: URL) -> String {
    let suffix = CredentialDigest.hash(data: Data(configurationDirectory.path.utf8)).prefix(4)
      .map { String(format: "%02x", $0) }.joined()
    return "Claude Code-credentials-" + suffix
  }

  var authenticationFile: ProfileFile {
    switch self {
    case .agy: ProfileFile(".gemini/antigravity-cli/antigravity-oauth-token")
    case .claude: ProfileFile(".claude/.credentials.json")
    case .codex: ProfileFile(".codex/auth.json")
    }
  }

  public var defaultLoginCommand: [String] {
    switch self {
    case .agy: ["agy", "acp", "--login"]
    case .claude: ["claude"]
    case .codex:
      Self.nativeCodex + ["login"]
    }
  }

  public static func isValidProfileName(_ name: String) -> Bool {
    let bytes = name.utf8
    guard !["auto", "default", "all", "help"].contains(name),
      let first = bytes.first, isLowercaseAlphanumeric(first), bytes.count <= 64
    else { return false }
    return bytes.allSatisfy { isLowercaseAlphanumeric($0) || $0 == 45 }
  }

  private static func isLowercaseAlphanumeric(_ byte: UInt8) -> Bool {
    (97...122).contains(byte) || (48...57).contains(byte)
  }
}

public enum CredentialDomain: String, Codable, CaseIterable, Sendable { case cli, app }
