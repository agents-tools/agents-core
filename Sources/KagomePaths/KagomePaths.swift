import Foundation

#if os(macOS)
  import Darwin
#else
  import Glibc
#endif

public struct ResolvedPathsReport: Sendable, Equatable {
  public enum Source: String, Sendable {
    case `default`, xdgEnv, explicitOverride
  }
  public struct Entry: Sendable, Equatable {
    public let name: String
    public let url: URL
    public let source: Source
  }
  public let entries: [Entry]
  public subscript(_ name: String) -> Entry? { entries.first { $0.name == name } }
}

public enum KagomePathError: Error, Equatable, Sendable {
  case invalid(String)
  case overlap(String, String)
}

/// Product overrides name final directories. XDG variables name base directories.
public final class KagomePaths: Sendable {
  public let configDirectory, dataDirectory, stateDirectory, cacheDirectory: URL
  public let credentialsDirectory, appCredentialsDirectory, runtimeDirectory, authoredDirectory: URL
  public var deploymentDirectory: URL { dataDirectory.appendingPathComponent("deployed") }
  public var packagesDirectory: URL { dataDirectory.appendingPathComponent("packages") }
  public var binDirectory: URL { dataDirectory.appendingPathComponent("bin") }
  public var recoveryDirectory: URL { stateDirectory.appendingPathComponent("recovery") }
  public var kagoConfigURL: URL { configDirectory.appendingPathComponent("kago.json") }
  public var kagoConfigLockURL: URL { configDirectory.appendingPathComponent(".kago-config.lock") }
  public var shimsURL: URL { stateDirectory.appendingPathComponent("shims.json") }
  public var shimsLockURL: URL { stateDirectory.appendingPathComponent(".shims.lock") }
  public let report: ResolvedPathsReport
  private let invalid: String?
  private let xdgRuntime: URL?
  private let projectStateDirectory: URL?
  package static let usageSnapshotsFileName = "usage-snapshots.json"
  public static let appControlPath = ".local/share/kagome/credentials/app"

  package static func currentAccount() -> (home: URL, username: String)? {
    var entry = passwd()
    var result: UnsafeMutablePointer<passwd>?
    var buffer = [CChar](repeating: 0, count: 16384)
    return buffer.withUnsafeMutableBufferPointer { bytes in
      guard getpwuid_r(getuid(), &entry, bytes.baseAddress!, bytes.count, &result) == 0,
        result != nil, let home = entry.pw_dir, let name = entry.pw_name, home.pointee == 47
      else { return nil }
      return (URL(fileURLWithPath: String(cString: home), isDirectory: true), String(cString: name))
    }
  }

  public convenience init(
    homeDirectory: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment,
    realHome: URL? = nil
  ) throws {
    let home =
      homeDirectory ?? environment["HOME"].flatMap {
        $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
      } ?? FileManager.default.homeDirectoryForCurrentUser
    self.init(layoutFor: home, environment: environment, realHome: realHome)
    try validate()
  }

