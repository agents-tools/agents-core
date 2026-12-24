import Foundation
import Testing

@testable import AgentsCredentials
@testable import AgentsUsage

#if os(macOS)
  import Darwin
#else
  import Glibc
#endif

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let secret = "SENTINEL_SECRET_TOKEN_9F8E7D6C5B4A"
private let email = "test@example.org"

private func fixture(
  _ provider: ProviderID, response: [Data] = [], relocated: Bool = false,
  _ body: (CredentialOperations, UsageOperations, URL) throws -> Void
) throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let paths = try CredentialPaths(
    root: relocated ? root.appendingPathComponent("relocated-cli") : nil, realHome: root)
  let program = root.appendingPathComponent(provider.rawValue)
  let output = root.appendingPathComponent("output")
  try response.reduce(Data(), +).write(to: output)
  let script = """
    #!/bin/sh
    set -eu
    umask 077
    case "$*" in
      *app-server)
        read -r line
        case "$line" in *initialize*) ;; *) exit 2 ;; esac
        printf '%s\\n' '{"id":1,"result":{}}'
        read -r line
        case "$line" in *initialized*) ;; *) exit 3 ;; esac
        read -r line
        case "$line" in *account/rateLimits/read*) ;; *) exit 4 ;; esac
        /usr/bin/tail -n +2 "$OUTPUT" ;;
      'usage --json') : > "$OUTPUT.launched"; /bin/cat "$OUTPUT" ;;
      *)
        if [ -n "${GEMINI_HOME:-}" ]; then
          /bin/mkdir -p "$GEMINI_HOME/antigravity-cli"
          echo fixture > "$GEMINI_HOME/antigravity-cli/antigravity-oauth-token"
        elif [ -n "${CODEX_HOME:-}" ]; then
          echo '{}' > "$CODEX_HOME/auth.json"
        else
          echo '{}' > "$CLAUDE_CONFIG_DIR/.credentials.json"
        fi ;;
    esac
    """
  // Only the writer process opens the executable for writing. Concurrent forks
  // in the test runner could otherwise inherit that descriptor and cause ETXTBSY.
  let writer = try Process.run(
    URL(fileURLWithPath: "/bin/sh"),
    arguments: ["-c", #"umask 077; printf '%s' "$1" > "$2""#, "sh", script, program.path])
  writer.waitUntilExit()
  try #require(writer.terminationStatus == 0)
  try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
  let credential = CredentialOperations(
    paths: paths, clock: FixedClock(now), environment: ["PATH": root.path, "OUTPUT": output.path],
    currentDirectory: root.path)
  try credential.login(provider: provider, profile: "work")
  try body(
    credential, UsageOperations(credentials: credential),
    paths.accountDirectory(provider: provider, profile: "work"))
}

private func makeDirectory(_ root: URL, _ path: String) throws -> URL {
  let folder = root.appendingPathComponent(path)
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  return folder
}

private func checkCache(_ credential: CredentialOperations) throws {
  let url = credential.paths.usageSnapshots
  let bytes = try Data(contentsOf: url)
  let text = String(decoding: bytes, as: UTF8.self)
  #expect(!text.contains(secret) && !text.contains(email) && !text.contains("/private"))
  #expect(try UsageParsing.json(bytes).integer("schemaVersion") == 1)
  #expect(try CredentialPaths.itemInfo(url)!.st_mode & 0o777 == 0o600)
}

@Test func codexOfflineCumulativeFallbackWindowsAndEscapes() throws {
  try fixture(.codex) { credential, usage, account in
    let folder = try makeDirectory(account, ".codex/sessions/2026/01")
    func line(_ info: String, _ limits: String = "null", _ time: Int = 0) -> String {
      """
      {"type":"event_msg","timestamp":\(1_800_000_000 + time),"payload":{"type":"token_count","info":{\(info)},"rate_limits":\(limits)}}
      """
    }
    let cumulative =
      #""total_token_usage":{"input_tokens":10,"cached_input_tokens":3,"output_tokens":5,"reasoning_output_tokens":2,"total_tokens":15}"#
    let last = #""last_token_usage":{"total_tokens":4}"#
    let first =
      #"{ "limit_id":"codex","primary":{"window_minutes":15,"used_percent":10,"resets_at":1800000030},"secondary":{"window_minutes":10080,"used_percent":100},"plan_type":"plus"}"#
    let second = #"{"limit_id":"codex-spark","primary":{"window_minutes":60,"used_percent":22}}"#
    let stale = #"{"limit_id":"codex","primary":{"used_percent":99}}"#
    let events = [
      line(last), line(cumulative, first), line(cumulative, second), line(cumulative, stale, -1),
      line(cumulative), "bad",
    ]
    try Data(events.joined(separator: "\n").utf8).write(
      to: folder.appendingPathComponent("rollout-a.jsonl"))
    try Data([line(last), line(last)].joined(separator: "\n").utf8).write(
      to: folder.appendingPathComponent("rollout-b.jsonl"))
    let outside = try makeDirectory(credential.paths.root, "outside")
    let target = outside.appendingPathComponent("rollout-escape.jsonl")
    try Data(line(cumulative).utf8).write(to: target)
    try FileManager.default.createSymbolicLink(
      at: folder.appendingPathComponent("rollout-link.jsonl"), withDestinationURL: target)
    try FileManager.default.createSymbolicLink(
      at: folder.appendingPathComponent("link"), withDestinationURL: outside)
    try Data(line(cumulative).utf8).write(to: folder.appendingPathComponent("auth.json"))
    _ = try credential.cooldown(provider: .codex, profile: "work", duration: 5, reason: "manual")
    let lease = try credential.withCredentialLock {
      try credential.leases.acquireExclusive(
        provider: .codex, profile: "work", launchesChild: false)
    }
    defer { lease.release() }
    let report = try #require(try usage.report().first)
    let metrics = try #require(report.localUsage)
    #expect(try usage.cachedReport().first?.localUsage == nil)
    #expect(metrics.totalTokens == 23 && metrics.sessionCount == 2)
    #expect(
      metrics.inputTokens == 10 && metrics.cachedInputTokens == 3 && metrics.reasoningTokens == 2)
    #expect(report.quota.count == 3 && report.planTier == "plus")
    let primary = try #require(report.quota.first { $0.bucketID == "codex:primary" })
    #expect(
      primary.label == "codex 15m" && primary.remainingPercent == 90 && primary.observedAt == now)
    #expect(primary.resetsAt == now.addingTimeInterval(30))
    #expect(report.quota.contains { $0.label == "codex 7d" && $0.remainingPercent == 0 })
    #expect(report.cooldown?.remainingSeconds == 5 && report.cooldown?.reason == "manual")
    #expect(try CredentialPaths.itemInfo(credential.paths.usageSnapshots) == nil)
    #expect(try usage.report() == [report])
  }
}

