import Foundation

enum NativeSlot: Equatable {
  case file(URL)
  case keychain(KeychainItem)

  // Pin interrupted recovery to the same native identity even if the Codex home moves.
  var identity: String {
    switch self {
    case .file(let url):
      kind + ":" + CodexAuthAdapter.item(home: url.deletingLastPathComponent()).account
    case .keychain(let item):
      kind + ":"
        + CredentialDigest.hash(data: Data((item.service + "\0" + item.account).utf8))
        .map { String(format: "%02x", $0) }.joined()
    }
  }

  var kind: String {
    switch self {
    case .file: "file"
    case .keychain: "keyring"
    }
  }
}

protocol AppCredentialAdapter {
  func resolve(in host: AppCredentials) throws -> NativeSlot
}

struct AntigravityAuthAdapter: AppCredentialAdapter {
  func resolve(in host: AppCredentials) -> NativeSlot {
    .keychain(KeychainItem(service: "gemini", account: "antigravity"))
  }
}

struct ClaudeAuthAdapter: AppCredentialAdapter {
  func resolve(in host: AppCredentials) throws -> NativeSlot {
    guard try !host.files.exists(host.paths.fallback) else { throw AppCredentialError.ambiguous }
    return .keychain(KeychainItem(service: "Claude Code-credentials", account: host.paths.username))
  }
}

struct CodexAuthAdapter: AppCredentialAdapter {
  enum Store: String { case file, keyring, auto, ephemeral }

  static func store(_ data: Data?) throws -> Store {
    guard let data else { return .file }
    guard let text = String(data: data, encoding: .utf8) else { throw AppCredentialError.ambiguous }
    var config = CodexConfig(text)
    return try config.store()
  }

  static func item(home: URL) -> KeychainItem {
    let digest = CredentialDigest.hash(data: Data(home.path.utf8)).prefix(8).map {
      String(format: "%02x", $0)
    }.joined()
    return KeychainItem(service: "Codex Auth", account: "cli|" + digest)
  }

  func resolve(in host: AppCredentials) throws -> NativeSlot {
    let home = try host.paths.checkedCodexHome()
    let mode = try Self.store(host.files.configuration(home.appendingPathComponent("config.toml")))
    guard mode != .ephemeral else { throw AppCredentialError.ephemeral }
    let file = home.appendingPathComponent("auth.json")
    let item = Self.item(home: home)
    let hasFile = try host.files.exists(file)
    let hasKey = try host.keychain.metadata(item) != nil
    guard !(hasKey && hasFile), !(mode == .file && hasKey), !(mode == .keyring && hasFile)
    else { throw AppCredentialError.ambiguous }
    return mode == .file || hasFile ? .file(file) : .keychain(item)
  }
}

struct AppCredentials: Sendable {
  let paths: AppPaths
  let files: any AppCredentialFileSystem
  let keychain: any KeychainBackend

  func resolve(_ provider: ProviderID) throws -> NativeSlot {
    let adapter: any AppCredentialAdapter =
      switch provider {
      case .agy: AntigravityAuthAdapter()
      case .claude: ClaudeAuthAdapter()
      case .codex: CodexAuthAdapter()
      }
    return try adapter.resolve(in: self)
  }

  func metadata(_ slot: NativeSlot) throws -> CredentialMetadata? {
    switch slot {
    case .file(let url): try files.metadata(url)
    case .keychain(let item): try keychain.metadata(item)
    }
  }

  func read(_ slot: NativeSlot) throws -> SecretBlob? {
    let value: SecretBlob?
    switch slot {
    case .keychain(let item): value = try keychain.read(item)
    case .file(let url): value = try files.read(url).map(SecretBlob.init)
    }
    if let value, value.bytes.isEmpty { throw AppCredentialError.missing }
    return value
  }

  enum InsertionOutcome { case complete, directorySyncFailed }

  func insert(_ value: SecretBlob, into slot: NativeSlot) throws -> InsertionOutcome {
    switch slot {
    case .keychain(let item): try keychain.insert(value, into: item)
    case .file(let url):
      do {
        try files.insert(value.bytes, at: url)
      } catch is AtomicFileStore.ExclusiveInsertSyncFailure {
        return .directorySyncFailed
      }
    }
    return .complete
  }

  func apply(_ value: SecretBlob?, to slot: NativeSlot) throws {
    switch slot {
    case .keychain(let item): try keychain.write(value, to: item)
    case .file(let url): try files.replace(value?.bytes, at: url)
    }
    guard try read(slot) == value else { throw AppCredentialError.unavailable }
  }
}
