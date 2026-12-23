import Foundation

package struct DriftedOrphanRecord: Codable, Hashable, Sendable {
  package enum Kind: String, Codable, Sendable { case skill, wholeFile, region }
  package let path: String
  package let kind: Kind
  package let component: String
  package let name: String
  package let reason: String
  package let region: String?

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
  package var version = 1
  package var appliedLedger: ResolvedLedger
  package var driftedOrphans: [DriftedOrphanRecord]

  package init(appliedLedger: ResolvedLedger, driftedOrphans: [DriftedOrphanRecord] = []) {
    self.appliedLedger = appliedLedger
    self.driftedOrphans = driftedOrphans
  }

  package func validate() throws {
    let limits = LedgerLimits.standard
    guard version == 1, appliedLedger.pendingDeployment == nil,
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
    let state = try JSONDecoder().decode(Self.self, from: bytes)
    guard let input = try JSONSerialization.jsonObject(with: bytes) as? NSDictionary,
      try input.isEqual(JSONSerialization.jsonObject(with: state.encoded()))
    else { throw CoreError.invalidState("unexpected checkout state fields") }
    return state
  }
}
