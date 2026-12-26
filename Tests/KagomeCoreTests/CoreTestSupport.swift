import Foundation
import StateTestSupport
import Testing

@testable import KagomeCore

func temporaryDirectory() throws -> URL {
  let url = try FixtureDirectory.path(prefix: "agents-tests-")
  try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  return url
}

func removeTemporaryDirectory(_ directory: URL) {
  do {
    try FileManager.default.removeItem(at: directory)
  } catch let error as CocoaError where error.code == .fileNoSuchFile {
  } catch {
    Issue.record(error)
  }
}

func makeDirectoriesWritable(_ root: URL) {
  guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
  else {
    return
  }
  for case let entry as URL in entries {
    var info = stat()
    if lstat(entry.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR {
      _ = chmod(entry.path, (info.st_mode & 0o7777) | S_IRWXU)
    }
  }
}

/// The inspection error while automatic recovery is pending.
let pendingRecovery = CoreError.recoveryPending(TransactionRecoveryDiagnostic.pendingMessage)

func stateTestProcess(
  root: URL, arguments: [String], functionalSync: Bool = false, environment: [String: String] = [:]
) throws -> Process {
  var directory = Bundle(for: TransactionTestBundle.self).bundleURL
  while !FileManager.default.isExecutableFile(
    atPath: directory.appendingPathComponent("StateTestProcess").path), directory.path != "/"
  {
    directory.deleteLastPathComponent()
  }
  let process = Process()
  process.executableURL = directory.appendingPathComponent("StateTestProcess")
  process.arguments = (functionalSync ? ["--functional-sync"] : []) + [root.path] + arguments
  var inherited = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
  inherited["GIT_CONFIG_GLOBAL"] = "/dev/null"
  inherited["GIT_CONFIG_NOSYSTEM"] = "1"
  process.environment = inherited.merging(environment) { _, supplied in
    supplied
  }
  try process.run()
  return process
}
private final class TransactionTestBundle: NSObject {}
