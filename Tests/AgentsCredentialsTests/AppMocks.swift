import Foundation
import Synchronization

@testable import AgentsCredentials

let sentinel = "SENTINEL_SECRET_TOKEN_9F8E7D6C5B4A"
let agyItem = KeychainItem(service: "gemini", account: "antigravity")
let claudeItem = KeychainItem(service: "Claude Code-credentials", account: "tester")
let testClock = FixedClock(Date(timeIntervalSince1970: 1_800_000_000))

func secret(_ value: String) -> SecretBlob { SecretBlob(Data(value.utf8)) }

final class MockKeychainBackend: KeychainBackend {
  struct State {
    var values: [KeychainItem: SecretBlob] = [:]
    var writes: [KeychainItem] = []
    var failures: Set<Int> = []
    var corrupt: Set<Int> = []
    var denied = false
    var revisions: [KeychainItem: Int] = [:]
    var reads: [KeychainItem] = []
    var competingInsert: KeychainItem?
    var replaceAfterWrite: KeychainItem?
  }
  let state = Mutex(State())

  func metadata(_ item: KeychainItem) throws -> CredentialMetadata? {
    try state.withLock {
      if $0.denied { throw AppCredentialError.interaction }
      guard $0.values[item] != nil else { return nil }
      return CredentialMetadata(revision: String($0.revisions[item, default: 0]))
    }
  }

  func read(_ item: KeychainItem) throws -> SecretBlob? {
    try state.withLock {
      $0.reads.append(item)
      if $0.denied { throw NSError(domain: sentinel, code: 1) }
      return $0.values[item]
    }
  }

  func insert(_ value: SecretBlob, into item: KeychainItem) throws {
    try write(value, to: item, exclusive: true)
  }

  func write(_ value: SecretBlob?, to item: KeychainItem) throws {
    try write(value, to: item, exclusive: false)
  }

  private func write(_ value: SecretBlob?, to item: KeychainItem, exclusive: Bool) throws {
    try state.withLock {
      if item == $0.competingInsert {
        $0.values[item] = secret("competing")
        $0.competingInsert = nil
      }
      if exclusive && $0.values[item] != nil { throw AppCredentialError.conflict }
      $0.writes.append(item)
      let n = $0.writes.count
      if $0.failures.contains(n) { throw NSError(domain: sentinel, code: 2) }
      $0.revisions[item, default: 0] += 1
      $0.values[item] = $0.corrupt.contains(n) ? secret(sentinel + "wrong") : value
      if item == $0.replaceAfterWrite {
        $0.replaceAfterWrite = nil
        $0.values[item] = secret("newer")
        $0.revisions[item, default: 0] += 1
      }
    }
  }

  func seed(_ value: String?, _ item: KeychainItem = agyItem) {
    state.withLock {
      $0.values[item] = value.map(secret)
      $0.revisions[item, default: 0] += 1
    }
  }
}

final class MockAppCredentialFileSystem: AppCredentialFileSystem {
  struct State {
    var writes: [URL] = []
    var failures: Set<Int> = []
    var reads: [URL] = []
    var postRenameFailures: Set<Int> = []
  }
  let state = Mutex(State())
  private let disk = LocalAppCredentialFileSystem()

  func metadata(_ url: URL) throws -> CredentialMetadata? { try disk.metadata(url) }
  func exists(_ url: URL) throws -> Bool { try disk.exists(url) }
  func configuration(_ url: URL) throws -> Data? {
    state.withLock { $0.reads.append(url) }
    return try disk.configuration(url)
  }

  func read(_ url: URL) throws -> Data? {
    state.withLock { $0.reads.append(url) }
    return try disk.read(url)
  }

  func insert(_ data: Data, at url: URL) throws {
    try writing(url, exclusive: true) { try disk.insert(data, at: url) }
  }

  func replace(_ data: Data?, at url: URL) throws {
    try writing(url) { try disk.replace(data, at: url) }
  }

  private func writing(_ url: URL, exclusive: Bool = false, _ body: () throws -> Void) throws {
    let failAfterRename = try state.withLock {
      $0.writes.append(url)
      if $0.failures.contains($0.writes.count) { throw NSError(domain: sentinel, code: 3) }
      return $0.postRenameFailures.contains($0.writes.count)
    }
    try body()
    if failAfterRename {
      if exclusive { throw AtomicFileStore.ExclusiveInsertSyncFailure() }
      throw NSError(domain: sentinel, code: 4)
    }
  }
}

final class MockDesktopController: DesktopController {
  struct State {
    var activity = DesktopActivity()
    var quitError: AppCredentialError?
    var failRelaunch = false
    var events: [String] = []
  }
  let state = Mutex(State())
  func inspect(_ provider: ProviderID) -> DesktopActivity {
    state.withLock {
      $0.events.append("inspect")
      return $0.activity
    }
  }
  func quit(_ provider: ProviderID, pid: pid_t) throws -> URL {
    try state.withLock {
      $0.events.append("quit")
      if let error = $0.quitError { throw error }
      $0.activity = DesktopActivity()
      return URL(fileURLWithPath: "/Test.app", isDirectory: true)
    }
  }
  func relaunch(_ url: URL) throws {
    try state.withLock {
      $0.events.append("relaunch")
      if $0.failRelaunch { throw AppCredentialError.appliedRelaunchFailed }
    }
  }
}

struct AppMocks: Sendable {
  let keychain = MockKeychainBackend()
  let apps = MockDesktopController()
  let files = MockAppCredentialFileSystem()

  func operations(_ root: URL, codexHome: String? = nil) -> AppCredentialOperations {
    let host = AppCredentials(
      paths: AppPaths(home: root, username: "tester", codexHomeOverride: codexHome), files: files,
      keychain: keychain)
    return AppCredentialOperations(
      store: AppCredentialStore(host: host), apps: apps, clock: testClock)
  }

}
