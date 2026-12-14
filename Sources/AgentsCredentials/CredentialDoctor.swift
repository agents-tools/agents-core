import CPlatform
import Foundation

public struct DoctorCheck: Codable, Equatable, Sendable {
  public enum Outcome: String, Codable, Sendable {
    case pass
    case warning
    case fail
  }

  public let item: String
  public let outcome: Outcome
  public let message: String
}

extension CredentialOperations {
  public func doctor(provider: ProviderID? = nil) -> [DoctorCheck] {
    var checks: [DoctorCheck] = []
    func report(_ item: String, _ body: () throws -> (DoctorCheck.Outcome, String)) {
      do {
        let (outcome, message) = try body()
        checks.append(DoctorCheck(item: item, outcome: outcome, message: message))
      } catch {
        let message = (error as? CredentialError)?.errorDescription ?? "Check failed."
        checks.append(DoctorCheck(item: item, outcome: .fail, message: message))
      }
    }

    func check(_ item: String, _ body: () throws -> Void) {
      report(item) {
        try body()
        return (.pass, "OK")
      }
    }

    var rootIsSafe = false
    check("credential root") {
      guard try paths.requireExistingRoot() else {
        throw CredentialError.filesystem(operation: "find the credential root", code: ENOENT)
      }
      rootIsSafe = true
    }
    guard rootIsSafe else { return checks }

    check(".cli.lock") {
      try FileLock(url: paths.cliLock).reading {
        var accountsAreSafe = false
        check("accounts directory") {
          try paths.requireExistingDirectory(paths.profiles, mode: 0o700)
          accountsAreSafe = true
        }
        var binIsSafe = false
        check("alias directory") {
          try paths.requireExistingDirectory(paths.bin, mode: 0o700)
          binIsSafe = true
        }
        check("leases directory") {
          try paths.requireExistingDirectory(paths.leases, mode: 0o700)
          let names = try FileManager.default.contentsOfDirectory(atPath: paths.leases.path)
            .sorted()
          for name in names {
            if let provider, !name.hasPrefix(provider.rawValue + "-") { continue }
            try checkLockFile(paths.leases.appendingPathComponent(name))
          }
        }
        var state: CredentialState?
        report("state.json") {
          state = try readState()
          if try CredentialPaths.itemInfo(paths.state) == nil {
            return (.warning, "No state saved yet.")
          }
          return (.pass, "OK")
        }
        guard let state else { return }

        if accountsAreSafe {
          for id in ProviderID.allCases where provider == nil || provider == id {
            let entry = state.providers[id.rawValue] ?? ProviderState()
            let providerDirectory = paths.providerDirectory(id)
            check(id.rawValue + " account directory") {
              let exists = try CredentialPaths.itemInfo(providerDirectory) != nil
              if exists || !entry.profiles.isEmpty {
                try paths.requireExistingDirectory(providerDirectory, mode: 0o700)
              }
            }
            for profile in entry.profiles.keys.sorted() {
              let tag = "\(id.rawValue)-\(profile)"
              var account: URL?
              check(tag + " account directory") {
                account = try paths.requireAccount(provider: id, profile: profile)
              }
              guard let account else { continue }
              report(tag + " auth") {
                if try leases.isActive(provider: id, profile: profile) {
                  return (.warning, "Account is in use.")
                }
                guard try authentication.isPresent(for: id, in: account) else {
                  return (.fail, "Account has no provider authentication.")
                }
                return (.pass, "OK")
              }
            }
          }
        }
        if binIsSafe {
          checks += aliasChecks(state: state, provider: provider)
        }
      }
    }
    return checks
  }

  private func checkLockFile(_ url: URL) throws {
    guard let info = try CredentialPaths.itemInfo(url) else {
      throw CredentialError.filesystem(operation: "find a credential lock file", code: ENOENT)
    }
    try CredentialPaths.validate(info, type: S_IFREG, mode: 0o600)
  }

  private func aliasChecks(state: CredentialState, provider: ProviderID?) -> [DoctorCheck] {
    let expected = ShimManager.namedShims(state: state, provider: provider)
    do {
      let names = expected.union(try shims.entries()).sorted()
      return try names.compactMap { name in
        let item = name + " alias"
        let retired = ShimManager.retiredAutoProvider(name)
        guard let id = retired ?? ShimManager.parseInvocationName(name)?.provider,
          provider == nil || provider == id
        else { return nil }
        let destination = try shims.destination(for: name)
        if !expected.contains(name) {
          guard let executablePath, let destination,
            shims.isManagedTarget(destination, executablePath: executablePath)
          else { return nil }
          let message = retired == nil ? "Stale alias." : "Retired automatic alias."
          return DoctorCheck(item: item, outcome: .fail, message: message)
        }
        let url = paths.bin.appendingPathComponent(name)
        guard let info = try CredentialPaths.itemInfo(url) else {
          return DoctorCheck(item: item, outcome: .fail, message: "Missing alias.")
        }
        guard info.st_mode & S_IFMT == S_IFLNK else {
          return DoctorCheck(item: item, outcome: .fail, message: "Alias path is not a symlink.")
        }
        guard access(url.path, X_OK) == 0 else {
          return DoctorCheck(item: item, outcome: .fail, message: "Broken or non-executable alias.")
        }
        guard let destination, (destination as NSString).lastPathComponent == "agents",
          executablePath == nil || destination == executablePath
        else {
          return DoctorCheck(
            item: item, outcome: .fail, message: "Alias points to a different executable.")
        }
        return DoctorCheck(item: item, outcome: .pass, message: "OK")
      }
    } catch {
      return [DoctorCheck(item: "aliases", outcome: .fail, message: "Could not inspect aliases.")]
    }
  }
}