@Test func claudeSessionsDeduplicateAndMergeStatusLine() throws {
  try fixture(.claude) { credential, usage, account in
    let folder = try makeDirectory(account, ".claude/projects/project")
    func event(_ message: String, _ request: String, _ output: Int) -> String {
      """
      {"type":"assistant","requestId":"\(request)","timestamp":"2027-01-15T08:00:00.123Z","message":{"id":"\(message)","usage":{"input_tokens":5,"output_tokens":\(output),"cache_creation_input_tokens":3,"cache_read_input_tokens":4}}}
      """
    }
    let lines = [
      event("a", "r1", 1), event("a", "r1", 2), event("a", "r2", 2), event("b", "r2", 2),
      event("c", "r3", 3),
    ]
    try Data(lines.joined(separator: "\n").utf8).write(
      to: folder.appendingPathComponent("chat.jsonl"))
    let status = """
      {"email":"\(email)","auth":"\(secret)","rate_limits":{"five_hour":{"used_percentage":42.5,"resets_at":1800000900},"seven_day":{"used_percentage":5}},"cost":{"total_cost_usd":2.5},"context_window":{"total_input_tokens":9,"context_window_size":200000,"used_percentage":11}}
      """
    try usage.ingest(provider: .claude, profile: "work", data: Data(status.utf8))
    let report = try #require(try usage.report().first)
    let metrics = try #require(report.localUsage)
    #expect(try usage.cachedReport().first?.localUsage?.source == .statusLine)
    #expect(metrics.inputTokens == 10 && metrics.outputTokens == 5 && metrics.totalTokens == 29)
    #expect(metrics.cachedInputTokens == 8 && metrics.cacheCreationInputTokens == 6)
    #expect(metrics.estimatedCostUSD == 2.5 && metrics.contextRemainingPercent == 89)
    #expect(metrics.reasoningTokens == nil && metrics.sessionCount == 1)
    #expect(report.quota.map(\.remainingPercent) == [57.5, 95])
    #expect(!report.capabilities.officialRefresh)
    #expect(throws: UsageError.unsupportedRefresh) {
      try usage.refresh(provider: .claude, profile: "work")
    }
    try checkCache(credential)
    try credential.remove(provider: .claude, profile: "work")
    #expect(try usage.cachedReport().isEmpty)
  }
}

