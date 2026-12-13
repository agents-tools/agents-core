import AgentsCredentials
import Foundation

public enum QuotaFreshness: String, Codable, Equatable, Sendable {
  case fresh, cached, stale, expired, unknown

  public static func classify(observedAt: Date?, resetsAt: Date?, now: Date) -> Self {
    if let resetsAt, resetsAt <= now { return .expired }
    guard let observedAt else { return .unknown }
    switch now.timeIntervalSince(observedAt) {
    case ..<0: return .unknown
    case ..<300: return .fresh
    case ..<3600: return .cached
    default: return .stale
    }
  }
}

public enum UsageMeasurement: String, Codable, Equatable, Sendable {
  case serverSnapshot, localCount, estimated
}

public enum UsageSource: String, Codable, Equatable, Sendable {
  case codexSession, claudeSession, statusLine, agyUsage, codexAppServer
}

public struct LocalUsageMetrics: Codable, Equatable, Sendable {
  public internal(set) var inputTokens: Int?
  public internal(set) var outputTokens: Int?
  public internal(set) var cachedInputTokens: Int?
  public internal(set) var cacheCreationInputTokens: Int?
  public internal(set) var reasoningTokens: Int?
  public internal(set) var totalTokens: Int?
  public internal(set) var estimatedCostUSD: Double?
  public internal(set) var contextWindowSize: Int?
  public internal(set) var contextRemainingPercent: Double?
  public internal(set) var sessionCount: Int?
  public internal(set) var lastActivityAt: Date?
  public internal(set) var measurement: UsageMeasurement
  public let source: UsageSource
}

public struct QuotaBucket: Codable, Equatable, Sendable {
  public let bucketID: String
  public let label: String
  public let windowMinutes: Int?
  public let remainingPercent: Double?
  public let remainingAmount: Double?
  public let remainingUnit: String?
  public let resetsAt: Date?
  public let disabled: Bool?
  public let observedAt: Date?
  public internal(set) var freshness: QuotaFreshness
  public let source: UsageSource
  public let measurement: UsageMeasurement

  static func windowLabel(_ minutes: Int) -> String {
    if minutes.isMultiple(of: 1440) { return "\(minutes / 1440)d" }
    if minutes.isMultiple(of: 60) { return "\(minutes / 60)h" }
    return "\(minutes)m"
  }
}

public struct UsageCapabilities: Codable, Equatable, Sendable {
  public let localSessions: Bool
  public let statusLineIngest: Bool
  public let officialRefresh: Bool
}

public struct CooldownSnapshot: Codable, Equatable, Sendable {
  public let until: Date
  public let remainingSeconds: Int
  public let reason: String?
}

public struct ProfileUsageReport: Codable, Equatable, Sendable {
  public let domain: CredentialDomain
  public let registrationID: UUID
  public let provider: ProviderID
  public let profile: String
  public let capabilities: UsageCapabilities
  public let localUsage: LocalUsageMetrics?
  public let planTier: String?
  public let quota: [QuotaBucket]
  public let cooldown: CooldownSnapshot?
}

public enum UsageError: String, Error, LocalizedError, Sendable {
  case invalid = "Invalid or oversized usage data."
  case unsupportedIngest = "Status line ingestion requires agy or claude."
  case unsupportedRefresh =
    "Official non-interactive quota refresh is not supported for this provider or domain."
  case ambiguousProfile = "Specify the CLI or App domain for this profile."
  case registrationChanged = "The account registration changed. Retry with the current profile."
  case codexAuthenticationExpired = "Codex authentication expired. Sign in again."
  case failed = "Official quota refresh failed or timed out."

  public var errorDescription: String? { rawValue }
}

struct UsageSnapshot: Codable, Sendable {
  var quota: [QuotaBucket] = []
  var planTier: String?
  var localUsage: LocalUsageMetrics?
}
