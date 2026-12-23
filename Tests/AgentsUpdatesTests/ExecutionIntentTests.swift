import AgentsCore
import AgentsManifest
import Foundation
import Testing

@testable import AgentsUpdates

struct ExecutionIntentTests {
  @Test func pruningFollowsOperationAndSelection() {
    func prunes(_ intent: ExecutionIntent) -> Bool {
      ResolvedSelection(intent).shouldPrune(intent)
    }
    #expect(prunes(.update()))
    #expect(prunes(.restore()))
    #expect(!prunes(.update(.init(kinds: [.skills]))))
    #expect(!prunes(.restore(.init(names: ["guide"]))))
    #expect(!prunes(.update(.init(agents: [.codex]))))
    let selected = ComponentSelection(identity: "guide", occurrence: nil, generation: "snapshot")
    #expect(!prunes(.update(.init(selections: [selected]))))
    #expect(!prunes(.edit(.edits([]))))
    #expect(!prunes(.edit(.declaration(.init()))))
    #expect(!prunes(.remove(.init())))
    #expect(!prunes(.update(options: .init(pruneObsolete: false))))
    #expect(prunes(.update(.init(kinds: [.plugin]), options: .init(pruneObsolete: true))))
    var resolved = ResolvedSelection(.update())
    resolved.selectedIdentities = []
    #expect(!resolved.shouldPrune(.update()))
  }

  @Test func onlyLockedReplayCanBeOffline() {
    #expect(!ExecutionIntent.update().restoresOffline)
    #expect(!ExecutionIntent.restore().restoresOffline)
    #expect(ExecutionIntent.restore(offline: true).restoresOffline)
    let frozen = MarketplaceOperations.frozenDeploymentRequest()
    #expect(frozen.restoresOffline)
    #expect(!ResolvedSelection(frozen).shouldPrune(frozen))
  }

  @Test func writeOptionsPreserveTheExactEditAndDigest() {
    let bytes = Data("version: 1\r\n".utf8)
    var intent = ExecutionIntent.edit(.yaml(bytes, expectedDeclarationDigest: "absent"))
    intent.options = .init(replace: true, changingAccess: true)
    guard case .edit(let edit, let options) = intent,
      case .yaml(let captured, let digest) = edit.payload
    else {
      Issue.record("Expected a complete YAML edit")
      return
    }
    #expect(options.replace && options.changingAccess)
    #expect(captured == Array(bytes))
    #expect(digest == "absent")
    #expect(!ResolvedSelection(intent).shouldPrune(intent))
  }
}
