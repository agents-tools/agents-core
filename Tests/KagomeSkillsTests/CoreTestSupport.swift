import Foundation
import KagomeManifest
import StateTestSupport
import Testing

@testable import KagomeCore
@testable import KagomeSkills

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

/// A child that survives the termination deadline fails the test instead of blocking the run.
func terminateProcess(_ process: Process) {
  do { try ProcessWait.terminate(process) } catch { Issue.record(error) }
}

extension StateStore {
  /// Writes the document that a first write of `declaration` creates, without a lock
  /// state or scope lock.
  func writeDeclaration(_ declaration: Declaration) throws {
    let change = try planDeclaration(
      declaration, replacing: Declaration(), prepared: StatePrecondition(store: self))
    try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
    try (change?.bytes ?? manifestText()).write(to: declarationURL)
  }
}
