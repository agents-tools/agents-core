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
    func check(_ item: String, missing: (URL, String)? = nil, _ body: () throws -> Void) {
      do {
        try body()
        if let (url, message) = missing, try CredentialPaths.itemInfo(url) == nil {
          checks.append(DoctorCheck(item: item, outcome: .warning, message: message))
        } else {
          checks.append(DoctorCheck(item: item, outcome: .pass, message: "OK"))
        }
      } catch {
        let message = (error as? CredentialError)?.errorDescription ?? "Check failed."
        checks.append(DoctorCheck(item: item, outcome: .fail, message: message))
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

    var accountsAreSafe = false
    check("accounts directory") {
      try paths.requireExistingDirectory(paths.profiles, mode: 0o700)
      accountsAreSafe = true
    }
    var binIsSafe = false
    check("shim directory") {
      try paths.requireExistingDirectory(paths.bin, mode: 0o700)
      binIsSafe = true
    }
    check(".cli.lock") { try checkLockFile(paths.cliLock) }
    check("leases directory") {
      try paths.requireExistingDirectory(paths.leases, mode: 0o700)
      let names = try FileManager.default.contentsOfDirectory(atPath: paths.leases.path).sorted()
      for name in names {
        if let provider, !name.hasPrefix(provider.rawValue + "-") { continue }
        try checkLockFile(paths.leases.appendingPathComponent(name))
      }
    }
    var state: CredentialState?
    check("state.json", missing: (paths.state, "No state saved yet.")) {
      state = try readState()
    }
    guard let state else { return checks }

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
        for (profile, record) in entry.profiles.sorted(by: { $0.key < $1.key }) {
          let tag = "\(id.rawValue)-\(profile)"
          var account: URL?
          check(tag + " account directory") {
            account = try paths.requireAccount(provider: id, profile: profile)
          }
          guard let account else { continue }
          do {
            if try leases.isActive(provider: id, profile: profile) {
              checks.append(
                DoctorCheck(item: tag + " auth", outcome: .warning, message: "Account is in use."))
            } else {
              let fingerprint = try accountFingerprint(at: account)
              let message: String
              let outcome: DoctorCheck.Outcome
              if fingerprint == nil {
                outcome = .fail
                message = "Account has no auth files."
              } else if fingerprint != record.fingerprint {
                outcome = .warning
                message = "Account files changed since the last login."
              } else {
                outcome = .pass
                message = "Account files match the last login."
              }
              checks.append(DoctorCheck(item: tag + " auth", outcome: outcome, message: message))
            }
          } catch {
            checks.append(
              DoctorCheck(
                item: tag + " auth", outcome: .fail, message: "Could not verify the account files.")
            )
          }
        }
      }
    }
    if binIsSafe {
      checks += shimChecks(state: state, provider: provider)
    }
    return checks
  }

  private func checkLockFile(_ url: URL) throws {
    guard let info = try CredentialPaths.itemInfo(url) else {
      throw CredentialError.filesystem(operation: "find a credential lock file", code: ENOENT)
    }
    try CredentialPaths.validate(info, type: S_IFREG, mode: 0o600)
  }

  private func shimChecks(state: CredentialState, provider: ProviderID?) -> [DoctorCheck] {
    let expected = ShimManager.namedShims(state: state, provider: provider)
    do {
      let names = expected.union(try shims.entries()).sorted()
      return try names.compactMap { name in
        guard let invocation = ShimManager.parseInvocationName(name) else { return nil }
        if let provider, invocation.provider != provider { return nil }
        let url = paths.bin.appendingPathComponent(name)
        let info = try CredentialPaths.itemInfo(url)
        let destination = try shims.destination(for: name)
        let item = name + " shim"
        if !expected.contains(name) {
          if destination != executablePath, destination == nil || access(url.path, X_OK) == 0 {
            return nil
          }
          return DoctorCheck(item: item, outcome: .fail, message: "Stale shim.")
        }
        guard let info else {
          return DoctorCheck(item: item, outcome: .fail, message: "Missing shim.")
        }
        guard info.st_mode & S_IFMT == S_IFLNK else {
          return DoctorCheck(item: item, outcome: .fail, message: "Shim path is not a symlink.")
        }
        guard access(url.path, X_OK) == 0 else {
          return DoctorCheck(item: item, outcome: .fail, message: "Broken or non-executable shim.")
        }
        guard let destination, (destination as NSString).lastPathComponent == "agents",
          executablePath == nil || destination == executablePath
        else {
          return DoctorCheck(
            item: item, outcome: .fail, message: "Shim points to a different executable.")
        }
        return DoctorCheck(item: item, outcome: .pass, message: "OK")
      }
    } catch {
      return [DoctorCheck(item: "shims", outcome: .fail, message: "Could not inspect shims.")]
    }
  }
}
