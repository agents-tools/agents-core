import CPlatform
import Dispatch
import Foundation
import Testing

@testable import KagomeCredentials

private struct OverlayContractFixture {
  let base: URL
  let home: URL
  let paths: CredentialPaths
  let operations: CredentialOperations

  init() throws {
    base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    home = base.appendingPathComponent("home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    paths = try CredentialPaths(
      root: home.appendingPathComponent(".local/share/kagome/credentials/cli"),
      environment: ["HOME": home.path]
    )
    operations = CredentialOperations(
      paths: paths, environment: ["HOME": home.path], currentDirectory: base.path)
  }

  var canonicalHome: URL {
    let pointer = realpath(home.path, nil)!
    defer { free(pointer) }
    return URL(fileURLWithPath: String(cString: pointer), isDirectory: true)
  }

  func cleanup() { try? FileManager.default.removeItem(at: base) }

  func source(_ path: String, directory: Bool = false, content: String = "sentinel") throws {
    let url = home.appendingPathComponent(path)
    if directory {
      try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try Data(content.utf8).write(to: url.appendingPathComponent("sentinel"))
    } else {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(content.utf8).write(to: url)
    }
  }

  func login(_ provider: ProviderID) throws {
    let script: String
    switch provider {
    case .codex: script = #"umask 077; echo '{}' > "$CODEX_HOME/auth.json""#
    case .claude: script = #"umask 077; echo '{}' > "$CLAUDE_CONFIG_DIR/.credentials.json""#
    case .agy:
      script =
        #"umask 077; mkdir -p "$GEMINI_HOME/antigravity-cli"; echo token > "$GEMINI_HOME/antigravity-cli/antigravity-oauth-token""#
    }
    try operations.login(provider: provider, profile: "one", command: ["/bin/sh", "-ec", script])
  }
}

