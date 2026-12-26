import KagomeCore

package enum FunctionalFileSystem {
  package static func run<Result>(_ body: () throws -> Result) rethrows -> Result {
    try DirectoryHandle.withFunctionalSynchronization(body)
  }

  package static func run(_ body: @Sendable () async throws -> Void) async rethrows {
    try await DirectoryHandle.withFunctionalSynchronization(body)
  }
}
