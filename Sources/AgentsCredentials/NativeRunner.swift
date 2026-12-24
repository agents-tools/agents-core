import CPlatform
import Dispatch
import Foundation
import Synchronization

final class SignalDispositions: @unchecked Sendable {
  static let shared = SignalDispositions()

  private let lock = NSLock()
  private var users = 0
  private var priorHandlers: [(Int32, sig_t?)] = []

  func acquire() {
    lock.lock()
    defer { lock.unlock() }
    if users == 0 {
      for number in [SIGINT, SIGTERM] {
        priorHandlers.append((number, signal(number, SIG_IGN)))
      }
    }
    users += 1
  }

  func release() {
    lock.lock()
    defer { lock.unlock() }
    users -= 1
    if users == 0 {
      for (number, handler) in priorHandlers { signal(number, handler) }
      priorHandlers.removeAll()
    }
  }
}

private struct FileIdentity: Equatable, Sendable {
  let device: dev_t
  let inode: ino_t
  init(_ info: stat) {
    device = info.st_dev
    inode = info.st_ino
  }
}

private final class DirectoryAncestry {
  let fd: Int32
  init(_ path: String) throws {
    fd = open(path, O_RDONLY | O_CLOEXEC | O_DIRECTORY)
    guard fd >= 0 else { throw CredentialError.invalidCommand }
  }
  deinit { close(fd) }
  func contains(_ other: DirectoryAncestry) -> Bool {
    var result = false
    return platform_directory_contains(fd, other.fd, &result) != 0 || result
  }
}

struct NativeRunSpec: Equatable, Sendable {
  let executablePath: String
  let arguments: [String]
  let workdir: String
  let env: [String: String]
  let unsetEnv: [String]
  let provider: ProviderID
  private let directory: URL

  init(
    provider: ProviderID, account: URL, command: [String], workdir: String,
    paths: CredentialPaths, launcher: String?, environment: [String: String]
  ) throws {
    guard let program = command.first, !program.isEmpty, !program.hasPrefix("-"),
      !command.contains(where: { $0.utf8.contains(0) }),
      !workdir.isEmpty, let cwd = canonicalPath(workdir),
      (try? DirectoryAncestry(cwd)) != nil
    else { throw CredentialError.invalidCommand }
    self.workdir = cwd
    self.provider = provider
    executablePath = try Self.resolve(
      program, in: cwd, paths: paths, launcher: launcher, environment: environment)
    arguments = Array(command.dropFirst())
    directory = provider.configurationDirectory(in: account)
    switch provider {
    case .codex:
      env = ["CODEX_HOME": directory.path]
      unsetEnv = ["CODEX_API_KEY", "CODEX_ACCESS_TOKEN", "CODEX_SQLITE_HOME", "OPENAI_API_KEY"]
    case .claude:
      env = ["CLAUDE_CONFIG_DIR": directory.path]
      unsetEnv = [
        "CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN",
        "CLAUDE_SECURESTORAGE_CONFIG_DIR",
      ]
    case .agy:
      env = [
        "HOME": account.path, "GEMINI_HOME": directory.path,
        "AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1",
        "AGY_CLI_DISABLE_AUTO_UPDATE": "true",
      ]
      unsetEnv = ["GEMINI_API_KEY", "GOOGLE_API_KEY", "AGY_ACP_FORCE_FILE_STORAGE"]
    }
  }

  func validatePreview() throws { try validateHome(create: false) }

  func prepare() throws { try validateHome(create: true) }

  private func validateHome(create: Bool) throws {
    guard let account = CredentialPaths.openAccountDirectory(directory.deletingLastPathComponent())
    else { throw CredentialError.unsafeFilesystemItem }
    defer { close(account) }
    var info = stat()
    guard fstat(account, &info) == 0 else { throw CredentialError.unsafeFilesystemItem }
    try CredentialPaths.validate(info, type: S_IFDIR, mode: 0o700)

    let name = directory.lastPathComponent
    if create, mkdirat(account, name, 0o700) != 0, errno != EEXIST {
      throw CredentialError.filesystem(operation: "create a provider directory", code: errno)
    }
    guard fstatat(account, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
      if !create, errno == ENOENT { return }
      throw CredentialError.unsafeFilesystemItem
    }
    try CredentialPaths.validate(info, type: S_IFDIR)
    // Providers may create 0755 directories inside the 0700 account.
    let mode = info.st_mode & 0o7777
    guard mode == 0o700 || mode == 0o755 else { throw CredentialError.unsafeFilesystemItem }
  }

