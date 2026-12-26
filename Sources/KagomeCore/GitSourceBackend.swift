import Foundation

/// Provides exact Git evidence to package fixtures through the normal source and replay paths.
package protocol GitSourceBackend: Sendable {
  func isRepository(at directory: URL) throws -> Bool
  /// The revision resolver observes the same immutable graph as the advertised catalog.
  func catalog(for source: SourceDeclaration) throws -> (
    catalog: SourceCatalog, resolve: @Sendable (String) -> String?
  )
  func resolveCommit(_ expression: String, of source: SourceDeclaration, offline: Bool) throws
    -> String
  func export(
    _ source: SourceDeclaration, commit: String, selections: [GitSelection],
    offline: Bool, historical: Bool, uncoveredSupport: Set<Data>, into directory: URL
  ) throws -> GitCoverage
  func retain(sourceID: String, location: String, commits: [String], offline: Bool) throws
}

/// A structural request admits an entry and its ancestry without selecting its children.
package struct GitSelection: Hashable, Sendable {
  package let path: String
  package var recursive: Bool
  package var followsLinks: Bool
  package var optional: Bool

  package init(
    path: String, recursive: Bool = true, followsLinks: Bool = true, optional: Bool = false
  ) {
    self.path = path
    self.recursive = recursive
    self.followsLinks = followsLinks
    self.optional = optional
  }

  package static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.path.utf8.elementsEqual(rhs.path.utf8) && lhs.recursive == rhs.recursive
      && lhs.followsLinks == rhs.followsLinks && lhs.optional == rhs.optional
  }

  package func hash(into hasher: inout Hasher) {
    hasher.combine(Data(path.utf8))
    hasher.combine(recursive)
    hasher.combine(followsLinks)
    hasher.combine(optional)
  }
}

package struct GitCoverage {
  package var entries: Set<Data>
  package var links: Set<Data>
  package var gitlinks: Set<Data>
  package var omittedDirectories: Set<Data>
  package var optionalSelections: [GitSelection: SourceSnapshot.Lookup]

  package init(
    entries: Set<Data> = [], links: Set<Data> = [], gitlinks: Set<Data> = [],
    omittedDirectories: Set<Data> = [],
    optionalSelections: [GitSelection: SourceSnapshot.Lookup] = [:]
  ) {
    self.entries = entries
    self.links = links
    self.gitlinks = gitlinks
    self.omittedDirectories = omittedDirectories
    self.optionalSelections = optionalSelections
  }
}