@Test func agyFreshnessRedactionAndAtomicCache() throws {
  try fixture(.agy) { credential, usage, _ in
    let status = """
      {"email":"\(email)","cwd":"/private/path","plan_tier":"Pro","cost":{"total_usd":3.5},"context_window":{"total_input_tokens":8,"total_output_tokens":2},"quota":{"gemini-weekly":{"remaining_fraction":0.75,"reset_in_seconds":7200},"credits":{"remaining_amount":17,"remaining_unit":"credits"},"\(secret)":{"disabled":true,"unit":"\(secret)"}}}
      """
    try usage.ingest(provider: .agy, profile: "work", data: Data(status.utf8))
    let report = try #require(try usage.report().first)
    #expect(report.planTier == "Pro" && report.localUsage?.totalTokens == 10)
    #expect(report.localUsage?.estimatedCostUSD == 3.5 && report.localUsage?.sessionCount == nil)
    #expect(report.quota.contains { $0.disabled == true && $0.remainingPercent == nil })
    #expect(
      report.quota.contains {
        $0.remainingAmount == 17 && $0.remainingUnit == "credits" && $0.remainingPercent == nil
      })
    try checkCache(credential)
    let file = credential.paths.usageSnapshots
    let original = try Data(contentsOf: file)
    for (age, expected) in [
      (0, QuotaFreshness.fresh), (300, .cached), (3600, .stale), (7200, .expired),
    ] {
      let reader = UsageOperations(
        paths: credential.paths,
        clock: FixedClock(now.addingTimeInterval(Double(age))))
      let bucket = try #require(
        try reader.report().first?.quota.first { $0.bucketID == "gemini-weekly" })
      #expect(
        bucket.observedAt == now && bucket.freshness == expected && bucket.remainingPercent == 75)
    }
    #expect(QuotaFreshness.classify(observedAt: nil, resetsAt: nil, now: now) == .unknown)
    #expect(try Data(contentsOf: file) == original)
    let moved = file.appendingPathExtension("backup")
    try FileManager.default.moveItem(at: file, to: moved)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: moved)
    #expect(throws: CredentialError.self) { try usage.report() }
    #expect(throws: CredentialError.self) {
      try usage.ingest(provider: .agy, profile: "work", data: Data(status.utf8))
    }
    #expect(try Data(contentsOf: moved) == original)
  }
}

@Test func refreshRejectsReplacementBeforeLaunchAndSnapshotCommit() throws {
  let response = """
    {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
      {"name":"Gemini Models","buckets":[{"id":"credits","remaining_amount":33}]}
    ]}}}
    """
  try fixture(.agy, response: [Data(response.utf8)]) { credentials, usage, _ in
    let paths = credentials.paths
    let root = URL(fileURLWithPath: credentials.currentDirectory)
    let launched = root.appendingPathComponent("output.launched")
    let other = CredentialOperations(
      paths: paths, clock: FixedClock(now), environment: ["PATH": root.path],
      currentDirectory: root.path)
    let selected = try usage.registration(.agy, "work", .cli)
    try other.remove(provider: .agy, profile: "work")
    #expect(throws: UsageError.registrationChanged) {
      try usage.refresh(provider: .agy, profile: "work", expectedRegistrationID: selected.id)
    }
    let current = try other.login(provider: .agy, profile: "work")
    try #require(current != selected.id)
    try usage.ingest(
      provider: .agy, profile: "work", domain: .cli,
      data: Data(#"{"quota":{"credits":{"remaining_amount":15}}}"#.utf8))
    let cache = try Data(contentsOf: paths.usageSnapshots)
    #expect(throws: UsageError.registrationChanged) {
      try usage.refresh(
        provider: .agy, profile: "work", domain: .cli, expectedRegistrationID: selected.id)
    }

    // A replacement can also happen between lookup and shared lease acquisition.
    do {
      try credentials.runBounded(selected, command: ["agy", "usage", "--json"]) { _ in
        Issue.record("A stale registration reached the provider.")
      }
      Issue.record("A stale registration acquired the lease.")
    } catch CredentialError.registrationChanged(provider: .agy, profile: "work") {}
    #expect(throws: UsageError.registrationChanged) {
      try usage.store.save(UsageSnapshot(), for: selected)
    }
    #expect(!FileManager.default.fileExists(atPath: launched.path))
    #expect(try Data(contentsOf: paths.usageSnapshots) == cache)
    try usage.refresh(provider: .agy, profile: "work", expectedRegistrationID: current)
    #expect(FileManager.default.fileExists(atPath: launched.path))
    let report = try #require(try usage.cachedReport(domain: .cli).first)
    #expect(report.registrationID == current && report.quota.first?.remainingAmount == 33)
  }
}

