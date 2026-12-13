import AgentsCredentials
import Foundation

public struct UsageOperations: Sendable {
  public static let inputLimit = 256 * 1024
  let credentials: CredentialOperations
  var store: UsageSnapshotStore { UsageSnapshotStore(credentials: credentials) }

  public init(credentials: CredentialOperations) { self.credentials = credentials }

  public init(paths: CredentialPaths, clock: any CredentialClock = SystemClock()) {
    self.init(credentials: CredentialOperations(paths: paths, clock: clock))
  }

  func domains(_ domain: CredentialDomain?) -> [CredentialDomain] {
    if let domain { return [domain] }
    return credentials.paths.supportsApp ? [.cli, .app] : [.cli]
  }

  func registration(
    _ provider: ProviderID, _ profile: String, _ domain: CredentialDomain?,
    expectedRegistrationID: UUID? = nil
  ) throws -> Registration {
    guard ProviderID.isValidProfileName(profile) else { throw CredentialError.invalidProfileName }
    let matches = try domains(domain).compactMap { current in
      try credentials.withRegistrations(current) { rows, _ in
        let row = rows.first { $0.provider == provider && $0.profile == profile }
        if let expectedRegistrationID, row?.id != expectedRegistrationID {
          throw UsageError.registrationChanged
        }
        return row
      }
    }
    guard let row = matches.first else {
      throw CredentialError.unknownProfile(provider: provider, profile: profile)
    }
    guard matches.count == 1 else { throw UsageError.ambiguousProfile }
    return row
  }

  public func readLocalUsage(provider: ProviderID, profile: String, domain: CredentialDomain) throws
    -> LocalUsageMetrics?
  {
    try report(provider: provider, profile: profile, domain: domain).first?.localUsage
  }

  public func readQuotaSnapshot(provider: ProviderID, profile: String, domain: CredentialDomain)
    throws -> [QuotaBucket]
  {
    try report(provider: provider, profile: profile, domain: domain).first?.quota ?? []
  }

  public func readCachedQuotaSnapshot(
    provider: ProviderID, profile: String, domain: CredentialDomain
  ) throws -> [QuotaBucket] {
    try cachedReport(provider: provider, profile: profile, domain: domain).first?.quota ?? []
  }

  /// Persisted observations only. Suitable for polling without walking any session trees.
  public func cachedReport(
    provider: ProviderID? = nil, profile: String? = nil, domain: CredentialDomain? = nil
  ) throws -> [ProfileUsageReport] {
    try reports(provider, profile, domain, scan: false)
  }

  public func report(
    provider: ProviderID? = nil, profile: String? = nil, domain: CredentialDomain? = nil
  ) throws -> [ProfileUsageReport] {
    try reports(provider, profile, domain, scan: true)
  }

  private func reports(
    _ provider: ProviderID?, _ profile: String?, _ domain: CredentialDomain?, scan: Bool
  ) throws -> [ProfileUsageReport] {
    if let profile, !ProviderID.isValidProfileName(profile) {
      throw CredentialError.invalidProfileName
    }
    let now = credentials.clock.now()
    var reports: [ProfileUsageReport] = []
    for current in domains(domain) {
      let rows = try store.read(current)
      for (record, cached) in rows.sorted(by: {
        ($0.0.provider.rawValue, $0.0.profile) < ($1.0.provider.rawValue, $1.0.profile)
      }) {
        let id = record.provider
        let name = record.profile
        guard provider == nil || provider == id, profile == nil || profile == name else { continue }
        let home = record.account
        let capabilities = UsageCapabilities(
          localSessions: home != nil && id != .agy, statusLineIngest: id != .codex,
          officialRefresh: home != nil && id != .claude)
        var snapshot = cached
        if scan, let home, capabilities.localSessions {
          var reader = SessionReader()
          let local = reader.read(home, provider: id)
          guard try registration(id, name, current).id == record.id else {
            throw UsageError.registrationChanged
          }
          if var usage = local.localUsage {
            usage.estimatedCostUSD = snapshot.localUsage?.estimatedCostUSD
            usage.contextWindowSize = snapshot.localUsage?.contextWindowSize
            usage.contextRemainingPercent = snapshot.localUsage?.contextRemainingPercent
            snapshot.localUsage = usage
          }
          if !local.quota.isEmpty {
            snapshot.mergeSessions(local)
          }
        }
        let cooldown = record.cooldownUntil.map {
          CooldownSnapshot(
            until: $0, remainingSeconds: Int(max(0, $0.timeIntervalSince(now)).rounded(.up)),
            reason: record.cooldownReason)
        }
        reports.append(
          ProfileUsageReport(
            domain: current, registrationID: record.id, provider: id, profile: name,
            capabilities: capabilities,
            localUsage: snapshot.localUsage,
            planTier: snapshot.planTier, quota: snapshot.quotaAt(now),
            cooldown: cooldown))
      }
    }
    if let provider, let profile, reports.isEmpty {
      throw CredentialError.unknownProfile(provider: provider, profile: profile)
    }
    return reports
  }

  public func ingest(
    provider: ProviderID, profile: String, domain: CredentialDomain? = nil, data: Data
  ) throws {
    let row = try registration(provider, profile, domain)
    let snapshot = try UsageParsing.statusLine(
      data, provider: provider, at: credentials.clock.now())
    try store.save(snapshot, for: row)
  }
}

extension UsageSnapshot {
  func quotaAt(_ now: Date) -> [QuotaBucket] {
    quota.map { bucket in
      var item = bucket
      item.freshness = .classify(observedAt: item.observedAt, resetsAt: item.resetsAt, now: now)
      return item
    }.sorted { $0.bucketID < $1.bucketID }
  }

  // A limit is one observation of both windows. Mixing windows can resurrect a removed limit.
  mutating func mergeSessions(_ local: UsageSnapshot) {
    func group(_ item: QuotaBucket) -> Substring { item.bucketID.prefix { $0 != ":" } }
    let cached = Dictionary(grouping: quota, by: group)
    let newer = Dictionary(grouping: local.quota, by: group).filter { key, items in
      (items.first?.observedAt ?? .distantPast) > (cached[key]?.first?.observedAt ?? .distantPast)
    }
    if planTier == nil
      || (local.quota.compactMap(\.observedAt).max() ?? .distantPast)
        > (quota.compactMap(\.observedAt).max() ?? .distantPast)
    {
      planTier = local.planTier ?? planTier
    }
    quota = cached.merging(newer) { _, latest in latest }.values.flatMap { $0 }
  }
}
