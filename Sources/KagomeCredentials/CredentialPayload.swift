import Foundation

public enum CredentialStorageKind: String, Codable, Equatable, Sendable {
  case file
  case keychain
}

public struct CredentialPayload: Equatable, Sendable, CustomStringConvertible,
  CustomDebugStringConvertible, CustomReflectable
{
  public let bytes: Data
  public let kind: CredentialStorageKind
  public let relativePath: String

  public init(bytes: Data, kind: CredentialStorageKind, relativePath: String) {
    self.bytes = bytes
    self.kind = kind
    self.relativePath = relativePath
  }

  public var description: String { "<redacted>" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [:]) }
}

public enum AuxiliaryProfileFile: String, Codable, Equatable, Sendable {
  case claudeAccountMetadata = ".claude.json"
  case agyJetskiState = ".gemini/antigravity-cli/jetski_state.pbtxt"

  var provider: ProviderID {
    switch self {
    case .claudeAccountMetadata: .claude
    case .agyJetskiState: .agy
    }
  }
}

struct ProfileFile {
  let relativePath: String
  private let components: [Substring]

  init(_ relativePath: String) {
    self.relativePath = relativePath
    components = relativePath.split(separator: "/")
  }

  var name: String { String(components.last!) }

  func parent(in account: CredentialDirectory, create: Bool = false) throws -> CredentialDirectory?
  {
    try parent(in: account, descending: components.dropLast(), create: create)
  }

  func parent(inConfiguration configuration: CredentialDirectory) throws -> CredentialDirectory? {
    try parent(in: configuration, descending: components.dropFirst().dropLast(), create: false)
  }

  private func parent(
    in directory: CredentialDirectory, descending path: ArraySlice<Substring>, create: Bool
  ) throws -> CredentialDirectory? {
    var parent = directory
    for component in path {
      let name = String(component)
      guard
        let next = try
          (create ? parent.createProviderContainer(name) : parent.providerContainer(name))
      else { return nil }
      parent = next
    }
    return parent
  }
}

extension CredentialOperations {
  static var liveKeychain: (any KeychainBackend)? {
    #if os(macOS)
      SecurityKeychainBackend()
    #else
      nil
    #endif
  }

  public func readCredentialPayload(
    provider: ProviderID, profile: String, expectedRegistrationID: UUID? = nil
  ) throws -> CredentialPayload {
    try withProfileFiles(provider, profile: profile, expectedRegistrationID: expectedRegistrationID)
    { account, pinned in
      let file = provider.authenticationFile
      guard
        let payload = try credentialPayload(
          provider: provider, file: file, parent: file.parent(in: pinned), account: account)
      else {
        throw CredentialError.loginProducedNoAuthFiles
      }
      return payload
    }
  }

  /// Pass the raw SHA-256 digest of the observed bytes, or empty data to require absence.
  public func commitRefreshedCredential(
    _ bytes: Data, provider: ProviderID, profile: String, expectedRegistrationID: UUID? = nil,
    expectedPreviousDigest: Data? = nil
  ) throws {
    let file = provider.authenticationFile
    guard !bytes.isEmpty else { throw CredentialError.invalidMetadata(file: file.relativePath) }
    try withProfileFiles(provider, profile: profile, expectedRegistrationID: expectedRegistrationID)
    { account, pinned in
      let parent = try file.parent(in: pinned)
      if let expectedPreviousDigest {
        let current = try credentialPayload(
          provider: provider, file: file, parent: parent, account: account)
        try requirePreviousDigest(
          expectedPreviousDigest, currentBytes: current?.bytes, provider: provider, profile: profile
        )
      }
      if provider == .claude {
        let existing = try parent?.item(file.name)
        if let existing { try AtomicFileStore.validateProfileFile(existing) }
        if (existing?.st_size ?? 0) == 0,
          try withClaudeKeychain(
            in: account,
            { backend, item in
              guard try backend.metadata(item) != nil else { return false }
              try backend.write(SecretBlob(bytes), to: item)
              return true
            }) == true
        {
          return
        }
      }
      try writeProfileFile(bytes, file: file, in: pinned, parent: parent)
    }
  }