@Test func agyOfficialRefreshUnderLease() throws {
  let response = """
    {"status":"SUCCESS","command":{"name":"usage","data":{"email":"\(email)","plan_tier":"Ultra","groups":[
      {"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.5,"reset_time":"2027-01-16T08:00:00Z"},{"id":"gemini-weekly","window":"weekly","disabled":true}]},
      {"name":"Claude and GPT models","description":"\(secret)","buckets":[{"id":"credits","remaining_amount":33,"remaining_unit":"requests"}]}
    ]}}}
    """
  try fixture(.agy, response: [Data(response.utf8)]) { credential, usage, _ in
    let exclusive = try credential.withCredentialLock {
      try credential.leases.acquireExclusive(provider: .agy, profile: "work", launchesChild: false)
    }
    #expect(throws: CredentialError.self) { try usage.refresh(provider: .agy, profile: "work") }
    exclusive.release()
    let shared = try credential.withCredentialLock {
      try credential.leases.acquireShared(provider: .agy, profile: "work")
    }
    defer { shared.release() }
    try usage.refresh(provider: .agy, profile: "work")
    let report = try #require(try usage.report().first)
    #expect(report.quota.count == 3 && report.planTier == "Ultra")
    #expect(
      report.quota.contains {
        $0.windowMinutes == 300 && $0.remainingPercent == 50 && $0.resetsAt != nil
      })
    #expect(report.quota.contains { $0.windowMinutes == 10080 && $0.disabled == true })
    #expect(report.quota.contains { $0.remainingAmount == 33 && $0.remainingPercent == nil })
    #expect(report.quota.allSatisfy { $0.source == .agyUsage && $0.observedAt == now })
    try checkCache(credential)
  }
}

@Test func codexRPCAndInvalidResponses() throws {
  let initialize = Data("{\"id\":1,\"result\":{}}\n".utf8)
  let response = """
    {"method":"account/rateLimits/updated","params":{}}
    {"id":2,"result":{"rateLimits":{"planType":"plus"},"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":4,"windowDurationMins":90,"resetsAt":1800000040}},"codex-spark":{"primary":{"usedPercent":20},"email":"\(email)","token":"\(secret)"}}}}

    """
  try fixture(
    .codex,
    response: [initialize, Data(response.utf8.prefix(15)), Data(response.utf8.dropFirst(15))]
  ) { credential, usage, _ in
    try usage.refresh(provider: .codex, profile: "work")
    let report = try #require(try usage.report().first)
    #expect(report.quota.count == 2 && report.planTier == "plus")
    #expect(
      report.quota.contains {
        $0.remainingPercent == 96 && $0.windowMinutes == 90 && $0.source == .codexAppServer
      })
    try checkCache(credential)
  }
  for output in [
    Data("malformed\n".utf8), Data(repeating: 65, count: 1_048_577),
    Data("{\"id\":2,\"error\":\"\(secret)\"}\n".utf8),
  ] {
    try fixture(.codex, response: [initialize, output]) { credential, usage, _ in
      #expect(throws: UsageError.self) {
        try usage.refresh(provider: .codex, profile: "work")
      }
      let cache = try CredentialPaths.itemInfo(credential.paths.usageSnapshots)
      #expect(cache == nil)
    }
  }
}

