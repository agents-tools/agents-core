import Foundation

/// Git selection intent, encoded using the declaration's requirement keys.
public enum SourceRequirement: Codable, Equatable, Sendable {
  case branch(String)
  case revision(String)
  case exact(String)
  case upToNextMajor(from: String)
  case upToNextMinor(from: String)
  case range(from: String, to: String)

  package var kind: String {
    switch self {
    case .branch: "branch"
    case .revision: "revision"
    case .exact: "exact"
    case .upToNextMajor: "from"
    case .upToNextMinor: "minor"
    case .range: "range"
    }
  }

  package var value: String {
    switch self {
    case .branch(let value), .revision(let value), .exact(let value),
      .upToNextMajor(let value), .upToNextMinor(let value), .range(let value, _):
      value
    }
  }

  package var upperBound: String? {
    if case .range(_, let upper) = self { return upper }
    return nil
  }

  private enum CodingKeys: String, CodingKey {
    case branch, revision, exact, from, upToNextMinor, to
  }

  public init(from decoder: Decoder) throws {
    guard let requirement = try Self.decodeIfPresent(from: decoder) else {
      throw CoreError.invalidState("empty requirement")
    }
    self = requirement
  }

  private static func decodeIfPresent(from decoder: Decoder) throws -> SourceRequirement? {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let keys: [CodingKeys] = [.branch, .revision, .exact, .from, .upToNextMinor]
    let present = keys.filter { container.contains($0) }
    guard present.count <= 1, !container.contains(.to) || container.contains(.from) else {
      throw CoreError.invalidState("conflicting source requirements")
    }
    guard let key = present.first else { return nil }
    let value = try container.decode(String.self, forKey: key)
    let upper = try container.decodeIfPresent(String.self, forKey: .to)
    let requirement: Self
    switch key {
    case .branch: requirement = .branch(value)
    case .revision: requirement = .revision(value)
    case .exact: requirement = .exact(value)
    case .upToNextMinor: requirement = .upToNextMinor(from: value)
    case .from:
      requirement = upper.map { .range(from: value, to: $0) } ?? .upToNextMajor(from: value)
    case .to: throw CoreError.invalidState("upper bound needs a lower bound")
    }
    try requirement.validate()
    return requirement
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    let key =
      kind == "minor"
      ? CodingKeys.upToNextMinor : kind == "range" ? .from : CodingKeys(rawValue: kind)
    guard let key else { throw CoreError.invalidState("unsupported requirement: \(kind)") }
    try container.encode(value, forKey: key)
    try container.encodeIfPresent(upperBound, forKey: .to)
  }

  package func validate() throws {
    guard !value.isEmpty, !value.hasPrefix("-"), !value.contains("\0") else {
      throw CoreError.invalidState("invalid source requirement")
    }
    if isVersionRequirement {
      guard let lower = SemanticVersion(value) else {
        throw CoreError.invalidState("invalid version: \(value)")
      }
      if (kind == "from" && lower.major == Int.max) || (kind == "minor" && lower.minor == Int.max) {
        throw CoreError.invalidState("version bound cannot be incremented")
      }
      if kind == "range" {
        guard let upperBound, let upper = SemanticVersion(upperBound), lower < upper else {
          throw CoreError.invalidState("invalid version range")
        }
      }
    } else if kind != "branch" && kind != "revision" {
      throw CoreError.invalidState("unsupported requirement: \(kind)")
    }
  }

  var isVersionRequirement: Bool {
    switch kind {
    case "exact", "from", "minor", "range":
      return true
    default:
      return false
    }
  }
}

struct SemanticVersion: Comparable, Equatable, Sendable, CustomStringConvertible {
  var major: Int
  var minor: Int
  var patch: Int
  var prerelease: [String]
  var buildMetadata: [String]

  init(major: Int, minor: Int, patch: Int) {
    self.major = major
    self.minor = minor
    self.patch = patch
    self.prerelease = []
    self.buildMetadata = []
  }

