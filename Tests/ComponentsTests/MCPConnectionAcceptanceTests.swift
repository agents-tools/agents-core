import Foundation
import KagomeCore
import StateTestSupport
import Synchronization
import Testing

@testable import Components

private final class MCPAcceptanceBundle: NSObject {}

private struct TimedMCPOutcome: Sendable {
  let outcome: MCPConnectionOutcome
  let elapsed: Duration
}

private final class WatchdogContinuation<Value: Sendable>: Sendable {
  private let storage: Mutex<CheckedContinuation<Value, any Error>?>

  init(_ continuation: CheckedContinuation<Value, any Error>) {
    self.storage = Mutex(continuation)
  }

  func take() -> CheckedContinuation<Value, any Error>? {
    storage.withLock { value in
      let current = value
      value = nil
      return current
    }
  }
}

@Suite struct MCPConnectionAcceptanceTests {
  @Test func deadlineInterruptsBlockedInitializeWrite() async throws {
    let root = try FixtureDirectory.path(prefix: "mcp-blocked-write-")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    var directory = Bundle(for: MCPAcceptanceBundle.self).bundleURL
    var executable: URL?
    for _ in 0..<8 {
      let candidate = directory.appendingPathComponent("MCPTestProcess")
      if FileManager.default.isExecutableFile(atPath: candidate.path) {
        executable = candidate
        break
      }
      directory.deleteLastPathComponent()
    }
    let program = try #require(executable)
    let configuration = DuplexProcessConfiguration(
      executable: program.path, arguments: ["blocked-input", root.path], directory: root,
      environment: ["PATH": "/usr/bin:/bin", "HOME": root.path])
    var limits = MCPConnectionLimits()
    limits.totalTimeout = 1.5
    limits.requestTimeout = 2.0
    limits.textBytes = 2_000_000
    limits.sentBytes = 4_000_000
    limits.frameBytes = 4_000_000
    limits.queueBytes = 4_000_000
    let ready = root.appendingPathComponent("holder-ready")
    let pending = root.appendingPathComponent("stdin-pending")
    let backpressure = Mutex(false)
    let runner = Task(priority: .high) { [limits] in
      let started = ContinuousClock.now
      let result = await MCPBoundedTransport.$onWriteBackpressure.withValue({
        backpressure.withLock { observed in
          if !observed {
            observed =
              FileManager.default.fileExists(atPath: ready.path)
              && FileManager.default.fileExists(atPath: pending.path)
          }
        }
      }) {
        await MCPConnectionRunner.run(
          .stdio(configuration),
          client: MCPConnectionClient(name: String(repeating: "x", count: 2_000_000), version: "1"),
          limits: limits)
      }
      return TimedMCPOutcome(outcome: result, elapsed: started.duration(to: .now))
    }
    let timed: TimedMCPOutcome =
      try await withCheckedThrowingContinuation { continuation in
        let settled = WatchdogContinuation(continuation)
        let watchdog = Task(priority: .high) { @Sendable in
          try? await Task.sleep(for: .seconds(30))
          guard !Task.isCancelled else { return }
          if let pending = settled.take() {
            pending.resume(
              throwing: CoreError.invalidState("MCP blocked-write cleanup exceeded 30s watchdog"))
            runner.cancel()
          }
        }
        Task(priority: .high) { @Sendable in
          let outcome = await runner.value
          watchdog.cancel()
          if let pending = settled.take() {
            pending.resume(returning: outcome)
          }
        }
      }
    let result = timed.outcome
    let elapsed = timed.elapsed
    #expect(
      backpressure.withLock { $0 }, "The parent never observed backpressure with the child ready")
    #expect(FileManager.default.fileExists(atPath: ready.path))
    #expect(FileManager.default.fileExists(atPath: pending.path))
    #expect(result.status == .failed(.timeout))
    #expect(result.cleanupComplete)
    #expect(elapsed < .seconds(15))
    let pidText = try String(contentsOf: root.appendingPathComponent("pid"), encoding: .utf8)
    let pid = try #require(Int32(pidText))
    #expect(kill(pid, 0) == -1 && errno == ESRCH)
  }
}