  func applying(to environment: [String: String]) -> [String: String] {
    var result = environment
    for key in unsetEnv { result[key] = nil }
    result.merge(env) { _, value in value }
    return result
  }

  private static func resolve(
    _ program: String, in cwd: String, paths: CredentialPaths, launcher: String?,
    environment: [String: String]
  ) throws -> String {
    let path = environment["PATH"] ?? ""
    var bins = Set([paths.bin.path, paths.realHome.path + "/.agents/credentials/cli/bin"])
    if let home = environment["HOME"] { bins.insert(home + "/.agents/credentials/cli/bin") }
    let excluded = bins.compactMap { try? DirectoryAncestry($0) }
    let launchers = [launcher, executableOnPath("agents", pathEnv: path, relativeTo: cwd)]
      .compactMap { path -> FileIdentity? in
        var info = stat()
        guard let path, stat(path, &info) == 0 else { return nil }
        return FileIdentity(info)
      }
    func allowed(_ candidate: String) -> Bool {
      guard let target = canonicalPath(candidate) else { return false }
      for file in [candidate, target] {
        let url = URL(fileURLWithPath: file)
        guard url.lastPathComponent != "agents",
          let parent = try? DirectoryAncestry(url.deletingLastPathComponent().path),
          !excluded.contains(where: { $0.contains(parent) })
        else { return false }
      }
      var info = stat()
      return stat(target, &info) == 0 && !launchers.contains(FileIdentity(info))
    }
    guard let found = executableOnPath(program, pathEnv: path, relativeTo: cwd, accepting: allowed)
    else { throw CredentialError.nativeExecutableUnavailable }
    return found
  }
}

struct NativeRunner {
  let environment: [String: String]

  private func launch(_ spec: NativeRunSpec, lease: ProfileLease, streams: [Int32]? = nil) throws
    -> pid_t
  {
    try spec.prepare()
    let env = spec.applying(to: environment)
    guard
      env.allSatisfy({
        !$0.key.contains("=") && !$0.key.utf8.contains(0) && !$0.value.utf8.contains(0)
      })
    else {
      throw CredentialError.invalidCommand
    }
    var arguments = ([spec.executablePath] + spec.arguments).map { strdup($0) } + [nil]
    var variables = env.map { strdup($0.key + "=" + $0.value) } + [nil]
    defer {
      for pointer in arguments { free(pointer) }
      for pointer in variables { free(pointer) }
    }
    guard !arguments.dropLast().contains(nil), !variables.dropLast().contains(nil) else {
      throw CredentialError.filesystem(operation: "prepare a command", code: ENOMEM)
    }
    var child = platform_registered_process()
    func start(_ fds: UnsafePointer<Int32>?) -> Int32 {
      platform_registered_start(
        &child, spec.executablePath, &arguments, &variables, spec.workdir, fds, streams != nil)
    }
    let code = streams?.withUnsafeBufferPointer { start($0.baseAddress) } ?? start(nil)
    guard code == 0 else {
      throw CredentialError.filesystem(operation: "start a command", code: code)
    }
    let pid = child.identity.pid
    do { try lease.register(identity: child.identity) } catch {
      _ = platform_registered_finish(&child, false)
      if reap(pid) == 0 { try? lease.retireMarker() }
      throw error
    }
    let result = platform_registered_finish(&child, true)
    guard result == 0 else {
      if reap(pid) == 0 { try? lease.retireMarker() }
      throw CredentialError.filesystem(operation: "execute a command", code: result)
    }
    return pid
  }

  func run(_ spec: NativeRunSpec, lease: ProfileLease) throws {
    let queue = DispatchQueue(label: "agents.native-signals")
    SignalDispositions.shared.acquire()
    defer { SignalDispositions.shared.release() }
    let child = Mutex<pid_t?>(nil)
    let sources = [SIGINT, SIGTERM].map { number in
      let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
      source.setEventHandler {
        child.withLock { if let pid = $0 { kill(pid, number) } }
      }
      source.activate()
      return source
    }
    defer {
      child.withLock { $0 = nil }
      for source in sources { source.cancel() }
    }
    let pid = try child.withLock { current in
      let pid = try launch(spec, lease: lease)
      current = pid
      return pid
    }
    // Reserve the PID until pending signal handlers have drained.
    var result = platform_child_status()
    let code = platform_child_observe(pid, false, &result)
    child.withLock { $0 = nil }
    let reapCode = reap(pid)
    if reapCode == 0 { try lease.retireMarker() }
    guard code == 0, reapCode == 0 else {
      throw CredentialError.filesystem(
        operation: "wait for command", code: code == 0 ? reapCode : code)
    }
    guard result.exited && result.status == 0 else {
      throw CredentialError.nativeFailed(
        status: result.exited ? result.status : 128 + result.status)
    }
  }

