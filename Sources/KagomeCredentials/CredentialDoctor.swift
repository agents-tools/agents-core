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
        check("leases directory") {
          try leases.validateDirectory(provider: provider)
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
              do {
                let overlay = ProfileOverlay(
                  paths: paths, provider: id, account: account,
                  recordedHome: entry.profiles[profile]?.overlayHome)
                let diagnostics = try overlay.inspect(checkAuthentication: false).checks
                if diagnostics.isEmpty {
                  checks.append(DoctorCheck(item: tag + " overlay", outcome: .pass, message: "OK"))
                }
                checks += diagnostics.map {
                  DoctorCheck(
                    item: tag + " overlay " + $0.item, outcome: $0.outcome, message: $0.message)
                }
              } catch {
                checks.append(
                  DoctorCheck(
                    item: tag + " overlay", outcome: .fail, message: "Unsafe overlay path."))
              }
              report(tag + " auth") {
                let lease = try leases.inspect(provider: id, profile: profile)
                switch lease.mode {
                case .exclusive: return (.warning, "Account is locked for login or removal.")
                case .shared:
                  return (
                    .warning, "Account is in use (\(lease.activeSessionCount) active session(s))."
                  )
                case .idle: break
                }
                guard try authentication.isPresent(for: id, in: account) else {
                  return (.fail, "Account has no provider authentication.")
                }
                return (.pass, "OK")
              }
            }
          }
        }
      }
    }
    return checks
  }

}
