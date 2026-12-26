import Foundation
import KagomeCore
import KagomeUpdates
import StateTestSupport
import Testing

private final class MCPFacadeBundle: NSObject {}

func runMCPFixture(
  _ snapshot: MCPConnectionSnapshot, environment: RuntimeEnvironment,
  bindings: any RuntimeBindingProvider, options: MCPConnectionTestOptions = .fixture
) async -> MCPConnectionTestResult {
  let task = Task(priority: .high) {
    await MCPConnectionOperations.test(
      snapshot, options: options, environment: environment, bindings: bindings)
  }
  return await withTaskCancellationHandler {
    await task.value
  } onCancel: {
    task.cancel()
  }
}

extension MCPConnectionTestOptions {
  fileprivate static var fixture: Self {
    var options = Self()
    options.totalTimeout = 30
    options.requestTimeout = 12
    return options
  }
}

/// Only the call list mutates, under lock; values are immutable fixture input.
final class MCPBindingSpy: RuntimeBindingProvider, @unchecked Sendable {
  private let lock = NSLock()
  private var names: [String] = []
  let values: [String: Data]
  let onRequest: @Sendable () -> Void
  init(_ values: [String: Data] = [:], onRequest: @escaping @Sendable () -> Void = {}) {
    self.values = values
    self.onRequest = onRequest
  }
  var calls: [String] { lock.withLock { names } }
  func value(for binding: String, environment: RuntimeEnvironment) throws -> Data {
    lock.withLock { names.append(binding) }
    onRequest()
    guard let value = values[binding] else { throw MCPConnectionPreparationError.invalidSelection }
    return value
  }
}

private struct MCPRemovingDirectoryProvider: RuntimeBindingProvider {
  let directory: URL
  func value(for binding: String, environment: RuntimeEnvironment) throws -> Data {
    try FileManager.default.removeItem(at: directory)
    return Data("unused-after-path-removal".utf8)
  }
}

final class MCPFacadeFixture {
  let root: URL
  let observation: URL
  let environment: RuntimeEnvironment
  static var executable: URL {
    var directory = Bundle(for: MCPFacadeBundle.self).bundleURL
    for _ in 0..<8 {
      let candidate = directory.appendingPathComponent("MCPTestProcess")
      if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
      directory.deleteLastPathComponent()
    }
    return directory.appendingPathComponent("MCPTestProcess")
  }
  init() throws {
    root = try FixtureDirectory.path(prefix: "mcp-facade-")
    observation = root.appendingPathComponent("observed")
    environment = RuntimeEnvironment(
      projectDirectory: root, homeDirectory: root.appendingPathComponent("home"),
      environment: [
        "PATH": Self.executable.deletingLastPathComponent().path + ":/usr/bin:/bin",
        "SELECTED_ENV": "environment-canary",
      ])
    try FileManager.default.createDirectory(at: observation, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
      at: root.appendingPathComponent(".agents"), withIntermediateDirectories: true)
    try Data("untouched declaration".utf8).write(
      to: root.appendingPathComponent("facet.yaml"))
    try Data("untouched ledger".utf8).write(
      to: root.appendingPathComponent("facet.lock"))
  }
  func snapshot(
    _ mode: String = "normal", selection: String = "source-a/same-name",
    values: [String: RuntimeBinding] = [:]
  ) throws -> MCPConnectionSnapshot {
    try MCPConnectionOperations.snapshot(
      selectionID: selection,
      transport: .stdio(
        .init(
          executable: "MCPTestProcess", arguments: [mode, observation.path], environment: values)),
      workingDirectory: .live(root))
  }
  func text(_ path: String) -> String? {
    try? String(contentsOf: observation.appendingPathComponent(path), encoding: .utf8)
  }
  func waitFor(_ marker: String) async -> Bool {
    let url = observation.appendingPathComponent(marker)
    return await ProcessWait.readiness {
      (try? String(contentsOf: url, encoding: .utf8)) != nil
    }
  }
  func unchanged() throws {
    #expect(
      try String(contentsOf: root.appendingPathComponent("facet.yaml"), encoding: .utf8)
        == "untouched declaration")
    #expect(
      try String(contentsOf: root.appendingPathComponent("facet.lock"), encoding: .utf8)
        == "untouched ledger")
  }
  deinit { try? FileManager.default.removeItem(at: root) }
}

