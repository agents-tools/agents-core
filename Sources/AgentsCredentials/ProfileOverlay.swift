import CPlatform
import Foundation

struct ProfileOverlay {
  private struct Group {
    let directory: String
    let names: [String]
  }

  private static func groups(for provider: ProviderID) -> [Group] {
    switch provider {
    case .codex:
      [
        Group(
          directory: ".codex",
          names: [
            "config.toml", "AGENTS.md", "skills", "plugins", "rules", "prompts", "agents",
          ])
      ]
    case .claude:
      [
        Group(
          directory: ".claude",
          names: [
            "settings.json", "settings.local.json", "CLAUDE.md", "skills", "plugins", "agents",
            "commands", "hooks", "rules",
          ])
      ]
    case .agy:
      [
        Group(directory: ".gemini", names: ["config"]),
        Group(directory: ".agents", names: ["skills"]),
        Group(directory: "", names: [".gitconfig", ".gitignore_global", ".ssh"]),
      ]
    }
  }

  private static let claudeAuthVariables: Set<String> = [
    "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN",
    "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY",
    "ANTHROPIC_FOUNDRY_API_KEY", "AWS_BEARER_TOKEN_BEDROCK", "ANTHROPIC_PROFILE",
    "ANTHROPIC_FEDERATION_RULE_ID", "ANTHROPIC_ORGANIZATION_ID",
  ]

  enum Source {
    case missing, eligible, ineligibleSettings, unsafe
  }

  fileprivate enum Action {
    case link(target: String, replacing: stat?)
    case unlink(target: String, mandatory: Bool)
  }

  fileprivate struct Change {
    let directory: String
    let name: String
    let action: Action
  }

  struct Inspection {
    fileprivate var parents: [String: CredentialDirectory] = [:]
    fileprivate var configurationToCreate: String?
    fileprivate var changes: [Change] = []
    var checks: [DoctorCheck] = []

    var needsConfiguration: Bool { configurationToCreate != nil }
    var needsMutation: Bool { needsConfiguration || !changes.isEmpty }
    var needsSafetyCorrection: Bool {
      changes.contains { if case .unlink(_, true) = $0.action { true } else { false } }
    }

    func validateAdmission(canCorrect: Bool) throws {
      if checks.contains(where: { $0.outcome == .fail }) || (!canCorrect && needsSafetyCorrection) {
        throw CredentialError.unsafeFilesystemItem
      }
    }

    private func createContainer(_ name: String) throws -> CredentialDirectory {
      let account = parents[""]!
      if mkdirat(account.fd, name, 0o700) != 0, errno != EEXIST {
        throw CredentialError.filesystem(operation: "create a provider directory", code: errno)
      }
      guard let directory = try account.providerContainer(name, privateOnly: name == ".agents")
      else { throw CredentialError.unsafeFilesystemItem }
      return directory
    }

    func apply(reconciling: Bool) throws {
      try validateAdmission(canCorrect: reconciling)
      var parents = parents
      if let name = configurationToCreate { parents[name] = try createContainer(name) }
      guard reconciling else { return }
      // Correct ineligible linked settings before applying optional changes.
      for change in changes {
        if case .unlink(let target, true) = change.action {
          try Self.unlink(change.name, at: parents[change.directory]!, target: target)
        }
      }
      for change in changes {
        switch change.action {
        case .unlink(let target, false):
          try Self.unlink(change.name, at: parents[change.directory]!, target: target)
        case .unlink(_, true):
          break
        case .link(let target, let replacing):
          if parents[change.directory] == nil {
            parents[change.directory] = try createContainer(change.directory)
          }
          let parent = parents[change.directory]!
          if let replacing {
            guard let current = try parent.item(change.name),
              CredentialDirectory.sameItem(current, replacing)
            else { throw CredentialError.unsafeFilesystemItem }
            guard unlinkat(parent.fd, change.name, AT_REMOVEDIR) == 0 else {
              throw CredentialError.filesystem(
                operation: "remove an empty overlay slot", code: errno)
            }
          }
          guard symlinkat(target, parent.fd, change.name) == 0 else {
            throw CredentialError.filesystem(operation: "create a shared profile link", code: errno)
          }
        }
      }
    }

