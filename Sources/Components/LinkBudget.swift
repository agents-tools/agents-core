import Foundation
import KagomeCore
import KagomeManifest

/// Spent work belongs to the whole search, including rejected candidates and repeated paths.
final class LinkBudget {
  struct Limits {
    let steps: Int
    let snapshots: Int
    let manifestBytes: Int
    let contributions: Int
    let activeReferences: Int
    let expandedManifestStringBytes: Int?

    init(
      steps: Int = 1_000_000, snapshots: Int = 256, manifestBytes: Int = 16_777_216,
      contributions: Int = 10_000, activeReferences: Int = 64,
      expandedManifestStringBytes: Int? = nil
    ) {
      self.steps = steps
      self.snapshots = snapshots
      self.manifestBytes = manifestBytes
      self.contributions = contributions
      self.activeReferences = activeReferences
      self.expandedManifestStringBytes = expandedManifestStringBytes
    }
  }

  private let limits: Limits
  private var steps = 0
  private var snapshots = Set<SourceSnapshotID>()
  private struct Manifest: Hashable {
    let snapshot: SourceSnapshotID
    let path: String
  }
  private var manifests = Set<Manifest>()
  private var bytes = 0
  private var contributions = 0

  init(limits: Limits = Limits()) {
    self.limits = limits
  }

  func expansionBudget() -> ManifestExpansionBudget {
    ManifestExpansionBudget(maximumStringBytes: limits.expandedManifestStringBytes)
  }

  func step(_ count: Int = 1) throws {
    try Task.checkCancellation()
    steps += count
    guard steps <= limits.steps else { throw LinkError.budget("resolution/evaluation steps") }
  }

  func snapshot(_ value: SourceSnapshotID) throws {
    try step()
    snapshots.insert(value)
    guard snapshots.count <= limits.snapshots else { throw LinkError.budget("distinct snapshots") }
  }

  func manifest(_ snapshot: SourceSnapshotID, path: String, bytes count: Int) throws {
    try step()
    if manifests.insert(Manifest(snapshot: snapshot, path: path)).inserted { bytes += count }
    guard bytes <= limits.manifestBytes else { throw LinkError.budget("aggregate manifest bytes") }
  }

  func contribution(chain: Int) throws {
    try step(1 + chain)
    contributions += 1
    guard contributions <= limits.contributions else {
      throw LinkError.budget("contribution occurrences")
    }
  }

  func enterReference(active: Int) throws {
    guard active < limits.activeReferences else { throw LinkError.budget("active references") }
  }
}
