import Foundation
import KagomeCredentials

#if os(macOS)
  import CoreFoundation
#else
  import func CoreFoundation.CFGetTypeID
  import func CoreFoundation.CFBooleanGetTypeID
#endif

typealias UsageObject = [String: Any]

extension Dictionary where Key == String, Value == Any {
  func object(_ key: String) -> UsageObject? { self[key] as? UsageObject }

  private func finiteNumber(_ key: String) -> Double? {
    guard let value = self[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
      value.doubleValue.isFinite
    else { return nil }
    return value.doubleValue
  }

  func number(_ key: String) -> Double? {
    finiteNumber(key).flatMap { $0 >= 0 ? $0 : nil }
  }

  func integer(_ key: String) -> Int? {
    number(key).flatMap { $0 <= Double(Int32.max) ? Int(exactly: $0) : nil }
  }

  func date(_ key: String) -> Date? {
    if let seconds = number(key), seconds <= 253_402_300_799 {
      return Date(timeIntervalSince1970: seconds)
    }
    guard let text = self[key] as? String else { return nil }
    return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
      ?? (try? Date.ISO8601FormatStyle().parse(text))
  }

  func percent(_ key: String) -> Double? {
    finiteNumber(key).map { Swift.min(100, Swift.max(0, $0)) }
  }
}

enum UsageParsing {
  static func json(_ data: Data) throws -> UsageObject {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? UsageObject else {
      throw UsageError.invalid
    }
    return object
  }

  // Free-form model descriptions, labels and arbitrary JSON keys may identify the account.
  static func identifier(_ raw: String) -> String {
    let name = raw.lowercased().replacingOccurrences(of: " ", with: "-")
    let words = name.split(omittingEmptySubsequences: false, whereSeparator: { "-_.".contains($0) })
    let vocabulary: Set<String> = [
      "3p", "all", "and", "model", "models", "gemini", "claude", "gpt", "codex", "spark",
      "bengalfox",
      "codereview", "extra", "codexspark", "quota",
      "opus", "sonnet", "haiku", "flash", "pro", "low", "high", "weekly", "daily", "hourly",
      "standard", "premium", "credits", "requests", "review", "code", "fast", "default",
      "five", "hour", "seven", "day", "spend", "limit", "primary", "secondary",
    ]
    if name.utf8.count <= 80, !words.isEmpty,
      name.wholeMatch(of: /[a-z0-9._-]+/) != nil,
      words.allSatisfy({
        vocabulary.contains(String($0)) || $0.wholeMatch(of: /[1-9][0-9]{0,4}[mhd]/) != nil
      })
    {
      return name
    }
    return "bucket-"
      + CredentialDigest.hash(data: Data(raw.utf8)).prefix(6).map { String(format: "%02x", $0) }
      .joined()
  }

  private static func label(_ identifier: String) -> String {
    identifier.hasPrefix("bucket-") ? "quota" : identifier
  }

  static func plan(_ value: Any?) -> String? {
    guard let name = value as? String,
      [
        "free", "go", "plus", "pro", "prolite", "pro_lite", "team", "business", "enterprise",
        "edu", "max", "ultra", "standard", "premium", "google ai pro", "google ai ultra",
        "individual", "basic", "unknown",
      ].contains(name.lowercased())
    else { return nil }
    return name
  }

  static func unit(_ value: Any?) -> String? {
    guard let name = value as? String,
      ["credit", "credits", "tokens", "requests", "usd", "points", "ai credits", "units"].contains(
        name.lowercased())
    else { return nil }
    return name
  }

