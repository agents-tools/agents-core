import CoreFoundation
import Foundation

public enum LayerOwner: String, Codable, Hashable, Sendable {
  case repository, personal
}

package struct CheckoutBundleReceipt: Codable, Equatable, Sendable {
  package let destinationPath: String
  package let bundleDigest: String
  package let registrationPath: String
  package var owners: Set<LayerOwner>
  package let excluded: Bool
  package init(
    destinationPath: String, bundleDigest: String, registrationPath: String,
    owners: Set<LayerOwner>, excluded: Bool = false
  ) {
    self.destinationPath = destinationPath
    self.bundleDigest = bundleDigest
    self.registrationPath = registrationPath
    self.owners = owners
    self.excluded = excluded
  }
}

package struct CheckoutVendorReceipt: Codable, Equatable, Sendable {
  package let agent: AgentID
  package let id: String
  package var enabled: Bool
  package let previous: Bool?
  package var owners: Set<LayerOwner>

  package init(agent: AgentID, id: String, enabled: Bool, previous: Bool?, owners: Set<LayerOwner>)
  {
    self.agent = agent
    self.id = id
    self.enabled = enabled
    self.previous = previous
    self.owners = owners
  }
}

package struct DriftedOrphanRecord: Codable, Hashable, Sendable {
  package enum Kind: String, Codable, Sendable { case skill, wholeFile, region }
  package let path: String
  package let kind: Kind
  package let component: String
  package let name: String
  package let reason: String
  package let region: String?
  package var owners: Set<LayerOwner> = [.repository]

  package init(
    path: String, kind: Kind, component: String, name: String, reason: String, region: String? = nil
  ) {
    self.path = path
    self.kind = kind
    self.component = component
    self.name = name
    self.reason = reason
    self.region = region
  }
}

/// Physical ownership travels with a checkout, independently of the portable lock.
package struct CheckoutState: Codable, Equatable, Sendable {
  package var version = 2
  package var deploymentOwners: [String: Set<LayerOwner>]
  package var bundles: [CheckoutBundleReceipt] = []
  package var vendorPlugins: [CheckoutVendorReceipt] = []
  package var appliedLedger: ResolvedLedger
  package var driftedOrphans: [DriftedOrphanRecord]

  package init(appliedLedger: ResolvedLedger, driftedOrphans: [DriftedOrphanRecord] = []) {
    deploymentOwners = Dictionary(
      uniqueKeysWithValues: appliedLedger.deployments.map { ($0.id, [.repository]) })
    self.appliedLedger = appliedLedger
    self.driftedOrphans = driftedOrphans
  }

  package func validate() throws {
    let limits = LedgerLimits.standard
    guard version == 2, Set(deploymentOwners.keys) == Set(appliedLedger.deployments.map(\.id)),
      deploymentOwners.values.allSatisfy({ !$0.isEmpty }),
      driftedOrphans.allSatisfy({ !$0.owners.isEmpty }),
      Set(bundles.map(\.destinationPath)).count == bundles.count,
      bundles.allSatisfy({
        !$0.owners.isEmpty && $0.bundleDigest.count == 64
          && $0.bundleDigest.allSatisfy(\.isHexDigit)
      }),
      vendorPlugins.allSatisfy({
        !$0.owners.isEmpty && [.codex, .claudeCode].contains($0.agent) && !$0.id.isEmpty
      }),
      appliedLedger.pendingDeployment == nil,
      driftedOrphans.count <= limits.entries, Set(driftedOrphans).count == driftedOrphans.count
    else { throw CoreError.invalidState("invalid checkout state") }
    for orphan in driftedOrphans {
      guard orphan.path.hasPrefix("/"), (orphan.kind == .region) == (orphan.region != nil),
        [orphan.path, orphan.component, orphan.name, orphan.reason, orphan.region].compactMap({ $0 }
        ).allSatisfy({
          !$0.isEmpty && !$0.contains("\0") && $0.utf8.count <= limits.keyBytes
        })
      else { throw CoreError.invalidState("invalid checkout orphan") }
    }
    try ResolvedLedgerCodec.checkModel(appliedLedger, limits: limits)
    try appliedLedger.validate()
  }

  package func encoded() throws -> Data {
    try validate()
    let bytes = try StateStore.encode(self)
    try LedgerAdmission.check(bytes, limits: .standard)
    return bytes
  }

  static func decode(_ bytes: Data) throws -> Self {
    try LedgerAdmission.check(bytes, limits: .standard)
    guard var input = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
      throw CoreError.invalidState("invalid checkout state")
    }
    if let version = input["version"], Self.equalJSON(version, NSNumber(value: 1)) {
      guard Set(input.keys) == ["version", "appliedLedger", "driftedOrphans"],
        let ledger = input["appliedLedger"] as? [String: Any],
        let deployments = ledger["deployments"] as? [[String: Any]],
        let orphans = input["driftedOrphans"] as? [[String: Any]]
      else { throw CoreError.invalidState("invalid legacy checkout") }
      input["version"] = 2
      var owners = [String: [String]]()
      for deployment in deployments {
        if let id = deployment["id"] as? String { owners[id] = ["repository"] }
      }
      input["deploymentOwners"] = owners
      input["bundles"] = []
      input["vendorPlugins"] = []
      input["driftedOrphans"] = try orphans.map { orphan in
        guard orphan["owners"] == nil else { throw CoreError.invalidState("invalid legacy owners") }
        return orphan.merging(["owners": ["repository"]]) { _, new in new }
      }
    }
    let state = try JSONDecoder().decode(
      Self.self, from: JSONSerialization.data(withJSONObject: input))
    let encoded = try JSONSerialization.jsonObject(with: state.encoded())
    guard Self.equalJSON(input, encoded) else {
      throw CoreError.invalidState("unexpected checkout state fields")
    }
    return state
  }

  private static func equalJSON(_ lhs: Any, _ rhs: Any) -> Bool {
    switch (lhs, rhs) {
    case (let a as [String: Any], let b as [String: Any]):
      return a.count == b.count
        && a.allSatisfy { key, value in
          guard let other = b[key] else { return false }
          return equalJSON(value, other)
        }
    case (let a as [Any], let b as [Any]):
      guard a.count == b.count else { return false }
      // Codable emits owner sets in arbitrary order.
      if let owners = a as? [String], Set(owners) == ["repository", "personal"],
        let other = b as? [String]
      {
        return owners.sorted() == other.sorted()
      }
      return zip(a, b).allSatisfy(equalJSON)
    case (let a as NSNumber, let b as NSNumber):
      return CFGetTypeID(a) == CFGetTypeID(b) && a == b
    case (let a as String, let b as String): return a == b
    case (is NSNull, is NSNull): return true
    default: return false
    }
  }
}
