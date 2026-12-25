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
    return try hasKeychainCredential(ProviderID.claudeKeychainService(for: directory))
  }

  static func hasAuthenticationFile(for provider: ProviderID, configuration: CredentialDirectory?)
    throws -> Bool
  {
    let file = provider.authenticationFile
    guard let configuration, let parent = try file.parent(inConfiguration: configuration),
      let (_, info) = try AtomicFileStore().openProfileFile(at: parent, name: file.name)
    else { return false }
    return info.st_size > 0
  }
}