  public func readAuxiliaryState(
    provider: ProviderID, profile: String, name: AuxiliaryProfileFile,
    expectedRegistrationID: UUID? = nil
  ) throws -> Data? {
    guard name.provider == provider else {
      throw CredentialError.invalidMetadata(file: name.rawValue)
    }
    return try withProfileFiles(
      provider, profile: profile, expectedRegistrationID: expectedRegistrationID
    ) { _, pinned in
      let file = ProfileFile(name.rawValue)
      guard let parent = try file.parent(in: pinned) else { return nil }
      return try files.readProfileFile(at: parent, name: file.name)
    }
  }

  /// Pass the raw SHA-256 digest of the observed bytes, or empty data to require absence.
  public func commitAuxiliaryState(
    _ bytes: Data, provider: ProviderID, profile: String, name: AuxiliaryProfileFile,
    expectedRegistrationID: UUID? = nil, expectedPreviousDigest: Data? = nil
  ) throws {
    guard name.provider == provider else {
      throw CredentialError.invalidMetadata(file: name.rawValue)
    }
    try withProfileFiles(provider, profile: profile, expectedRegistrationID: expectedRegistrationID)
    { _, pinned in
      let file = ProfileFile(name.rawValue)
      let parent = try file.parent(in: pinned)
      if let expectedPreviousDigest {
        let current = try parent.flatMap { try files.readProfileFile(at: $0, name: file.name) }
        try requirePreviousDigest(
          expectedPreviousDigest, currentBytes: current, provider: provider, profile: profile)
      }
      try writeProfileFile(bytes, file: file, in: pinned, parent: parent)
    }
  }

  private func credentialPayload(
    provider: ProviderID, file: ProfileFile, parent: CredentialDirectory?, account: URL
  ) throws -> CredentialPayload? {
    if let parent, let bytes = try files.readProfileFile(at: parent, name: file.name),
      !bytes.isEmpty
    {
      return CredentialPayload(bytes: bytes, kind: .file, relativePath: file.relativePath)
    }
    if provider == .claude,
      let secret = try withClaudeKeychain(in: account, { try $0.read($1) }), !secret.bytes.isEmpty
    {
      return CredentialPayload(
        bytes: secret.bytes, kind: .keychain, relativePath: file.relativePath)
    }
    return nil
  }

  private func requirePreviousDigest(
    _ expected: Data, currentBytes: Data?, provider: ProviderID, profile: String
  ) throws {
    let current = currentBytes.map { Data(CredentialDigest.hash(data: $0)) } ?? Data()
    guard expected == current else {
      throw CredentialError.credentialRevisionConflict(provider: provider, profile: profile)
    }
  }

  private func withProfileFiles<T>(
    _ provider: ProviderID, profile: String, expectedRegistrationID: UUID? = nil,
    _ body: (URL, CredentialDirectory) throws -> T
  ) throws -> T {
    try withCredentialLock {
      _ = try registeredProvider(
        in: readState(), provider: provider, profile: profile,
        expectedRegistrationID: expectedRegistrationID)
      guard try leases.inspect(provider: provider, profile: profile).mode != .exclusive else {
        throw CredentialError.profileBusy(provider: provider, profile: profile)
      }
      let account = try paths.requireAccount(provider: provider, profile: profile)
      return try body(account, CredentialPaths.pinAccount(account))
    }
  }

  private func writeProfileFile(
    _ bytes: Data, file: ProfileFile, in account: CredentialDirectory,
    parent: CredentialDirectory? = nil
  ) throws {
    guard let directory = try parent ?? file.parent(in: account, create: true) else {
      throw CredentialError.unsafeFilesystemItem
    }
    try files.writeProfileFile(bytes, at: directory, name: file.name)
  }

  private func withClaudeKeychain<T>(
    in account: URL, _ body: (any KeychainBackend, KeychainItem) throws -> T?
  ) throws -> T? {
    guard let keychain else { return nil }
    do {
      let item = KeychainItem(
        service: ProviderID.claudeKeychainService(
          for: ProviderID.claude.configurationDirectory(in: account)),
        account: try AppPaths.current().username)
      return try body(keychain, item)
    } catch {
      throw CredentialError.authenticationStoreUnavailable
    }
  }
}