@Test func latestCodexQuotaPerLimitAcrossSources() throws {
  let response = """
    {"id":1,"result":{}}
    {"id":2,"result":{"rateLimits":{"primary":{"usedPercent":35,"windowDurationMins":300}}}}

    """
  try fixture(.codex, response: [Data(response.utf8)]) { credential, usage, account in
    try usage.refresh(provider: .codex, profile: "work")
    let folder = try makeDirectory(account, ".codex/sessions")
    let file = folder.appendingPathComponent("rollout-sample.jsonl")
    func writeEvent(_ timestamp: Int) throws {
      let event = """
        {"type":"event_msg","timestamp":\(timestamp),"payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":12,"window_minutes":45}}}}
        """
      let large = String(repeating: "x", count: 1_048_577)
      try Data((large + "\n" + event).utf8).write(to: file)
    }
    try writeEvent(1_799_999_999)
    let cached = try usage.readQuotaSnapshot(provider: .codex, profile: "work", domain: .cli)
    #expect(cached.map(\.remainingPercent) == [65])
    try writeEvent(1_800_000_001)
    let latest = try usage.readQuotaSnapshot(provider: .codex, profile: "work", domain: .cli)
    #expect(latest.map(\.remainingPercent) == [88])
    #expect(try usage.readLocalUsage(provider: .codex, profile: "work", domain: .cli) == nil)
    let saved = try usage.readCachedQuotaSnapshot(
      provider: .codex, profile: "work", domain: .cli)
    #expect(saved == cached)
  }
}

@Test func concurrentIngestKeepsEveryProfile() throws {
  try fixture(.agy) { credential, usage, _ in
    let names = ["work", "personal", "other"]
    for name in names.dropFirst() { try credential.login(provider: .agy, profile: name) }
    DispatchQueue.concurrentPerform(iterations: names.count) { i in
      do {
        let data = Data("{\"quota\":{\"credits\":{\"remaining_amount\":\(i)}}}".utf8)
        try usage.ingest(provider: .agy, profile: names[i], data: data)
      } catch {
        Issue.record(error)
      }
    }
    for (i, name) in names.enumerated() {
      let quota = try usage.readQuotaSnapshot(provider: .agy, profile: name, domain: .cli)
      #expect(quota.first?.remainingAmount == Double(i))
    }
    try checkCache(credential)
  }
}

@Test func numericQuotaIdentifiersNeverReachReportsOrDisk() throws {
  let phone = "212-555-0100"
  let payload = """
    {"quota":{"\(phone)":{"remaining_amount":12},"gemini-\(phone)":{"remaining_fraction":0.2}}}
    """
  try fixture(.agy) { credential, usage, _ in
    try usage.ingest(provider: .agy, profile: "work", data: Data(payload.utf8))
    let reports = try usage.report()
    let buckets = try #require(reports.first?.quota)
    #expect(Set(buckets.map(\.bucketID)).count == 2)
    #expect(buckets.allSatisfy { $0.bucketID.hasPrefix("bucket-") && $0.label == "quota" })
    let report = String(decoding: try JSONEncoder().encode(reports), as: UTF8.self)
    let cache = try String(contentsOf: credential.paths.usageSnapshots, encoding: .utf8)
    #expect(!report.contains(phone) && !cache.contains(phone))
    let unsafe = cache.replacingOccurrences(of: buckets[0].bucketID, with: phone)
    try credential.files.write(Data(unsafe.utf8), to: credential.paths.usageSnapshots)
    #expect(throws: CredentialError.self) { try usage.report() }
  }
  let response = """
    {"groups":[{"name":"\(phone)","buckets":[{"id":"12345","remaining_fraction":0.9}]}]}
    """
  let agy = try UsageParsing.agyResponse(Data(response.utf8), at: now)
  #expect(agy.quota.first?.bucketID.hasPrefix("bucket-") == true)
  #expect(agy.quota.first?.label == "quota")
}

@Test func codexClampsPercentagesAndRejectsNegativeTokenCounts() throws {
  try fixture(.codex) { _, usage, account in
    let folder = try makeDirectory(account, ".codex/sessions")
    let event = """
      {"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":-1,"output_tokens":5}},"rate_limits":{"limit_id":"212-555-0100","primary":{"used_percent":-1},"secondary":{"used_percent":105}}}}
      """
    try Data(event.utf8).write(to: folder.appendingPathComponent("rollout-sample.jsonl"))
    let report = try #require(try usage.report().first)
    #expect(report.quota.map(\.remainingPercent) == [100, 0])
    #expect(report.quota.map(\.label) == ["quota primary", "quota secondary"])
    #expect(report.quota.allSatisfy { $0.bucketID.hasPrefix("bucket-") })
    #expect(report.localUsage?.inputTokens == nil && report.localUsage?.outputTokens == 5)
  }
}

