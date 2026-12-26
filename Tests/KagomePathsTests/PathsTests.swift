import Foundation
import KagomeCredentials
import KagomePaths
import Testing

@Test func appReportUsesTheAccountHomeIndependentlyOfCLIOverrides() throws {
  let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let home = base.appendingPathComponent("overlay")
  let appHomeDirectory = base.appendingPathComponent("account")
  let environment = [
    "HOME": home.path, "KAGOME_CREDENTIALS_DIR": base.appendingPathComponent("cli").path,
  ]
  let paths = try KagomePaths(
    homeDirectory: home, environment: environment, realHome: appHomeDirectory)
  let credentials = try CredentialPaths(environment: environment, realHome: appHomeDirectory)
  #expect(paths.report["app"]?.url == credentials.appRoot)
  #expect(paths.credentialsDirectory == credentials.root)
  let live = try KagomePaths(environment: environment)
  #expect(live.report["app"]?.url == (try CredentialPaths(environment: environment)).appRoot)
}

@Test func defaultsAndOverrides() throws {
  let home = URL(fileURLWithPath: "/kagome-test-home")
  let paths = try KagomePaths(
    homeDirectory: home,
    environment: [
      "XDG_CONFIG_HOME": "relative", "XDG_DATA_HOME": "", "XDG_STATE_HOME": "/state",
      "KAGOME_CACHE_HOME": "/cache",
    ])
  #expect(paths.configDirectory.path == "/kagome-test-home/.config/kagome")
  #expect(paths.dataDirectory.path == "/kagome-test-home/.local/share/kagome")
  #expect(paths.stateDirectory.path == "/state/kagome")
  #expect(paths.cacheDirectory.path == "/cache")
  #expect(paths.report["cache"]?.source == .explicitOverride)
  #expect(paths.report["state"]?.source == .xdgEnv)
  #expect(paths.report["credentials"]?.source == .default)
}

@Test(arguments: [
  "KAGOME_CONFIG_HOME", "KAGOME_DATA_HOME", "KAGOME_STATE_HOME", "KAGOME_CACHE_HOME",
  "KAGOME_CREDENTIALS_DIR", "KAGO_RUNTIME_DIR",
])
func explicitOverridesFailClosed(_ name: String) {
  for value in ["", "relative", "/tmp/../other", "/tmp/a\0b", "/"] {
    #expect(throws: KagomePathError.invalid(name)) {
      try KagomePaths(
        homeDirectory: URL(fileURLWithPath: "/kagome-test-home"), environment: [name: value])
    }
  }
}

@Test func socketBudgetIncludesTheCanonicalPrefixAndTerminator() throws {
  let fallback = try KagomePaths(environment: [:])
  for value in [
    "/var/a:b", "/var/a,b", "/" + String(repeating: "a", count: 87),
    "/" + String(repeating: "é", count: 44),
  ] {
    #expect(throws: KagomePathError.self) {
      try KagomePaths(environment: ["KAGO_RUNTIME_DIR": value])
    }
    let ambient = try KagomePaths(environment: ["XDG_RUNTIME_DIR": value])
    #expect(ambient.report["runtime"] == fallback.report["runtime"])
  }
  let longest = "/" + String(repeating: "a", count: 86)
  let paths = try KagomePaths(environment: ["KAGO_RUNTIME_DIR": longest])
  #expect(paths.runtimeDirectory.path == longest)
}

@Test func physicalAliasesAboveMissingLeavesAreRejected() throws {
  let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let alias = home.appendingPathComponent("alias")
  try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: home) }
  try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: home)
  for suffix in [
    ".local/share/kagome/deployed", ".local/state/kagome", ".agents/skills", ".config/kagome",
  ] {
    #expect(throws: KagomePathError.self) {
      try KagomePaths(
        homeDirectory: home,
        environment: ["KAGOME_CACHE_HOME": alias.appendingPathComponent(suffix).path])
    }
  }
}

@Test func runtimeAndConfigLocksHaveIndependentLifetimes() throws {
  let home = URL(fileURLWithPath: "/kagome-test-home", isDirectory: true)
  let base = URL(fileURLWithPath: "/tmp/\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(
    at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  defer { try? FileManager.default.removeItem(at: base) }
  let env = [
    "XDG_RUNTIME_DIR": base.path, "KAGOME_DATA_HOME": "/storage/data",
    "KAGOME_CREDENTIALS_DIR": "/protected/accounts",
  ]
  let paths = try KagomePaths(homeDirectory: home, environment: env)
  #expect(paths.report["runtime"]?.source == .xdgEnv)
  #expect(paths.runtimeDirectory.path == base.appendingPathComponent("kagome/kago").path)
  #expect(try FileManager.default.contentsOfDirectory(atPath: base.path).isEmpty)
  try paths.prepareRuntimeDirectory()
  #expect(paths.credentialsDirectory.path == "/protected/accounts")
  #expect(paths.binDirectory.path == "/storage/data/bin")
  #expect(paths.kagoConfigLockURL.deletingLastPathComponent().path == paths.configDirectory.path)
  #expect(paths.shimsLockURL.deletingLastPathComponent().path == paths.stateDirectory.path)
  #expect(paths.report["deployed"]?.source == .explicitOverride)
  #expect(paths.report["app"]?.source == .default)
  let alias = base.appendingPathComponent("alias")
  try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: base)
  let missing = base.appendingPathComponent("missing")
  for invalid in ["", "relative", "/tmp", missing.path, alias.path, alias.path + "/kagome"] {
    let ignored = try KagomePaths(homeDirectory: home, environment: ["XDG_RUNTIME_DIR": invalid])
    #expect(ignored.report["runtime"]?.source == .default)
  }
  #expect(!FileManager.default.fileExists(atPath: missing.path))
  let explicit = try KagomePaths(
    homeDirectory: home,
    environment: ["KAGO_RUNTIME_DIR": alias.path, "XDG_RUNTIME_DIR": base.path])
  #expect(explicit.report["runtime"]?.source == .explicitOverride)
  #expect(throws: KagomePathError.invalid("KAGO_RUNTIME_DIR")) {
    try explicit.prepareRuntimeDirectory()
  }
}
