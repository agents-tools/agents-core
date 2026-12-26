import Foundation

#if os(macOS)
  import AppKit
  import CPlatform
  import Synchronization
  import System
#endif

extension ProviderID {
  var bundleID: String {
    switch self {
    case .agy: "com.google.antigravity"
    case .codex: "com.openai.codex"
    case .claude: "com.anthropic.claudefordesktop"
    }
  }
}

struct DesktopActivity {
  var desktop: pid_t?
  var helpers = false
  var independent = false
}

protocol DesktopController: Sendable {
  func inspect(_ provider: ProviderID) throws -> DesktopActivity
  func quit(_ provider: ProviderID, pid: pid_t) throws -> URL
  func relaunch(_ url: URL) throws
}

extension DesktopController {
  func quiesce(_ provider: ProviderID, reload: Bool) throws -> URL? {
    let activity = try inspect(provider)
    guard !activity.independent else { throw AppCredentialError.busy }
    guard let pid = activity.desktop else {
      guard !activity.helpers else { throw AppCredentialError.busy }
      return nil
    }
    guard reload else { throw AppCredentialError.running }
    return try quit(provider, pid: pid)
  }
}

#if os(macOS)
  struct DesktopProcess {
    let pid: pid_t
    let parent: pid_t
    let executable: String
    var appServer = false
    var nodeProvider: ProviderID?

    // Node options with a required operand (including aliases). Optional inspector
    // addresses use an inline '=' and never consume the next argument.
    private static let nodeValueOptions: Set<String> = [
      "--allow-fs-read", "--allow-fs-write", "--build-sea", "--build-snapshot-config",
      "--conditions", "--cpu-prof-dir", "--cpu-prof-interval", "--cpu-prof-name", "--debug-port",
      "--diagnostic-dir", "--disable-proto", "--disable-warning", "--dns-result-order",
      "--env-file", "--env-file-if-exists", "--experimental-config-file",
      "--experimental-default-type", "--experimental-loader", "--experimental-policy",
      "--experimental-sea-config", "--experimental-test-isolation", "--heap-prof-dir",
      "--heap-prof-interval", "--heap-prof-name", "--heapsnapshot-near-heap-limit",
      "--heapsnapshot-signal", "--icu-data-dir", "--import", "--input-type", "--inspect-port",
      "--inspect-publish-uid", "--loader", "--localstorage-file", "--max-http-header-size",
      "--max-old-space-size-percentage", "--network-family-autoselection-attempt-timeout",
      "--openssl-config", "--policy-integrity", "--redirect-warnings", "--report-dir",
      "--report-directory", "--report-filename", "--report-signal", "--require", "--secure-heap",
      "--secure-heap-min", "--security-revert", "--snapshot-blob", "--sqlite-session",
      "--test-concurrency", "--test-coverage-branches", "--test-coverage-exclude",
      "--test-coverage-functions", "--test-coverage-include", "--test-coverage-lines",
      "--test-global-setup", "--test-isolation", "--test-name-pattern", "--test-reporter",
      "--test-reporter-destination", "--test-rerun-failures", "--test-shard", "--test-skip-pattern",
      "--test-timeout", "--title", "--tls-cipher-list", "--tls-keylog", "--trace-event-categories",
      "--trace-event-file-pattern", "--trace-require-module", "--unhandled-rejections",
      "--use-largepages", "--v8-pool-size", "--watch-kill-signal", "--watch-path", "-C", "-r",
    ]

    static func nodeScript(_ arguments: [String]) -> String? {
      var args = arguments.makeIterator()
      while let argument = args.next() {
        if argument == "--" { return args.next() }
        guard argument.hasPrefix("-") else { return argument }
        let option = argument.prefix { $0 != "=" }.replacingOccurrences(of: "_", with: "-")
        switch option {
        case "-", "-e", "--eval", "-p", "--print", "-pe", "-ep", "-c", "--check", "--run":
          return nil
        default:
          if !argument.contains("="), nodeValueOptions.contains(option) {
            _ = args.next()
          }
        }
      }
      return nil
    }

    static func scriptProvider(_ script: String, cwd: String?) -> ProviderID? {
      let path = script.hasPrefix("/") ? script : (cwd ?? "") + "/" + script
      let normalized = FilePath(path).lexicallyNormalized()
      guard let file = normalized.lastComponent?.string else { return nil }
      for provider in ProviderID.allCases {
        if ["", ".js", ".cjs", ".mjs"].contains(where: { file == provider.rawValue + $0 }) {
          return provider
        }
      }
      guard ["cli.js", "cli.mjs", "cli.cjs", "index.js", "index.mjs", "index.cjs"].contains(file)
      else { return nil }
      // A package can itself have node_modules containing unrelated entry points.
      let package = normalized.string.components(separatedBy: "/node_modules/").last ?? ""
      let location = "/" + package
      if location.contains("/@anthropic-ai/claude-code/") { return .claude }
      if location.contains("/@openai/codex/") { return .codex }
      if location.contains("/@google/antigravity-cli/")
        || location.contains("/@google/antigravity/")
      {
        return .agy
      }
      return nil
    }

    static func activity(
      _ provider: ProviderID, desktop: pid_t?, bundle: URL?, processes: [DesktopProcess]
    ) -> DesktopActivity {
      var activity = DesktopActivity(desktop: desktop)
      var owned = Set([desktop].compactMap { $0 })
      var count: Int
      repeat {
        count = owned.count
        for process in processes where owned.contains(process.parent) { owned.insert(process.pid) }
      } while owned.count > count
      for process in processes where process.pid != desktop {
        let name = (process.executable as NSString).lastPathComponent.lowercased()
        let native =
          process.nodeProvider == provider || name == provider.rawValue
          || name.hasPrefix(provider.rawValue + "-")
          || (provider == .claude && process.executable.contains("/claude/versions/"))
          || (provider == .claude && process.executable.contains("/@anthropic-ai/claude-code/"))
          || (provider == .codex && process.executable.contains("/@openai/codex/"))
        let bundled = bundle.map { process.executable.hasPrefix($0.path + "/Contents/") } ?? false
        let helper = owned.contains(process.pid) && (bundled || process.appServer)
        if native && !helper { activity.independent = true }
        if bundled || (native && helper) { activity.helpers = true }
      }
      return activity
    }
  }

  struct MacDesktopController: DesktopController {
    private func onMain<T: Sendable>(_ body: @MainActor () throws -> T) rethrows -> T {
      if Thread.isMainThread { return try MainActor.assumeIsolated { try body() } }
      return try DispatchQueue.main.sync { try body() }
    }

    func inspect(_ provider: ProviderID) throws -> DesktopActivity {
      let (desktop, bundle) = try onMain {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: provider.bundleID)
        guard apps.count <= 1 else { throw AppCredentialError.busy }
        return (
          apps.first?.processIdentifier,
          apps.first?.bundleURL
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: provider.bundleID)
        )
      }
      return try DesktopProcess.activity(
        provider, desktop: desktop, bundle: bundle,
        processes: processes(provider, desktop: desktop))
    }

    private func workingDirectory(_ pid: pid_t) -> String? {
      var info = proc_vnodepathinfo()
      let size = Int32(MemoryLayout.size(ofValue: info))
      guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
      return withUnsafeBytes(of: info.pvi_cdir.vip_path) {
        String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
      }
    }

    private func arguments(_ pid: pid_t) throws -> [String] {
      var query = [CTL_KERN, KERN_PROCARGS2, pid]
      var size = Int(ARG_MAX)
      var bytes = [UInt8](repeating: 0, count: size)
      guard sysctl(&query, 3, &bytes, &size, nil, 0) == 0 else {
        if errno == ESRCH { return [] }
        throw AppCredentialError.busy
      }
      // KERN_PROCARGS2 includes the environment after argv. Stop at argc.
      guard size > MemoryLayout<Int32>.size else { throw AppCredentialError.busy }
      let argc = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
      guard argc > 1 else { return [] }
      let block = bytes[MemoryLayout<Int32>.size..<size]
      var args = block.drop(while: { $0 != 0 }).drop(while: { $0 == 0 })
      var result: [String] = []
      for index in 0..<argc {
        guard let end = args.firstIndex(of: 0) else { throw AppCredentialError.busy }
        if index > 0 { result.append(String(decoding: args[..<end], as: UTF8.self)) }
        args = args[(end + 1)...]
      }
      return result
    }

    private func processes(_ provider: ProviderID, desktop: pid_t?) throws -> [DesktopProcess] {
      var query = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(getuid())]
      var size = 0
      guard sysctl(&query, 4, nil, &size, nil, 0) == 0 else { throw AppCredentialError.busy }
      let stride = MemoryLayout<kinfo_proc>.stride
      var entries = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 32)
      size = entries.count * stride
      guard sysctl(&query, 4, &entries, &size, nil, 0) == 0 else { throw AppCredentialError.busy }
      return try entries.prefix(size / stride).compactMap { entry in
        let pid = entry.kp_proc.p_pid
        guard pid != getpid(), pid != desktop else { return nil }
        var path = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &path, UInt32(path.count))
        let executable: String
        if length > 0 {
          executable = String(
            decoding: path.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        } else {
          executable = withUnsafeBytes(of: entry.kp_proc.p_comm) {
            String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
          }
        }
        let name = (executable as NSString).lastPathComponent
        var process = DesktopProcess(
          pid: pid, parent: entry.kp_eproc.e_ppid, executable: executable)
        if name == "node", let script = try DesktopProcess.nodeScript(arguments(pid)) {
          process.nodeProvider = DesktopProcess.scriptProvider(
            script, cwd: script.hasPrefix("/") ? nil : workingDirectory(pid))
        }
        if provider == .codex, name == "codex" {
          process.appServer = try arguments(pid).first == "app-server"
        }
        return process
      }
    }

    func quit(_ provider: ProviderID, pid: pid_t) throws -> URL {
      let url = try onMain {
        guard let app = NSRunningApplication(processIdentifier: pid),
          app.bundleIdentifier == provider.bundleID,
          let url = app.bundleURL, app.terminate()
        else { throw AppCredentialError.running }
        return url
      }
      let deadline = ContinuousClock.now + .seconds(15)
      while ContinuousClock.now < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        let remaining = try inspect(provider)
        if remaining.desktop == nil && !remaining.helpers && !remaining.independent { return url }
      }
      throw AppCredentialError.timeout
    }

    func relaunch(_ url: URL) throws {
      let result = Mutex<Bool?>(nil)
      onMain {
        NSWorkspace.shared.openApplication(at: url, configuration: .init()) { app, error in
          result.withLock { $0 = app != nil && error == nil }
        }
      }
      let deadline = ContinuousClock.now + .seconds(15)
      while ContinuousClock.now < deadline {
        if let success = result.withLock({ $0 }) {
          guard success else { throw AppCredentialError.appliedRelaunchFailed }
          return
        }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
      }
      throw AppCredentialError.appliedRelaunchFailed
    }
  }

#endif
