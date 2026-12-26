import CPlatform
import Foundation
import KagomeCore
import StateTestSupport
import Synchronization
import Testing

struct OwnedDuplexProcessTests {
  @Test(arguments: [false, true])
  func execInheritsOnlyRequestedDescriptors(_ inherit: Bool) async throws {
    let root = try temporaryDirectory()
    defer { removeTemporaryDirectory(root) }
    let firstURL = root.appendingPathComponent("first")
    let secondURL = root.appendingPathComponent("second")
    let first = open(firstURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    try #require(first >= 0)
    defer { close(first) }
    let second = open(secondURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    try #require(second >= 0)
    defer { close(second) }
    let unrelated = fcntl(first, F_DUPFD, 64)
    try #require(unrelated >= 64)
    defer { close(unrelated) }

    let script =
      inherit
      ? "test ! -e /dev/fd/$1 && printf first >&3 && printf second >&4"
      : "test ! -e /dev/fd/$1 && test ! -e /dev/fd/3 && test ! -e /dev/fd/4"
    let process = try OwnedDuplexProcess(
      .init(
        executable: "/bin/sh", arguments: ["-c", script, "sh", String(unrelated)],
        directory: root, environment: [:], inheritedDescriptors: inherit ? [first, second] : []))
    #expect(fcntl(first, F_GETFD) == FD_CLOEXEC)
    #expect(fcntl(second, F_GETFD) == FD_CLOEXEC)

    let observedExit = Mutex<OwnedDuplexProcess.Exit?>(nil)
    _ = await ProcessWait.readiness {
      guard let exit = process.exitIfFinished() else { return false }
      observedExit.withLock { $0 = exit }
      return true
    }
    let exit = observedExit.withLock { $0 }
    #expect(await process.finish(grace: .zero, terminate: .zero, killWait: .seconds(2)))
    guard case .status(0) = exit else {
      Issue.record("Child did not confirm its descriptor layout: \(String(describing: exit))")
      return
    }
    #expect(try String(contentsOf: firstURL, encoding: .utf8) == (inherit ? "first" : ""))
    #expect(try String(contentsOf: secondURL, encoding: .utf8) == (inherit ? "second" : ""))
  }
}
