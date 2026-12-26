import CPlatform
import Foundation
import KagomePaths
import Synchronization

#if os(macOS)
  import Security
#endif

public enum AppCredentialError: String, Error, LocalizedError {
  case unsupported = "App credentials require macOS."
  case userUnavailable = "Cannot identify the local user."
  case duplicate = "Snapshot already exists. Use --force to replace it."
  case missing = "No non-empty native credential found."
  case unavailable = "App credential storage is unavailable or unsafe."
  case interaction = "Keychain access requires user interaction. No prompt was opened."
  case conflict =
    "Credential state changed. Check the current login and profile status before retrying."
  case differentHome = "CODEX_HOME differs from the desktop Codex home. Unset it before switching."
  case ambiguous = "Ambiguous or unsupported native credential storage."
  case ephemeral = "Codex ephemeral credentials cannot be switched."
  case invalidSlot = "App snapshot or recovery slot is missing or invalid."
  case running = "Quit the desktop app or use --reload."
  case busy = "Close independent CLI sessions and background processes before switching."
  case timeout = "The desktop app or its helpers did not quit in time."
  case pending =
    "An interrupted app switch requires rollback. Run facet credentials app rollback for the affected provider."
  case rolledBack = "Switch failed. The prior credential was restored and verified."
  case uncertainPersistence =
    "The index could not be synchronized. Check app status and run doctor before switching."
  case recoveryRequired =
    "recovery-required: run facet credentials app rollback before switching again."
  case appliedRelaunchFailed =
    "applied-relaunch-failed: the credential was committed. Reopen the app manually."
  case cleanupFailed = "The index was updated but a retired Keychain item could not be deleted."

  public var status: String? {
    switch self {
    case .conflict: "conflict"
    case .recoveryRequired: "recovery-required"
    case .appliedRelaunchFailed: "applied-relaunch-failed"
    case .rolledBack: "rolled-back"
    case .cleanupFailed: "cleanup-failed"
    case .uncertainPersistence: "uncertain-persistence"
    default: nil
    }
  }

  public var errorDescription: String? { rawValue }
}

struct AppPaths: Sendable {
  let home: URL
  let username: String
  var codexHomeOverride: String?

  func checkedCodexHome() throws -> URL {
    let resolved = canonicalPath(codex.path)
    if let override = codexHomeOverride, !override.isEmpty, override != codex.path {
      guard let resolved, canonicalPath(override) == resolved
      else { throw AppCredentialError.differentHome }
    }
    return resolved.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? codex
  }

  static func current() throws -> Self {
    var entry = passwd()
    var result: UnsafeMutablePointer<passwd>?
    var buffer = [CChar](repeating: 0, count: 16384)
    return try buffer.withUnsafeMutableBufferPointer { bytes in
      guard getpwuid_r(getuid(), &entry, bytes.baseAddress!, bytes.count, &result) == 0,
        result != nil, let home = entry.pw_dir, let name = entry.pw_name, home.pointee == 47
      else { throw AppCredentialError.userUnavailable }
      return Self(
        home: URL(fileURLWithPath: String(cString: home), isDirectory: true),
        username: String(cString: name),
        codexHomeOverride: ProcessInfo.processInfo.environment["CODEX_HOME"])
    }
  }

  static let controlPath = KagomePaths.appControlPath
  var control: URL { home.appending(path: Self.controlPath, directoryHint: .isDirectory) }
  var codex: URL { home.appending(path: ".codex", directoryHint: .isDirectory) }
  var fallback: URL {
    home.appending(path: ".claude/.credentials.json", directoryHint: .notDirectory)
  }
}

struct SecretBlob: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable
{
  let bytes: Data
  init(_ bytes: Data) { self.bytes = bytes }
  var description: String { "<redacted>" }
  var debugDescription: String { description }
  var customMirror: Mirror { Mirror(self, children: [:]) }

  // A missing login is a restorable value, distinct from a missing Keychain item.
  static func snapshot(_ credential: Self?) -> Self {
    Self(Data([1, credential == nil ? 0 : 1]) + (credential?.bytes ?? Data()))
  }

  func credential() throws -> Self? {
    if bytes == Data([1, 0]) { return nil }
    guard bytes.starts(with: [1, 1]), bytes.count > 2 else { throw AppCredentialError.invalidSlot }
    return Self(Data(bytes.dropFirst(2)))
  }
}

struct KeychainItem: Hashable, Sendable {
  let service: String
  let account: String
}

struct CredentialMetadata {
  let revision: String?
}

protocol KeychainBackend: Sendable {
  func metadata(_ item: KeychainItem) throws -> CredentialMetadata?
  func read(_ item: KeychainItem) throws -> SecretBlob?
  func insert(_ value: SecretBlob, into item: KeychainItem) throws
  func write(_ value: SecretBlob?, to item: KeychainItem) throws
}

