import Foundation
import KagomeCore
import KagomeManifest
import Testing

@testable import KagomeUpdates

@Suite("Marketplace resolution from observed releases")
struct MarketplaceSolverTests {
  @Test func reportsIncompatiblePathsAndCycles() throws {
    let v1 = SourceRequirement.exact("1.0.0")
    let releases = [
      Release("shared", "2.0.0"),
      Release("shared"),
      Release("left", edges: ["shared": v1]),
      Release("right", edges: ["shared": .exact("2.0.0")]),
      Release("conflict", edges: ["left": v1, "right": v1]),
      Release("loop-a", edges: ["loop-b": v1]),
      Release("loop-b", edges: ["loop-a": v1]),
    ]
    let project = try UpdateFixture(source: .empty)
    let catalog = try Catalog(project: project, releases: releases)
    let conflict = try catalog.root("conflict")
    #expect {
      try catalog.solve([conflict])
    } throws: { error in
      guard case MarketplaceError.unsatisfiable(let detail) = error else { return false }
      return detail.contains("left") && detail.contains("right") && detail.contains("shared")
    }
    let cycle = try catalog.root("loop-a")
    #expect {
      try catalog.solve([cycle])
    } throws: { error in
      guard case MarketplaceError.dependencyCycle(let detail) = error else { return false }
      return detail.contains("loop-a") && detail.contains("loop-b")
    }
    #expect(!FileManager.default.fileExists(atPath: project.store.stateDirectory.path))
  }

  @Test func backtrackingSharesTheSelectedNodeAndReportsLatestVersions() throws {
    let v1 = SourceRequirement.exact("1.0.0")
    let range = SourceRequirement.range(from: "1.0.0", to: "3.0.0")
    let releases = [
      Release("shared", "2.0.0"),
      Release("shared"),
      Release("left", "2.0.0", edges: ["shared": .exact("2.0.0")]),
      Release("left", edges: ["shared": range]),
      Release("right", edges: ["shared": v1]),
      Release("starter", edges: ["left": range, "right": v1]),
    ]
    let project = try UpdateFixture(source: .empty)
    let catalog = try Catalog(project: project, releases: releases)
    let solution = try catalog.solve([catalog.root("starter"), catalog.root("right")])
    let left = try #require(solution.versions.first { $0.node.package == "left" })
    #expect(left.eligible.version == "1.0.0")
    #expect(left.latest?.version == "2.0.0")
    let shared = try #require(solution.graph.nodes.first { $0.id.package == "shared" })
    #expect(shared.coordinate.version == "1.0.0")
    #expect(solution.graph.rootsRequiring(shared.id) == ["starter", "right"])
    #expect(solution.graph.incoming(to: shared.id).map(\.parent.package) == ["left", "right"])
    #expect(solution.bundles[shared.id]?.components.map(\.name) == ["demo"])
  }

  @Test func retainsACompatibleLockedPreferenceUntilAnExplicitUpgrade() throws {
    let project = try UpdateFixture(source: .empty)
    let original = try Catalog(project: project, releases: [Release("demo")])
    let root = try original.root("demo", requirement: .upToNextMajor(from: "1.0.0"))
    let prior = try original.solve([root]).graph
    let refreshed = try Catalog(
      project: project, releases: [Release("demo", "1.1.0"), Release("demo")])
    let retained = try #require(refreshed.solve([root], previous: prior).versions.first)
    #expect(retained.locked?.version == "1.0.0")
    #expect(retained.eligible.version == "1.0.0")
    #expect(retained.latest?.version == "1.1.0")

    let upgraded = try #require(
      refreshed.solve([root], previous: prior, updating: root.name).versions.first)
    #expect(upgraded.eligible.version == "1.1.0")
  }

  private struct Release {
    let name: String
    let version: String
    let edges: [String: SourceRequirement]

    init(_ name: String, _ version: String = "1.0.0", edges: [String: SourceRequirement] = [:]) {
      self.name = name
      self.version = version
      self.edges = edges
    }
  }

  private struct Catalog {
    let project: UpdateFixture
    let origin: MarketplaceOrigin
    let index: [MarketplaceRelease]
    let bundles: [MarketplaceCoordinate: BundleInspection]

    init(project: UpdateFixture, releases: [Release]) throws {
      self.project = project
      origin = try MarketplaceOrigin(kind: .directory, location: project.repo.path)
      var index: [MarketplaceRelease] = []
      var bundles: [MarketplaceCoordinate: BundleInspection] = [:]
      for release in releases {
        let edges = try release.edges.keys.sorted().map {
          try MarketplacePackageRequirement(package: $0, requirement: release.edges[$0]!)
        }
        let coordinate = try MarketplaceCoordinate(package: release.name, version: release.version)
        let bytes = try PortableSkillArchive.bytes(
          .init(name: release.name, version: release.version, dependencies: edges))
        let bundle = try BundleOperations.inspect(bytes)
        let metadata = ReleaseMetadata(
          coordinate: coordinate, archiveDigest: bundle.archiveDigest,
          archiveByteCount: bytes.count, summary: nil)
        index.append(
          .init(
            origin: origin, catalogCommit: nil, metadata: metadata,
            originPath: project.repo.resolvingSymlinksInPath().path))
        bundles[coordinate] = bundle
      }
      self.index = index
      self.bundles = bundles
    }

    func root(
      _ package: String, requirement: SourceRequirement = .exact("1.0.0")
    ) throws -> MarketplaceRoot {
      try MarketplaceRoot(
        name: package, catalog: origin, package: package, requirement: requirement)
    }

    func solve(
      _ roots: [MarketplaceRoot], previous: MarketplaceGraph? = nil, updating: String? = nil
    ) throws -> MarketplaceSolution {
      var ledger = ResolvedLedger()
      ledger.marketplaceGraph = previous
      let store = project.store
      return try MarketplaceSolver(
        store: store, policy: SourcePolicySnapshot(store: store),
        organizationPolicy: OrganizationPolicySnapshot(store: store), declaration: Declaration(),
        previous: ledger, updatingRoot: updating, hostedAccess: nil
      ) { requested in
        #expect(requested == origin)
        return .init(commit: nil, releases: index) { release in
          (try #require(bundles[release.coordinate]), nil)
        }
      }.solve(roots, previous: previous)
    }
  }
}
