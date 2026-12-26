import Foundation
import KagomeCore

/// Vendor commands receive no interactive input. Captured output is used only to classify failures.
public struct ProcessHostPluginCommandRunner: HostPluginCommandRunner {
  public let timeout: Duration

  public init(timeout: Duration = .seconds(120)) {
    self.timeout = timeout
  }

  public func run(argv: [String], environment: RuntimeEnvironment) async -> HostPluginCommandResult
  {
    guard let executable = argv.first, timeout > .zero, !Task.isCancelled else { return .failed }
    let deadline = ContinuousClock.now + timeout
    var variables = environment.environment
    variables["HOME"] = environment.homeDirectory.path
    variables["GIT_TERMINAL_PROMPT"] = "0"
    variables["GCM_INTERACTIVE"] = "never"
    guard let path = variables["PATH"],
      path.split(separator: ":", omittingEmptySubsequences: false)
        .contains(where: { entry in
          let base = URL(
            fileURLWithPath: String(entry),
            relativeTo: URL(
              fileURLWithPath: environment.projectDirectory.path, isDirectory: true))
          let path = base.appendingPathComponent(executable).path
          var directory: ObjCBool = false
          return FileManager.default.fileExists(atPath: path, isDirectory: &directory)
            && !directory.boolValue && FileManager.default.isExecutableFile(atPath: path)
        })
    else { return .cliUnavailable }
    func spawn(inheriting descriptors: [Int32]) throws -> OwnedDuplexProcess {
      try OwnedDuplexProcess(
        .init(
          executable: executable, arguments: Array(argv.dropFirst()),
          directory: environment.projectDirectory, environment: variables,
          inheritedDescriptors: descriptors))
    }
    let process: OwnedDuplexProcess
    do {
      process =
        try executable == "codex"
        ? HostPluginConfigurationRoute.withCodexCommandDescriptors(spawn)
        : spawn(inheriting: [])
    } catch { return .failed }
    process.closeInput()

    var output = Data()
    var errors = Data()
    func read(_ stream: () throws -> DuplexRead, into bytes: inout Data, limit: Int = 16) throws {
      for _ in 0..<limit {
        guard case .bytes(let data) = try stream() else { return }
        // Keep the end of each stream, where the CLI reports its final result.
        bytes.append(data)
        if bytes.count > 32_768 { bytes.removeFirst(bytes.count - 32_768) }
      }
    }

    var result: HostPluginCommandResult = .timeout
    do {
      while true {
        try Task.checkCancellation()
        try read(process.readStandardOutput, into: &output)
        try read(process.readStandardError, into: &errors)
        if let exit = process.exitIfFinished() {
          try read(process.readStandardOutput, into: &output, limit: 1_024)
          try read(process.readStandardError, into: &errors, limit: 1_024)
          if case .status(0) = exit {
            result = .success
          } else {
            let message = String(decoding: errors + output, as: UTF8.self).lowercased()
            let auth = [
              "authentication required", "not logged in", "not authenticated", "please log in",
              "please login", "sign in to", "login required", "unauthorized", "status 401",
              "authentication failed", "authentication_required", "auth_required",
            ]
            result = auth.contains(where: message.contains) ? .authRequired : .failed
          }
          break
        }
        if ContinuousClock.now >= deadline { break }
        try await Task.sleep(for: .milliseconds(10))
      }
    } catch { result = .failed }
    guard
      await process.finish(
        grace: .zero, terminate: .milliseconds(100), killWait: .seconds(2))
    else { return result == .timeout ? .timeout : .failed }
    return result
  }
}
