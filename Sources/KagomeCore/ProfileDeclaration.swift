import Foundation

public enum ManifestRole: Sendable {
  case repository, user, localOverlay, producer
}

public struct ProfileWhenLeafClause: Equatable, Sendable {
  public var path: [String]
  public var remote: [String]
  public var has: [String]
  public var hasAll: [String]

  public init(path: [String] = [], remote: [String] = [], has: [String] = [], hasAll: [String] = [])
  {
    self.path = path
    self.remote = remote
    self.has = has
    self.hasAll = hasAll
  }
}

public struct ProfileWhenClause: Equatable, Sendable {
  public var predicates: ProfileWhenLeafClause
  public var not: ProfileWhenLeafClause?

  public init(
    path: [String] = [], remote: [String] = [], has: [String] = [], hasAll: [String] = [],
    not: ProfileWhenLeafClause? = nil
  ) {
    predicates = .init(path: path, remote: remote, has: has, hasAll: hasAll)
    self.not = not
  }
}

public struct ProfileDeclaration: Equatable, Sendable {
  public var name: String
  public var when: [ProfileWhenClause]
  public var sourceDeclarations: [NamedSourceDeclaration]
  public var components: [ComponentDeclaration]

  public init(
    name: String, when: [ProfileWhenClause], sourceDeclarations: [NamedSourceDeclaration] = [],
    components: [ComponentDeclaration]
  ) {
    self.name = name
    self.when = when
    self.sourceDeclarations = sourceDeclarations
    self.components = components
  }

  public func declaration(inheriting user: Declaration, environment: RuntimeEnvironment) throws
    -> Declaration
  {
    var body = Declaration(
      agents: user.agents, sourceDeclarations: sourceDeclarations, components: components)
    body.sources = try body.visibleSources(externalSources: user.sources, environment: environment)
    return body
  }
}

extension Declaration {
  /// Only the returned view includes imported aliases. Authored sources retain their provenance.
  public func visibleSources(
    externalSources: [String: SourceDeclaration], environment: RuntimeEnvironment
  )
    throws -> [String: SourceDeclaration]
  {
    var result = externalSources
    for entry in sourceDeclarations {
      if let other = result[entry.name],
        !entry.source.equivalent(to: other, environment: environment)
      {
        throw CoreError.invalidState("Ambiguous source alias across declarations: " + entry.name)
      }
      result[entry.name] = entry.source
    }
    return result
  }
}

extension SourceDeclaration {
  package func equivalent(to rhs: SourceDeclaration, environment: RuntimeEnvironment) -> Bool {
    let lhs = self
    func identity(_ source: SourceDeclaration) -> String {
      (try? source.identity(environment: environment)) ?? source.location
    }
    func subpath(_ source: SourceDeclaration) -> String {
      source.path.map { (try? PathSafety.sanitizeSubpath($0)) ?? $0 } ?? "."
    }
    let requirements: Bool
    switch (lhs.requirement, rhs.requirement) {
    case (nil, nil): requirements = true
    case (let left?, let right?): requirements = left.declarationEquivalent(to: right)
    default: requirements = false
    }
    return lhs.kind == rhs.kind && requirements && identity(lhs) == identity(rhs)
      && subpath(lhs) == subpath(rhs)
  }
}