@Suite struct ProfileOverlayContractTests {
  @Test(arguments: [ProviderID.codex, .claude, .agy])
  func projectionAndRemovalPreserveEveryGlobalTarget(provider: ProviderID) throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    let files: [String]
    let dirs: [String]
    let privateFiles: [String]
    let privateDirs: [String]
    switch provider {
    case .codex:
      files = [".codex/config.toml", ".codex/AGENTS.md"]
      dirs = [".codex/skills", ".codex/plugins", ".codex/rules", ".codex/prompts", ".codex/agents"]
      privateFiles = []
      privateDirs = []
    case .claude:
      files = [".claude/settings.json", ".claude/settings.local.json", ".claude/CLAUDE.md"]
      dirs = [
        ".claude/skills", ".claude/plugins", ".claude/agents", ".claude/commands", ".claude/hooks",
        ".claude/rules",
      ]
      privateFiles = [".claude.json", ".claude/.claude.json"]
      privateDirs = [".claude/projects"]
    case .agy:
      files = [".gitconfig", ".gitignore_global"]
      dirs = [".gemini/config", ".agents/skills", ".ssh"]
      privateFiles = []
      privateDirs = [".gemini/antigravity-cli/conversations"]
    }
    for path in files {
      try f.source(path, content: path.contains("settings") ? "{}" : "sentinel")
    }
    for path in privateFiles { try f.source(path) }
    for path in dirs + privateDirs { try f.source(path, directory: true) }
    try f.login(provider)
    let account = try f.paths.requireAccount(provider: provider, profile: "one")
    for path in files + dirs {
      #expect(
        try FileManager.default.destinationOfSymbolicLink(
          atPath: account.appendingPathComponent(path).path)
          == f.canonicalHome.appendingPathComponent(path).path)
    }
    for path in privateFiles + privateDirs {
      #expect(try CredentialPaths.itemInfo(account.appendingPathComponent(path)) == nil)
    }
    if provider == .agy {
      let info = try #require(
        try CredentialPaths.itemInfo(account.appendingPathComponent(".agents")))
      #expect(info.st_mode & S_IFMT == S_IFDIR)
      #expect(info.st_mode & 0o777 == 0o700)
    }
    try f.operations.remove(provider: provider, profile: "one")
    #expect(try CredentialPaths.itemInfo(account) == nil)
    for path in files + privateFiles {
      #expect(
        try Data(contentsOf: f.home.appendingPathComponent(path))
          == Data((path.contains("settings") ? "{}" : "sentinel").utf8))
    }
    for path in dirs + privateDirs {
      #expect(
        try Data(contentsOf: f.home.appendingPathComponent(path).appendingPathComponent("sentinel"))
          == Data("sentinel".utf8))
    }
  }

  @Test(arguments: [true, false])
  func removalLeavesSimulatedMountContentsUntouched(accountIsMount: Bool) throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    try f.login(.codex)
    let account = try f.paths.requireAccount(provider: .codex, profile: "one")
    let nested = account.appendingPathComponent("nested")
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
    let sentinel = nested.appendingPathComponent("sentinel")
    let contents = Data("mounted file".utf8)
    try contents.write(to: sentinel)
    let mount = try CredentialDirectory(accountIsMount ? account.path : nested.path)
    let provider = try CredentialDirectory(f.paths.providerDirectory(.codex).path)
    let opened = try #require(try provider.directory("one"))
    var rejectedMount = false
    do {
      try provider.removeTree("one", matching: opened) { parent, child in
        var info = stat()
        guard fstat(child, &info) == 0 else { return false }
        if CredentialDirectory.sameItem(info, mount.info) {
          rejectedMount = true
          return false
        }
        return platform_directories_share_mount(parent, child)
      }
      Issue.record("Removal entered a simulated mount point")
    } catch CredentialError.unsafeFilesystemItem {}
    #expect(rejectedMount)
    #expect(try Data(contentsOf: sentinel) == contents)
  }

  @Test(arguments: [true, false])
  func hardLinkedExternalRegularFilesAreSkipped(throughSymlink: Bool) throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    let relative = ".codex/config.toml"
    let source = throughSymlink ? ".codex/original.toml" : relative
    try f.source(source)
    let original = f.home.appendingPathComponent(source)
    let duplicate = f.base.appendingPathComponent("duplicate")
    try FileManager.default.linkItem(at: original, to: duplicate)
    if throughSymlink {
      try FileManager.default.createSymbolicLink(
        at: f.home.appendingPathComponent(relative), withDestinationURL: original)
    }

    try f.login(.codex)
    let account = try f.paths.requireAccount(provider: .codex, profile: "one")
    #expect(try CredentialPaths.itemInfo(account.appendingPathComponent(relative)) == nil)
    #expect(
      f.operations.doctor().contains {
        $0.item == "codex-one overlay \(relative)" && $0.outcome == .warning
      })
    #expect(try Data(contentsOf: original) == Data("sentinel".utf8))
    #expect(try Data(contentsOf: duplicate) == Data("sentinel".utf8))
  }

  @Test(arguments: [true, false])
  func hardLinkedProfileEntriesBlockLaunch(localShadow: Bool) throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    let relative = ".codex/config.toml"
    try f.source(relative)
    try f.login(.codex)
    let account = try f.paths.requireAccount(provider: .codex, profile: "one")
    let slot = account.appendingPathComponent(relative)
    let original = localShadow ? slot : f.home.appendingPathComponent(relative)
    let contents = Data((localShadow ? "local contents" : "sentinel").utf8)
    if localShadow {
      try FileManager.default.removeItem(at: slot)
      try contents.write(to: slot)
      try #require(chmod(slot.path, 0o600) == 0)
    }
    let duplicate = f.base.appendingPathComponent("duplicate")
    try FileManager.default.linkItem(at: original, to: duplicate)

    let marker = f.base.appendingPathComponent("launched")
    do {
      try f.operations.exec(
        provider: .codex, profile: "one", command: ["/usr/bin/touch", marker.path])
      Issue.record("A profile entry sharing a regular-file inode was admitted")
    } catch CredentialError.unsafeFilesystemItem {}
    #expect(
      f.operations.doctor().contains {
        $0.item == "codex-one overlay \(relative)" && $0.outcome == .fail
      })
    #expect(try CredentialPaths.itemInfo(marker) == nil)
    #expect(try Data(contentsOf: slot) == contents)
    #expect(try Data(contentsOf: duplicate) == contents)
  }

  @Test(arguments: [true, false])
  func claudeSettingsRejectChangedMetadataBeforeReading(hardLink: Bool) throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    let name = "settings.json"
    try f.source(".claude/" + name, content: "{}")
    let settings = f.home.appendingPathComponent(".claude/" + name)
    let parent = try CredentialDirectory(f.home.appendingPathComponent(".claude").path)
    let original = try #require(try parent.item(name))
    #expect(original.st_nlink == 1)
    #expect(original.st_mode & 0o002 == 0)
    let unreadable = ProfileOverlay.classifyClaudeSettings(name, at: parent, matching: original) {
      _ in
      throw CocoaError(.fileReadNoPermission)
    }
    #expect(unreadable == .ineligibleSettings)

    if hardLink {
      try FileManager.default.linkItem(
        at: settings, to: f.base.appendingPathComponent("settings-duplicate.json"))
    } else {
      try #require(chmod(settings.path, 0o666) == 0)
    }
    let current = try #require(try parent.item(name))
    #expect(CredentialDirectory.sameItem(original, current))
    let source = ProfileOverlay.classifyClaudeSettings(name, at: parent, matching: original) { _ in
      Issue.record("Claude settings contents were read after trust checks failed")
      return Data("{}".utf8)
    }
    #expect(source == .unsafe)
    #expect(try Data(contentsOf: settings) == Data("{}".utf8))
  }

  @Test(arguments: [".", ".codex", "resolved"])
  func worldWritableSourceParentsAreIneligible(parent: String) throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    let relative = ".codex/config.toml"
    let file = parent == "resolved" ? "resolved/source" : relative
    try f.source(file)
    let original = f.home.appendingPathComponent(file)
    if parent == "resolved" {
      try FileManager.default.createDirectory(
        at: f.home.appendingPathComponent(".codex"), withIntermediateDirectories: false)
      try FileManager.default.createSymbolicLink(
        at: f.home.appendingPathComponent(relative), withDestinationURL: original)
    }
    try #require(chmod(original.path, 0o600) == 0)
    try #require(chmod(f.home.appendingPathComponent(parent).path, 0o777) == 0)

    try f.login(.codex)
    let account = try f.paths.requireAccount(provider: .codex, profile: "one")
    #expect(try CredentialPaths.itemInfo(account.appendingPathComponent(relative)) == nil)
    #expect(
      f.operations.doctor().contains {
        $0.item == "codex-one overlay \(relative)" && $0.outcome == .warning
      })
    #expect(try Data(contentsOf: original) == Data("sentinel".utf8))
  }

  @Test(
    arguments: [
      "apiKeyHelper", "ANTHROPIC_API_KEY", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX",
      "CLAUDE_CODE_USE_FOUNDRY", "ANTHROPIC_PROFILE", "ANTHROPIC_FEDERATION_RULE_ID",
      "ANTHROPIC_ORGANIZATION_ID",
    ], ["settings.json", "settings.local.json"])
  func claudeSafetyCorrectionOnIdleLaunch(key: String, name: String) throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    let relative = ".claude/" + name
    try f.source(relative, content: "{}")
    try f.login(.claude)
    let account = try f.paths.requireAccount(provider: .claude, profile: "one")
    let link = account.appendingPathComponent(relative)
    #expect(
      try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
        == f.canonicalHome.appendingPathComponent(relative).path)
    let text = key == "apiKeyHelper" ? "{\"apiKeyHelper\":null}" : "{\"env\":{\"\(key)\":null}}"
    let bytes = Data(text.utf8)
    try bytes.write(to: f.home.appendingPathComponent(relative))
    try f.operations.exec(provider: .claude, profile: "one", command: ["/usr/bin/true"])
    #expect(try CredentialPaths.itemInfo(link) == nil)
    #expect(try Data(contentsOf: f.home.appendingPathComponent(relative)) == bytes)
  }

  @Test func explicitEmptyEnvironmentNeverProjectsHostHome() throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    let isolated = try CredentialPaths(
      root: f.base.appendingPathComponent("isolated"), environment: [:])
    #expect(isolated.overlayHome == nil)
    let op = CredentialOperations(paths: isolated, environment: [:], currentDirectory: f.base.path)
    try op.login(
      provider: .codex, profile: "one",
      command: ["/bin/sh", "-ec", #"umask 077; echo '{}' > "$CODEX_HOME/auth.json""#])
    let account = try isolated.requireAccount(provider: .codex, profile: "one")
    for name in ["config.toml", "AGENTS.md", "skills", "plugins", "rules", "prompts", "agents"] {
      #expect(try CredentialPaths.itemInfo(account.appendingPathComponent(".codex/" + name)) == nil)
    }
  }

  @Test(arguments: [ProviderID.codex, .claude, .agy], [false, true])
  func unsafeAuthenticationIsRejectedBeforeChild(provider: ProviderID, symlink: Bool) throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    try f.login(provider)
    let account = try f.paths.requireAccount(provider: provider, profile: "one")
    let relative: String
    switch provider {
    case .codex: relative = ".codex/auth.json"
    case .claude: relative = ".claude/.credentials.json"
    case .agy: relative = ".gemini/antigravity-cli/antigravity-oauth-token"
    }
    let auth = account.appendingPathComponent(relative)
    if symlink {
      try FileManager.default.removeItem(at: auth)
      let target = f.base.appendingPathComponent("external-auth")
      try Data("secret".utf8).write(to: target)
      try FileManager.default.createSymbolicLink(at: auth, withDestinationURL: target)
    } else {
      try #require(chmod(auth.path, 0o640) == 0)
    }
    let marker = f.base.appendingPathComponent("child-ran")
    do {
      try f.operations.exec(
        provider: provider, profile: "one", command: ["/usr/bin/touch", marker.path])
      Issue.record("Unsafe authentication was admitted")
    } catch CredentialError.unsafeFilesystemItem {}
    #expect(!FileManager.default.fileExists(atPath: marker.path))
  }

  @Test(arguments: ["", "local contents"])
  func localFilesSurviveReconciliationAndWarn(contents: String) throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    try f.login(.codex)
    let account = try f.paths.requireAccount(provider: .codex, profile: "one")
    let local = account.appendingPathComponent(".codex/config.toml")
    try Data(contents.utf8).write(to: local)
    try f.source(".codex/config.toml", content: "global")
    try f.operations.exec(provider: .codex, profile: "one", command: ["/usr/bin/true"])
    #expect(try Data(contentsOf: local) == Data(contents.utf8))
    #expect(
      f.operations.doctor().contains {
        $0.outcome == .warning && $0.message.contains("Move it aside")
          && $0.item.contains("config.toml")
      })
  }

  @Test func foreignLinkIsRefusedAndDiagnosed() throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    try f.source(".codex/AGENTS.md")
    try f.login(.codex)
    let account = try f.paths.requireAccount(provider: .codex, profile: "one")
    let link = account.appendingPathComponent(".codex/AGENTS.md")
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f.base)
    #expect(f.operations.doctor().contains { $0.outcome == .fail && $0.item.contains("AGENTS.md") })
    do {
      try f.operations.exec(provider: .codex, profile: "one", command: ["/usr/bin/true"])
      Issue.record("Foreign link was admitted")
    } catch CredentialError.unsafeFilesystemItem {}
  }

  @Test func doctorAndPreviewLeavePendingProjectionUntouched() throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    try f.login(.codex)
    try f.source(".codex/AGENTS.md")
    let account = try f.paths.requireAccount(provider: .codex, profile: "one")
    let link = account.appendingPathComponent(".codex/AGENTS.md")
    let state = try Data(contentsOf: f.paths.state)
    _ = f.operations.doctor()
    _ = try f.operations.exec(
      provider: .codex, profile: "one", printEnvOnly: true, command: ["/usr/bin/true"])
    #expect(try CredentialPaths.itemInfo(link) == nil)
    #expect(try Data(contentsOf: f.paths.state) == state)
  }

  @Test(arguments: [#"{"apiKeyHelper":"bad"}"#, "malformed", nil] as [String?])
  func loginCorrectsIneligibleClaudeSettingsWithoutContention(content: String?) throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    let relative = ".claude/settings.json"
    try f.source(relative, content: "{}")
    try f.login(.claude)
    let account = try f.paths.requireAccount(provider: .claude, profile: "one")
    let link = account.appendingPathComponent(relative)
    let source = f.home.appendingPathComponent(relative)
    if let content {
      try Data(content.utf8).write(to: source)
    } else {
      try FileManager.default.removeItem(at: source)
      try f.source(relative, directory: true)
    }
    try f.login(.claude)
    #expect(try CredentialPaths.itemInfo(link) == nil)
    let settings = content == nil ? source.appendingPathComponent("sentinel") : source
    #expect(try Data(contentsOf: settings) == Data((content ?? "sentinel").utf8))
  }

  @Test func boundedRecordsHomeAndNestedLaunchValidatesLinks() throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    try f.login(.agy)
    try f.source(".gitconfig")
    let registration = try f.operations.withRegistrations(.cli) { rows, _ in
      try #require(rows.first)
    }
    try f.operations.runBounded(registration, command: ["/usr/bin/true"]) { _ in }
    let before = try #require(try f.operations.readState().providers["agy"]?.profiles["one"])
    #expect(before.lastUsedAt == nil)
    #expect(before.overlayHome == f.canonicalHome.path)
    let account = try f.paths.requireAccount(provider: .agy, profile: "one")
    let link = account.appendingPathComponent(".gitconfig")
    let destination = try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
    let nestedPaths = try CredentialPaths(root: f.paths.root, environment: ["HOME": account.path])
    let nested = CredentialOperations(
      paths: nestedPaths, environment: ["HOME": account.path], currentDirectory: f.base.path)
    try nested.exec(provider: .agy, profile: "one", command: ["/usr/bin/true"])
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == destination)
    #expect(
      try nested.readState().providers["agy"]?.profiles["one"]?.overlayHome == before.overlayHome)
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f.base)
    do {
      try nested.exec(provider: .agy, profile: "one", command: ["/usr/bin/true"])
      Issue.record("Nested launch accepted a foreign link")
    } catch CredentialError.unsafeFilesystemItem {}
  }

  @Test func emptyOverlayDirectoryIsReplaced() throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    try f.login(.agy)
    let account = try f.paths.requireAccount(provider: .agy, profile: "one")
    let slot = account.appendingPathComponent(".gemini/config")
    try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: false)
    try f.source(".gemini/config", directory: true)
    try f.operations.exec(provider: .agy, profile: "one", command: ["/usr/bin/true"])
    #expect(
      try FileManager.default.destinationOfSymbolicLink(atPath: slot.path)
        == f.canonicalHome.appendingPathComponent(".gemini/config").path)
  }

  @Test func activeSharedChildDefersOptionalLinksAndBlocksSafetyCorrection() throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    try f.source(".claude/settings.json", content: "{}")
    try f.login(.claude)
    let account = try f.paths.requireAccount(provider: .claude, profile: "one")
    let ready = f.base.appendingPathComponent("ready")
    let hold = f.base.appendingPathComponent("hold")
    try #require(mkfifo(ready.path, 0o600) == 0)
    try #require(mkfifo(hold.path, 0o600) == 0)
    let readyFD = open(ready.path, O_RDWR | O_CLOEXEC)
    let holdFD = open(hold.path, O_RDWR | O_CLOEXEC)
    try #require(readyFD >= 0 && holdFD >= 0)
    defer {
      close(readyFD)
      close(holdFD)
    }
    let group = DispatchGroup()
    group.enter()
    let op = f.operations
    DispatchQueue.global().async {
      defer { group.leave() }
      do {
        try op.exec(
          provider: .claude, profile: "one",
          command: [
            "/bin/sh", "-ec", #"printf x > "$1"; IFS= read -r line < "$2""#, "sh", ready.path,
            hold.path,
          ])
      } catch { Issue.record("Shared child failed: \(error)") }
    }
    defer {
      _ = write(holdFD, "release\n", 8)
      _ = group.wait(timeout: .now() + 15)
    }
    var event = pollfd(fd: readyFD, events: Int16(POLLIN), revents: 0)
    try #require(poll(&event, 1, 15000) == 1)
    var byte: UInt8 = 0
    try #require(read(readyFD, &byte, 1) == 1)
    try f.source(".claude/CLAUDE.md")
    try f.operations.exec(provider: .claude, profile: "one", command: ["/usr/bin/true"])
    let registration = try f.operations.withRegistrations(.cli) { rows, _ in
      try #require(rows.first)
    }
    try f.operations.runBounded(registration, command: ["/usr/bin/true"]) { _ in }
    #expect(
      try CredentialPaths.itemInfo(account.appendingPathComponent(".claude/CLAUDE.md")) == nil)
    let settings = f.home.appendingPathComponent(".claude/settings.json")
    let bytes = Data(#"{"env":{"ANTHROPIC_API_KEY":"bad"}}"#.utf8)
    try bytes.write(to: settings)
    do {
      try f.operations.exec(provider: .claude, profile: "one", command: ["/usr/bin/true"])
      Issue.record("A shared launch admitted ineligible settings")
    } catch CredentialError.profileBusy(provider: .claude, profile: "one") {}
    do {
      try f.operations.runBounded(registration, command: ["/usr/bin/true"]) { _ in }
      Issue.record("A bounded launch admitted ineligible settings")
    } catch CredentialError.profileBusy(provider: .claude, profile: "one") {}
    let link = account.appendingPathComponent(".claude/settings.json")
    let target = try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
    let nestedPaths = try CredentialPaths(root: f.paths.root, environment: ["HOME": account.path])
    let nested = CredentialOperations(
      paths: nestedPaths, environment: ["HOME": account.path], currentDirectory: f.base.path)
    do {
      try nested.exec(provider: .claude, profile: "one", command: ["/usr/bin/true"])
      Issue.record("A nested launch admitted ineligible settings")
    } catch CredentialError.unsafeFilesystemItem {}
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target)
    #expect(try Data(contentsOf: settings) == bytes)
  }

  @Test(arguments: [".ssh", ".agents/skills", ".codex/skills"])
  func relocatedRootInsideSourceIsNotProjected(relative: String) throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    try f.source(relative, directory: true)
    if relative == ".agents/skills" {
      #expect(throws: CredentialError.self) {
        try CredentialPaths(
          root: f.home.appendingPathComponent(relative + "/credentials"),
          environment: ["HOME": f.home.path])
      }
      return
    }
    let paths = try CredentialPaths(
      root: f.home.appendingPathComponent(relative + "/credentials"),
      environment: ["HOME": f.home.path])
    let op = CredentialOperations(
      paths: paths, environment: ["HOME": f.home.path], currentDirectory: f.base.path)
    let provider: ProviderID = relative.hasPrefix(".codex") ? .codex : .agy
    let script =
      provider == .codex
      ? #"umask 077; echo '{}' > "$CODEX_HOME/auth.json""#
      : #"umask 077; mkdir -p "$GEMINI_HOME/antigravity-cli"; echo token > "$GEMINI_HOME/antigravity-cli/antigravity-oauth-token""#
    try op.login(provider: provider, profile: "one", command: ["/bin/sh", "-ec", script])
    let account = try paths.requireAccount(provider: provider, profile: "one")
    #expect(try CredentialPaths.itemInfo(account.appendingPathComponent(relative)) == nil)
    #expect(op.doctor().contains { $0.outcome == .warning && $0.item.contains(relative) })
  }

  @Test(arguments: [ProviderID.codex, .claude, .agy])
  func redirectedProviderContainerIsRefusedBeforeChild(provider: ProviderID) throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    try f.login(provider)
    let account = try f.paths.requireAccount(provider: provider, profile: "one")
    let name = provider == .codex ? ".codex" : provider == .claude ? ".claude" : ".gemini"
    let container = account.appendingPathComponent(name)
    let moved = f.base.appendingPathComponent("moved")
    try FileManager.default.moveItem(at: container, to: moved)
    try FileManager.default.createSymbolicLink(at: container, withDestinationURL: moved)
    let marker = f.base.appendingPathComponent("child-ran")
    do {
      try f.operations.exec(
        provider: provider, profile: "one", command: ["/usr/bin/touch", marker.path])
      Issue.record("Redirected provider container was admitted")
    } catch CredentialError.unsafeFilesystemItem {}
    #expect(!FileManager.default.fileExists(atPath: marker.path))
  }

  @Test func claudeLaunchesPermitAbsentCredentialFile() throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    try f.login(.claude)
    let account = try f.paths.requireAccount(provider: .claude, profile: "one")
    try FileManager.default.removeItem(
      at: account.appendingPathComponent(".claude/.credentials.json"))
    let registration = try f.operations.withRegistrations(.cli) { rows, _ in
      try #require(rows.first)
    }
    try f.operations.exec(provider: .claude, profile: "one", command: ["/usr/bin/true"])
    try f.operations.runBounded(registration, command: ["/usr/bin/true"]) { _ in }
    #expect(
      try CredentialPaths.itemInfo(account.appendingPathComponent(".claude/.credentials.json"))
        == nil)
  }

  @Test func atomicReplacementWithLocalFileIsPreserved() throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    try f.source(".codex/config.toml", content: "global")
    try f.login(.codex)
    let account = try f.paths.requireAccount(provider: .codex, profile: "one")
    let slot = account.appendingPathComponent(".codex/config.toml")
    let replacement = account.appendingPathComponent(".codex/replacement")
    let bytes = Data("local replacement".utf8)
    try bytes.write(to: replacement)
    try #require(rename(replacement.path, slot.path) == 0)
    try f.operations.exec(provider: .codex, profile: "one", command: ["/usr/bin/true"])
    #expect(try Data(contentsOf: slot) == bytes)
    #expect(
      f.operations.doctor().contains {
        $0.outcome == .warning && $0.item.contains("config.toml")
          && $0.message.contains("Move it aside")
      })
    #expect(
      try Data(contentsOf: f.home.appendingPathComponent(".codex/config.toml"))
        == Data("global".utf8))
  }

  @Test func populatedLegacyDirectorySurvivesReconciliation() throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    try f.login(.agy)
    let account = try f.paths.requireAccount(provider: .agy, profile: "one")
    let slot = account.appendingPathComponent(".gemini/config")
    try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: false)
    let local = slot.appendingPathComponent("local")
    try Data("local".utf8).write(to: local)
    try f.source(".gemini/config", directory: true)
    try f.operations.exec(provider: .agy, profile: "one", command: ["/usr/bin/true"])
    #expect(try Data(contentsOf: local) == Data("local".utf8))
    #expect(
      f.operations.doctor().contains {
        $0.outcome == .warning && $0.item.contains(".gemini/config")
          && $0.message.contains("Move it aside")
      })
  }

  @Test func codexOverridesGlobalRuntimePathsAndKeepsSessionsLocal() throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    try f.source(
      ".codex/config.toml", content: "sqlite_home = \"/outside\"\nlog_dir = \"/outside\"\n")
    try f.source(".codex/sessions", directory: true)
    try f.login(.codex)
    let account = try f.paths.requireAccount(provider: .codex, profile: "one")
    let config = account.appendingPathComponent(".codex")
    let executable = f.base.appendingPathComponent("codex")
    let args = f.base.appendingPathComponent("arguments")
    try Data("#!/bin/sh\nprintf '%s\\n' \"$@\" > arguments\n".utf8).write(to: executable)
    try #require(chmod(executable.path, 0o700) == 0)
    try f.operations.exec(provider: .codex, profile: "one", command: [executable.path])
    let lines = try String(contentsOf: args, encoding: .utf8).split(separator: "\n").map(
      String.init)
    #expect(lines.contains("sqlite_home=\"\(config.path)\""))
    #expect(lines.contains("log_dir=\"\(config.appendingPathComponent("log").path)\""))
    for key in ["sqlite_home=", "log_dir="] {
      let index = try #require(lines.firstIndex { $0.hasPrefix(key) })
      #expect(index > 0 && lines[index - 1] == "-c")
    }
    #expect(try CredentialPaths.itemInfo(config.appendingPathComponent("sessions")) == nil)
    let auth = try #require(
      try CredentialPaths.itemInfo(config.appendingPathComponent("auth.json")))
    #expect(auth.st_mode & S_IFMT == S_IFREG)
  }

  @Test func nestedLaunchRejectsLinkWithoutRecordedHome() throws {
    let f = try OverlayContractFixture()
    defer { f.cleanup() }
    let paths = try CredentialPaths(root: f.paths.root, environment: [:])
    let op = CredentialOperations(paths: paths, environment: [:], currentDirectory: f.base.path)
    try op.login(
      provider: .codex, profile: "one",
      command: ["/bin/sh", "-ec", #"umask 077; echo '{}' > "$CODEX_HOME/auth.json""#])
    let account = try paths.requireAccount(provider: .codex, profile: "one")
    let link = account.appendingPathComponent(".codex/config.toml")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f.base)
    let nestedPaths = try CredentialPaths(root: paths.root, environment: ["HOME": account.path])
    let nested = CredentialOperations(
      paths: nestedPaths, environment: ["HOME": account.path], currentDirectory: f.base.path)
    do {
      try nested.exec(provider: .codex, profile: "one", command: ["/usr/bin/true"])
      Issue.record("Nested launch accepted an unrecorded link")
    } catch CredentialError.unsafeFilesystemItem {}
  }

}