@Test func claudeLinkedIdentitiesAreOrderIndependent() throws {
  try fixture(.claude) { _, usage, account in
    let folder = try makeDirectory(account, ".claude/projects/project")
    let file = folder.appendingPathComponent("session.jsonl")
    func line(_ message: String?, _ request: String?, _ count: Int) throws -> String {
      var body: UsageObject = ["usage": ["output_tokens": count, "input_tokens": 1]]
      body["id"] = message
      var event: UsageObject = ["type": "assistant", "message": body]
      event["requestId"] = request
      return String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
    }
    let records = try [
      line("a", "r1", 1), line("a", "r2", 3), line("b", "r2", 4),
      line(nil, "r1", 8), line("b", nil, 7), line("c", "r3", 2),
    ]
    for order in [
      [0, 1, 2, 3, 4, 5], [0, 2, 1, 3, 4, 5], [3, 4, 2, 0, 5, 1], [5, 4, 3, 2, 1, 0],
    ] {
      try Data(order.map { records[$0] }.joined(separator: "\n").utf8).write(to: file)
      let counts = try #require(
        try usage.readLocalUsage(provider: .claude, profile: "work", domain: .cli))
      #expect(counts.outputTokens == 10 && counts.inputTokens == 2 && counts.totalTokens == 12)
    }
  }
}

@Test func codexRejectsMalformedTrailingFramesBeforeSaving() throws {
  let frames = """
    {"id":1,"result":{}}
    {"id":2,"result":{"rateLimits":{"primary":{"usedPercent":29}}}}

    """
  for chunks in [
    [frames + "invalid\n"], [frames, "inv", "alid"], [frames, "{}\n"],
  ] {
    try fixture(.codex, response: chunks.map { Data($0.utf8) }) { credential, usage, _ in
      #expect(throws: UsageError.invalid) {
        try usage.refresh(provider: .codex, profile: "work")
      }
      let cache = try CredentialPaths.itemInfo(credential.paths.usageSnapshots)
      #expect(cache == nil)
    }
  }
  let notification = "\n{\"method\":\"account/rateLimits/updated\",\"params\":{}}\n"
  try fixture(.codex, response: [Data(frames.utf8), Data(notification.utf8)]) { _, usage, _ in
    try usage.refresh(provider: .codex, profile: "work")
    #expect(try usage.report().first?.quota.first?.remainingPercent == 71)
  }
}

@Test func agyGroupedUsagePreservesWindowIDsAndRedactsNumericIdentifiers() throws {
  let response = """
    \r{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
      {"name":"Gemini Models","buckets":[
        {"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.0822,"reset_time":"2026-12-18T03:05:28Z"},
        {"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.5231,"reset_time":"2026-12-12T19:41:31Z"}]},
      {"name":"Claude and GPT models","buckets":[
        {"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0,"reset_time":"2026-12-18T03:32:28Z"},
        {"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","disabled":true,"remaining_fraction":1}]}
    ]}}}\r\u{0}
    """
  try fixture(.agy, response: [Data(response.utf8)]) { credential, usage, _ in
    try usage.refresh(provider: .agy, profile: "work")
    let buckets = try usage.readQuotaSnapshot(provider: .agy, profile: "work", domain: .cli)
    #expect(buckets.map(\.bucketID) == ["3p-5h", "3p-weekly", "gemini-5h", "gemini-weekly"])
    #expect(
      buckets.map(\.label) == [
        "claude-and-gpt-models 5h", "claude-and-gpt-models 7d", "gemini-models 5h",
        "gemini-models 7d",
      ])
    #expect(buckets.first?.disabled == true && buckets.first?.remainingPercent == 100)
    #expect(buckets.last?.resetsAt?.ISO8601Format() == "2026-12-18T03:05:28Z")
    #expect(UsageParsing.identifier("212-555-0100").hasPrefix("bucket-"))
    try checkCache(credential)
  }
}

