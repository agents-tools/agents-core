import Foundation

public struct ProfileMatchResult: Equatable, Sendable, Codable {
  public struct Predicate: Equatable, Sendable, Codable {
    public let key: String
    public let pattern: String
    public let matched: Bool
    public let value: String?
    public let remoteName: String?
  }
  public struct Clause: Equatable, Sendable, Codable {
    public let index: Int
    public let matched: Bool
    public let predicates: [Predicate]
  }
  public let clauses: [Clause]
  package init(clauses: [Clause]) { self.clauses = clauses }
  public var matched: Bool { clauses.contains(where: \.matched) }
}

public enum ProfileMatcher {
  package static func validate(_ clause: ProfileWhenClause) throws {
    for leaf in [clause.predicates, clause.not].compactMap({ $0 }) {
      for pattern in leaf.path + leaf.remote + leaf.has + leaf.hasAll {
        guard !pattern.isEmpty, pattern.utf8.count <= 4096, !pattern.utf8.contains(0) else {
          throw CoreError.invalidState("Expected a nonempty profile pattern of at most 4096 bytes.")
        }
      }
      for pattern in leaf.has + leaf.hasAll {
        let parts = segments(pattern)
        guard !pattern.hasPrefix("/"), !pattern.hasPrefix("~/"), !pattern.contains("**"),
          parts.count <= 64, parts.allSatisfy({ !$0.isEmpty && $0 != ".." && $0 != "." }),
          parts.filter(isGlob).count <= 1
        else {
          throw CoreError.unsafePath(
            "Expected a relative has path with at most one glob segment: " + pattern)
        }
      }
    }
  }

  private static func segments(_ path: String) -> [String] {
    path.utf8.split(separator: 47, omittingEmptySubsequences: false).map {
      String(decoding: $0, as: UTF8.self)
    }
  }

  private static func isGlob(_ pattern: String) -> Bool {
    pattern.utf8.contains(42) || pattern.utf8.contains(63)
  }

  public static func match(
    _ profile: ProfileDeclaration, in worktree: GitWorktreeResolver,
    homeDirectory: URL
  ) throws -> ProfileMatchResult {
    var evaluation = Evaluation(
      worktree: worktree,
      home: PathSafety.realPath(homeDirectory.path) ?? homeDirectory.standardizedFileURL.path,
      root: try DirectoryHandle(at: worktree.checkoutRoot))
    let clauses = try profile.when.enumerated().map { index, clause -> ProfileMatchResult.Clause in
      try validate(clause)
      var reasons: [ProfileMatchResult.Predicate] = []
      let positive = try evaluation.test(clause.predicates, prefix: "", reasons: &reasons)
      let excluded =
        try clause.not.map { try evaluation.test($0, prefix: "not.", reasons: &reasons) } ?? false
      return .init(index: index, matched: positive && !excluded, predicates: reasons)
    }
    return ProfileMatchResult(clauses: clauses)
  }

  private struct Evaluation {
    let worktree: GitWorktreeResolver
    let home: String
    let root: DirectoryHandle
    var entries = 10_000
    var work = 4_000_000

    mutating func test(
      _ leaf: ProfileWhenLeafClause, prefix: String,
      reasons: inout [ProfileMatchResult.Predicate]
    ) throws -> Bool {
      var result = true
      for (key, patterns) in [
        ("path", leaf.path), ("remote", leaf.remote), ("has", leaf.has), ("hasAll", leaf.hasAll),
      ]
      where !patterns.isEmpty {
        var count = 0
        for pattern in patterns {
          try Task.checkCancellation()
          var value: String?
          var remoteName: String?
          switch key {
          case "path":
            let expanded =
              pattern == "~" || pattern.hasPrefix("~/") ? home + pattern.dropFirst() : pattern
            for path in [worktree.checkoutRoot.path, worktree.primaryRoot.path]
            where try glob(expanded, path) {
              value = path
              break
            }
          case "remote":
            for remote in worktree.remotes where try glob(pattern, remote.identity) {
              remoteName = remote.name
              value = remote.identity
              break
            }
          default:
            value = try find(segments(pattern)[...], from: [root], prefix: "")
          }
          if value != nil { count += 1 }
          reasons.append(
            .init(
              key: prefix + key, pattern: pattern, matched: value != nil,
              value: value, remoteName: remoteName))
        }
        if key == "hasAll" ? count != patterns.count : count == 0 { result = false }
      }
      return result
    }

    mutating func find(_ parts: ArraySlice<String>, from parents: [DirectoryHandle], prefix: String)
      throws -> String?
    {
      let parent = parents.last!
      let pattern = parts.first!
      let wildcard = isGlob(pattern)
      let names = try wildcard ? parent.names(maximumCount: entries) : [pattern]
      if wildcard { entries -= names.count }
      for name in names {
        try charge(1)
        if wildcard, try !glob(pattern, name) { continue }
        guard try parent.info(name) != nil else { continue }
        let child = try HostPluginBundleTree.containedEntry(name, from: parents, remaining: &work)
        let path = prefix + name
        if parts.count == 1 { return path }
        if let child,
          let match = try find(parts.dropFirst(), from: child, prefix: path + "/")
        {
          return match
        }
      }
      return nil
    }

    mutating func charge(_ units: Int) throws {
      guard units <= work else {
        throw CoreError.invalidState("Profile matching work limit exceeded.")
      }
      work -= units
    }

    // One row of reachable input offsets per pattern token. Stars consume
    // characters in place, so failed alternatives never trigger backtracking.
    mutating func glob(_ pattern: String, _ input: String) throws -> Bool {
      try charge(pattern.utf8.count + input.utf8.count + 1)
      let tokens = Array(pattern.unicodeScalars)
      let text = Array(input.unicodeScalars)
      var row = [true] + Array(repeating: false, count: text.count)
      var i = 0
      while i < tokens.count {
        try charge(row.count)
        let token = tokens[i]
        i += 1
        if token == "*" {
          let recursive = i < tokens.count && tokens[i] == "*"
          if recursive { i += 1 }
          let directories =
            recursive && (i == 2 || tokens[i - 3] == "/") && i < tokens.count && tokens[i] == "/"
          if directories { i += 1 }
          var reachable = false
          for j in text.indices {
            reachable = (row[j] || reachable) && (recursive || text[j] != "/")
            row[j + 1] = row[j + 1] || (reachable && (!directories || text[j] == "/"))
          }
        } else {
          for j in text.indices.reversed() {
            row[j + 1] = row[j] && (token == "?" ? text[j] != "/" : token == text[j])
          }
          row[0] = false
        }
      }
      return row[text.count]
    }
  }
}