  /// RuntimeEnvironment also carries invalid inputs for diagnostics. Admission validates
  /// the captured layout before any scope or settings I/O.
  package init(
    layoutFor home: URL, environment env: [String: String], realHome: URL? = nil,
    projectStateDirectory: URL? = nil
  ) {
    self.projectStateDirectory = projectStateDirectory
    typealias Source = ResolvedPathsReport.Source
    var entries: [ResolvedPathsReport.Entry] = []
    var error: String?
    func entry(_ name: String, _ url: URL, _ source: Source) -> URL {
      entries.append(.init(name: name, url: url, source: source))
      return url
    }
    func explicit(_ name: String) -> URL? {
      guard let path = env[name] else { return nil }
      guard path.hasPrefix("/"), !path.contains("\0"), !path.split(separator: "/").contains(".."),
        path.split(separator: "/").contains(where: { $0 != "." })
      else {
        error = name
        return URL(fileURLWithPath: "/dev/null/invalid-" + name, isDirectory: true)
      }
      return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }
    func ambient(_ name: String) -> URL? {
      guard let path = env[name], path.hasPrefix("/"), !path.contains("\0") else { return nil }
      return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }
    func directory(_ role: String, _ fallback: String) -> URL {
      let key = role.uppercased() + "_HOME"
      if let url = explicit("KAGOME_" + key) { return entry(role, url, .explicitOverride) }
      let base = ambient("XDG_" + key)
      let url = (base ?? home.appendingPathComponent(fallback)).appendingPathComponent(
        "kagome", isDirectory: true)
      return entry(role, url, base == nil ? .default : .xdgEnv)
    }
    configDirectory = directory("config", ".config")
    dataDirectory = directory("data", ".local/share")
    let dataSource = entries.last!.source
    stateDirectory = directory("state", ".local/state")
    let stateSource = entries.last!.source
    cacheDirectory = directory("cache", ".cache")
    let cacheSource = entries.last!.source
    authoredDirectory = entry("authored", home.appendingPathComponent(".agents"), .default)
    let cli = explicit("KAGOME_CREDENTIALS_DIR")
    credentialsDirectory = entry(
      "credentials", cli ?? dataDirectory.appendingPathComponent("credentials/cli"),
      cli == nil ? dataSource : .explicitOverride)
    let appHomeDirectory = realHome ?? Self.currentAccount()?.home
    if appHomeDirectory == nil { error = "app" }
    appCredentialsDirectory = entry(
      "app", (appHomeDirectory ?? home).appendingPathComponent(Self.appControlPath), .default)
    let runtime = explicit("KAGO_RUNTIME_DIR")
    var xdg = runtime == nil ? ambient("XDG_RUNTIME_DIR") : nil
    if let base = xdg,
      env["XDG_RUNTIME_DIR"]?.split(separator: "/").contains("..") == true
        || !Self.validRuntime(base.appendingPathComponent("kagome/kago"))
        || (try? Self.walkRuntimeDirectory(base, xdgBase: base, isDefault: false)) == nil
    {
      xdg = nil
    }
    xdgRuntime = xdg
    let run = runtime ?? xdg?.appendingPathComponent("kagome/kago") ?? Self.defaultRuntime
    runtimeDirectory = entry(
      "runtime", run, runtime != nil ? .explicitOverride : xdg == nil ? .default : .xdgEnv)
    for name in ["skills", "instructions"] {
      _ = entry(name, authoredDirectory.appendingPathComponent(name), .default)
    }
    for name in ["git", "http", "bundles"] {
      _ = entry(name, cacheDirectory.appendingPathComponent(name), cacheSource)
    }
    for name in ["deployed", "packages", "bin"] {
      _ = entry(name, dataDirectory.appendingPathComponent(name), dataSource)
    }
    for name in [
      "facet.yaml", "facet.lock", "policy.yaml", "remotes.yaml", ".remotes.lock",
      "marketplaces.yaml", "kago.json", ".kago-config.lock",
    ] {
      _ = entry(name, configDirectory.appendingPathComponent(name), entries[0].source)
    }
    for name in [
      "installed.json", "materializations.json", "cursor-host-plugins.json", "transaction.json",
      "transaction.new", "scope.lock", "git-refs.pending", "recovery", "lifecycle/receipts.json",
      "shims.json", ".shims.lock",
    ] {
      _ = entry(name, stateDirectory.appendingPathComponent(name), stateSource)
    }
    report = .init(entries: entries)
    invalid = error
  }