@Test func agyQualifiesOnlyCollidingGroupIDsAndWindows() throws {
  let response = """
    {"command":{"name":"usage","data":{"groups":[
      {"name":"Gemini Models","buckets":[
        {"id":"credits","remaining_amount":33},{"window":"weekly","disabled":true},
        {"id":"gemini-5h","remaining_fraction":0.5}]},
      {"name":"Claude and GPT models","buckets":[
        {"id":"credits","remaining_amount":17},{"window":"weekly","remaining_fraction":0.2},
        {"id":"3p-5h","remaining_fraction":0.4}]},
      {"name":"\(email)","buckets":[{"id":"credits","remaining_amount":9}]}
    ]}}}
    """
  try fixture(.agy, response: [Data(response.utf8)]) { credential, usage, _ in
    try usage.refresh(provider: .agy, profile: "work")
    let buckets = try usage.readQuotaSnapshot(provider: .agy, profile: "work", domain: .cli)
    let ids = Set(buckets.map(\.bucketID))
    #expect(ids.count == 7)
    #expect(ids.contains("3p-5h") && ids.contains("gemini-5h"))
    #expect(ids.contains("gemini-models:weekly") && ids.contains("claude-and-gpt-models:weekly"))
    #expect(buckets.first { $0.bucketID == "gemini-models:credits" }?.remainingAmount == 33)
    #expect(buckets.first { $0.bucketID == "claude-and-gpt-models:credits" }?.remainingAmount == 17)
    #expect(ids.contains { $0.hasPrefix("bucket-") && $0.hasSuffix(":credits") })
    try checkCache(credential)
  }
}

@Test func domainSeparatedObservationsAndRecreatedProfiles() throws {
  try fixture(.agy, relocated: true) { credentials, usage, _ in
    let paths = credentials.paths
    let app = paths.appRoot
    try FileManager.default.createDirectory(
      at: app.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    try CredentialPaths.ensureDirectory(app, mode: 0o700)
    let appLock = FileLock(url: app.appendingPathComponent(".app.lock"))
    func register(_ id: UUID) throws {
      try appLock.withExclusiveLock {
        var index = AppCredentialIndex()
        index[.agy].profiles["work"] = SavedLogin(slot: id, hint: nil, savedAt: now)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try AtomicFileStore().write(
          encoder.encode(index), to: app.appendingPathComponent("state.json"))
      }
    }
    let slot = UUID()
    try register(slot)
    let data = Data(#"{"quota":{"credits":{"remaining_amount":15}}}"#.utf8)
    #expect(throws: UsageError.ambiguousProfile) {
      try usage.ingest(provider: .agy, profile: "work", data: data)
    }
    try usage.ingest(provider: .agy, profile: "work", domain: .cli, data: data)
    try usage.ingest(
      provider: .agy, profile: "work", domain: .app,
      data: Data(#"{"quota":{"credits":{"remaining_amount":25}}}"#.utf8))
    let reports = try usage.report()
    #expect(reports.map(\.domain) == [.cli, .app])
    #expect(reports.map { $0.quota.first?.remainingAmount } == [15, 25])
    #expect(reports.last?.registrationID == slot)
    #expect(try usage.cachedReport() == reports)
    let appCache = app.appendingPathComponent("usage-snapshots.json")
    #expect(paths.usageSnapshots == paths.root.appendingPathComponent("usage-snapshots.json"))
    #expect(FileManager.default.fileExists(atPath: paths.usageSnapshots.path))
    #expect(appCache != paths.usageSnapshots)
    let original = try Data(contentsOf: appCache)
    let old = try usage.registration(.agy, "work", .cli)
    try credentials.remove(provider: .agy, profile: "work")
    #expect(try usage.cachedReport().map(\.domain) == [.app])
    try credentials.login(provider: .agy, profile: "work")
    #expect(try usage.cachedReport(domain: .cli).first?.registrationID != old.id)
    #expect(
      try usage.readCachedQuotaSnapshot(provider: .agy, profile: "work", domain: .cli).isEmpty)
    #expect(throws: UsageError.registrationChanged) {
      try usage.store.save(UsageSnapshot(), for: old)
    }
    #expect(try Data(contentsOf: appCache) == original)
    try register(UUID())
    #expect(
      try usage.readCachedQuotaSnapshot(provider: .agy, profile: "work", domain: .app).isEmpty)
    #expect(throws: UsageError.unsupportedRefresh) {
      try usage.refresh(provider: .agy, profile: "work", domain: .app)
    }
  }
}

