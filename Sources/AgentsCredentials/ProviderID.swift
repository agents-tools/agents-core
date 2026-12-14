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

  package static let nativeCodex = ["codex", "-c", #"cli_auth_credentials_store="file""#]

  func configurationDirectory(in account: URL) -> URL {
    switch self {
    case .agy: account.appendingPathComponent(".gemini")
    case .claude: account.appendingPathComponent(".claude")
    case .codex: account.appendingPathComponent(".codex")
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
