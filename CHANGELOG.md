# Changelog

User-visible changes are recorded here in [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)
style. Versions follow the organization [versioning standard](https://github.com/kagome-sh/.github/blob/master/VERSIONING.md);
publication follows the [release checklist](Documentation/Reference/Release.md).

## Unreleased

### Removed

- Remove source watching, plugin declaration migration and credential shim management.

### Changed

- Publish the Swift libraries under the Kagome names. Use `KagomePaths` for the
  shared XDG layout and path diagnostics. Facet reads `facet.yaml` and
  `facet.lock` at the checkout root or in the user configuration directory.
- Journal version 2 coordinates state, configuration and retained deployments
  across directories. Clear the acquisition cache without breaking installed
  links. Finish pending transactions with the original version before switching.

- Reset derived state to a single version 1 schema and remove internal route
  suffixes. Follow the [cutover guide](Documentation/Migrations/SchemaBaseline.md)
  before upgrading existing installations.
- Preserve host-owned plugin fields and distinguish advisory import diagnostics
  from blocking failures. Compare installed bundles with the source filters.
- Coordinate Claude local settings across linked worktrees and allow independent
  plugin targets to sync when another target is unsupported.

## 0.4.0

### Added

- Add `HostPluginMutations.add` and `HostPluginMutations.remove` along with
  `HostPluginAddRequest`, `HostPluginAddResult`, `HostPluginRemoveRequest`,
  `HostPluginRemoveResult`, `HostPluginDeclarationAction`,
  `HostPluginRemoveCleanup` and `HostPluginOutcome.isSuccess` for declarative
  `agents.yaml` host plugin additions and removals, including dry-run previews,
  optional sync skipping and ownership-checked disable or uninstall cleanup.

### Changed

- Add `.uninstalled` to `HostPluginOutcome` to represent completed host plugin
  uninstall operations. Update exhaustive switches over `HostPluginOutcome` to
  handle `.uninstalled` or migrate to `HostPluginOutcome.isSuccess`.

## 0.3.9

### Changed

- Require an explicit profile in `CredentialOperations.exec(provider:profile:...)`.
  Pass the parsed alias's `ShimInvocation.profile` directly to `exec`.
  Alias sync installs `<provider>-<profile>` links and removes managed
  `<provider>-auto` links. Use `ShimManager.isRetiredAutoInvocationName(_:)`
  to identify retired invocations.

### Fixed

- Verify provider-specific authentication at login and in doctor, including
  isolated Claude Code Keychain credentials on macOS. Runtime files and token
  refreshes no longer affect authentication checks.

## 0.3.8

### Added

- Use `AgentsCredentials` for isolated Codex, Claude and Antigravity CLI
  profiles on macOS and Linux, plus transactional desktop login switching
  and Keychain backups on macOS.
- Use `AgentsUsage` for registration-scoped quota snapshots, local session
  metrics, status-line ingestion and explicit provider refresh. Both new
  libraries use first-party process and SHA-256 support in `CPlatform`.

### Changed

- The Swift package and repository are now `agents-core`. Change the dependency
  URL from `https://github.com/agents-tools/core.git` to
  `https://github.com/agents-tools/agents-core.git` and use
  `package: "agents-core"` in product dependencies. Existing product names
  and Swift imports stay the same.
- New SPDX documents use the namespace
  `https://github.com/agents-tools/agents-core/spdxdocs/<digest>`.

## 0.3.7

### Added

- Install Cursor user instructions in `~/.cursor/rules/` and project
  instructions as native rules unless shared through `AGENTS.md`. Locked
  installs preserve legacy Cursor Markdown targets; updates migrate unedited
  targets and report edits that would leave both outputs active.
- Sync Cursor user bundles as managed local copies and reconcile Cursor project
  catalog or remote Git plugin settings without invoking Cursor. Observe cached
  marketplace bundles without assuming enablement.
- Include Cursor local plugin skills and project `.cursor/skills` in skill
  governance. Recognize the `agent` launcher when it resolves to Cursor’s CLI.
- Preview direct Antigravity project plugin copies as file changes
  (`HostPluginPreview.fileChanges`) and report successful refreshes as
  `HostPluginOutcome.updated`, distinct from first installations.

### Changed

- Extend `HostPluginOutcome` with `.updated`, `HostPluginPreview` with
  `fileChanges`, and `HostPluginConfigurationValue` with `.string` and
  `.remove`. CLI consumers switching over these public types must handle the
  new cases and bump host-plugin JSON schemas accordingly.

### Fixed

- Detect stale local-source Antigravity and Codex user plugin copies and
  Claude Code directory marketplace version drift before host plugin sync.
  Skill governance scans Claude Code's live directory marketplace bundles.
- Tolerate concurrent creation (`EEXIST`) of private coordination directories
  and lock files during parallel host-plugin sync.

## 0.3.6

### Fixed

- Materialize external Antigravity project plugin bundles into
  `.agents/local-plugins/<id>` and register them via workspace-relative
  `.agents/plugins.json` entries so project-scoped plugins stay within the
  active project root.
- Clear POSIX write bits (`0o222`) on materialized Antigravity project plugin
  regular files while keeping directories owner-writable (`0o700`), and detect
  POSIX mode drift during `hostPlugin` preview and sync.

## 0.3.5

### Changed

- Skill and instruction operations reuse verified Git content during discovery
  and application. State transactions avoid repeated directory flushes while
  preserving recovery after interruption.

## 0.3.4

### Changed

- Install user-scope skills exclusively under each host's private directory
  using the `skills-<agent>` ledger root. The defaults are `~/.codex/skills`,
  `~/.claude/skills`, `~/.cursor/skills`, `~/.gemini/skills`,
  `~/.config/opencode/skills`, and `~/.gemini/config/skills`. Overrides use
  `CODEX_HOME`, `CLAUDE_CONFIG_DIR`, and `XDG_CONFIG_HOME`. User-scope skill
  installations no longer write to `~/.agents/skills`. Project placement is
  unchanged.
- Replace `codex-legacy-skill-link` with `shared-user-skill` warnings for skill
  directories and symlinks, including dangling symlinks, exposed across hosts
  through `~/.agents/skills`. Host plugin drift, collision, and listing-budget
  checks continue to cover the private skill directories.

### Removed

- Remove the transitional `skills-codex-private` ledger root, the
  `codex-private` journal root, and automatic shared-root migration. When
  upgrading from 0.3.2 or 0.3.3, finish pending user transactions with that
  version. Before running `agents update --apply --scope user` to regenerate
  `~/.agents/agents.resolved`, set aside the old lock and move previously managed
  entries out of the private install destinations. Skills kept in
  `~/.agents/skills` remain discoverable as unmanaged entries. To prevent
  cross-host exposure, move them into the intended host's private directory.

## 0.3.3

### Fixed

- Materialize only the Git files needed by the resolved ledger. Combined updates
  retire oversized and expired pins in the same transaction as deployments.
- Preserve live-edit skill paths during filtered updates and pin maintenance.
- Store exact Git instruction and include coordinates for Antigravity rules.
  Existing self-contained locks can still restore their outputs offline.
- Check locked instruction bodies, includes and prompt inputs independently of
  deployed files during doctor audits.

## 0.3.2

### Added

- Support `kind: hostPlugin` declarations for Codex, Claude Code, and Antigravity
  in `agents.yaml` with explicit recipient validation and manifest schema
  generation.
- Add `HostPluginExecutor` in `AgentsUpdates` for read-only filesystem
  inspection and preview (`inspect`, `preview`) plus explicit, lock-external host
  plugin synchronization (`sync(apply:)`), using `OwnedDuplexProcess` with closed
  stdin, bounded timeouts, and mandatory filesystem readback after every command.
- Add `SkillGovernance.inspect` in `AgentsUpdates` for deterministic doctor
  checks covering host plugin drift, unmanaged legacy Codex shared-root symlinks,
  realpath-resolved plugin-vs-standalone skill collisions, and per-host UTF-8
  always-visible skill listing estimates (supporting
  `SLASH_COMMAND_TOOL_CHAR_BUDGET` for Claude Code).
- Recognize portable root `plugin.json` manifests declaring the exact Agent
  Plugins 1.0 `$schema`, coalesce dual `.claude-plugin/plugin.json` + root
  `plugin.json` bundles into a single catalog entry, and discover skills through
  `.agents/plugins/marketplace.json`.

### Changed

- Route new user-scope Codex skill deployments to `$CODEX_HOME/skills`
  (`~/.codex/skills`) under a dedicated `skills-codex-private` ledger root while
  preserving historical ledger and journal paths. Selected deployments migrate
  after ownership and destination checks. Unselected deployments retain their
  recorded paths, and leaves shared with other agents retain their ownership.
- Include `~/.agents/skills` in `AgentRegistry.nativeUserScanDirectories` for
  Antigravity.

## 0.3.1

### Fixed

- Swift packages can depend on Core by semantic version. Core uses the published
  MCP Swift SDK 0.12.1 release.
- Cancelled lifecycle commands have time to finish their termination handlers.
  Subprocess cleanup reports success when the owned process group has stopped
  and its leader has been reaped within the cleanup deadline.

### Removed

- Removed `ExistingGlobalConfiguration`, which converted user `agents.json`
  declarations and version 1 locks. Finish any pending conversion with the
  version that started it before upgrading. Declare user configuration in
  `~/.agents/agents.yaml` and use the standard preview and apply flow.

## 0.3.0

### Added

- Select instruction recipients per client, install Antigravity global rules and
  generate copyable instructions for ChatGPT App and Gemini App.
- Back up local sessions and configuration for Codex, Claude Code and Gemini CLI,
  with a file-level preview before restoring.
- Discover MCP servers through a registry, apply source policies, and export or
  import portable configuration bundles.

- Linux support.
- The `AgentsManifest` library reads and edits YAML declarations, reports field
  locations and preserves comments and unrelated text during configuration edits.
- Consumers can inspect and import sources, select exported groups, preview
  native component changes and apply the reviewed configuration. An explicit
  MCP connection test supports initialization and tool discovery.

### Changed

- Projects declare configuration in `.agent/agents.yaml` and users in
  `~/.agents/agents.yaml`. Prepare and verify the declaration in each existing
  scope before applying it with the updated CLI. See the
  [manifest reference](Documentation/Reference/Manifest.md).
- `agents.resolved` uses the version 2 JSON ledger. It records locked resources
  and ownership of native configuration. Both CLI consumers must use the same
  ledger format. See [state and recovery](Documentation/Architecture/State.md).

## 0.2.0 - 2026-10-27

### Added

- Instructions files may sit in subdirectories of `instructions/` and
  `.agents/instructions/`; a file's name is its container-relative path, such
  as `epd/review`.
- A project's own instructions in `.agent/instructions/` are selected by bare
  name and read from the working tree. `InstructionAddOptions(source: ".")`
  adds them; `listOwn(environment:)` lists them. Restoring a lock fails with
  `InstructionError.ownChanged` when an own file changed since the lock.
- Front matter `paths` scopes a section: its patterns are named after its first
  heading, and in project scope the section is written to the `AGENTS.md` of
  the directory the patterns share.
- `InstructionOperations.export(projectRoots:environment:)` maps the locked
  targets of the user scope and given projects to their sections.
- Doctor reports own files changed since the lock and links in generated
  targets that no longer resolve.

### Changed

- **Breaking:** an instructions file needs front matter with a `description`,
  and its body may start at any heading level. Add front matter to existing
  files; headings are written as authored.
- **Breaking:** targets are generated in full: a notice line followed by the
  sections. Custom content in targets, managed blocks, title detection, heading
  offsets and adoption of matching custom sections are gone. Move hand-written
  content into instructions files. A file is owned when it is blank or starts
  with the notice; writing over any other file needs `replace`, and
  `InstructionError.unownedTargets` names it. Upgrading from 0.1.2 therefore
  takes over targets that kept custom content only with `replace`.
- **Breaking:** `InstructionTargetChange.assembly` is replaced by `foreign`,
  and `InstructionDrift` is `clean`, `drifted` or `missing`. Diagnostic kinds
  `missingBlock`, `adoption` and `conflict` are removed; `missingTarget`,
  `foreignTarget`, `ownChanged` and `invalidLink` are added.
- **Breaking:** `initializeInstructions(named:environment:)` replaces
  `initializeInstructions(named:directory:)` and creates
  `.agent/instructions/<name>.md` in the project, using the project's state
  lock.
- A declaration may omit `sources`.
- `agents.json` and `agents.resolved` are written in Prettier's default JSON
  layout: two-space indentation, `"key": value`, expanded objects, empty
  containers as `{}` and `[]`, and an array on one line when it fits in 80
  columns. Any operation that writes state rewrites a file in another layout,
  such as the one earlier versions wrote, even when its content is unchanged.
  Empty lock sections remain so earlier readers decode the lock.
- A local link in a section must resolve, from the target, to a file in the
  checkout being written; user targets accept no local links.
- Removing a name that equals a declared reference removes that reference, so
  an own file's bare name no longer collides with a source's same-named file.
- Install restores the locked Claude import files instead of recomputing them.
- A nested target's directory cannot be a symbolic link, `.git`, or inside
  another repository. Discovery skips `AGENTS.md` and `GEMINI.md` in
  containers, and a symbolic link at or below a source's search path is an
  error.
- Doctor reports a Claude file that keeps Claude Code from reading a generated
  nested `AGENTS.md`, and checks root forwarding only when the root
  `AGENTS.md` is a Claude target.
- A target that no longer receives sections is deleted only while it equals its
  locked rendering.

### Fixed

- Materializing a source and copying a subtree keep a dangling symbolic link
  that stays inside, such as one to an uncommitted file, instead of rejecting
  the whole source; a link that leaves the tree is still rejected.
- Doctor's Codex size check counts only the project chain, as Codex does: the
  user file is loaded separately without a limit, separators are not counted,
  whitespace-only files add nothing, fallback names apply in every directory,
  and an existing `AGENTS.override.md`, even an empty one, hides `AGENTS.md`.

## 0.1.2 - 2026-10-25

### Added

- `AgentsUpdates` composes skill and instruction updates from one scope
  generation. `UpdateOperations.preview` returns a combined report;
  `withPreparedUpdate` holds the writer lock through preparation, rendering
  and a single recoverable apply. Its one-use handle expires at closure exit.
- Skill update results include `oldVersion`, `newVersion`, `lockMissing` and
  per-agent `SkillMembershipChange` rows, including unchanged and pinless
  live installations. Missing lock records do not grant ownership of existing
  targets.
- `UpdateApplyError` distinguishes confirmed unchanged, committed and
  recovery-required outcomes and preserves the underlying error.

### Changed

- **Breaking:** Require Swift 6.3 or newer and macOS 15 or newer. Upgrade the
  consumer toolchain and raise downstream macOS deployment targets to 15.
- **Breaking:** `SkillFileEntry.file(Data)` becomes
  `file(Data, executable: Bool)`. Upgrade constructors and pattern matches to
  supply or read the Boolean, which means any execute bit is set. Render it
  separately from content; it is not a complete permission mask.
- **Breaking:** synthesized `Codable` reports have a new file-case payload
  and required `UpdateResult.lockMissing` and `membership` fields. Update
  serialized report fixtures and custom codecs; old reports are not reusable
  apply plans. CLI JSON adapters remain owned by their consumer repositories.
- Standalone update callbacks retain their signatures and receipt semantics.
  Updates now reject changes to state, target identities, skill content/mode,
  instruction bytes and forwarding inputs made during the callback. Live
  source contents remain live, with identity and skill metadata revalidated.

### Fixed

- Report and apply executable-only changes, including local copy drift at an
  unchanged pin. Verify prepared, cached and staged modes separately from the
  unchanged persistent tree hashes and version 1 state formats.
- Resolve shared sources once during combined planning, merge domain-owned
  lock records, and include state-only changes in `CombinedUpdateReport.hasChanges`.
  Both kinds, changed state files and pruning commit or recover together.

## [0.1.1] - 2026-10-20

### Fixed

- Source arguments accept typed selectors again, such as
  `owner/repo@branch:main@path:skills@skill:pdf`, in skill add and listing,
  instruction add and watch add. `@ref:` is a revision.
- Sources whose locations end in the same component, such as
  `anthropics/skills` and `sketch-hq/skills`, can share a scope: the later one
  is declared under a prefixed alias such as `anthropics-skills`.

## [0.1.0] - 2026-10-19

The first release of the libraries behind `agents` and `skill`.

### Migration

- Consumers depend on `"0.1.0"..<"0.2.0"` instead of the `master` branch.

### Added

- Public `AgentsCore`, `AgentsSkills` and `AgentsInstructions` libraries for
  source resolution, skill management and instruction lifecycle operations.
- Declarative sources and per-item pins, verified source caches, exact restore
  and recoverable transactions for installations and state.
- Editable local skill installations, update previews and diagnostics.
- Managed instruction sections, Claude forwarding and named ChatGPT prompts.
- Independent source watch subscriptions with status, content diffs and seen
  baselines for Git and well-known sources.

### Changed

- Command parsing and executable distribution moved to the consuming CLI
  repositories; this package exposes reusable library APIs.

### Fixed

- Preserve exact prerelease pins while excluding prereleases from stable ranges.
- Reject unreadable resolved state before changing installed content.
- Keep inspection, watch status and diffs read-only; include physical recipient
  changes in update previews.
- Never replace a skill directory, file or resolvable link that the scope's lock
  does not manage; adding or installing over one fails and leaves it and the
  state unchanged.
- Diagnose shared installations correctly and allow removing managed records
  whose files are missing.
- Drain subprocess output concurrently and make Git operations non-interactive,
  with concise source-specific failures.

[0.1.1]: https://github.com/agents-tools/core/releases/tag/0.1.1
[0.1.0]: https://github.com/agents-tools/core/releases/tag/0.1.0
