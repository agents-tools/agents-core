import CPlatform
import Foundation

public enum ShimInvocation: Equatable, Sendable {
  case profile(ProviderID, String)

  public var provider: ProviderID {
    switch self {
    case .profile(let id, _): id
    }
  }

  public var profile: String {
    switch self {
    case .profile(_, let name): name
    }
  }
}

public struct ShimManager: Sendable {
  public let paths: CredentialPaths

  public init(paths: CredentialPaths) {
    self.paths = paths
  }

  public static func parseInvocationName(_ argv0: String) -> ShimInvocation? {
    let name = (argv0 as NSString).lastPathComponent
    guard let separator = name.firstIndex(of: "-"),
      let provider = ProviderID(rawValue: String(name[..<separator]))
    else { return nil }

    let profile = String(name[name.index(after: separator)...])
    return ProviderID.isValidProfileName(profile) ? .profile(provider, profile) : nil
  }

  public static func isRetiredAutoInvocationName(_ argv0: String) -> Bool {
    retiredAutoProvider(argv0) != nil
  }

  static func retiredAutoProvider(_ argv0: String) -> ProviderID? {
    let name = (argv0 as NSString).lastPathComponent
    return ProviderID.allCases.first { name == $0.rawValue + "-auto" }
  }

  @discardableResult
  func sync(state: CredentialState, executablePath: String) throws
    -> [String]
  {
    try paths.requireExistingDirectory(paths.root, mode: 0o700)
    try CredentialPaths.ensureDirectory(paths.bin, mode: 0o700)
    let expected = Self.namedShims(state: state)

    var updates: [String] = []
    for name in expected.sorted() {
      let url = paths.bin.appendingPathComponent(name)
      if let info = try CredentialPaths.itemInfo(url) {
        guard info.st_mode & S_IFMT == S_IFLNK else { throw CredentialError.shimConflict }
        guard let target = try destination(for: name),
          (target as NSString).lastPathComponent == "agents"
        else { throw CredentialError.shimConflict }
        if target == executablePath { continue }
      }
      updates.append(name)
    }

    for name in updates {
      let url = paths.bin.appendingPathComponent(name)
      let temporary = paths.bin.appendingPathComponent(".alias-\(UUID().uuidString)")
      guard symlink(executablePath, temporary.path) == 0 else {
        throw CredentialError.filesystem(operation: "create an alias", code: errno)
      }
      defer { unlink(temporary.path) }
      guard rename(temporary.path, url.path) == 0 else {
        throw CredentialError.filesystem(operation: "install an alias", code: errno)
      }
    }

    let stale = try entries().filter { name in
      guard !expected.contains(name),
        Self.isRetiredAutoInvocationName(name) || Self.parseInvocationName(name) != nil,
        let target = try destination(for: name)
      else { return false }
      return isManagedTarget(target, executablePath: executablePath)
    }
    for name in stale {
      guard unlink(paths.bin.appendingPathComponent(name).path) == 0 else {
        throw CredentialError.filesystem(operation: "remove a stale alias", code: errno)
      }
    }
    return expected.sorted()
  }

  func isManagedTarget(_ target: String, executablePath: String) -> Bool {
    if target == executablePath { return true }
    let absolute = target.hasPrefix("/") ? target : paths.bin.path + "/" + target
    guard let executable = canonicalPath(executablePath) else { return false }
    return canonicalPath(absolute) == executable
  }

  func entries() throws -> [String] {
    do {
      return try FileManager.default.contentsOfDirectory(atPath: paths.bin.path).sorted()
    } catch {
      throw CredentialError.filesystem(operation: "list the alias directory", code: 0)
    }
  }

  func destination(for name: String) throws -> String? {
    let url = paths.bin.appendingPathComponent(name)
    guard let info = try CredentialPaths.itemInfo(url), info.st_mode & S_IFMT == S_IFLNK else {
      return nil
    }
    do {
      return try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    } catch {
      throw CredentialError.filesystem(operation: "read an alias link", code: 0)
    }
  }

  static func namedShims(state: CredentialState, provider filter: ProviderID? = nil) -> Set<String>
  {
    var names: Set<String> = []
    for provider in ProviderID.allCases where filter == nil || provider == filter {
      if let profiles = state.providers[provider.rawValue]?.profiles {
        for name in profiles.keys where ProviderID.isValidProfileName(name) {
          names.insert("\(provider.rawValue)-\(name)")
        }
      }
    }
    return names
  }
}