  init?(_ raw: String) {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let body =
      trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
    let metadataParts = body.split(
      separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
    let versionParts = metadataParts[0].split(
      separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
    let parts = versionParts[0].split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3,
      parts.allSatisfy({ Self.isNumeric(String($0)) && ($0.count == 1 || !$0.hasPrefix("0")) }),
      let major = Int(parts[0]),
      let minor = Int(parts[1]),
      let patch = Int(parts[2])
    else {
      return nil
    }
    let prerelease =
      versionParts.count == 2
      ? versionParts[1].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
      : []
    let buildMetadata =
      metadataParts.count == 2
      ? metadataParts[1].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
      : []
    guard
      prerelease.allSatisfy({
        Self.isIdentifier($0) && (!Self.isNumeric($0) || $0.count == 1 || !$0.hasPrefix("0"))
      }), buildMetadata.allSatisfy(Self.isIdentifier)
    else {
      return nil
    }
    self.major = major
    self.minor = minor
    self.patch = patch
    self.prerelease = prerelease
    self.buildMetadata = buildMetadata
  }

  var description: String {
    let suffix = prerelease.isEmpty ? "" : "-" + prerelease.joined(separator: ".")
    let metadata = buildMetadata.isEmpty ? "" : "+" + buildMetadata.joined(separator: ".")
    return "\(major).\(minor).\(patch)" + suffix + metadata
  }

  /// Checks a lower-inclusive, upper-exclusive range using SemVer precedence.
  /// Prereleases require a prerelease bound with the same major, minor, and patch.
  func isInRange(from lowerBound: SemanticVersion, to upperBound: SemanticVersion) -> Bool {
    guard self >= lowerBound && self < upperBound else { return false }
    return prerelease.isEmpty
      || [lowerBound, upperBound].contains { bound in
        !bound.prerelease.isEmpty
          && major == bound.major && minor == bound.minor && patch == bound.patch
      }
  }

  // Build metadata does not affect SemVer precedence.
  static func == (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
    lhs.major == rhs.major && lhs.minor == rhs.minor && lhs.patch == rhs.patch
      && lhs.prerelease == rhs.prerelease
  }

  static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
    if lhs.major != rhs.major {
      return lhs.major < rhs.major
    }
    if lhs.minor != rhs.minor {
      return lhs.minor < rhs.minor
    }
    if lhs.patch != rhs.patch {
      return lhs.patch < rhs.patch
    }
    if lhs.prerelease.isEmpty || rhs.prerelease.isEmpty {
      return !lhs.prerelease.isEmpty && rhs.prerelease.isEmpty
    }
    for (left, right) in zip(lhs.prerelease, rhs.prerelease) {
      if left == right { continue }
      let leftNumeric = isNumeric(left)
      let rightNumeric = isNumeric(right)
      if leftNumeric && rightNumeric && left.count != right.count {
        return left.count < right.count
      }
      if leftNumeric != rightNumeric {
        return leftNumeric
      }
      return left < right
    }
    return lhs.prerelease.count < rhs.prerelease.count
  }

  private static func isNumeric(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
  }

  private static func isIdentifier(_ value: String) -> Bool {
    !value.isEmpty
      && value.utf8.allSatisfy {
        $0 == 45 || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
      }
  }
}

extension SourceRequirement {
  /// Canonical spelling for new declaration and ledger fields. Decoding keeps stored spelling.
  public func canonicalized() throws -> SourceRequirement {
    try validate()
    switch self {
    case .branch, .revision: return self
    case .exact(let version): return .exact(SemanticVersion(version)!.description)
    default:
      let (lower, upper) = declarationBounds!
      let (major, majorOverflow) = lower.major.addingReportingOverflow(1)
      if !majorOverflow, upper == SemanticVersion(major: major, minor: 0, patch: 0) {
        return .upToNextMajor(from: lower.description)
      }
      let (minor, minorOverflow) = lower.minor.addingReportingOverflow(1)
      if !minorOverflow, upper == SemanticVersion(major: lower.major, minor: minor, patch: 0) {
        return .upToNextMinor(from: lower.description)
      }
      return .range(from: lower.description, to: upper.description)
    }
  }

  package var canonical: SourceRequirement { (try? canonicalized()) ?? self }

  /// Declaration comparison expands range spellings; exact requirements retain metadata.
  package func declarationEquivalent(to other: SourceRequirement) -> Bool {
    switch (self, other) {
    case (.branch(let lhs), .branch(let rhs)), (.revision(let lhs), .revision(let rhs)):
      return lhs == rhs
    case (.exact(let lhs), .exact(let rhs)):
      guard let left = SemanticVersion(lhs), let right = SemanticVersion(rhs) else { return false }
      return left.description == right.description
    default:
      guard let left = declarationBounds, let right = other.declarationBounds else { return false }
      return left.0 == right.0 && left.1 == right.1
    }
  }

  package func validateMarketplaceVersion() throws {
    try validate()
    guard isVersionRequirement, value.utf8.count <= 128,
      upperBound.map({ $0.utf8.count <= 128 }) ?? true,
      self == canonical
    else { throw MarketplaceError.invalidPackage("invalid version requirement: " + value) }
  }

  package func admitsMarketplaceVersion(_ version: String) -> Bool {
    if case .exact(let exact) = self { return version == exact }
    guard let parsed = SemanticVersion(version), let (lower, upper) = declarationBounds else {
      return false
    }
    return parsed.isInRange(from: lower, to: upper)
  }

  package var marketplaceDescription: String {
    if case .exact(let exact) = self { return exact }
    guard let (lower, upper) = declarationBounds else { return value }
    return ">=\(lower), <\(upper)"
  }

  private var declarationBounds: (SemanticVersion, SemanticVersion)? {
    switch self {
    case .range(let from, let to):
      guard let lower = SemanticVersion(from), let upper = SemanticVersion(to) else { return nil }
      return (lower, upper)
    case .upToNextMajor(let from), .upToNextMinor(let from):
      guard let lower = SemanticVersion(from) else { return nil }
      if case .upToNextMajor = self {
        let (major, overflow) = lower.major.addingReportingOverflow(1)
        return overflow ? nil : (lower, SemanticVersion(major: major, minor: 0, patch: 0))
      }
      let (minor, overflow) = lower.minor.addingReportingOverflow(1)
      return overflow ? nil : (lower, SemanticVersion(major: lower.major, minor: minor, patch: 0))
    default: return nil
    }
  }
}
