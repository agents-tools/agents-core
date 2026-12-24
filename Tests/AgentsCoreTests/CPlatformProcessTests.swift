import CPlatform
import Foundation
import Testing

struct CPlatformProcessTests {
  private func withDirectory(_ body: (URL, Int32) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let fd = open(root.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
    try #require(fd >= 0)
    defer { close(fd) }
    try body(root, fd)
  }

  private func start(
    _ script: String, executable: String = "/bin/sh", directory: String = "/",
    streams: [Int32]? = nil, group: Bool = false
  ) throws -> platform_registered_process {
    let arguments: [String] = [executable, "-c", script]
    var args: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
    var env = [strdup("TEST_VALUE=registered"), nil]
    defer {
      for pointer in args + env { free(pointer) }
    }
    var child = platform_registered_process()
    let result = (streams ?? []).withUnsafeBufferPointer { buffer in
      platform_registered_start(
        &child, executable, &args, &env, directory, streams == nil ? nil : buffer.baseAddress, group
      )
    }
    try #require(result == 0)
    return child
  }

  private func cleanup(_ child: inout platform_registered_process) {
    if child.gate >= 0 { _ = platform_registered_finish(&child, false) }
    let pid = child.identity.pid
    guard pid > 0 else { return }
    _ = kill(pid, SIGKILL)
    while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
  }

  private func observe(_ pid: pid_t) throws -> platform_child_status {
    var status = platform_child_status()
    let end = ContinuousClock.now.advanced(by: .seconds(5))
    repeat {
      let result = platform_child_observe(pid, true, &status)
      try #require(result == 0)
      if status.pid == pid { return status }
      usleep(5_000)
    } while ContinuousClock.now < end
    throw POSIXError(.ETIMEDOUT)
  }

  @Test func registeredLaunch() throws {
    try withDirectory { root, directory in
      let lock = openat(directory, "lease", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
      try #require(lock >= 0)
      defer { close(lock) }
      try #require(platform_flock(lock, LOCK_EX) == 0)
      let unrelated = fcntl(lock, F_DUPFD, 64)
      try #require(unrelated >= 64)
      defer { close(unrelated) }
      let script = """
        test "$TEST_VALUE" = registered && test -z "${HOME+x}" || exit 10
        test ! -e /dev/fd/\(lock) && test ! -e /dev/fd/\(unrelated) || exit 11
        test "$(cat lease)" = "$$" || exit 12
        printf started > marker
        exit 126
        """
      var child = try start(script, directory: root.path)
      defer { cleanup(&child) }
      let pid = child.identity.pid
      #expect(pid > 0)
      #expect(!child.identity.zombie)
      for fd in [child.gate, child.report] {
        #expect(fcntl(fd, F_GETFD) & FD_CLOEXEC != 0)
      }
      var descriptor = pollfd(fd: child.report, events: Int16(POLLIN), revents: 0)
      #expect(poll(&descriptor, 1, 50) == 0)
      #expect(faccessat(directory, "marker", F_OK, 0) == -1)
      var status = platform_child_status()
      #expect(platform_child_observe(pid, true, &status) == 0)
      #expect(status.pid == 0)
      let registration = Array(String(pid).utf8)
      let written = registration.withUnsafeBytes { write(lock, $0.baseAddress, $0.count) }
      try #require(written == registration.count)
      try #require(platform_registered_finish(&child, true) == 0)
      status = try observe(pid)
      #expect(status.exited && !status.signaled)
      #expect(status.status == 126)
      #expect(faccessat(directory, "marker", F_OK, 0) == 0)
      var zombie = platform_process_identity()
      try #require(platform_process_identity_read(pid, &zombie) == 0)
      #expect(zombie.zombie)
      #if os(macOS)
        #expect(zombie.start_seconds == child.identity.start_seconds)
        #expect(zombie.start_microseconds == child.identity.start_microseconds)
        #expect(zombie.start_seconds > 0)
      #else
        #expect(zombie.start_ticks == child.identity.start_ticks)
        #expect(zombie.start_ticks > 0)
        let boot = withUnsafeBytes(of: zombie.boot_id) {
          String(decoding: $0.prefix(36), as: UTF8.self)
        }
        let current = try String(contentsOfFile: "/proc/sys/kernel/random/boot_id", encoding: .utf8)
        #expect(boot + "\n" == current)
      #endif
      #expect(platform_child_observe(pid, false, &status) == 0)
      try #require(waitpid(pid, nil, 0) == pid)
      child.identity.pid = 0
      #expect(platform_process_identity_read(pid, &zombie) == ESRCH)
    }
  }

  @Test func closedGateAbortsBeforeExec() throws {
    try withDirectory { root, directory in
      var child = try start("echo started > marker", directory: root.path)
      defer { cleanup(&child) }
      close(child.gate)
      child.gate = -1
      defer { close(child.report) }
      let status = try observe(child.identity.pid)
      #expect(status.exited && status.status == 126)
      #expect(faccessat(directory, "marker", F_OK, 0) == -1)
    }
  }

  @Test func registeredProviderDoesNotKeepCallerPipeOpen() throws {
    try withDirectory { root, _ in
      let hold = root.appendingPathComponent("hold")
      try #require(mkfifo(hold.path, 0o600) == 0)
      let channel = Pipe()
      // F_DUPFD deliberately creates a writer without FD_CLOEXEC.
      let writer = fcntl(channel.fileHandleForWriting.fileDescriptor, F_DUPFD, 64)
      try #require(writer >= 64)
      let inherited = FileHandle(fileDescriptor: writer, closeOnDealloc: true)
      defer { try? inherited.close() }
      try channel.fileHandleForWriting.close()
      try #require(fcntl(writer, F_GETFD) & FD_CLOEXEC == 0)
      var child = try start("read -r release <hold", directory: root.path)
      defer { cleanup(&child) }
      try #require(platform_registered_finish(&child, true) == 0)
      try inherited.close()

      // EOF must arrive while the provider is still blocked opening the FIFO.
      let reader = channel.fileHandleForReading.fileDescriptor
      var event = pollfd(fd: reader, events: Int16(POLLIN), revents: 0)
      try #require(poll(&event, 1, 1_000) == 1)
      var byte: UInt8 = 0
      #expect(read(reader, &byte, 1) == 0)
      var status = platform_child_status()
      try #require(platform_child_observe(child.identity.pid, true, &status) == 0)
      #expect(status.pid == 0)
    }
  }

  @Test func registrationFailureCancelsLaunch() throws {
    var child = try start("exit 0")
    defer { cleanup(&child) }
    try #require(platform_registered_finish(&child, false) == 0)
    #expect(platform_registered_finish(&child, true) == EINVAL)
    let status = try observe(child.identity.pid)
    #expect(status.exited && status.status == 126)
  }

  @Test func missingExecutableReportsErrno() throws {
    var child = try start("", executable: "/dev/null/missing")
    defer { cleanup(&child) }
    #expect(platform_registered_finish(&child, true) == ENOTDIR)
    let status = try observe(child.identity.pid)
    #expect(status.exited && status.status == 126)
  }

  @Test func childSignalAndBrokenGate() throws {
    var child = try start("exit 0")
    defer { cleanup(&child) }
    let pid = child.identity.pid
    try #require(kill(pid, SIGKILL) == 0)
    let status = try observe(pid)
    #expect(status.signaled && !status.exited && status.status == SIGKILL)
    #expect(platform_registered_finish(&child, true) == EPIPE)
  }

  @Test(arguments: [Int32(0), ENOTSUP, EACCES, EPERM])
  func refreshStreamsAndGroupCleanup(inspectionError: Int32) throws {
    let input = open("/dev/null", O_RDONLY | O_CLOEXEC)
    try #require(input >= 0)
    defer { close(input) }
    var pipeFDs: [Int32] = [-1, -1]
    try #require(pipe(&pipeFDs) == 0)
    defer { close(pipeFDs[0]) }
    defer { if pipeFDs[1] >= 0 { close(pipeFDs[1]) } }
    var child = try start(
      "trap '' TERM; sleep 30 & printf x; exit 0",
      streams: [input, pipeFDs[1], pipeFDs[1]], group: true)
    defer { cleanup(&child) }
    let pid = child.identity.pid
    #expect(getpgid(pid) == pid)
    close(pipeFDs[1])
    pipeFDs[1] = -1
    try #require(platform_registered_finish(&child, true) == 0)
    let status = try observe(pid)
    try #require(status.exited && status.status == 0)
    var byte: UInt8 = 0
    var descriptor = pollfd(fd: pipeFDs[0], events: Int16(POLLIN), revents: 0)
    try #require(poll(&descriptor, 1, 1_000) == 1)
    #expect(read(pipeFDs[0], &byte, 1) == 1)
    #expect(byte == 120)
    #expect(poll(&descriptor, 1, 0) == 0)
    let result: Int32
    var reaped = false
    if inspectionError == 0 {
      result = platform_terminate_group(pid, 20, 2_000, &reaped)
    } else {
      // Simulate losing process visibility after launch. A permanent failure
      // must force termination even though the descendant ignores SIGTERM.
      let probe: @convention(c) (pid_t, UnsafeMutablePointer<Bool>?) -> Int32
      switch inspectionError {
      case ENOTSUP: probe = { _, _ in ENOTSUP }
      case EACCES: probe = { _, _ in EACCES }
      default: probe = { _, _ in EPERM }
      }
      let start = ContinuousClock.now
      result = platform_terminate_group_with_probe(pid, 5_000, 2_000, probe, &reaped)
      #expect(start.duration(to: .now) < .seconds(2))
    }
    if reaped { child.identity.pid = 0 }
    try #require(result == inspectionError)
    try #require(reaped)
    let waited = waitpid(pid, nil, WNOHANG)
    let error = errno
    #expect(waited == -1 && error == ECHILD)
    #expect(platform_terminate_group(pid, 0, 0, &reaped) == ECHILD)
    #expect(!reaped)
    try #require(poll(&descriptor, 1, 2_000) == 1)
    #expect(read(pipeFDs[0], &byte, 1) == 0)
  }

  #if os(Linux)
    @Test func gatedChildIdentityRequiresMatchingParentAndGroup() throws {
      var child = try start("exit 0")
      defer { cleanup(&child) }
      let pid = child.identity.pid
      try #require(getpgid(pid) == getpgrp())
      try #require(getpgid(pid) != pid)
      var identity = platform_process_identity()
      #expect(platform_registered_child_identity(pid, true, &identity) == ENOTSUP)
      #expect(platform_registered_child_identity(getpid(), false, &identity) == ENOTSUP)
      #expect(identity.pid == 0 && identity.start_ticks == 0)

      // Only the group changes while the child remains gated.
      try #require(setpgid(pid, pid) == 0)
      try #require(platform_registered_child_identity(pid, true, &identity) == 0)
      #expect(identity.pid == pid && identity.start_ticks == child.identity.start_ticks)
      #expect(!identity.zombie)
    }

    @Test func groupedLaunchChecksMountVisibilityWithoutScanningPIDs() throws {
      let proc = open("/proc", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
      try #require(proc >= 0)
      defer { close(proc) }
      var expired = timespec(tv_sec: -1, tv_nsec: 0)
      #expect(platform_duplex_check_proc_view(proc, &expired) == EAGAIN)
      #expect(platform_duplex_check_proc_view(proc, nil) == 0)
      #expect(lseek(proc, 0, SEEK_CUR) == 0)
      try withDirectory { _, directory in
        #expect(platform_duplex_check_proc_view(directory, nil) == ENOTSUP)
      }

      func check(_ line: String) -> Int32 {
        var buffer = Array(line.utf8CString)
        return platform_duplex_proc_mount_options(&buffer, 42)
      }
      let prefix = "42 1 0:4 / /proc rw - proc proc rw"
      #expect(check(prefix) == 0)
      #expect(check(prefix + ",hidepid=0") == 0)
      for value in ["1", "2", "invisible", "ptraceable"] {
        #expect(check(prefix + ",hidepid=" + value + ",gid=100") == ENOTSUP)
      }
      #expect(check("42 1 0:4 / /proc rw") == EINVAL)
    }

    @Test func processNameWithSpacesAndParentheses() throws {
      var child = try start("printf 'a ) ( b)) c' > /proc/self/comm")
      defer { cleanup(&child) }
      try #require(platform_registered_finish(&child, true) == 0)
      let status = try observe(child.identity.pid)
      try #require(status.exited && status.status == 0)
      var identity = platform_process_identity()
      try #require(platform_process_identity_read(status.pid, &identity) == 0)
      let record = try String(contentsOfFile: "/proc/\(status.pid)/stat", encoding: .utf8)
      try #require(record.contains("(a ) ( b)) c) Z "))
      let fields = try #require(record.split(separator: ")").last).split(separator: " ")
      #expect(UInt64(fields[19]) == identity.start_ticks)
      #expect(identity.zombie)
    }
  #endif

  @Test func physicalDirectoryAncestry() throws {
    try withDirectory { _, root in
      try #require(mkdirat(root, "first", 0o700) == 0)
      try #require(mkdirat(root, "second", 0o700) == 0)
      try #require(mkdirat(root, "first/leaf", 0o700) == 0)
      try #require(symlinkat("../first/leaf", root, "second/link") == 0)
      let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC
      let first = openat(root, "first", flags | O_NOFOLLOW)
      defer { close(first) }
      let second = openat(root, "second", flags | O_NOFOLLOW)
      defer { close(second) }
      let leaf = openat(second, "link", flags)
      defer { close(leaf) }
      try #require(first >= 0 && second >= 0 && leaf >= 0)
      try #require(renameat(root, "first", root, "renamed") == 0)
      for (a, b, expected) in [
        (root, leaf, true), (first, leaf, true), (leaf, leaf, true),
        (second, leaf, false), (leaf, first, false),
      ] {
        var contains = false
        #expect(platform_directory_contains(a, b, &contains) == 0)
        #expect(contains == expected)
      }
    }
  }

  @Test func readOnlyLeaseProbe() throws {
    try withDirectory { _, root in
      var busy = false
      var length = 0
      var bytes = [UInt8](repeating: 0, count: 8)
      #expect(platform_probe_lease(root, "lease", &busy, nil, 0, nil) == ENOENT)
      #expect(faccessat(root, "lease", F_OK, 0) == -1)
      let fd = openat(root, "lease", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
      try #require(fd >= 0)
      defer { close(fd) }
      try #require(write(fd, "marker", 6) == 6)
      var before = stat()
      try #require(fstat(fd, &before) == 0)
      try #require(platform_flock(fd, LOCK_EX | LOCK_NB) == 0)
      #expect(platform_probe_lease(root, "lease", &busy, &bytes, 8, &length) == 0)
      #expect(busy && length == 0)
      try #require(platform_flock(fd, LOCK_UN) == 0)
      #expect(platform_probe_lease(root, "lease", &busy, &bytes, 5, &length) == EOVERFLOW)
      #expect(platform_probe_lease(root, "lease", &busy, &bytes, 8, &length) == 0)
      #expect(!busy && length == 6)
      #expect(String(decoding: bytes.prefix(length), as: UTF8.self) == "marker")
      #expect(platform_flock(fd, LOCK_EX | LOCK_NB) == 0)
      var after = stat()
      try #require(fstat(fd, &after) == 0)
      #expect(platform_same_generation(&before, &after))
      #expect(platform_stat_mtime(&after).tv_sec == platform_stat_mtime(&before).tv_sec)
      try #require(fchmod(fd, 0o644) == 0)
      #expect(platform_probe_lease(root, "lease", &busy, nil, 0, nil) == EACCES)
      try #require(fstat(fd, &after) == 0)
      #expect(after.st_mode & 0o777 == 0o644)
      try #require(symlinkat("lease", root, "link") == 0)
      #expect(platform_probe_lease(root, "link", &busy, nil, 0, nil) == ELOOP)
    }
  }
}
