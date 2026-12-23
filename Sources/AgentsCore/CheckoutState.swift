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
    let decoder = JSONDecoder()
    guard case .object(var input) = try decoder.decode(JSONValue.self, from: bytes) else {
      throw CoreError.invalidState("invalid checkout state")
    }
    let current: Data
    if input["version"] == .int(1) {
      guard Set(input.keys) == ["version", "appliedLedger", "driftedOrphans"],
        case .object(let ledger) = input["appliedLedger"],
        case .array(let deployments) = ledger["deployments"],
        case .array(let orphans) = input["driftedOrphans"]
      else { throw CoreError.invalidState("invalid legacy checkout") }
      input["version"] = .int(2)
      let repository = JSONValue.array([.string(LayerOwner.repository.rawValue)])
      var owners = [String: JSONValue]()
      for deployment in deployments {
        guard case .object(let fields) = deployment, case .string(let id) = fields["id"] else {
          throw CoreError.invalidState("invalid legacy deployment")
        }
        owners[id] = repository
      }
      input["deploymentOwners"] = .object(owners)
      input["bundles"] = .array([])
      input["vendorPlugins"] = .array([])
      input["driftedOrphans"] = .array(
        try orphans.map { orphan in
          guard case .object(var fields) = orphan, fields["owners"] == nil else {
            throw CoreError.invalidState("invalid legacy owners")
          }
          fields["owners"] = repository
          return .object(fields)
        })
      current = try JSONEncoder().encode(input)
    } else {
      current = bytes
    }
    let state = try decoder.decode(Self.self, from: current)
    guard try decoder.decode(JSONValue.self, from: state.encoded()) == .object(input) else {
      throw CoreError.invalidState("unexpected checkout state fields")
    }
    return state
  }
}

private enum JSONValue: Decodable, Equatable {
  case object([String: Self])
  case array([Self])
  case string(String)
  case int(Int64)
  case double(Double)
  case bool(Bool)
  case null

  init(from decoder: Decoder) throws {
    let value = try decoder.singleValueContainer()
    if value.decodeNil() {
      self = .null
    } else if let flag = try? value.decode(Bool.self) {
      self = .bool(flag)
    } else if let number = try? value.decode(Int64.self) {
      self = .int(number)
    } else if let number = try? value.decode(Double.self) {
      self = .double(number)
    } else if let text = try? value.decode(String.self) {
      self = .string(text)
    } else if let array = try? value.decode([Self].self) {
      // Codable emits the two layer owners in either order.
      self = .array(
        array == [.string("repository"), .string("personal")] ? array.reversed() : array)
    } else {
      self = .object(try value.decode([String: Self].self))
    }
  }
}

extension JSONValue: Encodable {
  func encode(to encoder: Encoder) throws {
    var value = encoder.singleValueContainer()
    switch self {
    case .object(let fields): try value.encode(fields)
    case .array(let items): try value.encode(items)
    case .string(let text): try value.encode(text)
    case .int(let number): try value.encode(number)
    case .double(let number): try value.encode(number)
    case .bool(let flag): try value.encode(flag)
    case .null: try value.encodeNil()
    }
  }
}