    private static func unlink(_ name: String, at parent: CredentialDirectory, target: String)
      throws
    {
      guard ProfileOverlay.links(name, at: parent, to: target) else {
        throw CredentialError.unsafeFilesystemItem
      }
      guard unlinkat(parent.fd, name, 0) == 0 else {
        throw CredentialError.filesystem(operation: "remove a shared profile link", code: errno)
      }
    }
  }

  let paths: CredentialPaths
  let provider: ProviderID
  let account: URL
  let recordedHome: String?

  func inspect(checkAuthentication: Bool = true) throws -> Inspection {
    let profile = try CredentialPaths.pinAccount(account)
    let configurationName = provider.configurationDirectory(in: account).lastPathComponent
    let configuration = try profile.providerContainer(configurationName)
    if checkAuthentication {
      _ = try AuthenticationEvidence.hasAuthenticationFile(
        for: provider, configuration: configuration)
    }
    var result = Inspection()
    result.parents[""] = profile
    result.parents[configurationName] = configuration
    if configuration == nil, !paths.overlayHomeIsNested {
      result.configurationToCreate = configurationName
    }
    if provider == .agy {
      result.parents[".agents"] = try profile.providerContainer(".agents", privateOnly: true)
    }

    let home = try expectedHome()
    let boundaries = try [
      CredentialDirectoryPrefix(paths.root), CredentialDirectoryPrefix(paths.appRoot),
      CredentialDirectoryPrefix(account),
    ]
    for group in Self.groups(for: provider) {
      for name in group.names {
        let relative = group.directory.isEmpty ? name : group.directory + "/" + name
        let target = home?.appendingPathComponent(relative)
        let parent = result.parents[group.directory]
        let destination = try parent?.item(name)
        let type = destination.map { $0.st_mode & S_IFMT }
        func report(_ outcome: DoctorCheck.Outcome, _ message: String) {
          result.checks.append(DoctorCheck(item: relative, outcome: outcome, message: message))
        }
        func change(_ action: Action) {
          result.changes.append(Change(directory: group.directory, name: name, action: action))
        }

        if let destination {
          if type == S_IFLNK {
            guard destination.st_uid == geteuid(), let parent, let target,
              Self.links(name, at: parent, to: target.path)
            else {
              report(.fail, "Unexpected symlink at \(relative).")
              continue
            }
          } else {
            guard let type, type == S_IFREG || type == S_IFDIR,
              (try? CredentialPaths.validate(destination, type: type)) != nil
            else {
              report(.fail, "Unsafe local item at \(relative).")
              continue
            }
          }
        }

        guard let target, let home else { continue }
        let claudeSettings =
          provider == .claude
          && (name == "settings.json" || name == "settings.local.json")
        let source = Self.inspectSource(
          target, home: home, directory: group.directory, boundaries: boundaries,
          linked: type == S_IFLNK, claudeSettings: claudeSettings)
        switch source {
        case .missing:
          if type == S_IFLNK {
            report(.warning, "Dangling shared link at \(relative). It can be removed when idle.")
            change(.unlink(target: target.path, mandatory: false))
          }
        case .unsafe:
          if type == S_IFLNK {
            report(.fail, "Unsafe shared source for \(relative).")
          } else {
            report(.warning, "Skipping unsafe shared source for \(relative).")
          }
        case .ineligibleSettings:
          report(
            .warning,
            "Skipping \(relative) because shared Claude settings are unreadable, invalid, or contain authentication overrides."
          )
          if type == S_IFLNK {
            change(.unlink(target: target.path, mandatory: true))
          }
        case .eligible:
          if type == S_IFLNK { continue }
          if destination == nil {
            change(.link(target: target.path, replacing: nil))
          } else if type == S_IFDIR, let directory = try parent?.directory(name),
            let destination, CredentialDirectory.sameItem(directory.info, destination),
            try directory.isEmpty()
          {
            change(.link(target: target.path, replacing: destination))
          } else {
            report(
              .warning,
              "Local \(relative) shadows the shared entry. Move it aside while the profile is idle to share it on the next launch without logging in again."
            )
            continue
          }
          report(.warning, "Shared entry \(relative) is pending reconciliation.")
        }
      }
    }
    return result
  }

  private func expectedHome() throws -> URL? {
    if let home = paths.overlayHome { return home }
    guard let recordedHome else { return nil }
    guard recordedHome.hasPrefix("/"), !recordedHome.utf8.contains(0),
      !recordedHome.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
    else { throw CredentialError.unsafeFilesystemItem }
    return URL(fileURLWithPath: recordedHome, isDirectory: true)
  }

