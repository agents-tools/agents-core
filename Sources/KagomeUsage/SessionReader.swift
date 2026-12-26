import Foundation
import KagomeCredentials

#if os(macOS)
  import Darwin
#else
  import Glibc
#endif

// Open each component relative to a pinned directory. A live client can replace any entry
// between enumeration and open, including a parent of the session file.
private struct SessionFiles {
  let provider: ProviderID
  var entries = 50_000
  var bytes = 512 * 1024 * 1024

  mutating func scan(_ account: URL, visit: (FileHandle, Date, Int) -> Void) {
    let path = provider == .codex ? [".codex", "sessions"] : [".claude", "projects"]
    guard let fd = CredentialPaths.openAccountDirectory(account, components: path) else { return }
    walk(fd, depth: 16, visit: visit)
  }

  private mutating func walk(_ fd: Int32, depth: Int, visit: (FileHandle, Date, Int) -> Void) {
    var directoryInfo = stat()
    guard fstat(fd, &directoryInfo) == 0,
      (try? CredentialPaths.validate(directoryInfo, type: S_IFDIR)) != nil,
      let directory = fdopendir(fd)
    else {
      close(fd)
      return
    }
    defer { closedir(directory) }
    while entries > 0, bytes > 0, let entry = readdir(directory) {
      entries -= 1
      guard
        let name = withUnsafePointer(
          to: &entry.pointee.d_name,
          {
            String(validatingCString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
          }), name != ".", name != ".."
      else { continue }
      var info = stat()
      guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
      if info.st_mode & S_IFMT == S_IFDIR, depth > 0 {
        let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if child >= 0 { walk(child, depth: depth - 1, visit: visit) }
        continue
      }
      guard name.hasSuffix(".jsonl"), provider == .claude || name.hasPrefix("rollout-"),
        info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1
      else { continue }
      let file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
      guard file >= 0 else { continue }
      let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
      defer { try? handle.close() }
      guard fstat(file, &info) == 0, (try? CredentialPaths.validate(info, type: S_IFREG)) != nil,
        info.st_size > 0, info.st_size <= bytes
      else { continue }
      bytes -= Int(info.st_size)
      #if os(macOS)
        let modified = info.st_mtimespec
      #else
        let modified = info.st_mtim
      #endif
      visit(
        handle,
        Date(
          timeIntervalSince1970: Double(modified.tv_sec) + Double(
            modified.tv_nsec) / 1e9), Int(info.st_size))
    }
  }

  static func lines(
    _ handle: FileHandle, size: Int, provider: ProviderID, visit: (UsageObject) -> Void
  ) {
    let marker = Data((provider == .codex ? "token_count" : "usage").utf8)
    var remaining = size
    var line = Data()
    var oversized = false
    func finish() {
      if !oversized, line.range(of: marker) != nil, let object = try? UsageParsing.json(line) {
        visit(object)
      }
      oversized = false
      line.removeAll(keepingCapacity: true)
    }
    while remaining > 0, var chunk = try? handle.read(upToCount: min(remaining, 65_536)),
      !chunk.isEmpty
    {
      remaining -= chunk.count
      while !chunk.isEmpty {
        let end = chunk.firstIndex(of: 10) ?? chunk.endIndex
        if line.count + end - chunk.startIndex > 1024 * 1024 { oversized = true }
        if !oversized { line.append(chunk[..<end]) }
        if end == chunk.endIndex { break }
        finish()
        chunk = chunk[(end + 1)...]
      }
    }
    if !line.isEmpty { finish() }
  }
}

private struct Counts {
  var input: Int?
  var output: Int?
  var cached: Int?
  var creation: Int?
  var reasoning: Int?
  var total: Int?

  init(_ object: UsageObject = [:], claude: Bool = false) {
    input = object.integer("input_tokens")
    output = object.integer("output_tokens")
    cached = object.integer(claude ? "cache_read_input_tokens" : "cached_input_tokens")
    creation = object.integer("cache_creation_input_tokens")
    reasoning = object.integer("reasoning_output_tokens")
    total = object.integer("total_tokens")
    // Claude cache reads and writes are additional input. Codex cache and reasoning
    // are already included in input and output respectively.
    if total == nil, let input, let output {
      total = [input, output, claude ? cached ?? 0 : 0, claude ? creation ?? 0 : 0].reduce(0, +)
    }
  }

  var present: Bool { [input, output, cached, creation, reasoning, total].contains { $0 != nil } }