  private static var defaultRuntime: URL {
    #if os(macOS)
      var path = [CChar](repeating: 0, count: Int(PATH_MAX))
      let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &path, path.count)
      guard length > 1, length <= path.count else { return URL(fileURLWithPath: "/") }
      let base = path.withUnsafeBufferPointer {
        URL(fileURLWithPath: String(cString: $0.baseAddress!), isDirectory: true)
      }
      return URL(fileURLWithPath: canonicalProspectivePath(base), isDirectory: true)
        .appendingPathComponent("k4e", isDirectory: true)
    #else
      return URL(fileURLWithPath: "/tmp/kagome-\(geteuid())/kago", isDirectory: true)
    #endif
  }

  /// Resolve the longest existing prefix, including aliases above missing leaves.
  public static func canonicalProspectivePath(_ url: URL) -> String {
    canonicalProspectivePath(url, foldingMissingNames: false)
  }

  private static func canonicalProspectivePath(_ url: URL, foldingMissingNames: Bool) -> String {
    var ancestor = url.standardizedFileURL
    var suffix = [String]()
    while true {
      if let pointer = realpath(ancestor.path, nil) {
        defer { free(pointer) }
        let base = String(cString: pointer)
        guard !suffix.isEmpty else { return base }
        var relative = suffix.reversed().joined(separator: "/")
        if foldingMissingNames {
          let existing = URL(fileURLWithPath: base, isDirectory: true)
          let sensitive = try? existing.resourceValues(forKeys: [
            .volumeSupportsCaseSensitiveNamesKey
          ]).volumeSupportsCaseSensitiveNames
          if sensitive == false {
            relative = relative.decomposedStringWithCanonicalMapping.folding(
              options: .caseInsensitive, locale: nil)
          }
        }
        return (base == "/" ? "" : base) + "/" + relative
      }
      if ancestor.path == "/" { return url.path }
      suffix.append(ancestor.lastPathComponent)
      ancestor.deleteLastPathComponent()
    }
  }

  private static func validRuntime(_ directory: URL) -> Bool {
    [directory.path, canonicalProspectivePath(directory)].allSatisfy {
      $0 != "/" && !$0.contains(":") && !$0.contains(",") && $0.utf8.count <= 87
    }
  }

  public func validate() throws {
    if let invalid { throw KagomePathError.invalid(invalid) }
    guard Self.validRuntime(runtimeDirectory) else {
      throw KagomePathError.invalid("KAGO_RUNTIME_DIR")
    }
    func overlap(_ a: String, _ b: String) -> Bool {
      a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
    }
    func comparisonPath(_ url: URL) -> String {
      Self.canonicalProspectivePath(url, foldingMissingNames: true)
    }
    let roles = [
      "config", "state", "cache", "data", "authored", "runtime", "credentials", "app", "deployed",
      "packages", "bin",
    ]
    var paths: [(String, String, String)] = []
    for role in roles {
      let url = report[role]!.url
      let path = comparisonPath(url)
      for (other, prior, lexical) in paths {
        if other == "data", ["credentials", "app", "deployed", "packages", "bin"].contains(role),
          path.hasPrefix(prior + "/"), url.path.hasPrefix(lexical + "/")
        {
          let relative = String(url.path.dropFirst(lexical.count + 1))
          guard path == prior + "/" + relative,
            role != "credentials" || relative == "credentials/cli",
            role != "app" || relative == "credentials/app"
          else { throw KagomePathError.overlap(other, role) }
          continue
        }
        if overlap(prior, path) || overlap(lexical, url.path) {
          throw KagomePathError.overlap(other, role)
        }
      }
      paths.append((role, path, url.path))
    }
    guard let projectStateDirectory else { return }
    // Authored content and project state can share .agents when the checkout is HOME.
    paths.removeAll { $0.0 == "authored" }
    for role in ["recovery", "git", "http", "bundles"] {
      let url = report[role]!.url
      paths.append((role, comparisonPath(url), url.path))
    }
    let projectRoots =
      [projectStateDirectory]
      + ["deployed", "packages", "cache"].map { projectStateDirectory.appendingPathComponent($0) }
    for root in projectRoots {
      let canonical = comparisonPath(root)
      for (role, path, lexical) in paths
      where overlap(path, canonical) || overlap(lexical, root.path) {
        throw KagomePathError.overlap(role, "project")
      }
    }
  }

  public func prepareRuntimeDirectory() throws {
    try validate()
    try Self.walkRuntimeDirectory(
      runtimeDirectory, xdgBase: xdgRuntime, isDefault: report["runtime"]?.source == .default)
  }

  /// The XDG base must already exist. Only descendants may be created.
  private static func walkRuntimeDirectory(_ directory: URL, xdgBase: URL?, isDefault: Bool) throws
  {
    let parts = directory.pathComponents.dropFirst()
    guard !parts.isEmpty else { throw KagomePathError.invalid("KAGO_RUNTIME_DIR") }
    let privateDepth = xdgBase?.pathComponents.count ?? parts.count + 1
    var fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    defer { if fd >= 0 { close(fd) } }
    for (index, name) in parts.enumerated() {
      #if os(macOS)
        if index == 0 && ["tmp", "var", "etc"].contains(name) {
          let next = openat(fd, "private", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
          close(fd)
          fd = next
        }
      #endif
      let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
      var next = openat(fd, name, flags)
      var created = false
      if next < 0 && errno == ENOENT && (xdgBase == nil || index + 2 > privateDepth) {
        guard mkdirat(fd, name, 0o700) == 0 || errno == EEXIST else {
          throw KagomePathError.invalid("KAGO_RUNTIME_DIR")
        }
        created = true
        next = openat(fd, name, flags)
      }
      close(fd)
      fd = next
      var info = stat()
      guard fd >= 0, fstat(fd, &info) == 0 else {
        throw KagomePathError.invalid("KAGO_RUNTIME_DIR")
      }
      if created || index + 2 >= privateDepth
        || (isDefault && index + 1 == parts.count - 1)
      {
        guard info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
          throw KagomePathError.invalid("KAGO_RUNTIME_DIR")
        }
      }
    }
  }

  public static func excludeCacheFromBackup(_ directory: URL) throws {
    #if os(macOS)
      var url = directory
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try url.setResourceValues(values)
    #endif
  }
}