  private static func links(_ name: String, at parent: CredentialDirectory, to target: String)
    -> Bool
  {
    var bytes = [UInt8](repeating: 0, count: target.utf8.count + 1)
    let size = readlinkat(parent.fd, name, &bytes, bytes.count)
    return size == target.utf8.count && bytes.prefix(size).elementsEqual(target.utf8)
  }

  private static func inspectSource(
    _ target: URL, home: URL, directory: String, boundaries: [CredentialDirectoryPrefix],
    linked: Bool, claudeSettings: Bool
  ) -> Source {
    do {
      let parentURL = target.deletingLastPathComponent()
      let name = target.lastPathComponent
      let parent: CredentialDirectory?
      if try CredentialPaths.itemInfo(home) != nil {
        let homeDirectory = try CredentialDirectory(home.path)
        guard isTrustedSource(homeDirectory.info) else { return .unsafe }
        parent = directory.isEmpty ? homeDirectory : try homeDirectory.directory(directory)
      } else {
        parent = nil
      }
      guard let parent else {
        if linked {
          let prefix = try CredentialDirectoryPrefix(parentURL)
          for boundary in boundaries where try boundary.contains(prefix) { return .unsafe }
        }
        return .missing
      }
      guard isTrustedSource(parent.info) else { return .unsafe }
      let entry = try parent.item(name)
      if entry != nil || linked {
        for boundary in boundaries where try boundary.contains(parent) { return .unsafe }
      }
      guard let entry else { return .missing }
      guard entry.st_uid == geteuid() else { return .unsafe }

      var sourceParent = parent
      var sourceName = name
      var info = entry
      let writeMask: mode_t = name == ".ssh" ? 0o022 : 0o002
      if entry.st_mode & S_IFMT == S_IFLNK {
        guard let path = canonicalPath(target.path) else { return .unsafe }
        let resolved = URL(fileURLWithPath: path)
        sourceParent = try CredentialDirectory(resolved.deletingLastPathComponent().path)
        guard isTrustedSource(sourceParent.info) else { return .unsafe }
        for boundary in boundaries where try boundary.contains(sourceParent) { return .unsafe }
        sourceName = path == "/" ? "." : resolved.lastPathComponent
        guard let actual = try sourceParent.item(sourceName),
          let current = try parent.item(name, follow: true),
          CredentialDirectory.sameItem(actual, current),
          current.st_mode & S_IFMT == actual.st_mode & S_IFMT,
          isTrustedSource(current, writeMask: writeMask)
        else { return .unsafe }
        info = actual
      }
      let type = info.st_mode & S_IFMT
      guard type == S_IFREG || type == S_IFDIR, isTrustedSource(info, writeMask: writeMask)
      else { return .unsafe }
      if type == S_IFDIR {
        guard let directory = try sourceParent.directory(sourceName),
          CredentialDirectory.sameItem(directory.info, info)
        else { return .unsafe }
        for boundary in boundaries where try boundary.overlaps(directory) { return .unsafe }
      }

      if claudeSettings {
        guard type == S_IFREG else { return .ineligibleSettings }
        return classifyClaudeSettings(sourceName, at: sourceParent, matching: info)
      }
      return .eligible
    } catch {
      return .unsafe
    }
  }

  private static func isTrustedSource(_ info: stat, writeMask: mode_t = 0o002) -> Bool {
    info.st_uid == geteuid() && info.st_mode & writeMask == 0
      && (info.st_mode & S_IFMT != S_IFREG || info.st_nlink == 1)
  }

  static func classifyClaudeSettings(
    _ name: String, at parent: CredentialDirectory, matching original: stat,
    readContents: (FileHandle) throws -> Data? = { try $0.readToEnd() }
  ) -> Source {
    let fd = openat(parent.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { return .ineligibleSettings }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, CredentialDirectory.sameItem(info, original),
      info.st_mode & S_IFMT == S_IFREG, isTrustedSource(info)
    else { return .unsafe }
    guard let data = try? readContents(handle),
      let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      !json.keys.contains("apiKeyHelper")
    else { return .ineligibleSettings }
    if let env = json["env"] as? [String: Any] {
      return claudeAuthVariables.isDisjoint(with: env.keys) ? .eligible : .ineligibleSettings
    }
    return .eligible
  }
}