@Test func sanitizedExpiryAndFailedRefreshKeepLastObservation() throws {
  let reply = """
    {"id":1,"result":{}}
    {"id":2,"result":{"rateLimits":{"primary":{"usedPercent":29}}}}

    """
  try fixture(.codex, response: [Data(reply.utf8)]) { credentials, usage, _ in
    try usage.refresh(provider: .codex, profile: "work")
    let original = try Data(contentsOf: credentials.paths.usageSnapshots)
    let output = credentials.paths.realHome.appendingPathComponent("output")
    let failure = "{\"id\":1,\"result\":{}}\n{\"id\":2,\"error\":{\"message\":\"401 \(secret)\"}}\n"
    try Data(failure.utf8).write(to: output)
    #expect(throws: UsageError.codexAuthenticationExpired) {
      try usage.refresh(provider: .codex, profile: "work")
    }
    #expect(!UsageError.codexAuthenticationExpired.localizedDescription.contains(secret))
    #expect(try Data(contentsOf: credentials.paths.usageSnapshots) == original)
    #expect(throws: UsageError.invalid) {
      try UsageParsing.statusLine(
        Data(repeating: 32, count: UsageOperations.inputLimit + 1), provider: .agy, at: now)
    }
  }
}

@Test func cachedReadsLeaveNewerSessionJSONLUntouched() throws {
  let response = """
    {"id":1,"result":{}}
    {"id":2,"result":{"rateLimits":{"primary":{"usedPercent":35,"windowDurationMins":300}}}}

    """
  try fixture(.codex, response: [Data(response.utf8)]) { _, usage, account in
    try usage.refresh(provider: .codex, profile: "work")
    let folder = try makeDirectory(account, ".codex/sessions")
    let file = folder.appendingPathComponent("rollout-sentinel.jsonl")
    let event = """
      {"type":"event_msg","timestamp":1800000001,"payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":137}},"rate_limits":{"limit_id":"codex","primary":{"used_percent":12,"window_minutes":300}}}}
      """
    try Data(event.utf8).write(to: file)

    // An old access time also detects a reader that scans and discards the result.
    let old = timespec(tv_sec: 1_000_000_000, tv_nsec: 0)
    try #require(utimensat(AT_FDCWD, file.path, [old, old], 0) == 0)
    let cached = try #require(try usage.cachedReport(domain: .cli).first)
    #expect(cached.localUsage == nil)
    #expect(cached.quota.map(\.remainingPercent) == [65])
    let quota = try usage.readCachedQuotaSnapshot(provider: .codex, profile: "work", domain: .cli)
    #expect(quota == cached.quota)
    let info = try #require(try CredentialPaths.itemInfo(file))
    #if os(macOS)
      #expect(info.st_atimespec.tv_sec == old.tv_sec)
    #else
      #expect(info.st_atim.tv_sec == old.tv_sec)
    #endif

    let full = try #require(try usage.report(domain: .cli).first)
    #expect(full.localUsage?.totalTokens == 137)
    #expect(full.quota.map(\.remainingPercent) == [88])
  }
}

@Test func sessionReaderSkipsWritableDirectoriesAndFiles() throws {
  try fixture(.codex) { _, usage, account in
    let folder = try makeDirectory(account, ".codex/sessions/2026/01")
    let file = folder.appendingPathComponent("rollout-event.jsonl")
    let event = """
      {"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":137}}}}
      """
    try Data(event.utf8).write(to: file)
    func tokens() throws -> Int? {
      try usage.readLocalUsage(provider: .codex, profile: "work", domain: .cli)?.totalTokens
    }
    try #require(chmod(file.path, 0o644) == 0)
    try #require(chmod(folder.path, 0o755) == 0)
    #expect(try tokens() == 137)
    for mode: mode_t in [0o777, 0o775, 0o757] {
      try #require(chmod(folder.path, mode) == 0)
      #expect(try tokens() == nil)
    }
    try #require(chmod(folder.path, 0o755) == 0)
    for mode: mode_t in [0o666, 0o620, 0o602] {
      try #require(chmod(file.path, mode) == 0)
      #expect(try tokens() == nil)
    }
    try #require(chmod(file.path, 0o600) == 0)
    #expect(try tokens() == 137)
  }
}
