import Foundation
import KagomeCore
import Testing

@testable import KagomeManifest

struct ManifestProfileTests {
  let manifest = """
    version: 1
    defaultAgents: [codex]
    sources: {tools: {path: ./tools}}
    profiles:
      swift:
        when: {path: ["~/dev/**"], not: {remote: ["example.org/**"]}}
        sources: {personal: {path: ./private}}
        components:
          - {kind: skills, source: tools}
          - {kind: plugin, mode: host, name: test, agents: [claude-code], source: personal, path: "."}
    """

  @Test func profileRoundTripAndRole() throws {
    let identity = DocumentIdentity("user")
    for role in [ManifestRole.repository, .producer, .localOverlay] {
      #expect(throws: ManifestFailure.self) {
        try DeclarationDocument(bytes: Array(manifest.utf8), identity: identity, role: role)
      }
    }
    let document = try DeclarationDocument(
      bytes: Array(manifest.utf8), identity: identity, role: .user)
    let user = try ManifestProjection.declaration(of: document, environment: projectionEnvironment)
    let profile = try #require(user.profiles.first)
    let body = try profile.declaration(inheriting: user, environment: projectionEnvironment)
    #expect(body.defaultAgents == [.codex])
    #expect(Set(body.sources.keys) == ["tools", "personal"])
    #expect(profile.when.first?.not?.remote == ["example.org/**"])
    guard case .plugin(.host(let spec)) = body.components.last else {
      Issue.record("missing plugin")
      return
    }
    #expect(spec.claudeScope == .local)
    #expect(document.node(at: "/profiles/0/when/0/not/remote/0") != nil)
    #expect(try !ManifestDump(document: document).encodedJSON().isEmpty)
    let bytes = try #require(
      try DeclarationEditPlan.bytes(
        replacing: Declaration(), with: user, in: nil,
        identity: identity, environment: projectionEnvironment, role: .user))
    let parsed = try DeclarationDocument(bytes: bytes, identity: identity, role: .user)
    #expect(parsed.declaration == document.declaration)
    let changed = try document.preparing([.setDefaultAgents([.claudeCode])])
    #expect(changed.expectedDeclaration.profiles == document.declaration.profiles)
  }

  @Test func editWhenAndRemoveLastDisable() throws {
    let identity = DocumentIdentity("personal")
    let document = try DeclarationDocument(
      bytes: Array(manifest.utf8), identity: identity, role: .user)
    let old = try ManifestProjection.declaration(of: document, environment: projectionEnvironment)
    var next = old
    next.profiles[0].when.append(.init(hasAll: ["Package.swift"]))
    let changed = try #require(
      try DeclarationEditPlan.bytes(
        replacing: old, with: next, in: document.bytes,
        identity: identity, environment: projectionEnvironment, role: .user))
    let parsed = try DeclarationDocument(bytes: changed, identity: identity, role: .user)
    #expect(
      try ManifestProjection.declaration(of: parsed, environment: projectionEnvironment) == next)
    let overlay = Array("version: 1\ndisableProfiles: [swift]\n".utf8)
    let cleared = try #require(
      try DeclarationEditPlan.bytes(
        replacing: Declaration(disableProfiles: ["swift"]), with: Declaration(), in: overlay,
        identity: identity,
        environment: projectionEnvironment, role: .localOverlay))
    #expect(!String(decoding: cleared, as: UTF8.self).contains("disableProfiles"))
  }

  @Test func overlayBindingsDoNotBecomeAuthoredSources() throws {
    let external = SourceDeclaration(
      kind: .local, location: "./tools",
      environment: .init(
        projectDirectory: URL(fileURLWithPath: "/producer"),
        homeDirectory: URL(fileURLWithPath: "/home")))
    let text = """
      version: 1
      disableProfiles: ["*"]
      components: [{kind: skills, source: shared, mode: edit}]
      """
    let sources = ["shared": external]
    let doc = try DeclarationDocument(
      bytes: Array(text.utf8), identity: .init("local"), role: .localOverlay,
      externalSources: sources)
    let overlay = try ManifestProjection.declaration(of: doc, environment: projectionEnvironment)
    #expect(overlay.disableProfiles == ["*"])
    #expect(overlay.sources.isEmpty)
    #expect(
      try overlay.visibleSources(externalSources: sources, environment: projectionEnvironment)
        == sources)
    let shadowed = Declaration(sources: ["shared": .init(kind: .local, location: "./tools")])
    #expect(throws: CoreError.self) {
      try shadowed.validate(environment: projectionEnvironment, externalSources: sources)
    }
    #expect(throws: ManifestFailure.self) {
      try DeclarationDocument(
        bytes: Array(text.utf8), identity: .init("local"), role: .localOverlay)
    }
  }

  @Test(arguments: [
    "exports: []", "exports: []", "packages: {}", "lifecycle: {}", "disableProfiles: []",
    "components: [{kind: plugin, name: test, agents: [claude-code], pluginId: t@m, claudeScope: project}]",
  ])
  func restrictedOverlay(_ field: String) {
    #expect(throws: ManifestFailure.self) {
      try DeclarationDocument(
        bytes: Array(("version: 1\n" + field).utf8), identity: .init("local"), role: .localOverlay)
    }
  }

  @Test(arguments: [
    "{}", "[]", "{path: []}", "{not: {not: {path: [x]}}}", "{has: ['**/x']}", "{hasAll: ['../x']}",
  ])
  func invalidPredicate(_ value: String) {
    let text = "version: 1\nprofiles: {dev: {when: " + value + ", components: []}}"
    #expect(throws: ManifestFailure.self) {
      try DeclarationDocument(bytes: Array(text.utf8), identity: .init("user"), role: .user)
    }
  }
}
