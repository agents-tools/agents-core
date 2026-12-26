import Foundation
import KagomeCredentials
import KagomePaths

struct UsageSnapshotStore: Sendable {
  let credentials: CredentialOperations

  struct Entry: Codable {
    let domain: CredentialDomain
    let registrationID: UUID
    let snapshot: UsageSnapshot
  }

  struct Cache: Codable {
    var schemaVersion = 1
    var providers: [String: [String: Entry]] = [:]

    subscript(row: Registration) -> UsageSnapshot? {
      get {
        guard let entry = providers[row.provider.rawValue]?[row.profile],
          entry.domain == row.domain, entry.registrationID == row.id
        else { return nil }
        return entry.snapshot
      }
      set {
        providers[row.provider.rawValue, default: [:]][row.profile] = newValue.map {
          Entry(domain: row.domain, registrationID: row.id, snapshot: $0)
        }
      }
    }
  }

  private func load(_ directory: URL, domain: CredentialDomain) throws -> Cache {
    let file = KagomePaths.usageSnapshotsFileName
    guard let data = try AtomicFileStore().read(from: directory.appendingPathComponent(file)) else {
      return Cache()
    }
    let cache = try credentials.decode(Cache.self, from: data, file: file)
    for (provider, profiles) in cache.providers {
      guard ProviderID(rawValue: provider) != nil else {
        throw CredentialError.invalidMetadata(file: file)
      }
      for (name, entry) in profiles {
        guard ProviderID.isValidProfileName(name), entry.domain == domain,
          entry.snapshot.planTier == UsageParsing.plan(entry.snapshot.planTier),
          entry.snapshot.quota.allSatisfy(Self.valid)
        else { throw CredentialError.invalidMetadata(file: file) }
      }
    }
    return cache
  }

  private static func valid(_ bucket: QuotaBucket) -> Bool {
    func safe(_ token: Substring) -> Bool {
      UsageParsing.identifier(String(token)) == token
    }
    return bucket.remainingUnit == UsageParsing.unit(bucket.remainingUnit)
      && bucket.bucketID.split(separator: ":", omittingEmptySubsequences: false).allSatisfy {
        safe($0) || $0.wholeMatch(of: /bucket-[0-9a-f]{12}/) != nil
      }
      && bucket.label.split(separator: " ", omittingEmptySubsequences: false).allSatisfy { token in
        safe(token) || bucket.windowMinutes.map { QuotaBucket.windowLabel($0) == token } == true
      }
      && bucket.remainingPercent.map { (0...100).contains($0) } ?? true
  }

  func read(_ domain: CredentialDomain) throws -> [(Registration, UsageSnapshot)] {
    try credentials.withRegistrations(domain) { rows, directory in
      guard !rows.isEmpty else { return [] }
      let cache = try load(directory, domain: domain)
      return rows.map { ($0, cache[$0] ?? UsageSnapshot()) }
    }
  }

  func save(_ snapshot: UsageSnapshot, for row: Registration) throws {
    guard snapshot.quota.allSatisfy(Self.valid) else { throw UsageError.invalid }
    try credentials.withRegistrations(row.domain, writing: true) { rows, directory in
      guard
        rows.contains(where: {
          $0.provider == row.provider && $0.profile == row.profile && $0.id == row.id
        })
      else {
        throw UsageError.registrationChanged
      }
      let existing = try load(directory, domain: row.domain)
      var value = snapshot
      let previous = existing[row]
      if value.quota.isEmpty { value.quota = previous?.quota ?? [] }
      value.localUsage = value.localUsage ?? previous?.localUsage
      value.planTier = value.planTier ?? previous?.planTier
      var cache = Cache()
      for current in rows { if let item = existing[current] { cache[current] = item } }
      cache[row] = value
      try AtomicFileStore().write(
        credentials.encode(cache),
        to: directory.appendingPathComponent(KagomePaths.usageSnapshotsFileName))
    }
  }
}
