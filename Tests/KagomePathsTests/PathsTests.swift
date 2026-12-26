import Foundation
import KagomePaths
import Testing

@Test func defaultsAndOverrides() throws {
  let home = URL(fileURLWithPath: "/home/test")
  let paths = try KagomePaths(
    homeDirectory: home,
    environment: [
      "XDG_CONFIG_HOME": "relative", "XDG_DATA_HOME": "", "XDG_STATE_HOME": "/state",
      "KAGOME_CACHE_HOME": "/cache",
    ])
  #expect(paths.configDirectory.path == "/home/test/.config/kagome")
  #expect(paths.dataDirectory.path == "/home/test/.local/share/kagome")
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
      try KagomePaths(homeDirectory: URL(fileURLWithPath: "/home/test"), environment: [name: value])
    }
  }
}

@Test func socketBudgetIncludesTheCanonicalPrefixAndTerminator() throws {
  for value in [
    "/var/a:b", "/var/a,b", "/" + String(repeating: "a", count: 87),
    "/" + String(repeating: "é", count: 44),
  ] {
    #expect(throws: KagomePathError.self) {
      try KagomePaths(environment: ["KAGO_RUNTIME_DIR": value])
    }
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
  let home = URL(fileURLWithPath: "/home/test", isDirectory: true)
  let env = [
    "XDG_RUNTIME_DIR": "/run/user/501", "KAGOME_DATA_HOME": "/storage/data",
    "KAGOME_CREDENTIALS_DIR": "/protected/accounts",
  ]
  let paths = try KagomePaths(homeDirectory: home, environment: env)
  #expect(paths.report["runtime"]?.source == .xdgEnv)
  #expect(paths.runtimeDirectory.path == "/run/user/501/kagome/kago")
  #expect(paths.credentialsDirectory.path == "/protected/accounts")
  #expect(paths.binDirectory.path == "/storage/data/bin")
  #expect(paths.kagoConfigLockURL.deletingLastPathComponent().path == paths.configDirectory.path)
  #expect(paths.shimsLockURL.deletingLastPathComponent().path == paths.stateDirectory.path)
  #expect(paths.report["deployed"]?.source == .explicitOverride)
  #expect(paths.report["app"]?.source == .default)
  for invalid in ["", "relative"] {
    let ignored = try KagomePaths(homeDirectory: home, environment: ["XDG_RUNTIME_DIR": invalid])
    #expect(ignored.report["runtime"]?.source == .default)
  }
}
