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
    let configuration = provider.configurationDirectory(in: account)
    let directory = configuration.lastPathComponent
    switch provider {
    case .codex:
      return try hasAuthenticationFile("auth.json", in: account, components: [directory])
    case .agy:
      return try hasAuthenticationFile(
        "antigravity-oauth-token", in: account, components: [directory, "antigravity-cli"])
    case .claude:
      if try hasAuthenticationFile(".credentials.json", in: account, components: [directory]) {
        return true
      }
      let suffix = CredentialDigest.hash(data: Data(configuration.path.utf8)).prefix(4)
        .map { String(format: "%02x", $0) }.joined()
      return try hasKeychainCredential("Claude Code-credentials-" + suffix)
    }
  }

  private func hasAuthenticationFile(_ name: String, in account: URL, components: [String])
    throws -> Bool
  {
    guard
      let parent = try CredentialPaths.openAccountDirectory(
        account, components: components, allowMissingComponents: true)
    else { return false }
    defer { close(parent) }
    let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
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
