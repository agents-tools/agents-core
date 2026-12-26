# Architecture

This directory holds the current truth for `kagome-core`, a SwiftPM library package.
`KagomeManifest` owns YAML admission, scalar resolution, schema validation,
source maps and lossless edits for the complete typed declaration. It plans
writes through `StateStore`, whose file I/O stays in `KagomeCore`. `KagomeCore` owns
syntax-independent declaration IR, spans, provenance, shared sources,
declaration bytes and lock storage, cache, and agent
locations, without knowing the declaration format. `KagomeSkills` owns skill
discovery and lifecycle operations and depends on `KagomeCore`,
`KagomeManifest` and Yams. `KagomeInstructions` owns instruction lifecycle and
text transformations. It depends on `KagomeCore` for sources and state,
`KagomeManifest` for the declaration, and `swift-markdown` for CommonMark
structure. `Components` links exact source exports through package readers above those
modules. `KagomeUpdates` composes the existing skill and instruction lifecycle. Tests
follow those module boundaries. `NativeDocuments` supplies package-only native
JSON/JSONC/TOML inspection and ownership-checked byte edits, backed by the
internal TOML semantic validator and pinned CST grammar.

[KagomeCredentials](Package.md#kagomecredentials) owns native provider
execution and account registration. [KagomeUsage](Package.md#kagomeusage)
depends on it for identity and locking. The two products have no external
SwiftPM dependencies. Each registration belongs to one domain under
`~/.local/share/kagome/credentials/`, either `cli/` on macOS and Linux or `app/` on macOS.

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
- `Updates.md`: combined preparation, report semantics, handle lifetime and apply outcomes