@Suite(.functionalFileSystem) struct MCPConnectionOperationsTests {
  @Test func describeIsPureAndExactSelectionUsesOnlyNecessaryBindings() async throws {
    let fixture = try MCPFacadeFixture()
    let spy = MCPBindingSpy([
      "wanted": Data("provider-canary".utf8), "controlled": Data("control-\ncanary".utf8),
    ])
    let selected = try fixture.snapshot(
      "facade",
      values: [
        "FACADE_SECRET": .secret("wanted"), "SECOND_SECRET": .secret("wanted"),
        "FACADE_LITERAL": .literal("literal-canary"), "FACADE_ENV": .environment("SELECTED_ENV"),
        "FACADE_CONTROLLED": .secret("controlled"),
      ])
    let other = try fixture.snapshot(
      "wrong-version", selection: "source-b/same-name", values: ["UNUSED": .secret("unused")])
    let before = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).sorted()
    let description = MCPConnectionOperations.describe(selected)
    #expect(description.snapshotID == selected.id && selected.id != other.id)
    #expect(description.startsOwnedProcess)
    #expect(description.requiredBindings == ["controlled", "wanted"])
    #expect(description.environmentBindings == ["SELECTED_ENV"])
    #expect(spy.calls.isEmpty && fixture.text("pid") == nil)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).sorted() == before)
    #expect(Mirror(reflecting: selected).children.isEmpty)
    #expect(!String(reflecting: selected).contains("literal-canary"))
    let result = await runMCPFixture(
      selected, environment: fixture.environment, bindings: spy)
    #expect(result.snapshotID == selected.id)
    #expect(result.outcome == .discovered && result.issue == nil)
    #expect(result.cleanupComplete && result.startedAt <= result.finishedAt)
    #expect(result.elapsed >= 0 && result.transport == .stdio)
    #expect(result.tools.map(\.name) == ["first", "second"])
    #expect(spy.calls == ["controlled", "wanted"])
    let encoded = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
    for secret in [
      "provider-canary", "control-canary", "literal-canary", "environment-canary",
      fixture.root.path,
    ] {
      #expect(!encoded.contains(secret))
    }
    let controls = CharacterSet.controlCharacters
    for tool in result.tools {
      let text = try #require(tool.description)
      #expect(text.contains("[redacted]"))
      #expect(!text.unicodeScalars.contains { controls.contains($0) })
    }
    let pid = try #require(Int32(fixture.text("pid") ?? ""))
    #expect(kill(pid, 0) == -1 && errno == ESRCH)
    try fixture.unchanged()
  }

  @Test func confirmationShowsFixedCommandAndSafeEndpointWithoutEffects() throws {
    let fixture = try MCPFacadeFixture()
    let live = try MCPConnectionResource.live(fixture.root)
    let snapshot = try MCPConnectionOperations.snapshot(
      selectionID: "description-only",
      transport: .stdio(
        .init(
          executable: "safe-command", arguments: ["--mode", "read-only", "literal-\ncanary", "é"],
          environment: ["TOKEN": .literal("literal-canary"), "SECRET": .secret("named-secret")])),
      workingDirectory: live)
    let before = try FileHash.folderHash(fixture.root)
    let description = MCPConnectionOperations.describe(snapshot)
    #expect(description.executable == "safe-command")
    #expect(description.arguments == ["--mode", "read-only", "[redacted]", "é"])
    #expect(description.workingDirectory == fixture.root.path)
    #expect(!description.workingDirectoryIsCaptured && !description.executableIsCaptured)
    #expect(description.endpoint == nil && description.startsOwnedProcess)
    #expect(description.requiredBindings == ["named-secret"])
    #expect(description.readDependencies == snapshot.readDependencies)
    #expect(snapshot.readDependencies.contains { $0.url.path == fixture.root.path })
    #expect(snapshot.readDependencies.allSatisfy { if case .entry = $0 { true } else { false } })
    let encoded = try JSONEncoder().encode(description)
    #expect(try JSONDecoder().decode(MCPConnectionDescription.self, from: encoded) == description)
    let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    #expect(object["readLocations"] == nil)
    let dependencies = try #require(object["readDependencies"] as? [[String: [String: String]]])
    #expect(
      dependencies == description.readDependencies.map { ["entry": ["_0": $0.url.absoluteString]] })
    #expect(try FileHash.folderHash(fixture.root) == before && fixture.text("pid") == nil)
    for transport: MCPTransportDeclaration in [
      .sse(
        url: "http://127.0.0.1:1/private-path?token=query-canary",
        headers: [
          "Authorization": .literal("header-canary"), "X-Secret": .secret("remote-secret"),
        ]),
      .streamableHTTP(url: "http://127.0.0.1:1/private-path?token=query-canary", headers: [:]),
    ] {
      // Projection only. No test() call is admitted for these endpoint values.
      let remote = try MCPConnectionOperations.snapshot(selectionID: "remote", transport: transport)
      let info = MCPConnectionOperations.describe(remote)
      #expect(info.endpoint == "http://127.0.0.1:1/[redacted]")
      #expect(!info.startsOwnedProcess && info.executable == nil && info.arguments == nil)
      #expect(info.workingDirectory == nil && info.readDependencies.isEmpty)
      let text = String(decoding: try JSONEncoder().encode(info), as: UTF8.self)
      for hidden in ["private-path", "query-canary", "header-canary"] {
        #expect(!text.contains(hidden))
      }
    }
    let credentialInOrigin = try MCPConnectionOperations.snapshot(
      selectionID: "header-redaction-only",
      transport: .sse(
        url: "http://127.0.0.1:1/mcp",
        headers: [
          "Authorization": .literal("Bearer 127.0.0.1")
        ]))
    #expect(
      MCPConnectionOperations.describe(credentialInOrigin).endpoint
        == "http://[redacted]:1/[redacted]")
    let long = try MCPConnectionOperations.snapshot(
      selectionID: "bounded",
      transport: .stdio(
        .init(
          executable: "safe-command", arguments: ["a" + String(repeating: "é", count: 20_000)])),
      workingDirectory: live)
    let projected = try #require(MCPConnectionOperations.describe(long).arguments?.first)
    #expect(projected.utf8.count == 4095 && projected.hasPrefix("a"))
    #expect(String(data: Data(projected.utf8), encoding: .utf8) != nil)
    #expect(fixture.text("pid") == nil)
    try FileManager.default.removeItem(at: fixture.root)
    #expect(MCPConnectionOperations.describe(snapshot) == description)
  }

  @Test func confirmationIdentifiesSelectedExecutableResourceInsteadOfDeclaration() throws {
    let fixture = try MCPFacadeFixture()
    let file = fixture.root.appendingPathComponent("selected-executable")
    try Data("description-only resource".utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    let cwd = try MCPConnectionResource.live(fixture.root)
    let declared = "/declared/different-executable"
    let live = try MCPConnectionOperations.snapshot(
      selectionID: "live-resource",
      transport: .stdio(.init(executable: declared, arguments: ["fixed-argument"])),
      workingDirectory: cwd, executable: .live(file))
    let captured = try MCPConnectionOperations.snapshot(
      selectionID: "captured-resource",
      transport: .stdio(.init(executable: declared)), workingDirectory: cwd,
      executable: .capture(
        sourceRoot: fixture.root, path: "selected-executable",
        expectedHash: "sha256:" + FileHash.sha256Hex(file: file),
        expectedExecutableFiles: [".": true]))
    let before = try FileHash.folderHash(fixture.root)
    let liveDescription = MCPConnectionOperations.describe(live)
    #expect(liveDescription.executable == file.path && !liveDescription.executableIsCaptured)
    #expect(liveDescription.arguments == ["fixed-argument"])
    #expect(liveDescription.readDependencies.contains { $0.url.path == file.path })
    let capturedDescription = MCPConnectionOperations.describe(captured)
    #expect(capturedDescription.executable == "selected-executable")
    #expect(capturedDescription.executableIsCaptured)
    #expect(!capturedDescription.readDependencies.contains { $0.url.path == file.path })
    let path = try MCPConnectionOperations.snapshot(
      selectionID: "path-command", transport: .stdio(.init(executable: "path-command")),
      workingDirectory: cwd)
    #expect(MCPConnectionOperations.describe(path).executable == "path-command")
    #expect(try FileHash.folderHash(fixture.root) == before && fixture.text("pid") == nil)
    try FileManager.default.removeItem(at: file)
    #expect(MCPConnectionOperations.describe(live) == liveDescription)
    #expect(MCPConnectionOperations.describe(captured) == capturedDescription)
  }

  @Test func invalidOptionsAndUnavailableEnvironmentDoNotConsultProvider() async throws {
    let fixture = try MCPFacadeFixture()
    let spy = MCPBindingSpy()
    let snapshot = try fixture.snapshot(values: ["TOKEN": .secret("unused")])
    var options = MCPConnectionTestOptions()
    options.totalTimeout = .infinity
    let invalid = await runMCPFixture(
      snapshot, environment: fixture.environment, bindings: spy, options: options)
    #expect(invalid.issue == .invalidInput && invalid.cleanupComplete)
    let missing = try fixture.snapshot(values: [
      "TOKEN": .secret("unused"), "MISSING": .environment("MISSING"),
    ])
    let unavailable = await runMCPFixture(
      missing, environment: fixture.environment, bindings: spy, options: .init())
    #expect(unavailable.issue == .bindingUnavailable && unavailable.cleanupComplete)
    #expect(spy.calls.isEmpty && fixture.text("pid") == nil)
    let cancelled = Task(priority: .high) { [environment = fixture.environment] in
      withUnsafeCurrentTask { $0?.cancel() }
      return await MCPConnectionOperations.test(
        snapshot, environment: environment, bindings: spy)
    }
    #expect(await cancelled.value.issue == .cancelled)
    #expect(spy.calls.isEmpty)
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let slow = MCPBindingSpy(["unused": Data("deadline-canary".utf8)]) {
      entered.signal()
      _ = release.wait(timeout: .now() + .seconds(3))
    }
    options.totalTimeout = 0.3
    let runner = Task(priority: .high) { [options, environment = fixture.environment] in
      await MCPConnectionOperations.test(
        snapshot, options: options, environment: environment, bindings: slow)
    }
    let acknowledged = await Task(priority: .high) {
      let acknowledged = await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          continuation.resume(returning: entered.wait(timeout: .now() + .seconds(2)) == .success)
        }
      }
      if acknowledged { try? await Task.sleep(for: .milliseconds(350)) }
      release.signal()
      return acknowledged
    }.value
    let expired = await runner.value
    #expect(acknowledged, "The provider never reached the pending call")
    #expect(expired.issue == .timeout && expired.cleanupComplete)
    #expect(slow.calls == ["unused"] && fixture.text("pid") == nil)
    try fixture.unchanged()
  }

  @Test func invalidHeaderBindingsFailBeforeNetworkWithoutLeakingValues() async throws {
    let fixture = try MCPFacadeFixture()
    let snapshot = try MCPConnectionOperations.snapshot(
      selectionID: "fixed-remote",
      transport: .streamableHTTP(
        url: "http://127.0.0.1:1/mcp", headers: ["Authorization": .secret("token")]))
    let spy = MCPBindingSpy(["token": Data("credential-canary\r\nInjected: value".utf8)])
    let result = await runMCPFixture(
      snapshot, environment: fixture.environment, bindings: spy, options: .init())
    #expect(result.issue == .invalidBinding && result.cleanupComplete)
    #expect(spy.calls == ["token"])
    #expect(
      !String(decoding: try JSONEncoder().encode(result), as: UTF8.self).contains(
        "credential-canary"))
    #expect(throws: MCPConnectionPreparationError.invalidConfiguration) {
      try MCPConnectionOperations.snapshot(
        selectionID: "invalid",
        transport: .sse(url: "http://127.0.0.1/mcp", headers: ["bad\nkey": .secret("unused")]))
    }
    for headers: [String: RuntimeBinding] in [
      ["MCP-Session-ID": .secret("unused")],
      ["Authorization": .secret("one"), "authorization": .secret("two")],
      ["Authorization": .secret("")],
    ] {
      #expect(throws: MCPConnectionPreparationError.invalidConfiguration) {
        try MCPConnectionOperations.snapshot(
          selectionID: "invalid", transport: .sse(url: "http://127.0.0.1/mcp", headers: headers))
      }
    }
    try fixture.unchanged()
  }

  @Test func capturedBorrowedResourcesSurviveCancellationUntilOwnedCleanup() async throws {
    try await Task(priority: .high) {
      try await Self.checkBorrowedResourcesDuringCancellation()
    }.value
  }

  private static func checkBorrowedResourcesDuringCancellation() async throws {
    let fixture = try MCPFacadeFixture()
    let borrowed = fixture.root.appendingPathComponent("borrowed")
    try FileManager.default.createDirectory(at: borrowed, withIntermediateDirectories: false)
    let tool = borrowed.appendingPathComponent("tool")
    try FileManager.default.copyItem(at: MCPFacadeFixture.executable, to: tool)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    let content = borrowed.appendingPathComponent("content")
    try FileManager.default.createDirectory(at: content, withIntermediateDirectories: false)
    try Data("required-support".utf8).write(to: content.appendingPathComponent("support"))
    let directoryLink = borrowed.appendingPathComponent("cwd")
    try FileManager.default.createSymbolicLink(
      atPath: directoryLink.path, withDestinationPath: "content")
    let executable = try MCPConnectionResource.capture(
      sourceRoot: borrowed, path: "tool",
      expectedHash: "sha256:" + FileHash.sha256Hex(file: tool), expectedExecutableFiles: [".": true]
    )
    let cwd = try MCPConnectionResource.capture(
      sourceRoot: borrowed, path: "cwd",
      expectedHash: "sha256:" + FileHash.folderHash(directoryLink),
      expectedExecutableFiles: FileHash.executableFlags(directoryLink))
    let snapshot = try MCPConnectionOperations.snapshot(
      selectionID: "fixed-source/entry",
      transport: .stdio(
        .init(executable: "./tool", arguments: ["stubborn", fixture.observation.path])),
      workingDirectory: cwd, executable: executable)
    try FileManager.default.removeItem(at: borrowed)
    let spy = MCPBindingSpy()
    let task = Task(priority: .high) { [environment = fixture.environment] in
      await runMCPFixture(snapshot, environment: environment, bindings: spy)
    }
    let ready = await fixture.waitFor("stubborn-ready")
    #expect(ready)
    let records = (fixture.text("wire.jsonl") ?? "").split(separator: "\n").compactMap {
      (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
    }
    let staged = records.first?["cwd"] as? String
    if let staged {
      #expect(FileManager.default.fileExists(atPath: staged + "/support"))
      #expect(!staged.hasPrefix(borrowed.path))
    } else {
      Issue.record("Missing owned resource working directory")
    }
    task.cancel()
    let result = await task.value
    #expect(result.issue == .cancelled && result.cleanupComplete)
    #expect(result.outcome == .incomplete)
    if let staged { #expect(!FileManager.default.fileExists(atPath: staged)) }
    let pid = try #require(Int32(fixture.text("pid") ?? ""))
    #expect(kill(pid, 0) == -1 && errno == ESRCH)
    #expect(spy.calls.isEmpty)
    try fixture.unchanged()
  }

  @Test func liveAliasChildrenStayLiveAndRetargetingRefusesBeforeBinding() async throws {
    let fixture = try MCPFacadeFixture()
    let logical = fixture.root.appendingPathComponent("live-alias")
    let first = fixture.root.appendingPathComponent("physical-first").resolvingSymlinksInPath()
    let second = fixture.root.appendingPathComponent("physical-second").resolvingSymlinksInPath()
    for directory in [first, second] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }
    try FileManager.default.createSymbolicLink(at: logical, withDestinationURL: first)
    let marker = first.appendingPathComponent("live-marker")
    try Data("before".utf8).write(to: marker)
    let snapshot = try MCPConnectionOperations.snapshot(
      selectionID: "live-alias",
      transport: .stdio(
        .init(
          executable: "MCPTestProcess",
          arguments: ["normal", fixture.observation.path],
          environment: ["TOKEN": .secret("wanted")])), workingDirectory: .live(logical))
    #expect(Set(snapshot.readDependencies.map { $0.url.path }) == Set([logical.path, first.path]))
    #expect(snapshot.readDependencies.allSatisfy { if case .entry = $0 { true } else { false } })
    try Data("after".utf8).write(to: marker)
    let spy = MCPBindingSpy(["wanted": Data("value".utf8)])
    let live = await runMCPFixture(
      snapshot, environment: fixture.environment, bindings: spy)
    #expect(live.outcome == .discovered && live.cleanupComplete && spy.calls == ["wanted"])
    let wire = try String(
      contentsOf: fixture.observation.appendingPathComponent("wire.jsonl"), encoding: .utf8)
    let startup = try #require(wire.split(separator: "\n").first)
    let record = try #require(
      JSONSerialization.jsonObject(with: Data(startup.utf8)) as? [String: Any])
    #expect(record["liveMarker"] as? String == "after")
    try FileManager.default.removeItem(at: logical)
    try FileManager.default.createSymbolicLink(at: logical, withDestinationURL: second)
    let forbidden = MCPBindingSpy(["wanted": Data("unused".utf8)])
    let stale = await runMCPFixture(
      snapshot, environment: fixture.environment, bindings: forbidden, options: .init())
    #expect(stale.issue == .resourceChanged && stale.cleanupComplete && forbidden.calls.isEmpty)
    try fixture.unchanged()
  }

  @Test func replacedLiveDirectoryRequiresNewSnapshotBeforeBinding() async throws {
    let fixture = try MCPFacadeFixture()
    let live = fixture.root.appendingPathComponent("live")
    try FileManager.default.createDirectory(at: live, withIntermediateDirectories: false)
    let snapshot = try MCPConnectionOperations.snapshot(
      selectionID: "live-entry",
      transport: .stdio(
        .init(
          executable: "MCPTestProcess", arguments: ["normal", fixture.observation.path],
          environment: ["TOKEN": .secret("unused")])), workingDirectory: .live(live))
    try FileManager.default.moveItem(at: live, to: fixture.root.appendingPathComponent("old-live"))
    try FileManager.default.createDirectory(at: live, withIntermediateDirectories: false)
    let spy = MCPBindingSpy()
    let result = await runMCPFixture(
      snapshot, environment: fixture.environment, bindings: spy, options: .init())
    #expect(result.issue == .resourceChanged && result.cleanupComplete)
    #expect(spy.calls.isEmpty && fixture.text("pid") == nil)
    let selected = try MCPConnectionOperations.snapshot(
      selectionID: "live-entry",
      transport: .stdio(
        .init(executable: "MCPTestProcess", environment: ["TOKEN": .secret("remove-directory")])),
      workingDirectory: .live(live))
    let removedDuringBinding = await runMCPFixture(
      selected, environment: fixture.environment,
      bindings: MCPRemovingDirectoryProvider(directory: live), options: .init())
    #expect(removedDuringBinding.issue == .resourceChanged && removedDuringBinding.cleanupComplete)
    #expect(!FileManager.default.fileExists(atPath: live.path) && fixture.text("pid") == nil)
    try fixture.unchanged()
  }
}
