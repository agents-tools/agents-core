import AgentsCore
import AgentsManifest
import Foundation

/// A linked checkout authors in its primary checkout, then deploys in a separate transaction.
struct LocalDeclarationEdit {
  let plan: EffectivePlan
  let primary: StateStore
  let evidence: TargetPrecondition
  let repositoryInput: TargetPrecondition
  var url: URL { primary.localDeclarationURL }

  init(_ store: StateStore) throws {
    guard store.scope == .project else {
      throw CoreError.invalidState("--local requires project scope.")
    }
    let input = try TargetPrecondition(store.declarationURL)
    let plan = try EffectivePlan(
      store: store, repository: store.loadDeclaration(), pure: false, diagnostics: true)
    guard let git = plan.resolver else {
      throw CoreError.unsafePath("--local requires a verified Git checkout.")
    }
    var environment = store.environment
    environment.projectDirectory = git.primaryRoot.resolvingSymlinksInPath()
    self.plan = plan
    primary = StateStore(scope: .project, environment: environment)
    evidence = try TargetPrecondition(primary.localDeclarationURL)
    repositoryInput = input
  }

  func visible(_ next: Declaration) throws -> Declaration {
    var copy = next
    copy.sources = try next.visibleSources(
      externalSources: plan.external, environment: primary.environment)
    return copy
  }

  func publish(_ next: Declaration, apply: Bool = true) throws {
    let candidate = try EffectivePlan(
      store: plan.store, repository: plan.repository, pure: false, diagnostics: true, proposed: next
    )
    try candidate.requireValid()
    guard
      let output = try DeclarationEditPlan.bytes(
        replacing: plan.local, with: next, in: plan.localBytes.map(Array.init),
        identity: .init(url.path), environment: primary.environment, role: .localOverlay,
        externalSources: plan.external), apply
    else { return }
    try primary.withLock {
      try repositoryInput.validate()
      try plan.validate()
      try evidence.validate()
      let transaction = FileTransaction(store: primary)
      transaction.requireUnchanged(since: repositoryInput)
      try transaction.replace(url, with: .data(Data(output)), expecting: evidence)
      try transaction.commit()
    }
  }
}
