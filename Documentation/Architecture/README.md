# Architecture

This directory holds the current truth for `agents-core`, a SwiftPM library package.
`AgentsManifest` owns YAML admission, scalar resolution, schema validation,
source maps and lossless edits for the complete typed declaration. It plans
writes through `StateStore`, whose file I/O stays in `AgentsCore`. `AgentsCore` owns
syntax-independent declaration IR, spans, provenance, shared sources,
declaration bytes and lock storage, cache, watch subscriptions, and agent
locations, without knowing the declaration format. `AgentsSkills` owns skill
discovery and lifecycle operations and depends on `AgentsCore`,
`AgentsManifest` and Yams. `AgentsInstructions` owns instruction lifecycle and
text transformations. It depends on `AgentsCore` for sources and state,
`AgentsManifest` for the declaration, and `swift-markdown` for CommonMark
structure. `Components` links exact source exports through package readers above those
modules. `AgentsUpdates` composes the existing skill and instruction lifecycle. Tests
follow those module boundaries. `NativeDocuments` supplies package-only native
JSON/JSONC/TOML inspection and ownership-checked byte edits, backed by the
internal TOML semantic validator and pinned CST grammar.

[AgentsCredentials](Package.md#agentscredentials) owns native provider
execution and account registration. [AgentsUsage](Package.md#agentsusage)
depends on it for identity and locking. The two products have no external
SwiftPM dependencies. Each registration belongs to one domain under
`~/.agents/credentials/`, either `cli/` on macOS and Linux or `app/` on macOS.

## Belongs Here

- current package structure
- current target boundaries
- current documentation model
- current placement and ownership guidance

## Does Not Belong Here

- unresolved alternatives: `../Proposals/`
- decision records and cutovers: `../Decisions/` and `../Migrations/`
- retired material: `../Archive/`
- supporting reference material and examples: `../Reference/`

## Current Files

- `Package.md`: library products, module boundaries, and public workflows
- `NativeDocuments.md`: native byte inspection, ownership evidence and regional edits
- `State.md`: declaration, resolved state, source cache and installation invariants
- `Instructions.md`: instruction discovery, targets, lifecycle, prompts and diagnostics
- `Watch.md`: subscription operations, upstream comparisons and seen-state retention
- `Updates.md`: combined preparation, report semantics, handle lifetime and apply outcomes
