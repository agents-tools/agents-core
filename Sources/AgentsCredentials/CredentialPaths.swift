import CPlatform
import Foundation

public struct CredentialPaths: Sendable {
  public let root: URL
  let realHome: URL
  package let supportsApp: Bool
  var appRoot: URL { realHome.appendingPathComponent(AppPaths.controlPath) }

  public init(root: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment)
    throws
  {
    #if os(macOS)
      let app = true
    #else
      let app = false
    #endif
    try self.init(
      root: root, environment: environment, realHome: AppPaths.current().home, supportsApp: app)
  }

  package init(
    root: URL? = nil, environment: [String: String] = [:], realHome: URL, supportsApp: Bool = true
  ) throws {
    self.realHome = realHome
    self.supportsApp = supportsApp
    func absolute(_ path: String) throws -> URL {
      guard path.hasPrefix("/"), !path.utf8.contains(0), !path.split(separator: "/").contains("..")
      else {
        throw CredentialError.unsafeFilesystemItem
      }
      return URL(fileURLWithPath: path, isDirectory: true)
    }
    if let root {
      guard root.isFileURL, root.baseURL == nil, root.host == nil || root.host == "" else {
        throw CredentialError.unsafeFilesystemItem
      }
      self.root = try absolute(root.path)
    } else if let override = environment["AGENTS_CREDENTIALS_DIR"] {
      self.root = try absolute(override)
    } else {
      let home = try environment["HOME"].flatMap { $0.isEmpty ? nil : try absolute($0) } ?? realHome
      self.root = home.appendingPathComponent(".agents/credentials/cli")
    }
    guard self.root.standardizedFileURL.path != "/" else {
      throw CredentialError.unsafeFilesystemItem
    }
    try checkSeparation()
  }

  // Bind the existing prefix to an open directory. Future components must also
  // be compared when the two domains have a common, as yet uncreated parent.
  private func checkSeparation() throws {
    func prefix(_ url: URL) throws -> (fd: Int32, tail: [String]) {
      var cursor = url
      var tail: [String] = []
      while try Self.itemInfo(cursor) == nil {
        guard cursor.path != "/" else { throw CredentialError.unsafeFilesystemItem }
        tail.insert(cursor.lastPathComponent.lowercased(), at: 0)
        cursor.deleteLastPathComponent()
      }
      let fd = open(cursor.path, O_DIRECTORY | O_RDONLY | O_CLOEXEC)
      guard fd >= 0 else { throw CredentialError.unsafeFilesystemItem }
      return (fd, tail)
    }
    let cli = try prefix(root)
    defer { close(cli.fd) }
    let app = try prefix(appRoot)
    defer { close(app.fd) }
    var above = false
    var below = false
    guard platform_directory_contains(cli.fd, app.fd, &above) == 0,
      platform_directory_contains(app.fd, cli.fd, &below) == 0
    else { throw CredentialError.unsafeFilesystemItem }
    if (above && cli.tail.isEmpty) || (below && app.tail.isEmpty)
      || (above && below && (cli.tail.starts(with: app.tail) || app.tail.starts(with: cli.tail)))
    {
      throw CredentialError.overlappingRoots
    }
  }

  public var profiles: URL { root.appendingPathComponent("profiles") }
  public var leases: URL { root.appendingPathComponent("leases") }
  public var bin: URL { root.appendingPathComponent("bin") }
  public var state: URL { root.appendingPathComponent("state.json") }
  public var usageSnapshots: URL { root.appendingPathComponent("usage-snapshots.json") }
  public var cliLock: URL { root.appendingPathComponent(".cli.lock") }

  public func providerDirectory(_ provider: ProviderID) -> URL {
    profiles.appendingPathComponent(provider.rawValue)
  }

  public func accountDirectory(provider: ProviderID, profile: String) throws -> URL {
    guard ProviderID.isValidProfileName(profile) else { throw CredentialError.invalidProfileName }
    return providerDirectory(provider).appendingPathComponent(profile)
  }

  public func leaseFile(provider: ProviderID, profile: String) throws -> URL {
    leases.appendingPathComponent(try leaseStem(provider: provider, profile: profile) + ".lock")
  }

  func leaseStem(provider: ProviderID, profile: String) throws -> String {
    guard ProviderID.isValidProfileName(profile) else { throw CredentialError.invalidProfileName }
    return "\(provider.rawValue)-\(profile)"
  }

