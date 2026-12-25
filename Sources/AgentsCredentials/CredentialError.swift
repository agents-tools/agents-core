import Foundation

public enum CredentialError: Error, LocalizedError, Sendable {
  case invalidProfileName
  case invalidDuration
  case invalidCooldownReason
  case overlappingRoots
  case invalidCommand
  case nativeExecutableUnavailable
  case nativeFailed(status: Int32)
  case unknownProfile(provider: ProviderID, profile: String)
  case registrationChanged(provider: ProviderID, profile: String)
  case credentialRevisionConflict(provider: ProviderID, profile: String)
  case profileBusy(provider: ProviderID, profile: String)
  case runtimeDomainConflict(provider: ProviderID, active: RuntimeDomain, requested: RuntimeDomain)
  case invalidMetadata(file: String)
  case unsupportedSchema(file: String)
  case unsafeFilesystemItem
  case filesystem(operation: String, code: Int32)
  case loginProducedNoAuthFiles
  case authenticationStoreUnavailable
  case shimConflict

  public var errorDescription: String? {
    switch self {
    case .invalidProfileName:
      "Profile names must be 1–64 lowercase ASCII letters, digits or hyphens, start with a letter or digit, and not be reserved."
    case .invalidDuration: "Specify a positive duration such as 30s, 15m, or 1h30m."
    case .invalidCooldownReason:
      "Use 1–64 ASCII letters, digits, periods, underscores, or hyphens for the cooldown reason."
    case .overlappingRoots: "CLI and App credential directories must be disjoint."
    case .invalidCommand: "Specify a command."
    case .nativeExecutableUnavailable:
      "Could not find a host executable outside the credential alias directory."
    case .nativeFailed(let status): "Native command failed (status \(status))."
    case .unknownProfile(let provider, _):
      "The requested \(provider.rawValue) profile is not registered."
    case .registrationChanged(let provider, _):
      "The \(provider.rawValue) registration changed. Refresh the profile list and try again."
    case .credentialRevisionConflict(let provider, let profile):
      "Credentials or auxiliary state changed for \(provider.rawValue)-\(profile). Read the current bytes before retrying."
    case .profileBusy(let provider, let profile):
      "Profile \(provider.rawValue)-\(profile) is already in use."
    case .runtimeDomainConflict(let provider, let active, let requested):
      "Stop the active \(active.rawValue) \(provider.rawValue) sessions before starting a \(requested.rawValue) session. Concurrent writes across native macOS and Linux container kernels are unsafe for SQLite WAL."
    case .invalidMetadata(let file): "Invalid credential metadata in \(file)."
    case .unsupportedSchema(let file): "Unsupported schema version in \(file)."
    case .unsafeFilesystemItem:
      "A credential path is unsafe or has unexpected ownership or permissions."
    case .filesystem(let operation, let code): "Could not \(operation) (system error \(code))."
    case .loginProducedNoAuthFiles: "Login completed without provider authentication."
    case .authenticationStoreUnavailable: "Could not inspect Claude's Keychain credentials."
    case .shimConflict: "An alias path is occupied by another item."
    }
  }

}
