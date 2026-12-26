import CPlatform
import Foundation
import KagomePaths

public struct CredentialPaths: Sendable {
  public let root: URL
  let realHome: URL
  public let overlayHome: URL?
  let overlayHomeIsNested: Bool
  package let supportsApp: Bool
  let shimDirectories: [URL]
  public var appRoot: URL { realHome.appendingPathComponent(AppPaths.controlPath) }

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
    let home = try environment["HOME"].flatMap { $0.isEmpty ? nil : try absolute($0) }
    var inputs = environment
    if let root {
      guard root.isFileURL, root.baseURL == nil, root.host == nil || root.host == "" else {
        throw CredentialError.unsafeFilesystemItem
      }
      inputs["KAGOME_CREDENTIALS_DIR"] = try absolute(root.path).path
    }
    do {
      var productHome = home ?? realHome
      if let home {
        let candidate = try CredentialDirectoryPrefix(home)
        let app = try CredentialDirectoryPrefix(
          realHome.appendingPathComponent(AppPaths.controlPath))
        let cli = try inputs["KAGOME_CREDENTIALS_DIR"].map {
          try CredentialDirectoryPrefix(absolute($0))
        }
        if try app.contains(candidate) || cli?.contains(candidate) == true {
          productHome = realHome
        }
      }
      let layout = try KagomePaths(
        homeDirectory: productHome, environment: inputs, realHome: realHome)
      self.root = layout.credentialsDirectory
      shimDirectories = [
        layout.binDirectory, productHome.appendingPathComponent(".local/share/kagome/bin"),
      ]
    } catch KagomePathError.overlap {
      throw CredentialError.overlappingRoots
    } catch {
      throw CredentialError.unsafeFilesystemItem
    }
    guard self.root.standardizedFileURL.path != "/" else {
      throw CredentialError.unsafeFilesystemItem
    }
    let cli = try CredentialDirectoryPrefix(self.root)
    let app = try CredentialDirectoryPrefix(realHome.appendingPathComponent(AppPaths.controlPath))
    if try cli.contains(app) || app.contains(cli) { throw CredentialError.overlappingRoots }
    if let candidate = home ?? (root == nil ? realHome : nil) {
      let source = try CredentialDirectoryPrefix(candidate)
      overlayHomeIsNested = try cli.contains(source) || app.contains(source)
      overlayHome = overlayHomeIsNested ? nil : source.canonicalURL
    } else {
      overlayHomeIsNested = false
      overlayHome = nil
    }
  }

  private func checkSeparation() throws {
    let cli = try CredentialDirectoryPrefix(root)
    let app = try CredentialDirectoryPrefix(appRoot)
    if try cli.contains(app) || app.contains(cli) { throw CredentialError.overlappingRoots }
  }

  public var profiles: URL { root.appendingPathComponent("profiles") }
  public var leases: URL { root.appendingPathComponent("leases") }
  public var state: URL { root.appendingPathComponent("state.json") }
  public var usageSnapshots: URL { root.appendingPathComponent(KagomePaths.usageSnapshotsFileName) }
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
      && ["cli", "app"].contains(root.lastPathComponent)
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
    for url in [root, profiles, leases] { try Self.ensureDirectory(url, mode: 0o700) }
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

  static func pinAccount(_ account: URL) throws -> CredentialDirectory {
    guard let fd = try openAccountDirectory(account, components: [], allowMissingComponents: false)
    else { throw CredentialError.unsafeFilesystemItem }
    return try CredentialDirectory(fd)
  }

  func removeAccount(provider: ProviderID, profile: String) throws {
    let root = try CredentialDirectory(root.path)
    try Self.validate(root.info, type: S_IFDIR, mode: 0o700)
    guard let profiles = try root.directory("profiles") else { return }
    try Self.validate(profiles.info, type: S_IFDIR, mode: 0o700)
    try root.requireDeletionChild(profiles)
    guard let providerDirectory = try profiles.directory(provider.rawValue) else { return }
    try Self.validate(providerDirectory.info, type: S_IFDIR, mode: 0o700)
    try profiles.requireDeletionChild(providerDirectory)
    guard let account = try providerDirectory.directory(profile) else { return }
    try Self.validate(account.info, type: S_IFDIR, mode: 0o700)
    try providerDirectory.removeTree(profile, matching: account)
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