  static func checkParents(of root: URL, create: Bool) throws {
    let parent = root.deletingLastPathComponent()
    let shared =
      parent.lastPathComponent == "credentials"
      && parent.deletingLastPathComponent().lastPathComponent == ".agents"
    let base = shared ? parent.deletingLastPathComponent() : parent
    if create, try itemInfo(base) == nil {
      try FileManager.default.createDirectory(
        at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    if shared {
      if let info = try itemInfo(base) {
        try validate(info, type: S_IFDIR)
      }
      if create {
        try ensureDirectory(parent, mode: 0o700)
      } else if let info = try itemInfo(parent) {
        try validate(info, type: S_IFDIR, mode: 0o700)
      }
    }
  }

  public func prepare() throws {
    try checkSeparation()
    try Self.checkParents(of: root, create: true)
    try checkSeparation()
    for url in [root, profiles, leases, bin] { try Self.ensureDirectory(url, mode: 0o700) }
  }

  func prepareAccount(provider: ProviderID, profile: String) throws -> URL {
    let directory = try accountDirectory(provider: provider, profile: profile)
    try requireExistingDirectory(root, mode: 0o700)
    try requireExistingDirectory(profiles, mode: 0o700)
    try Self.ensureDirectory(providerDirectory(provider), mode: 0o700)
    try Self.ensureDirectory(directory, mode: 0o700)
    return directory
  }

  func requireAccount(provider: ProviderID, profile: String) throws -> URL {
    let directory = try accountDirectory(provider: provider, profile: profile)
    try requireExistingDirectory(root, mode: 0o700)
    try requireExistingDirectory(profiles, mode: 0o700)
    try requireExistingDirectory(providerDirectory(provider), mode: 0o700)
    try requireExistingDirectory(directory, mode: 0o700)
    return directory
  }

  func requireExistingRoot() throws -> Bool {
    try checkSeparation()
    try Self.checkParents(of: root, create: false)
    guard let info = try Self.itemInfo(root) else { return false }
    try Self.validate(info, type: S_IFDIR, mode: 0o700)
    return true
  }

  func requireExistingDirectory(_ url: URL, mode: mode_t) throws {
    guard let info = try Self.itemInfo(url) else {
      throw CredentialError.filesystem(operation: "find a credential directory", code: ENOENT)
    }
    try Self.validate(info, type: S_IFDIR, mode: mode)
  }

  // Pin each directory before descending so a provider cannot redirect a read
  // through a replaced path component. The caller owns the final descriptor.
  package static func openAccountDirectory(_ account: URL, components: [String] = []) -> Int32? {
    try? openAccountDirectory(account, components: components, allowMissingComponents: false)
  }

  static func openAccountDirectory(
    _ account: URL, components: [String], allowMissingComponents: Bool
  ) throws -> Int32? {
    let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    func checked(_ fd: Int32, mode: mode_t?) -> Int32? {
      guard fd >= 0 else { return nil }
      var info = stat()
      guard fstat(fd, &info) == 0, (try? validate(info, type: S_IFDIR, mode: mode)) != nil else {
        close(fd)
        return nil
      }
      return fd
    }

    let parent = account.deletingLastPathComponent()
    let profiles = parent.deletingLastPathComponent()
    let base = profiles.deletingLastPathComponent()
    guard var fd = checked(open(base.path, flags), mode: 0o700) else {
      throw CredentialError.unsafeFilesystemItem
    }
    let privatePath = [
      profiles.lastPathComponent, parent.lastPathComponent, account.lastPathComponent,
    ]
    for (index, component) in (privatePath + components).enumerated() {
      let isDescendant = index >= privatePath.count
      let next = openat(fd, component, flags)
      let code = errno
      close(fd)
      if next < 0, allowMissingComponents, isDescendant, code == ENOENT { return nil }
      // Providers may create readable directories below the private profile.
      guard let validated = checked(next, mode: isDescendant ? nil : 0o700) else {
        throw CredentialError.unsafeFilesystemItem
      }
      fd = validated
    }
    return fd
  }

  package static func itemInfo(_ url: URL) throws -> stat? {
    guard url.isFileURL, !url.path.utf8.contains(0) else {
      throw CredentialError.unsafeFilesystemItem
    }
    var info = stat()
    if lstat(url.path, &info) == 0 { return info }
    let code = errno
    if code == ENOENT { return nil }
    throw CredentialError.filesystem(operation: "inspect a credential path", code: code)
  }

  package static func validate(_ info: stat, type: mode_t, mode: mode_t? = nil) throws {
    guard info.st_mode & S_IFMT == type, info.st_uid == geteuid(),
      info.st_mode & 0o022 == 0,
      type != S_IFREG || info.st_nlink == 1,
      mode == nil || info.st_mode & 0o7777 == mode
    else { throw CredentialError.unsafeFilesystemItem }
  }

  static func ensureDirectory(_ url: URL, mode: mode_t) throws {
    if mkdir(url.path, mode) != 0, errno != EEXIST {
      throw CredentialError.filesystem(operation: "create a credential directory", code: errno)
    }
    let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else {
      throw CredentialError.filesystem(operation: "open a credential directory", code: errno)
    }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0 else {
      throw CredentialError.filesystem(operation: "inspect a credential directory", code: errno)
    }
    try validate(info, type: S_IFDIR, mode: mode)
  }
}