  mutating func merge(_ other: Counts, cumulative: Bool = false) {
    for key in [\Self.input, \.output, \.cached, \.creation, \.reasoning, \.total] {
      guard let value = other[keyPath: key] else { continue }
      let previous = self[keyPath: key] ?? 0
      self[keyPath: key] = cumulative ? max(previous, value) : previous + value
    }
  }
}

// An assistant event may connect two sets of previously observed aliases. Move the
// smaller set so each ID changes groups at most logarithmically many times.
private struct ClaudeMessages {
  private enum Identity: Hashable {
    case message(String)
    case request(String)
  }

  private final class Group {
    var aliases: [Identity] = []
    var counts = Counts()
  }

  private var groups: [Identity: Group] = [:]
  private var anonymous = Counts()

  mutating func record(_ count: Counts, message: String?, request: String?) {
    let ids = [message.map(Identity.message), request.map(Identity.request)].compactMap { $0 }
    guard !ids.isEmpty else {
      anonymous.merge(count)
      return
    }
    let group = ids.compactMap { groups[$0] }.max { $0.aliases.count < $1.aliases.count } ?? Group()
    for id in ids {
      if let other = groups[id] {
        if other === group { continue }
        group.counts.merge(other.counts, cumulative: true)
        group.aliases += other.aliases
        for alias in other.aliases { groups[alias] = group }
      } else {
        group.aliases.append(id)
        groups[id] = group
      }
    }
    group.counts.merge(count, cumulative: true)
  }

  var totals: Counts {
    var sum = anonymous
    for (id, group) in groups where group.aliases.first == id {
      sum.merge(group.counts)
    }
    return sum
  }
}

struct SessionReader {
  private var result = UsageSnapshot()
  private var totals = Counts()
  private var activity: Date?
  private var sessions = 0
  private var messages = ClaudeMessages()
  private var limits: [String: UsageSnapshot] = [:]

  mutating func read(_ account: URL, provider: ProviderID) -> UsageSnapshot {
    var files = SessionFiles(provider: provider)
    files.scan(account) { handle, modified, size in
      var cumulative = Counts()
      var incremental = Counts()
      var recorded = false
      SessionFiles.lines(handle, size: size, provider: provider) { event in
        let date = event.date("timestamp") ?? modified
        if provider == .codex {
          guard event["type"] as? String == "event_msg", let payload = event.object("payload"),
            payload["type"] as? String == "token_count"
          else { return }
          if let rate = payload.object("rate_limits") {
            let item = UsageParsing.codex(rate, at: date, source: .codexSession)
            if let bucket = item.quota.first {
              let group = String(bucket.bucketID.prefix { $0 != ":" })
              if date >= limits[group]?.quota.first?.observedAt ?? .distantPast {
                limits[group] = item
              }
            }
          }
          guard let info = payload.object("info") else { return }
          let count = Counts(info.object("total_token_usage") ?? [:])
          let last = Counts(info.object("last_token_usage") ?? [:])
          guard count.present || last.present else { return }
          cumulative.merge(count, cumulative: true)
          incremental.merge(last)
        } else {
          guard event["type"] as? String == "assistant", let message = event.object("message"),
            let usage = message.object("usage")
          else { return }
          let count = Counts(usage, claude: true)
          guard count.present else { return }
          let request = event["requestId"] as? String ?? event["request_id"] as? String
          messages.record(count, message: message["id"] as? String, request: request)
        }
        recorded = true
        activity = max(activity ?? date, date)
      }
      if recorded {
        sessions += 1
        totals.merge(cumulative.present ? cumulative : incremental)
      }
    }
    if provider == .claude { totals = messages.totals }
    result.quota = limits.values.flatMap(\.quota)
    result.planTier =
      limits.values.filter { $0.planTier != nil }.max {
        ($0.quota.first?.observedAt ?? .distantPast) < ($1.quota.first?.observedAt ?? .distantPast)
      }?.planTier
    if totals.present {
      result.localUsage = LocalUsageMetrics(
        inputTokens: totals.input, outputTokens: totals.output, cachedInputTokens: totals.cached,
        cacheCreationInputTokens: totals.creation, reasoningTokens: totals.reasoning,
        totalTokens: totals.total,
        sessionCount: sessions, lastActivityAt: activity, measurement: .localCount,
        source: provider == .codex ? .codexSession : .claudeSession)
    }
    return result
  }
}