  static func codex(_ limits: UsageObject, id: String? = nil, at date: Date, source: UsageSource)
    -> UsageSnapshot
  {
    let group = identifier(
      id ?? (limits["limit_id"] as? String) ?? (limits["limitId"] as? String) ?? "codex")
    var result = UsageSnapshot(planTier: plan(limits["plan_type"] ?? limits["planType"]))
    for key in ["primary", "secondary"] {
      guard let window = limits.object(key),
        let used = window.percent("used_percent") ?? window.percent("usedPercent")
      else { continue }
      let duration = window.integer("window_minutes") ?? window.integer("windowDurationMins")
      let minutes = duration.flatMap { $0 > 0 ? $0 : nil }
      result.quota.append(
        QuotaBucket(
          bucketID: group + ":" + key,
          label: label(group) + " " + (minutes.map(QuotaBucket.windowLabel) ?? key),
          windowMinutes: minutes, remainingPercent: 100 - used, remainingAmount: nil,
          remainingUnit: nil,
          resetsAt: window.date("resets_at") ?? window.date("resetsAt"), disabled: nil,
          observedAt: date, freshness: .unknown, source: source, measurement: .serverSnapshot))
    }
    return result
  }

  static func codexResponse(_ response: UsageObject, at date: Date) throws -> UsageSnapshot {
    var result = UsageSnapshot()
    if let limits = response.object("rateLimits") {
      result = codex(limits, at: date, source: .codexAppServer)
    }
    if let groups = response.object("rateLimitsByLimitId"), !groups.isEmpty {
      result.quota = []
      for id in groups.keys.sorted() {
        guard let limits = groups.object(id) else { throw UsageError.invalid }
        let snapshot = codex(limits, id: id, at: date, source: .codexAppServer)
        result.quota += snapshot.quota
        result.planTier = result.planTier ?? snapshot.planTier
      }
    }
    guard !result.quota.isEmpty else { throw UsageError.invalid }
    return result
  }

  static func statusLine(_ data: Data, provider: ProviderID, at date: Date) throws -> UsageSnapshot
  {
    guard provider != .codex else { throw UsageError.unsupportedIngest }
    guard data.count <= UsageOperations.inputLimit else { throw UsageError.invalid }
    let body = try json(data)
    var result = UsageSnapshot(
      planTier: plan(body["plan_tier"]), localUsage: metrics(body, at: date))
    if provider == .agy {
      result.quota = agyQuota(body, at: date, source: .statusLine)
    } else if let limits = body.object("rate_limits") {
      for (key, minutes) in [("five_hour", 300), ("seven_day", 10080), ("spend_limit", nil)] {
        guard let item = limits.object(key), let used = item.percent("used_percentage") else {
          continue
        }
        result.quota.append(
          QuotaBucket(
            bucketID: key, label: minutes.map(QuotaBucket.windowLabel) ?? key,
            windowMinutes: minutes,
            remainingPercent: 100 - used, remainingAmount: nil, remainingUnit: nil,
            resetsAt: item.date("resets_at"),
            disabled: nil, observedAt: date, freshness: .unknown, source: .statusLine,
            measurement: .serverSnapshot))
      }
    }
    guard !result.quota.isEmpty || result.localUsage != nil else { throw UsageError.invalid }
    return result
  }

  private static func metrics(_ body: UsageObject, at date: Date, source: UsageSource = .statusLine)
    -> LocalUsageMetrics?
  {
    let cost = body.object("cost")
    let context = body.object("context_window")
    var metrics = LocalUsageMetrics(measurement: .localCount, source: source)
    metrics.inputTokens = context?.integer("total_input_tokens")
    metrics.outputTokens = context?.integer("total_output_tokens")
    if let input = metrics.inputTokens, let output = metrics.outputTokens, input <= Int.max - output
    {
      metrics.totalTokens = input + output
    }
    metrics.contextWindowSize = context?.integer("context_window_size").flatMap {
      $0 > 0 ? $0 : nil
    }
    metrics.contextRemainingPercent =
      context?.percent("remaining_percentage")
      ?? context?.percent("used_percentage").map { 100 - $0 }
    metrics.estimatedCostUSD = cost?.number("total_usd") ?? cost?.number("total_cost_usd")
    if metrics.inputTokens == nil && metrics.outputTokens == nil {
      guard
        metrics.estimatedCostUSD != nil || metrics.contextWindowSize != nil
          || metrics.contextRemainingPercent != nil
      else { return nil }
      if metrics.estimatedCostUSD != nil { metrics.measurement = .estimated }
    }
    metrics.lastActivityAt = date
    return metrics
  }

