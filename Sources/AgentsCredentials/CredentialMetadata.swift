import Foundation

extension CredentialOperations {
  func readStateForInspection() throws -> CredentialState {
    guard try paths.requireExistingRoot() else {
      return CredentialState(updatedAt: clock.now())
    }
    // Check state first. The writer creates the lock before publishing state.
    if try CredentialPaths.itemInfo(paths.state) == nil,
      try CredentialPaths.itemInfo(paths.cliLock) == nil
    {
      return CredentialState(updatedAt: clock.now())
    }
    return try FileLock(url: paths.cliLock).reading { try readState() }
  }

  func readState() throws -> CredentialState {
    guard try paths.requireExistingRoot(), let data = try files.read(from: paths.state) else {
      return CredentialState(updatedAt: clock.now())
    }
    var state = try decode(
      CredentialState.self, from: data, file: "state.json",
      allowedVersions: 1...CredentialState.containerRuntimeSchemaVersion)
    for (provider, entry) in state.providers {
      guard ProviderID(rawValue: provider) != nil else {
        throw CredentialError.invalidMetadata(file: "state.json")
      }
      for (name, record) in entry.profiles {
        guard ProviderID.isValidProfileName(name), record.cooldownReason.map(Self.validTag) ?? true
        else { throw CredentialError.invalidMetadata(file: "state.json") }
        if let hint = record.displayHint {
          state.providers[provider]?.profiles[name]?.displayHint = redactedHint(hint)
        }
      }
    }
    return state
  }

  // The caller holds .cli.lock exclusively through lease admission.
  func ensureSchemaV2OnDisk(_ state: inout CredentialState) throws {
    if try state.schemaVersion < 2 || CredentialPaths.itemInfo(paths.state) == nil {
      try writeState(&state, at: state.updatedAt)
    }
  }

  func writeState(_ state: inout CredentialState, at now: Date) throws {
    state.schemaVersion = max(2, state.schemaVersion)
    state.updatedAt = now
    try files.write(try encode(state), to: paths.state)
  }

  static func validTag(_ tag: String) -> Bool {
    !tag.isEmpty && tag.utf8.count <= 64
      && tag.utf8.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
          || $0 == 45 || $0 == 46 || $0 == 95
      }
  }
  package func decode<T: Decodable>(
    _ type: T.Type, from data: Data, file: String, allowedVersions: ClosedRange<Int> = 1...1
  ) throws -> T {
    let decoder = JSONDecoder()
    guard let header = try? decoder.decode(SchemaHeader.self, from: data) else {
      throw CredentialError.invalidMetadata(file: file)
    }
    guard allowedVersions.contains(header.schemaVersion) else {
      throw CredentialError.unsupportedSchema(file: file)
    }
    decoder.dateDecodingStrategy = .custom { decoder in
      let date = try decoder.singleValueContainer().decode(String.self)
      if let parsed = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(date) {
        return parsed
      }
      return try Date.ISO8601FormatStyle().parse(date)
    }
    guard let value = try? decoder.decode(type, from: data) else {
      throw CredentialError.invalidMetadata(file: file)
    }
    return value
  }

  package func encode(_ value: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .custom { date, encoder in
      var value = encoder.singleValueContainer()
      try value.encode(
        date.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
    do {
      return try encoder.encode(value)
    } catch {
      throw CredentialError.filesystem(operation: "encode credential metadata", code: 0)
    }
  }
}

private struct SchemaHeader: Decodable {
  let schemaVersion: Int
}
