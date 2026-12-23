# Decisions

This directory holds durable decision records for `skill-cli`.

## Records

- `UpdateReporting.md`: metadata, membership, composition and transaction rationale
- `CLIIdentity.md`: executable, package, distribution, and Swift-prefixed
  command identity
- `SPMInspiredRegistry.md`: SPM-inspired first-party skill registry schema
- `SwiftStyleFlagSurface.md`: Swift-style canonical flag spelling for
  install/list/remove/update
- [Unified plugins](UnifiedPlugins.md) covers plugin modes and host ownership.
- `YAMLManifest.md`: YAML authoring, bounded parsing and lossless source edits
- `SwiftManifest.md`: superseded frontend decision, retained as history
- `AgentComponents.md`: component model, capability registry, input adapters
  and native deployment
- `ConfigurationApplication.md`: shared configuration preview/application and
  explicitly invoked MCP connection tests
- `ExecutableApproval.md`: superseded decision, retained as history

## Placement

- Use this directory for accepted decisions and the rationale behind them.
- Keep current structure in `../Architecture/`.
- Keep migration mechanics in `../Migrations/`.