  private static func agyQuota(_ body: UsageObject, at date: Date, source: UsageSource)
    -> [QuotaBucket]
  {
    (body.object("quota") ?? [:]).compactMap { key, value in
      guard let item = value as? UsageObject else { return nil }
      return agyBucket(item, id: identifier(key), at: date, source: source)
    }
  }

  static func agyResponse(_ data: Data, at date: Date) throws -> UsageSnapshot {
    guard let text = String(data: data, encoding: .utf8) else { throw UsageError.invalid }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
    let root = try json(Data(trimmed.utf8))
    let command = root.object("command")
    if let status = root["status"] as? String, status != "SUCCESS" { throw UsageError.invalid }
    if let name = command?["name"] as? String, name != "usage" { throw UsageError.invalid }
    let body = command?.object("data") ?? root
    var result = UsageSnapshot(
      planTier: plan(body["plan_tier"] ?? root["plan_tier"]),
      localUsage: metrics(body, at: date, source: .agyUsage))
    var entries: [(item: UsageObject, id: String, name: String?, groupID: String)] = []
    var counts: [String: Int] = [:]
    let groups = body["groups"] as? [UsageObject] ?? [body]
    for (index, group) in groups.enumerated() {
      let name = (group["name"] as? String).map(identifier)
      let groupID = (group["id"] as? String).map(identifier) ?? name ?? identifier("group \(index)")
      for item in group["buckets"] as? [UsageObject] ?? [] {
        guard
          let key = item["id"] as? String ?? item["bucket_id"] as? String
            ?? item["window"] as? String
        else { throw UsageError.invalid }
        let id = identifier(key)
        counts[id, default: 0] += 1
        entries.append((item, id, name, groupID))
      }
    }
    for entry in entries {
      guard
        let bucket = agyBucket(
          entry.item, id: entry.id, group: entry.name,
          qualifier: counts[entry.id] == 1 ? nil : entry.groupID,
          at: date, source: .agyUsage)
      else { throw UsageError.invalid }
      result.quota.append(bucket)
    }
    if result.quota.isEmpty { result.quota = agyQuota(body, at: date, source: .agyUsage) }
    guard !result.quota.isEmpty else { throw UsageError.invalid }
    return result
  }

  private static func agyBucket(
    _ item: UsageObject, id: String, group: String? = nil, qualifier: String? = nil,
    at date: Date, source: UsageSource
  ) -> QuotaBucket? {
    let percent =
      item.number("remaining_fraction").map { min(1, $0) * 100 }
      ?? item.percent("remaining_percent")
    let amount = item.number("remaining_amount")
    let disabled = (item["disabled"] as? NSNumber).flatMap {
      CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil
    }
    guard percent != nil || amount != nil || disabled == true else { return nil }
    let window = item["window"] as? String ?? String(id.split(separator: "-").last ?? "")
    let minutes: Int?
    if window == "weekly" || window == "7d" || window == "seven_day" {
      minutes = 10080
    } else if window == "5h" || window == "five_hour" {
      minutes = 300
    } else {
      minutes = item.integer("window_minutes").flatMap { $0 > 0 ? $0 : nil }
    }
    let reset =
      item.date("reset_time")
      ?? item.number("reset_in_seconds").flatMap {
        $0 <= 253_402_300_799 - date.timeIntervalSince1970 ? date.addingTimeInterval($0) : nil
      }
    let title = label(group ?? id)
    let detail = minutes.map(QuotaBucket.windowLabel) ?? label(id)

    return QuotaBucket(
      bucketID: qualifier.map { $0 + ":" + id } ?? id,
      label: title == detail ? title : title + " " + detail,
      windowMinutes: minutes, remainingPercent: percent, remainingAmount: amount,
      remainingUnit: unit(item["remaining_unit"] ?? item["remaining_amount_unit"] ?? item["unit"]),
      resetsAt: reset,
      disabled: disabled,
      observedAt: date, freshness: .unknown, source: source, measurement: .serverSnapshot)
  }
}
