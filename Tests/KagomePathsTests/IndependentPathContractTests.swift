import Foundation
import KagomePaths
import Testing

@Test(arguments: ["", "relative/path"], ["CONFIG", "DATA", "STATE", "CACHE"])
func invalidAmbientXDGUsesPOSIXDefault(_ value: String, _ role: String) throws {
  let home = URL(fileURLWithPath: "/home/path-contract", isDirectory: true)
  let paths = try KagomePaths(homeDirectory: home, environment: ["XDG_\(role)_HOME": value])
  let expected = [
    "CONFIG": ".config/kagome", "DATA": ".local/share/kagome",
    "STATE": ".local/state/kagome", "CACHE": ".cache/kagome",
  ]
  let entry = try #require(paths.report[role.lowercased()])
  #expect(entry.url.path == home.appendingPathComponent(try #require(expected[role])).path)
  #expect(entry.source == .default)
}

@Test func finderAndTerminalDefaultsResolveIdentically() throws {
  let home = "/home/path-contract"
  let finder = try KagomePaths(environment: ["HOME": home])
  let terminal = try KagomePaths(
    environment: ["HOME": home, "PATH": "/usr/bin:/bin", "SHELL": "/bin/zsh", "TERM": "xterm"])
  #expect(finder.report.entries == terminal.report.entries)
}

@Test(arguments: [
  ".local/state/kagome", ".local/share/kagome/deployed", ".local/share/kagome/credentials/cli",
])
func cacheCannotAliasDurableRoots(_ target: String) throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let alias = root.appendingPathComponent("alias")
  try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
  #expect(throws: KagomePathError.self) {
    try KagomePaths(
      homeDirectory: root,
      environment: ["KAGOME_CACHE_HOME": alias.appendingPathComponent(target).path])
  }
}
