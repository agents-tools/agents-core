import AgentsCredentials
import Foundation

extension UsageOperations {
  public func refresh(
    provider: ProviderID, profile: String, domain: CredentialDomain = .cli,
    expectedRegistrationID: UUID? = nil
  ) throws {
    guard domain == .cli, provider != .claude else { throw UsageError.unsupportedRefresh }
    let row = try registration(
      provider, profile, domain, expectedRegistrationID: expectedRegistrationID)
    let command =
      provider == .agy ? ["agy", "usage", "--json"] : ProviderID.nativeCodex + ["app-server"]
    var snapshot: UsageSnapshot?
    var diagnostic: UsageError?
    func exchange(_ streams: any ProviderStreams) throws {
      var output = UsageOutput(streams: streams)
      if provider == .agy {
        try streams.closeInput()
        while try output.receive() {}
        snapshot = try UsageParsing.agyResponse(output.buffer, at: credentials.clock.now())
      } else {
        try output.send(
          #"{"method":"initialize","id":1,"params":{"clientInfo":{"name":"agents","title":"Agents","version":"1"}}}"#
        )
        let initialization = try output.response(id: 1)
        let reply: UsageObject
        if initialization["error"] != nil {
          reply = initialization
        } else {
          guard initialization.object("result") != nil else { throw UsageError.invalid }
          try output.send(#"{"method":"initialized"}"#)
          try output.send(#"{"method":"account/rateLimits/read","id":2}"#)
          reply = try output.response(id: 2)
        }
        try streams.closeInput()
        if let error = reply["error"], Self.isAuthenticationError(error) {
          diagnostic = .codexAuthenticationExpired
        }
        try output.finishRPC()
        if diagnostic != nil { return }
        guard let result = reply.object("result") else { throw UsageError.invalid }
        snapshot = try UsageParsing.codexResponse(result, at: credentials.clock.now())
      }
    }
    do {
      try credentials.runBounded(row, command: command, exchange: exchange)
    } catch CredentialError.registrationChanged {
      throw UsageError.registrationChanged
    } catch is TransportError {
      throw diagnostic ?? UsageError.failed
    } catch {
      if let diagnostic { throw diagnostic }
      throw error
    }
    if let diagnostic, snapshot == nil { throw diagnostic }
    guard let snapshot else { throw UsageError.failed }
    try store.save(snapshot, for: row)
  }

  private static func isAuthenticationError(_ value: Any) -> Bool {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)
    else { return false }
    let text = String(decoding: data, as: UTF8.self).lowercased()
    return text.contains("token_expired") || text.contains("unauthorized")
      || text.contains(/\b401\b/)
  }
}

private struct UsageOutput {
  let streams: any ProviderStreams
  var buffer = Data()
  var remaining = 1024 * 1024

  func send(_ line: String) throws { try streams.write(Data((line + "\n").utf8)) }

  mutating func receive() throws -> Bool {
    guard let chunk = try streams.read() else { return false }
    guard !chunk.isEmpty, chunk.count <= remaining else { throw UsageError.invalid }
    remaining -= chunk.count
    buffer.append(chunk)
    return true
  }

  // After the final reply, only notifications may precede EOF.
  mutating func finishRPC() throws {
    while try receive() {}
    for line in buffer.split(separator: 10) {
      if line.allSatisfy({ $0 == 13 || $0 == 32 || $0 == 9 }) { continue }
      let message = try UsageParsing.json(line)
      guard message["id"] == nil, let method = message["method"] as? String, !method.isEmpty,
        message["result"] == nil, message["error"] == nil
      else { throw UsageError.invalid }
    }
  }

  mutating func response(id: Int) throws -> UsageObject {
    while true {
      while let end = buffer.firstIndex(of: 10) {
        let message = try UsageParsing.json(buffer[..<end])
        buffer.removeSubrange(...end)
        if message["id"] == nil, let method = message["method"] as? String, !method.isEmpty,
          message["result"] == nil, message["error"] == nil
        {
          continue
        }
        guard message.integer("id") == id, message["method"] == nil,
          (message["error"] != nil) != (message["result"] != nil)
        else { throw UsageError.invalid }
        return message
      }
      guard try receive() else { throw UsageError.invalid }
    }
  }
}
