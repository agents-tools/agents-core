import Foundation

struct CredentialState: Codable, Equatable, Sendable {
  static let containerRuntimeSchemaVersion = 3

  var schemaVersion: Int
  var updatedAt: Date
  var providers: [String: ProviderState]

  init(updatedAt: Date, providers: [String: ProviderState] = [:]) {
    self.schemaVersion = 2
    self.updatedAt = updatedAt
    self.providers = providers
  }
}

struct ProviderState: Codable, Equatable, Sendable {
  var profiles: [String: ProfileRecord]

  init(profiles: [String: ProfileRecord] = [:]) {
    self.profiles = profiles
  }
}

struct ProfileRecord: Codable, Equatable, Sendable {
  var displayHint: String?
  let registrationID: UUID
  let createdAt: Date
  var lastLoginAt: Date?
  var lastUsedAt: Date?
  var cooldownUntil: Date?
  var cooldownReason: String?
  var overlayHome: String?

  init(
    displayHint: String? = nil, registrationID: UUID = UUID(), createdAt: Date,
    lastLoginAt: Date? = nil, lastUsedAt: Date? = nil, cooldownUntil: Date? = nil,
    cooldownReason: String? = nil, overlayHome: String? = nil
  ) {
    self.displayHint = displayHint
    self.registrationID = registrationID
    self.createdAt = createdAt
    self.lastLoginAt = lastLoginAt
    self.lastUsedAt = lastUsedAt
    self.cooldownUntil = cooldownUntil
    self.cooldownReason = cooldownReason
    self.overlayHome = overlayHome
  }

  func isCoolingDown(at now: Date) -> Bool {
    cooldownUntil.map { $0 > now } ?? false
  }
}

func redactedHint(_ hint: String) -> String {
  let clean = String(hint.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
  guard let first = clean.first else { return "" }
  let masked = String(first) + "***"
  guard let separator = clean.firstIndex(of: "@"), separator != clean.startIndex else {
    return masked
  }
  let domain = clean[clean.index(after: separator)...]
  guard domain.wholeMatch(of: /[a-zA-Z0-9.-]{1,60}/) != nil else { return masked }
  return masked + "@" + domain
}