#if os(macOS)
  enum KeychainPolicy {
    static func query(_ item: KeychainItem) -> [CFString: Any] {
      var query = query(service: item.service)
      query[kSecAttrAccount] = item.account
      return query
    }

    static func query(service: String) -> [CFString: Any] {
      [
        kSecClass: kSecClassGenericPassword, kSecAttrService: service,
        kSecAttrSynchronizable: false,
        kSecUseAuthenticationUI: kSecUseAuthenticationUIFail,
      ]
    }

    static func check(_ status: OSStatus) throws {
      switch status {
      case errSecSuccess: return
      case errSecInteractionNotAllowed: throw AppCredentialError.interaction
      case errSecDuplicateItem: throw AppCredentialError.conflict
      default: throw AppCredentialError.unavailable
      }
    }
  }

  struct SecurityKeychainBackend: KeychainBackend {
    // The file-based login Keychain has a process-wide interaction setting, independent
    // of the per-query UI policy used by the Data Protection Keychain.
    private static let interactionLock = Mutex<Void>(())

    private func noninteractive<T>(_ body: () throws -> T) throws -> T {
      try Self.interactionLock.withLock { _ in
        var allowed = DarwinBoolean(false)
        try KeychainPolicy.check(SecKeychainGetUserInteractionAllowed(&allowed))
        try KeychainPolicy.check(SecKeychainSetUserInteractionAllowed(false))
        defer { SecKeychainSetUserInteractionAllowed(allowed.boolValue) }
        return try body()
      }
    }

    private func lookup(_ match: [CFString: Any], returning key: CFString) throws -> CFTypeRef? {
      try noninteractive {
        var query = match
        query[key] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try KeychainPolicy.check(status)
        guard let result else { throw AppCredentialError.unavailable }
        return result
      }
    }

    func containsCredential(service: String) throws -> Bool {
      try lookup(KeychainPolicy.query(service: service), returning: kSecReturnAttributes) != nil
    }

    func metadata(_ item: KeychainItem) throws -> CredentialMetadata? {
      guard let result = try lookup(KeychainPolicy.query(item), returning: kSecReturnAttributes)
      else { return nil }
      guard let attributes = result as? [CFString: Any] else {
        throw AppCredentialError.unavailable
      }
      let date = attributes[kSecAttrModificationDate] as? Date
      return CredentialMetadata(revision: date.map { String($0.timeIntervalSinceReferenceDate) })
    }

    func read(_ item: KeychainItem) throws -> SecretBlob? {
      guard let result = try lookup(KeychainPolicy.query(item), returning: kSecReturnData)
      else { return nil }
      guard let bytes = result as? Data else { throw AppCredentialError.unavailable }
      return SecretBlob(bytes)
    }

    func insert(_ value: SecretBlob, into item: KeychainItem) throws {
      try noninteractive {
        var query = KeychainPolicy.query(item)
        query[kSecValueData] = value.bytes
        try KeychainPolicy.check(SecItemAdd(query as CFDictionary, nil))
      }
    }

    func write(_ value: SecretBlob?, to item: KeychainItem) throws {
      let query = KeychainPolicy.query(item) as CFDictionary
      guard let value else {
        let status = try noninteractive { SecItemDelete(query) }
        if status != errSecItemNotFound { try KeychainPolicy.check(status) }
        return
      }
      let status = try noninteractive {
        SecItemUpdate(query, [kSecValueData: value.bytes] as CFDictionary)
      }
      if status == errSecItemNotFound {
        try insert(value, into: item)
      } else {
        try KeychainPolicy.check(status)
      }
    }
  }

#endif

protocol AppCredentialFileSystem: Sendable {
  func metadata(_ url: URL) throws -> CredentialMetadata?
  func exists(_ url: URL) throws -> Bool
  func configuration(_ url: URL) throws -> Data?
  func read(_ url: URL) throws -> Data?
  func insert(_ data: Data, at url: URL) throws
  func replace(_ data: Data?, at url: URL) throws
}

struct LocalAppCredentialFileSystem: AppCredentialFileSystem {
  func metadata(_ url: URL) throws -> CredentialMetadata? {
    guard var info = try CredentialPaths.itemInfo(url) else { return nil }
    try CredentialPaths.validate(info, type: S_IFREG, mode: 0o600)
    guard info.st_size > 0 else { throw AppCredentialError.missing }
    let modified = platform_stat_mtime(&info)
    return CredentialMetadata(revision: "\(info.st_ino)-\(modified.tv_sec)-\(modified.tv_nsec)")
  }

  func exists(_ url: URL) throws -> Bool { try CredentialPaths.itemInfo(url) != nil }

  func configuration(_ url: URL) throws -> Data? {
    try AtomicFileStore().read(from: url, configuration: true)
  }

  func read(_ url: URL) throws -> Data? { try AtomicFileStore().read(from: url) }

  func insert(_ data: Data, at url: URL) throws {
    do {
      try AtomicFileStore().write(data, to: url, exclusive: true)
    } catch CredentialError.filesystem(_, EEXIST) {
      throw AppCredentialError.conflict
    }
  }

  func replace(_ data: Data?, at url: URL) throws {
    if let data {
      try AtomicFileStore().write(data, to: url)
    } else if let info = try CredentialPaths.itemInfo(url) {
      try CredentialPaths.validate(info, type: S_IFREG, mode: 0o600)
      let directory = open(
        url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard directory >= 0 else { throw AppCredentialError.unavailable }
      defer { close(directory) }
      guard unlinkat(directory, url.lastPathComponent, 0) == 0, fsync(directory) == 0 else {
        throw AppCredentialError.unavailable
      }
    }
  }
}
