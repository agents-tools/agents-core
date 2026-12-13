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
  case profileBusy(provider: ProviderID, profile: String)
  case noAvailableProfile(
    provider: ProviderID, earliestRecovery: Date?, busyCount: Int, coolingCount: Int)
  case invalidMetadata(file: String)
  case unsupportedSchema(file: String)
  case unsafeFilesystemItem
  case filesystem(operation: String, code: Int32)
  case loginProducedNoAuthFiles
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
      "Could not find a host executable outside the credential shims."
    case .nativeFailed(let status): "Native command failed (status \(status))."
    case .unknownProfile(let provider, _):
      "The requested \(provider.rawValue) profile is not registered."
    case .registrationChanged(let provider, _):
      "The \(provider.rawValue) registration changed. Refresh the profile list and try again."
    case .profileBusy(let provider, let profile):
      "Profile \(provider.rawValue)-\(profile) is already in use."
    case .noAvailableProfile(let provider, let recovery, let busy, let cooling):
      "No available \(provider.rawValue) profile (\(busy) busy, \(cooling) cooling)."
        + (recovery.map { " Earliest cooldown ends at \($0.ISO8601Format())." } ?? "")
    case .invalidMetadata(let file): "Invalid credential metadata in \(file)."
    case .unsupportedSchema(let file): "Unsupported schema version in \(file)."
    case .unsafeFilesystemItem:
      "A credential path is unsafe or has unexpected ownership or permissions."
    case .filesystem(let operation, let code): "Could not \(operation) (system error \(code))."
    case .loginProducedNoAuthFiles: "Login completed without writing any non-empty account files."
    case .shimConflict: "A shim path is occupied by a non-symlink."
    }
  }

}
