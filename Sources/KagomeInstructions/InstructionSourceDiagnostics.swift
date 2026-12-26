import Foundation
import KagomeCore

enum InstructionSourceDiagnostics {
  struct RevisionKey: Hashable {
    let identity: String
    let sourceKind: SourceKind
    let location: Data
    let requirementKind: String?
    let value: String?
    let upperBound: String?

    init(identity: String, source: SourceDeclaration) {
      let requirement = source.requirement?.canonical
      self.identity = identity
      sourceKind = source.kind
      location = Data(source.location.utf8)
      requirementKind = requirement?.kind
      value = requirement?.value
      upperBound = requirement?.upperBound
    }
  }

  static func inspect(
    store: StateStore, declaration: Declaration, ledger: ResolvedLedger, roots: [String: URL],
    sourcePolicy: EffectiveSourcePolicy, bundledSources: Set<String>
  ) -> [InstructionDiagnostic] {
    let cache = SourceCache(store: store, sourcePolicy: sourcePolicy)
    var diagnostics: [InstructionDiagnostic] = []
    var revisions: [RevisionKey: Result<SourceRevision, any Error>] = [:]
    var dirtyPaths: [URL: Set<String>] = [:]
    for (id, source) in ledger.sources.sorted(by: { $0.key < $1.key })
    where source.container == nil
      && (SourceCache.isObjectID(source.revision) || source.archive != nil)
    {
      var identity = id
      var root: URL?
      do {
        identity = try ledger.sourceIdentity(id, roots: roots)
        guard !bundledSources.contains(identity) else { continue }
        root = try source.location?.resolve(roots: roots)
        func belongs(_ source: String) -> Bool {
          var source = source
          while let parent = ledger.sources[source]?.container { source = parent }
          return source == id
        }
        let components = ledger.components.values.filter { component in
          component.kind == "instructions"
            && (belongs(component.source)
              || component.resources.contains {
                ledger.resources[$0].map { belongs($0.source) } ?? false
              })
        }
        guard !components.isEmpty else { continue }
        var uses = ledger.sourceUses.filter { $0.source == id }
        if uses.isEmpty {
          uses = Set(components.map(\.root)).sorted().map { .init(source: id, root: $0) }
        }
        for use in uses {
          let owned = components.filter { component in
            if component.root == use.root { return true }
            let path = component.resources.first.flatMap { ledger.resources[$0]?.path }
            return path.map {
              InstructionSnapshotReader.searchRoots(of: $0, name: component.name).contains(use.root)
            } ?? false
          }
          guard !owned.isEmpty else { continue }
          if let root {
            dirtyPaths[root, default: []].formUnion(
              owned.flatMap(\.resources).compactMap { resource in
                guard let resource = ledger.resources[resource], belongs(resource.source) else {
                  return nil
                }
                return resource.path
              })
          }
          let candidates = try declaration.sources.sorted(by: { $0.key < $1.key }).map(\.value)
            .filter {
              try $0.identity(environment: store.environment) == identity
                && PathSafety.sanitizeSubpath($0.path ?? ".") == use.root
            }
          let declared =
            candidates.first {
              switch ($0.requirement, use.requirement) {
              case (nil, nil): return true
              case (let lhs?, let rhs?): return lhs.declarationEquivalent(to: rhs)
              default: return false
              }
            } ?? (candidates.count == 1 ? candidates.first : nil)
          let locked = LockedSource(
            kind: source.kind, url: source.transport, requirement: use.requirement,
            path: use.root == "." ? nil : use.root)
          let selectedSource = try declared ?? cache.declaration(sourceID: identity, source: locked)
          let key = RevisionKey(identity: identity, source: selectedSource)
          let evidence = revisions[key] ?? Result { try cache.inspectRevision(selectedSource) }
          revisions[key] = evidence
          let current = try evidence.get()
          let outdated = owned.filter {
            source.revision != current.revision || $0.version != current.version
          }
          if !outdated.isEmpty {
            let files = Set(outdated.filter { !$0.chatGPT }.map(\.name)).sorted()
            let prompts = Set(
              outdated.filter(\.chatGPT).compactMap { $0.payload.object?["prompt"]?.text }
            ).sorted()
            let before = source.revision + (source.version.map { " (\($0))" } ?? "")
            let after = current.revision + (current.version.map { " (\($0))" } ?? "")
            var message =
              "Matching source revision differs from locked pins: \(identity) at \(use.root): \(before) -> \(after)."
            if !files.isEmpty { message += " File sections: \(files.joined(separator: ", "))." }
            if !prompts.isEmpty {
              message += " ChatGPT prompt pins: \(prompts.joined(separator: ", "))."
            }
            diagnostics.append(.init(kind: .sourceUpdateAvailable, message: message, path: root))
          }
        }
      } catch {
        diagnostics.append(
          .init(
            kind: .sourceResolutionFailed,
            message: "Cannot resolve instruction source \(identity): \(error)", path: root))
      }
    }
    guard store.environment.gitSourceOverride == nil else { return diagnostics }
    for (root, paths) in dirtyPaths.sorted(by: { $0.key.path < $1.key.path }) where !paths.isEmpty {
      do {
        func git(_ args: [String]) throws -> String {
          let result = try ProcessRunner.isolatedGit(
            ["--no-optional-locks", "--literal-pathspecs"] + args, in: root)
          guard result.exitCode == 0 else {
            throw CoreError.invalidSource(
              "Git could not read local worktree state: " + result.stderr)
          }
          return result.stdout.trimmingCharacters(in: .newlines)
        }
        guard try git(["rev-parse", "--is-inside-work-tree"]) == "true" else { continue }
        let output = try git(
          ["status", "--porcelain", "--untracked-files=all", "--"] + paths.sorted())
        if !output.isEmpty {
          diagnostics.append(
            .init(
              kind: .uncommittedSource,
              message: "Local source has uncommitted selected instructions:\n" + output, path: root)
          )
        }
      } catch {
        diagnostics.append(
          .init(
            kind: .stateUnavailable, message: "Cannot inspect local instruction source: \(error)",
            path: root))
      }
    }
    return diagnostics
  }
}