  func runBounded(
    _ spec: NativeRunSpec, lease: ProfileLease, timeout: Duration = .seconds(30),
    terminateGroup: (pid_t, inout Bool) -> Int32 = { pid, reaped in
      platform_terminate_group(pid, 100, 1000, &reaped)
    },
    reaperQueue: DispatchQueue = .global(),
    exchange: (any ProviderStreams) throws -> Void
  ) throws {
    var delegatedReap = false
    defer { if !delegatedReap { lease.release() } }
    let pipes = ClientPipes(timeout: timeout)
    let errors = open("/dev/null", O_WRONLY | O_CLOEXEC)
    guard errors >= 0 else { throw TransportError.failed }
    defer { close(errors) }
    let pid = try launch(
      spec, lease: lease,
      streams: [
        pipes.input.fileHandleForReading.fileDescriptor,
        pipes.output.fileHandleForWriting.fileDescriptor, errors,
      ])
    let outcome = Result {
      try pipes.input.fileHandleForReading.close()
      try pipes.output.fileHandleForWriting.close()
      try exchange(pipes)
      while ContinuousClock.now < pipes.deadline {
        var status = platform_child_status()
        guard platform_child_observe(pid, true, &status) == 0 else { throw TransportError.failed }
        if status.pid == pid {
          guard status.exited, status.status == 0 else { throw TransportError.failed }
          return
        }
        usleep(10000)
      }
      throw TransportError.failed
    }
    var reaped = false
    let code = terminateGroup(pid, &reaped)
    if reaped {
      try lease.retireMarker()
    } else if code != ECHILD {
      // The unreaped leader reserves the group identity until the final signal.
      delegatedReap = true
      reaperQueue.async {
        defer { lease.release() }
        var status = platform_child_status()
        guard platform_child_observe(pid, true, &status) != ECHILD else { return }
        _ = kill(-pid, SIGKILL)
        if reap(pid) == 0 { try? lease.retireMarker() }
      }
    }
    guard code == 0, reaped else { throw TransportError.failed }
    try outcome.get()
  }
}

private func reap(_ pid: pid_t) -> Int32 {
  var waited: pid_t
  repeat { waited = waitpid(pid, nil, 0) } while waited < 0 && errno == EINTR
  return waited == pid ? 0 : errno
}

package enum TransportError: Error { case failed }

package protocol ProviderStreams {
  func write(_ data: Data) throws
  func closeInput() throws
  func read() throws -> Data?
}

private final class ClientPipes: ProviderStreams {
  let input = Pipe()
  let output = Pipe()
  let deadline: ContinuousClock.Instant

  init(timeout: Duration) { deadline = .now.advanced(by: timeout) }
  func closeInput() throws { try input.fileHandleForWriting.close() }

  func write(_ data: Data) throws {
    let fd = input.fileHandleForWriting.fileDescriptor
    #if os(macOS)
      guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else { throw TransportError.failed }
    #endif
    guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
      data.withUnsafeBytes({ platform_duplex_write(fd, $0.baseAddress, $0.count) }) == data.count
    else { throw TransportError.failed }
  }

  func read() throws -> Data? {
    let fd = output.fileHandleForReading.fileDescriptor
    while ContinuousClock.now < deadline {
      var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      let ready = poll(&descriptor, 1, 100)
      if ready == 0 || (ready < 0 && errno == EINTR) { continue }
      guard ready > 0 else { throw TransportError.failed }
      var buffer = [UInt8](repeating: 0, count: 16384)
      let count = CPlatform.read(fd, &buffer, buffer.count)
      if count < 0 && errno == EINTR { continue }
      guard count >= 0 else { throw TransportError.failed }
      return count == 0 ? nil : Data(buffer.prefix(count))
    }
    throw TransportError.failed
  }
}
