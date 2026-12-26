import CPlatform
import Foundation

public protocol CredentialClock: Sendable {
  func now() -> Date
}

public struct SystemClock: CredentialClock {
  public init() {}

  public func now() -> Date { Date() }
}

public struct FixedClock: CredentialClock {
  public let date: Date

  public init(_ date: Date) {
    self.date = date
  }

  public func now() -> Date { date }
}

func canonicalPath(_ path: String) -> String? {
  guard !path.utf8.contains(0), let resolved = realpath(path, nil) else { return nil }
  defer { free(resolved) }
  return String(validatingCString: resolved)
}

func executableOnPath(
  _ name: String, pathEnv: String,
  relativeTo cwd: String = FileManager.default.currentDirectoryPath,
  accepting: (String) -> Bool = { _ in true }
) -> String? {
  func candidate(_ path: String) -> String? {
    let absolute = path.hasPrefix("/") ? path : cwd + "/" + path
    var info = stat()
    guard !absolute.utf8.contains(0), stat(absolute, &info) == 0,
      info.st_mode & S_IFMT == S_IFREG, access(absolute, X_OK) == 0, accepting(absolute)
    else { return nil }
    return absolute
  }
  if name.contains("/") { return candidate(name) }
  for entry in pathEnv.split(separator: ":", omittingEmptySubsequences: false) {
    if let match = candidate(entry.isEmpty ? name : entry + "/" + name) { return match }
  }
  return nil
}
