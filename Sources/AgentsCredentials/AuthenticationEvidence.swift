import CPlatform
import Foundation

struct AuthenticationEvidence: Sendable {
  let hasKeychainCredential: @Sendable (_ service: String) throws -> Bool

  static let live = Self { service in
    #if os(macOS)
      do {
        return try SecurityKeychainBackend().containsCredential(service: service)
      } catch {
        throw CredentialError.authenticationStoreUnavailable
      }
    #else
      return false
    #endif
  }

  func isPresent(for provider: ProviderID, in account: URL) throws -> Bool {
    let directory = provider.configurationDirectory(in: account)
    let profile = try CredentialPaths.pinAccount(account)
    let configuration = try profile.providerContainer(directory.lastPathComponent)
    if try Self.hasAuthenticationFile(for: provider, configuration: configuration) { return true }
    guard provider == .claude else { return false }
    let suffix = CredentialDigest.hash(data: Data(directory.path.utf8)).prefix(4)
      .map { String(format: "%02x", $0) }.joined()
    return try hasKeychainCredential("Claude Code-credentials-" + suffix)
  }

  static func hasAuthenticationFile(for provider: ProviderID, configuration: CredentialDirectory?)
    throws -> Bool
  {
    guard let configuration else { return false }
    let name: String
    let parent: CredentialDirectory
    switch provider {
    case .codex:
      name = "auth.json"
      parent = configuration
    case .claude:
      name = ".credentials.json"
      parent = configuration
    case .agy:
      name = "antigravity-oauth-token"
      guard let native = try configuration.providerContainer("antigravity-cli") else {
        return false
      }
      parent = native
    }
    let fd = openat(parent.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else {
      if errno == ENOENT { return false }
      throw CredentialError.unsafeFilesystemItem
    }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0 else {
      throw CredentialError.filesystem(operation: "inspect provider authentication", code: errno)
    }
    try CredentialPaths.validate(info, type: S_IFREG)
    guard info.st_mode & 0o066 == 0 else { throw CredentialError.unsafeFilesystemItem }
    return info.st_size > 0
  }
}
