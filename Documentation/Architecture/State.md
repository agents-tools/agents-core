# State and Source Cache

## Scope Locations

| Role | User default | Project |
| --- | --- | --- |
| Declaration and lock | `~/.config/kagome/{facet.yaml,facet.lock}` | `facet.yaml`, `facet.lock` |
| Optional policy and catalogs | `~/.config/kagome/` | `.agents/` |
| Authored skills and instructions | `~/.agents/` | `.agents/` |
| Local state | `~/.local/state/kagome/` | `.agents/.facet/` |
| Retained deployments and producer trees | `~/.local/share/kagome/{deployed,packages}/` | `.agents/.facet/{deployed,packages}/` |
| Disposable acquisitions | `~/.cache/kagome/` | `.agents/.facet/cache/` |

Commit the project declaration and lock together. Keep the primary checkout's
personal `facet.local.yaml` and the private `.agents/.facet/` directory untracked.
The state root owns `installed.json`, `materializations.json`, `scope.lock`,
`transaction.json`, `transaction.new` and `git-refs.pending`. The user state
root also owns `cursor-host-plugins.json`, lifecycle trust and handoff files,
`shims.json` and private archive reservations in `recovery/`. Version 2
reservations bind the full physical state path and its liveness path.
Shared native receipts stay with the resource in `.agents-native/`.

`KagomePaths` resolves each of config, data, state and cache independently.
An absolute `KAGOME_<ROLE>_HOME` names the final application
directory. Otherwise, an absolute `XDG_<ROLE>_HOME` supplies the base for `kagome/`,
and an empty or relative XDG value selects the default. Malformed explicit
paths and overlapping roots throw. Clients sharing configuration must use the
same state and data roots. Compare `RuntimeEnvironment.resolvedPaths().report`
in each process before changing a shared installation.

The config root also holds `policy.yaml`, `marketplaces.yaml`, `kago.json`
and machine remotes in `remotes.yaml` with `.remotes.lock`. The data root holds
`credentials/cli/` and `bin/`. `KAGOME_CREDENTIALS_DIR` names the CLI root itself.
Desktop snapshots use the real login home's `.local/share/kagome/credentials/app/`.
Runtime sockets use `KAGO_RUNTIME_DIR`, then `$XDG_RUNTIME_DIR/kagome/kago`,
then the Darwin per-user temporary directory's `k4e` child on macOS.

## Declaration

`facet.yaml` records user intent in the [manifest
language](../Reference/Manifest.md). The document is the declaration's only
truth. `KagomeManifest` parses and validates its bytes and projects them onto
`KagomeCore.Declaration`, the complete typed symbolic intent with no serialized
form. Ordered sources, components, groups, uses, exports, prompt sections and
parameters retain their occurrences. Conditions, native values, runtime bindings
and source declaration directories remain data for later linking. `KagomeCore` holds the declaration's bytes and evidence, the
absent-declaration rule and publication, and knows no syntax; `KagomeManifest`
extends `StateStore` with declaration reading, planning and loading. Parse, edit
and deployment-boundary failures are `ManifestFailure` diagnostics located in the declaration
file.

```yaml
version: 1
sources:
  drafts: {path: ~/Developer/skills}
  team:
    url: https://github.com/example/skills
    requirement: {from: "1.0.0"}
components:
  - kind: skills
    source: drafts
    select: [release-notes]
    mode: edit
    overrides: {release-notes: {agents: [codex]}}
  - {kind: skills, source: team, exclude: [retired]}
```

### Complete declarations

`loadDeclaration()` projects every declared component family, including MCP,
hooks, subagents, commands, LSP, permissions, ignores and plugins. It preserves
unused groups and inactive structures and never resolves sources, reads resources
or runs component programs. `Declaration.sourceDeclarations` and `components`
are the ordered owners; alias dictionaries and the flat skill/instruction accessors
are derived views. Source aliases retain their declaring project and home
directories so importing code cannot reinterpret their relative paths.

`KagomeUpdates` links the complete declaration, including group uses, conditions,
producer restrictions and native payloads, before choosing concrete deployments.
Concrete adapters own supported schemas and registered routes. A missing mapping
or route is an explicit preparation error, not a declaration-reader restriction.

`Declaration.skills` and `instructions` are throwing root-selection views: they
reject multiple matching occurrences. `setSkills`, `setInstructions`,
`updateSkills` and `updateInstructions` serve unambiguous root selections and
preserve unrelated components. Full occurrence edits use `components`, group
payloads and typed section references directly. `Declaration.validate(environment:)`
checks source identities using the aliases' declaring directories and validates
skill and instruction references.

`defaultAgents` defaults to `codex` and `claude-code`. Explicit recipients,
including an empty array, replace the default; the projection keeps omitted and
empty recipients distinct. A source added by location keeps the alias already
declaring it, or receives its location's last path component; while another
source holds that name, preceding components are prefixed (`anthropics-skills`),
then a number is appended.

A skill selection is all members, when `select` is omitted or `all`, or an
explicit name array, with optional exclusions, recipients, mode and per-skill
overrides. An all-member selection follows discovery membership on an unnamed
update. Removing a member adds an exclusion and uses recorded membership without
installing newly discovered members. Explicitly named updates resolve only those
members and fail if a requested member is missing. Physical skill targets have one
compatible owner; distinct sources may serve the same name at disjoint targets.

Requirements are `branch:`, `revision:`, `exact:`, `from:` (up to the next
major version), `upToNextMinor:` or `{from:, to:}`. Ranges include
their lower bound and exclude their upper bound. A prerelease requires a
prerelease bound with the same major, minor and patch. With no requirement,
resolution chooses the latest semantic-version tag, then the source's default
branch when no version tag exists.

Source IDs are Git `host[:port]/path` with a lowercase host and without user,
scheme or `.git`; `local:` plus an absolute path; or a well-known URL retaining
its scheme. Declaring two aliases for one normalized ID is an error.

The `.instructions` component holds recipients, ordered section references (a
bare string for the project's own instructions, `.section(name:source:)` for a
declared source), and named `chatGPT` prompts with ordered sections and optional
relative `append` paths.

### Absent declaration

| Declaration | Lock state | Behavior |
| --- | --- | --- |
| Absent | Absent | An empty declaration. Reads return empty results; the first write that declares something creates `facet.yaml` with no-replace publication. A write whose declaration and resulting lock are both empty creates neither file. |
| Present | Any | Normal. An absent lock is an empty resolved state. Declared marketplace packages require committed pins before restore. |
| Absent | Present | The state cannot be used. Throwing APIs report `CoreError.missingDeclaration` with the declaration path; export returns `.unavailable`, and batch doctor reports a `.stateUnavailable` diagnostic for the affected scope. Nothing is written, and no `scope.lock` is created. |

Read paths apply the rule after their pending-recovery check, and writers after
transaction recovery. Before taking the writer lock, a writer in a scope without
`scope.lock`, journal or pending Git-reference marker validates the lock and
checks only the declaration's presence. An interrupted first
write of the declaration and lock therefore recovers on the next write instead
of reporting a missing declaration.

### Declaration writes

Every declaration write passes through two entries.
`planDeclaration(_:replacing:prepared:)` in `KagomeManifest` compares the next
declaration with the previous one the operation read from the same prepared
baseline. It returns no change when they are semantically equal, and otherwise
bytes that passed the complete front end and the projection check.
`stageDeclaration(_:in:prepared:)` in `KagomeCore` publishes those bytes in the
operation's transaction, expecting the baseline's evidence for the declaration.
Skill, instruction and update writes use only these entries; adding or
changing a source is a difference in the declaration's sources. Combined and
skill updates leave the declaration unchanged; the transaction still checks its
prepared evidence through `FileTransaction.requireUnchanged(since:)` before
publication.

Planning completes before `beforeApply`, cache retention
and any staging, so an edit that cannot be addressed exactly fails without side
effects. When the previous declaration differs from the projection of the
baseline bytes, planning reports a stale preparation,
`CoreError.invalidState("declaration changed during preparation: <path>")`,
rather than overwriting an external change. Under the scope writer lock, a
later writer reads its own baseline and plans again, so concurrent writers lose
no update.

Semantic equality decides whether anything changes:

- sources are equal when identity, requirement and normalized subpath are
  equal, so URL spelling, relative or absolute local paths and range spelling
  never cause a rewrite;
- recipient arrays compare as sets, with omitted and empty distinct;
- omitted and empty exclusions, overrides, prompts and skills
  components are equal;
- components, source aliases, groups, uses, exports, sections and prompts compare
  in order; conditions, symbolic references, runtime bindings and native values
  all participate.

Planning edits direct fields, dictionary members and ordered occurrences. Core's
skill/instruction convenience mutations retain their insertion order. Repeated
ambiguous selections require an occurrence-addressed `ManifestEdit`. The editor
changes owned ranges and retains comments, while unrelated bytes stay exact.

Complete changes use one direct IR edit script throughout composition. Each array
step fixes the next target position or removes a surplus occurrence; each field is
visited once. Its finite operation bound is twice the combined current/target
value-node counts. Batches contain at most 100 operations and are sized against
actual editing work. Private drafts refresh the CST/source map and compare the
complete expected IR after every operation. Domain references can transition
across internal batches. Final normal domain validation, environment-aware typed
projection and full intended-IR comparison precede returning bytes. Public
prepared changes always validate final domain, including no-ops. No draft enters
state storage or a public change.

Without declaration bytes, planning prints the complete typed declaration with the
[YAML writer](../Reference/Manifest.md#edits-and-source-maps), retaining its
ordered collections and symbolic group uses. Dictionary-based convenience
initializers and domain mutations choose deterministic order for new entries.
The printed bytes pass the same front end and projection check and are published
with no-replace. A semantically empty declaration creates no file.

One transaction covers the declaration, lock, installation
targets, cache retention and pruning; a declaration-only change uses the same
journal and evidence. The declaration is published only as planned source bytes,
while the lock keeps its own encoder. Preparation records
presence, physical identity and byte digest for the declaration, lock and related targets. A changed comment, or another inode with equal bytes,
therefore invalidates a prepared preview, and a declaration created externally
after preparation is an existence conflict that keeps the external file.

### Requirement comparison

Semantic comparison expands range requirements to their bounds; raw case or
encoded-field equality is insufficient. Branch and revision compare their
strings, exact versions compare normalized full versions, and absence keeps its
distinct latest-tag/default-branch policy. Canonical spelling applies to new IR
and newly serialized requirement fields.

| Site | Rule |
| --- | --- |
| Declaration IR and dump | Canonical requirement kinds and normalized version strings; a factory and a literal range with equal bounds compare equal. |
| Declaration writes and `upsertSource` | Semantic values are compared; an equal edit keeps the original source bytes. New or changed nodes print canonically; untouched spelling is retained. |
| `LedgerSourceUse.requirement` in the ledger | Newly written records use canonical requirements. Existing records keep their bytes and are compared through a semantic view. A requirement-spelling difference alone never changes pins, reports an update or stages a write. |
| Linked component pins and change detection | Source identity, discovery root and semantic requirement values are compared; equal ranges have equal meaning. A semantically unchanged lock keeps its original bytes even when another state file changes; a necessary rewrite emits canonical requirements. |
| Resolution-session reuse and cache descriptors | Requirements are keyed by semantic value. Cache identity and materialization keys use source identity and exact revision or artifact digest; restoration uses the stored pins without re-resolving requirements. |

State transactions compare semantic state before choosing any serialization and
never rewrite records on read.

## Checkout state

Each scope keeps `CheckoutState` in `installed.json`. Its self-contained
`appliedLedger` records the graph deployed in this checkout, including
`nativeAuthorities` for owned regions. The portable `facet.lock` records
the wanted graph and pins. Switching branches can change that graph while
the applied ledger and physical targets stay in place.

Reconciliation compares the wanted graph, applied graph and live targets.
A missing checkout record permits bootstrap from the resolved ledger.
An invalid record fails admission. A missing lock gives no authority to retire
deployments. An empty lock explicitly selects an empty graph. Retirement
preserves edited targets and records them in `driftedOrphans`. Publication
stages checkout state in the same transaction as the corresponding edits.

## Resolved ledger

`facet.lock` is a version 1 JSON ledger. It records exact sources and source
uses, symbolic components, ordered occurrences and group dependencies, complete
resources, ownership, deployments and lowerings. Marketplace pins record
exact declared catalog/package/version selections, acquired archive digests and
the imported component closure. Local and artifact
resources retain deduplicated non-secret content objects; Git resources retain
exact acquisition coordinates and commits. Trees record empty directories,
symlinks and execute flags. Runtime bindings remain symbolic.

For installations with earlier derived state, follow the
[reversible cutover](../Migrations/SchemaBaseline.md) before upgrading.

The codec accepts one ledger version and rejects unknown fields, duplicate keys,
invalid references, unsupported versions and corrupt content objects. Admission
bounds bytes, depth, nodes, entries and decoded content before object decoding.
Equivalent state preserves the original bytes. Newly encoded state is deterministic
JSON with sorted map keys, meaningful array order, a trailing newline and no time
or machine-temporary fields. Journals keep their own encoders.

`StateStore.loadResolved()` supplies the existing skill/instruction inventory view
by projecting the ledger. This view is not a second stored graph and is never
saved as a lock. Native components and dependency relationships remain in the
ledger. Listings and diagnostics validate the same committed generation.
An unconfigured empty scope needs no resolved file; a declaration-backed empty
ledger remains valid.

Updates link the complete declaration and freeze one paired source result before
lowering. Restore uses only locked format/layout/resources and verifies every
rendered artifact. It never selects current producer requirements or refs.
Embedded inputs can reconstruct without their authoring tree; live edit skills
remain explicit live locations. Regional ownership is distinct from whole-file
freshness, and existing unmanaged equal values do not grant ownership.

`RetentionReferences` derives the complete source/resource closure, including
empty groups, container parents, other component domains and live
locations. The last skill's removal cannot prune resources still referenced by
instructions, native components. New materializations and pruning share
the configuration transaction. Source ref cleanup follows the committed closure
only after physical commit or recovery.

Tree content hashes exclude permissions. Resource entries and staging separately
verify regular-file execute flags. Pinned resource bytes, modes and locked renderer
outputs must agree before publication.

## State Transaction and Recovery

The scope's `transaction.json` is the sole persistent transaction owner for
installation targets, declaration, lock, deployment publication and
pruning. Its protocol accepts regular files, directories and symbolic links
independently of the declaration format. The declaration is published as the
source bytes its plan produced; the lock keeps its state encoder.

### Preparation and preconditions

Prepare captures presence, physical identity and content digest for declaration,
lock and affected targets. `TargetPrecondition`, `PathIdentity` and
`StatePrecondition` in `UpdatePreconditions.swift` bind those snapshots and
existing ancestry. Directory target snapshots include descendant identities.
Linked non-edit content is checked separately from its link; live edit content
remains live. Domain plans also validate source content and executable flags.

The scope writer lock covers recovery, preparation, retention and publication.
Recovery runs first. Apply checks the prepared evidence before retention, after
retention at commit entry, and after staging before publication. The journal's
expected preimages are the evidence the plan captured. Transactions without a state plan, such as deployment publication, do not
implicitly add declaration or lock preconditions. Domain hooks check
related inputs that the journal does not replace. State parsing consumes the
captured raw bytes, so decoded inputs and journal evidence describe the same
generation.

Changed bytes, including declaration comments or whitespace and target comments,
invalidate preparation. Another inode with equal bytes also invalidates a
captured target entry or directory descendant. Apply requires a newly prepared
plan and never rebases an old edit onto changed inputs.

Readers and writers serialize through `scope.lock`. Missing scope and target
ancestry is created with descriptor-relative operations. Parent directories are
synced before target mutation, including when an interrupted creator left a
visible entry. Empty ancestor directories can remain after a failed operation.
Successful managed directory creation uses mode 0700; files and locks use 0600.
Final file modes are set explicitly rather than inherited from the process
umask. Copies preserve their source modes, ACLs and extended attributes.
Materialized Antigravity project plugin copies clear POSIX write bits (`0o222`)
on regular files and ensure owner read, write and search mode bits (`0o700`)
on directories.

Directory permissions, inherited/default ACLs and other filesystem policy must
allow owner access to newly created entries. Core checks that access without
repairing the policy. Permission denial reports the affected path and asks the
owner to check directory permissions and default ACLs. Retrying does not bypass
the denial. Existing user content and metadata are preserved.

### Journal records

Journal version 2 uses logical roots `config`, `project-agents`, `state`,
`deployment`, `packages` and `cache` alongside native and skill roots.
Undo evidence and private staging stay on each destination parent's volume.
Disposable acquisitions never hold rollback evidence.
The root records its version, transaction UUID, scope identity, registered root
identities, transaction phase, operations, private containers, disposal
intent, shared physical footprint, reservation readiness and terminal finalization. A journal without this version, or with another version, is retained
unchanged. Recovery reports that it was written by another version and must be
recovered with the version that wrote it; it does not guess a compatible replay.

Paths are relative to named roots: scope state, registered agent installation
directories, registered instruction destinations and closed native routes.
Shared metadata destinations are derived by Core and cannot be requested as ordinary targets. The journal binds the state
directory, each root and every destination parent to its physical location and
identity. Registry boundaries resolve configured containers; descendants open
without following links. Symlinked journals or descendants, overlapping targets,
unregistered paths and copied or moved journals are rejected before replay.
Directory descriptors remain pinned.

Each operation records its path, install/delete action, expected preimage or
absence, parent identity, private container, sealed staged object, progress and
any conflict reason and retained locations. Object evidence contains device,
inode, type, SHA-256 digest, permission bits and executable status. Directory
evidence includes child identities and digests. Ordinary data replacements inherit the
existing regular file's metadata. Known sensitive files use private construction
for replacements, including ordinary byte edits. Undo restores the original object and its
metadata.

Each used target parent has one private container with a UUID-derived name and
mode 0700 on the same filesystem as its targets. The journal records the name
before `mkdir`, then records the container's physical identity before inserting
anything. Probes, extraction work and staging stay inside it. An identified
container owns all construction before publication: incomplete objects can be
disposed of as a whole without individual ownership evidence. Another writer has
no ownership claim on content inserted into this private transaction storage. An
unidentified container may only be removed with `rmdir` when empty; a nonempty
one is an unresolved conflict.

Construction is sealed once, and sealing is its only journal write. Snapshot and
content verification consume the same read bytes, and check the expected content
hash and executable flags. `ready` and that snapshot become durable together.
Changes after sealing are conflicts; recovery never refreshes a sealed snapshot
to adopt changed content.

Container entries are named by operation index and slot. `staged` holds a
creation's private staging. `exchanged` holds an exchange's private staging
until publication, then the displaced preimage, and after undo the published
object exchanged back out. `deleted` holds the object a deletion moved aside,
and `withdrawn` holds a published creation that undo moved aside. Displaced
preimages, the contents of `deleted` and `withdrawn`, and published objects are
user data. Their identity and digest remain mandatory evidence even inside a
private container. A container holding such slot objects receives complete
terminal disposal evidence after their expected distribution has been verified.

| Progress | Durable evidence and possible distribution |
| --- | --- |
| `queued` | Expected preimage and container name; construction is private and unsealed. |
| `ready` | Verified staged snapshot for an install; no publication intent. |
| `publishing` | Publication and temporary directory-write intent; objects can be prepared or installed. |
| `applied` | Rename parents and original directory modes synced; postimage and preimage verified. |
| `restoring` | Undo and temporary directory-write intent; installed or reverted objects can be present. |
| `restored` | Undo parents and original modes synced; restored target and remaining slot objects verified. |
| `cancelled` | Original modes restored; publication did not consume private staging. |
| `skipped` | Deferred ledger evidence matched its preimage. No replacement is staged. Commit and committed recovery require the original ledger. |

One operation-type/progress table defines every expected target and recovery
slot. Publication validation, rollback classification and disposal preparation
use that table. Before durable disposal intent, every expected slot object must
exist and match; absence cannot be treated as completed disposal.

Journal publication orders the new journal file barrier before rename, then the
parent directory barrier. Ordinary preimage files are synced once with their
parent barrier; tree synchronization syncs file contents and concentrates each
level's directory barrier after its children. On macOS a synchronization barrier
also uses `F_FULLFSYNC` to request a storage flush. During writable ancestry
traversal on proven single-store local APFS, each existing parent submits its
metadata with `fsync`. The last parent of each group flushes before it closes.
A group is bounded by the device and filesystem identities and by directory
creation checkpoints. Each parent receives its own barrier when the storage
topology cannot establish that guarantee. An anchored writer synchronizes the
project directory before acquiring the scope lock. Writers reuse the scope
descriptor from durable admission and revalidate the scope pathname and lock
identity. A shared resource captures ancestry access on the descriptors used
for admission and checks private metadata relative to the validated parent.

### Publication and concurrent writers

Atomic exchange and no-replace rename are checked before modifying any target,
preimage or state file. Before this check the transaction can only create
missing ancestry, its journal and its private containers. Probes run on
container objects on the actual publication device. A successful result is
cached by `st_dev` only for the rest of that commit; every commit probes its
devices again, because a device number can be reused after an unmount.
Unsupported primitives remove the journal and containers; empty missing ancestry
may remain. There is no replacing-rename fallback, including for declaration,
lock creation.

Only `EINVAL`, `ENOSYS`, `ENOTSUP` and `EOPNOTSUPP` mean unsupported. `EEXIST`
and `ENOTEMPTY` mean an existence conflict. Other failures retain their errno
and system reason. Probes and publication use the same classification.

| Expected destination | Publication |
| --- | --- |
| Absent | Persist the sealed inode and digest, then move it from the container with Darwin `renameatx_np(RENAME_EXCL)` or Linux `renameat2(RENAME_NOREPLACE)`. A concurrent creator keeps its bytes and inode. |
| Existing | Recheck the preimage, then exchange it with staging using Darwin `RENAME_SWAP` or Linux `RENAME_EXCHANGE`. The displaced object stays inside the container and is compared before confirmation. A mismatched preimage is retained as a conflict. |
| Deletion | Move the entry without replacement into the container's `deleted` slot, then verify its physical identity and digest. Disposal verifies that evidence again. |

Each operation checks its preimage before and again after its publication intent
becomes durable; a preparation already stale before the intent cancels from
`ready` without leasing or moving any object. Publication intent is durable
before rename. Both container and target parent are synced before `applied`
becomes durable. Replacement always retains a directory entry at the
installation path. The operation's complete target and recovery-object
distribution must match before confirmation and again before the commit marker.
The scope lock excludes cooperating writers; the atomic protocol also preserves
objects changed by editors that ignore it.

Read-only directory targets retain their final modes. Darwin and Linux require
write access to a directory to move it between parents, because the rename
updates its `..` entry. Before granting owner-write on a recorded inode,
`publishing` or `restoring` intent and the original permission bits are
durable. The transaction syncs the temporary mode, performs the atomic rename,
then restores and syncs the original mode before recording `applied`, `restored`
or `cancelled`. Only the recorded mode or that mode plus owner-write is admitted
while intent is active. Other modes and other inodes remain conflicts; ACL and
ownership denials are reported rather than bypassed.

### Recovery outcomes

Every mutating state operation first checks for an abandoned journal under the
scope lock, after taking any journal/request shared physical locks, finishes pending reference cleanup before
proceeding. Recovery never reads the declaration: journal and Git-reference
recovery complete even when `facet.yaml` does not parse, and orphaned mirror
locations come from the applied and committed ledgers, then from the mirror's origin.
Journal recovery selects and syncs a consistent generation before Git ref
reconciliation can release any ref. Pending Git-reference recovery also
reports `CoreError.transactionRecovered` when no journal remains. Retained refs
remain available while a journal conflict is unresolved.

Recovery treats any observed `transaction.json` as possibly renamed without its
directory barrier: before granting permissions, renaming objects or deleting any
resource it syncs that file and its parent, including on retry. Both journal names
must be readable and use the current schema. A lone verified unstarted
`transaction.new` owns no object and is discarded directly. An applying journal
reverses verified publications in reverse order. A committed journal completes
terminal disposal. Physical identity and digest distinguish a transaction's
publication even after rename but before `applied`. Another inode with identical
bytes remains external. Missing or changed evidence causes an unresolved
conflict; names and equal bytes never establish ownership. Other verified
operations can roll back while conflicted objects remain available.

Replacement undo exchanges a retained preimage only with the verified published
object and verifies the displaced object. An external replacement before or
during undo leaves both available versions and stops recovery. Deleted entries
return with no-replace rename, preserving an occupied original name. Creation
undo moves only a verified published object into its `withdrawn` slot and checks
it there. A retry recognizing an interrupted reverse rename repeats both parent
barriers before recording restoration.

Interrupted permission changes are restored by recorded inode, independently of
payload rollback. Changed payload bytes remain available. Restoration repeats the
mode barrier even when the original mode is already visible. A recorded directory
inode missing from every location the operation/progress table allows, or a mode
outside the original/temporary pair, leaves an unresolved conflict with the
original mode and intent retained.

Before disposal the journal persists terminal `committed` or `rolledBack` state
and the complete recovery-object evidence. A commit disposes immediately after
sealing that evidence; recovery first revalidates every target and container
against it. A separate global disposal intent then becomes durable. Only after
that intent may missing objects or descendants mean interrupted disposal.
Changed identities, digests or unexpected descendants in sealed disposal
evidence remain conflicts. Unpublished private construction is disposed of by
verified container identity. Links are never followed during deletion. Owner
access may be granted to directories being disposed of without changing
installed or restored metadata. Absent entries still receive a parent barrier.

After every container disposal barrier, the terminal journal durably records
`finalized = true`, retaining its `committed` or `rolledBack` phase. Only then
may it remove its reservations, sync their parents and remove the scope journal.
Recovery and diagnosis dispatch finalized records before constructing data roots
or parents: they validate scope and required coordination metadata only. Recovery
removes only that journal's metadata; diagnosis reports the terminal result and
pending cleanup without writes. A later writer's target, receipt and reservation
are left untouched, even when old data parents no longer exist.

Conflicts retain `transaction.json`, the available target objects and private
containers holding user data in their slots. Each conflicting entry records the
reason and scope-relative recovery locations. Doctor lists those reasons and
locations and asks for owner action; it does not promise that another write will
resolve them or provide a conflict-resolution command.

Recovery can itself be interrupted and repeated. Successful recovery reports
`CoreError.transactionRecovered` and callers retry the whole preparation.
Outcomes distinguish unchanged, committed and unresolved recovery and belong to
their journal UUID: recovering a cache publication cannot mark a later combined
update committed. Failure after a commit marker can still be unresolved if
recovery material changed. A committed failure is never described as rollback.

The public `StateStore.loadResolved()` in `KagomeCore` and
`loadDeclaration()` and `loadManifest()` in `KagomeManifest` are read-only, as
described below; the latter two require `import KagomeManifest`.
`loadDeclaration()` returns the complete typed symbolic declaration; `loadManifest()`
returns the complete `DeclarationDocument`, or `nil` for a
scope without state. Both can also throw the declaration's `ManifestFailure`.

### Private runtime materialization

Package callers obtain a `MaterializationTarget` from `StateStore` and prepare it
with `preparePrivateMaterialization`. Core admits only its registered file paths;
source-authoring and arbitrary external paths are refused. Current registrations
cover existing instruction-file destinations and the verified Claude MCP project,
local and user physical routes. `nativeTarget(for:)` accepts a closed
`NativeTargetRoute`; it grants no arbitrary external destination or regional
ownership. Native adapters still own regional editing and capability validation.

Callers pass the complete `footprint: Set<NativeTargetRoute>` to the existing
`withLock` or `withReadLock` boundary and retain that context around preparation.
Pending journal footprints are independently included before taking the scope lock. Preparation captures the target's physical identity, UID/GID, mode and ordered
ACL evidence, together with every existing physical ancestor. It does not call a
binding provider or renderer. A permissive existing file requires the caller's
explicit `changingAccess` intent, as does an existing owner-only mode that differs
from the intended 0600 (for example, owner execute). The prepared `accessChange` exposes its before
access and intended owner-only mode for the caller's report. This is part of the
prepared mutation, without a separate approval record. Missing ancestors may be
created by the transaction; their final identities and access are sealed before
staging. Existing ancestry, ACL, ownership or permission drift invalidates the
preparation. The prepared `accessFingerprint()` is a non-secret segment for the
complete displayed candidate fingerprint: it covers registered target, intended
owner, access/ancestry evidence, effective permission-change intent and local
receipt generation, and excludes binding values and materialized content digests.
It does not replace the enclosing candidate fingerprint or apply-handle lifecycle.

`FileTransaction.replacePrivate` queues a cold renderer and explicitly injected
`RuntimeBindingProvider` using the store's runtime environment. Binding names are
data, never commands supplied by a source. The same scope lock and sole journal
cover ordinary targets, private targets, declaration/lock updates and the local
receipt. Ordinary non-sensitive requests preserve their metadata behavior. A private
replacement uses its own independently sealed access rather than copying the
live target's metadata. Core verifies its private construction directory and an
empty owner-readable/writable file before resolving bindings or writing payload
bytes. It rechecks access before writing and publication. Arbitrary path-based
prepared producers are not a private materialization interface. Provider and
renderer failures have fixed diagnostics; returned values have no encoding and
redacted diagnostic/reflection representations.

The private `materializations.json` file in the scope directory stores only
registered target coordinates, materialization generation, registered-root
identity, materialized digest and access evidence. It contains no binding values,
source closure or declaration model. It is updated in the same transaction as
the target. A later ordinary byte replacement keeps both preimage and replacement
sensitive, constructs the replacement privately before its first byte and updates
the receipt from the sealed generation without invoking a provider. Region deletion
retains whole-file sensitivity while a file remains; whole-file deletion removes
the record in the same journal. Copy, link and arbitrary prepared producers cannot
replace a known sensitive file. Direct caller writes to the receipt
are refused. Corrupt, permissive or stale receipts stop mutation rather than
silently downgrading a known sensitive object. `materializationReceipt(for:)`
returns only the local generation and access metadata. A caller that knows from
its prior symbolic deployment that an existing target was materialized must set
`requiringReceiptForExistingTarget`; a missing receipt then stops preparation.
`expecting:` also binds a known local receipt generation. These expectations stay
local; host materialization data does not enter the portable declaration or
ledger. A freshly observed absent target has no sensitive preimage and can be
restored or removed while its stale receipt record is reconciled atomically.

Journal entries require preimage/replacement security classifications and the
necessary sealed access/ancestry evidence. Private container identity and access
are durable before payload construction. Missing security fields or older
journal versions require recovery with the writing version; there is no implicit
ordinary default or migration. Recovery consumes physical evidence only and
never invokes binding providers or renderers. Before restoring a sensitive
preimage, it verifies the destination ancestry, private container and preimage
access again, including after the restoration checkpoint. Unsafe or stale
access retains the journal and available private objects as a conflict.
Ordinary preimages keep their recorded metadata on rollback, including when a
private replacement had an explicit permission-change intent. Disposal validates
sensitive evidence before erasing retained objects.

Linux assessment applies POSIX ACL masks to named and owning-group entries;
default ACLs are captured and inherited access is checked on the actual created
inode. macOS assessment preserves ACE order/inheritance, ignores inherit-only
ACEs for the current inode, and refuses active content/control grants or relevant
denials whose principal membership cannot be proved without directory-service
lookups. Unprovable layouts fail without repairing host permissions. Traversable
ordinary ancestors are allowed when trusted ownership and effective replacement
protection hold; sticky protection is bound to the child owner. Root and same-UID
adversaries are outside this boundary. Snapshot capture may retry a transient
stat/ACL generation race; retries never refresh prepared or sealed evidence.

### Shared physical native targets

Claude local plugin settings use the primary checkout's
`.claude/settings.local.json`. Direct edits and local CLI commands share a
physical resource lock. Direct transactions also reserve that resource for
recovery. Project settings and installation rows remain specific to the
current checkout. When linked worktrees exist or ownership is uncertain,
retirement preserves shared toggles.

Claude project MCP uses project `.mcp.json` and remains scope-local. Claude local
and user MCP use the same `.claude.json`: a nonempty supplied `CLAUDE_CONFIG_DIR`
selects its parent, otherwise the supplied HOME does. Overrides must be absolute
filesystem directories; ambiguous relative roots are refused. This global configuration
root is distinct from the ordinary Claude skills/settings directory.

The opened parent's device, inode and kind plus the registered basename define
the coordination identity and total lock order. Pathname authorization and
freshness remain separate. HOME, route and path aliases do not split a physical
resource; replacing the file does not change its coordination identity. Private
metadata under that parent lives in `.agents-native/<physical-key>/`, containing
a persistent `lock`, authoritative private `receipt` and transient `reservation`.
The receipt records one physical file's generation, digest, root identity and
access evidence. Shared files have no second authoritative scope receipt.

Metadata, lock, receipt and reservation access are verified through opened
nofollow descriptors. A conflicting or unprovable domain stops publication.

Admission takes the union of requested routes and a bounded read of the pending
scope journal, deduplicates and locks shared resources in physical order, then
locks the scope. It rereads scope and footprint before any preparation callback.
An expanded footprint releases all locks and re-admits before callback delivery.
The thread-confined context spans preparation, apply, synchronous failure recovery
and disposal. Nested scope acquisition or upgrades are refused. Skill,
instruction and combined update mutations use this same boundary even
when only a pending journal requires shared coordination. Unrelated read-only
scope data does not acquire an absent shared footprint.

The sole scope journal durably records reservation intents before creating any
reservation slot. A journal-UUID-derived private temporary file is written and
synced, then published with no-replace rename and a parent barrier. All
reservations become durable before readiness and any target publication. A
half-written temporary slot is recognized by its exact durable intent and
verified private file metadata; cleanup does not decode partial bytes. Before
readiness, reservation-only recovery has no constructed data objects and disposes
only its intent-owned metadata. Unknown slots and malformed final reservations
are retained. Another scope reports the owner locator and journal UUID; it never
runs cross-project recovery or steals by PID, time or missing owner journal.
Ready non-finalized journals require their reservations to remain present.

The kernel locks last through finalization and metadata cleanup. A finalized
owner may encounter a newer reservation and leaves it untouched. Read-only paths
use existing locks and create no coordination directories, lock files, receipts
or reservations. They diagnose pending recovery without replay. External native
clients do not participate in these locks: preimage, digest, identity and access
changes cause freshness conflicts rather than overwriting client siblings.

Codex vendor commands and private receipt publishers share a separate advisory
lock at `.agents-host-commands/config.toml.lock` under the physical settings
parent. The host takes it before a brief scope read, runs the command with scope
and shared-resource locks released, and keeps the advisory lock through
readback. The Codex child inherits the locked open file description, so a child
that survives its parent continues to exclude writers until the last copy
closes. Managed writers try the host lock without waiting and retain it through
commit or rollback. A contended writer stops before publishing settings or a
receipt and can retry after the host lock is released.

E supplies the complete new/old deployment footprint and redacted composition;
F supplies exact owned-region edits and route semantics. These Core registrations
do not claim native parser, adapter or real-client acceptance.

### Read-only access

`ScopeAuditOperations` admits native routes and skill installation targets
from both graphs. Once admitted, the projections share one captured declaration,
lock and checkout record. The read validates that generation before returning.
Pending recovery selects a diagnostic result before parsing scope files.

Configuration preview additionally keeps all source acquisition temporary and never
creates persistent cache or shared coordination locks, retains content or invokes
a runtime binding provider. Exact cached objects are reused only through existing
read locks; missing objects and extraction are cleaned on every exit.

Non-applying skill and instruction operations, listings and previews take an existing shared lock, report pending recovery and never
replay it or create state files. With no lock, inspection rechecks for a new
lock or recovery marker before returning either its result or its error. A
writer causes that attempt to be discarded and retried under the shared lock.
Writers create the scope lock before mutation and never remove it. The scope
lock exists before the declaration is parsed, so a first writer that meets an
invalid `facet.yaml` reports its `ManifestFailure` after creating
`scope.lock`; invalid lock state stops the writer before the lock
exists.

The `load*` accessors follow the same rules and never create `scope.lock`.
Pending journals and Git-reference markers stop inspection with
`CoreError.recoveryPending`, whose description is the recovery diagnostic text
itself; a mutating operation on the scope performs the recovery. The
absent-declaration rule applies after this check. Doctor distinguishes pending
automatic recovery from an unresolved conflict requiring owner action, and skips
checks needing a consistent generation. Skill doctor uses `pending-recovery` or
`unresolved-transaction`; instruction doctor uses `pendingRecovery` or
`unresolvedTransaction`. Explicit multi-root instruction audits never write.
Corrupt or foreign-version journals remain available rather than being replayed.

### Git references and mirror locks

Mirror Git invocations pass `-c core.fsync=objects,reference,pack-metadata` and
`-c core.fsyncMethod=fsync`; durability settings never rewrite configuration.
Mirror configuration must be a regular file, checked before invoking Git. Before
a transaction publishes new pins, existing object bytes and object
directory entries are flushed as well. The retained ref, its parent, Git config
and HEAD, and mirror/cache directory entries are synced before the scope journal
can commit the baseline. This orders durable Git content before the durable
Git reference; power loss cannot publish a baseline ahead of its retained
content.

Before preparing a Git ref or changing ledger pins, the scope writes and
syncs `git-refs.pending`. Under the scope lock, reconciliation runs only after
the transaction has committed or journal recovery has selected and synced a
consistent generation. It removes only `refs/kagome-pins/<revision>` refs no
longer named by skills, instruction sections or prompt sections.
Loose-ref parents and packed refs are synced before the pending marker is
removed and its parent synced. The marker survives interrupted preparation or
cleanup, so the next mutating access repeats reconciliation against the
recovered state; refs needed for rollback remain until that state is durable.

Mirrors are exclusively owned by Facet. Each mirror has a per-source lock at
`cache/git/locks/<source-key>.lock`, created before cloning or first access. All
mirror reads and writes take this lock, including instruction listings and
cached revision inspection. Doctor uses only existing mirror locks; when one is
absent, cached revision inspection falls back to remote refs without creating
it. Scope mutations take the scope lock first, then the mirror lock; mirror
access never acquires the scope lock in reverse order. An instruction listing
can therefore populate a mirror before `scope.lock` exists while still
excluding concurrent recovery and mirror mutations.

Pending Git ref cleanup can leave mirror Git lock files that prevent safe fetch.
Recovery takes the mirror lock and validates and syncs their cleanup before Git
can proceed.

Git children explicitly inherit a duplicate of the mirror lock descriptor
allocated at 3 or above with `F_DUPFD_CLOEXEC`. Spawn file actions inherit that
duplicate without changing the parent's close-on-exec flags. Output pipe sources
also use descriptors above the standard streams before redirection; closed stdin
is connected to `/dev/null` in the child. Unrelated descriptors remain closed,
and the parent closes the temporary duplicates immediately after spawning. The
parent closes its lock descriptor without explicitly unlocking the shared open
file description. If the Swift parent is killed, a surviving Git child keeps the
mirror locked until it exits. Git automatic maintenance is disabled. Recovery
must acquire this same mirror lock before classifying Git `*.lock` files
(including `packed-refs.lock`) and the root `packed-refs.new` staging file as
abandoned. Within each mirror it validates all candidates as regular files
through directory descriptors, without following symlinks, before deleting any
candidate. It syncs lock-file deletions before retrying Git; the pending marker
also covers interruption of this cleanup. Live mirror users and surviving Git
children block recovery, so their Git locks and refs cannot be removed or
recreated beneath them.

Git runs with terminal and Git Credential Manager prompting disabled while
preserving the rest of the inherited environment. Failures identify the action
and source location rather than its mirror, staging or extraction paths; see
[process execution and errors](Package.md#process-execution-and-errors) for the
consumer error contract.

## Materialization and Installation

Git pins, downloaded artifacts and expanded artifact trees use private
journal-owned staging. The ledger groups Git resources by root source identity
and exact commit. The resulting pin includes the selected trees, link targets,
traversed links, and structural directories required to reach them. Structural
directories can be empty. Cache replacements and deletions publish in the same
transaction as deployments and the ledger.

The transaction streams file evidence for an ordinary directory preimage at an
admitted materialized pin. Recovery uses the journal's destination, the legal
slot layout and the recorded inode to identify that preimage. The same tree
and format limits apply to both evidence paths. Before the first publication,
the transaction removes prepared work and admits the terminal container reads
and journal encoding, including space to persist conflicts. Partial disposal
accepts surviving directories at their original mode or with owner access
added by disposal. It verifies every surviving entry through its opened
parent before unlinking it.

Each scope's cache contains:

```text
cache/
  mirrors/<source-key>.git/
  materialized/<source-key>/<full-revision>/
  artifacts/<sha256-hex>
  artifact-content/<sha256-hex>/
  locks/
```

A source key combines a readable prefix and the SHA-256 of its normalized ID.
A source has one bare mirror. Local discovery freezes the transport's ref and
HEAD advertisement and borrows the local object store in a temporary catalog.
Catalog refs retain their own namespace. Exact trees use a private archive
repository with a fixed unborn HEAD and committed attributes. The archive reader
walks committed tree entries before selecting paths. Stateful substitutions use
the full archive order, while extraction retains only the selected entries.
Replay checks selected hashes and compares coordinate-only support files with
their exact archive bytes.

A source session expands an address-stable workspace when discovery or replay
requires another path at the same pin. Looking up the repository root for
containment leaves the selection unchanged. Explicit root discovery and root
directory resources select the root recursively. Read-only operations keep
temporary acquisition disposable and leave mirrors and materialized pins
unchanged.

`link` points an agent's skill entry at verified cached content. `copy` installs
that content as a directory and rejects links escaping the installed subtree.
Links to content within the same project or user state root are relative, so
moving that root preserves them; external live edit links are absolute. `edit`
points directly at a live local skill without pin or hash and requires a source
without a requirement. Link and copy freeze non-Git local directories into embedded
resources that support cold restore; an explicit Git requirement needs a Git source.
Git-backed link and copy operations read committed trees, including when the source
has uncommitted changes.

Source listing and configuration previews use temporary acquisition and never
mutate persistent mirrors, refs, cache contents or locks. Inspection snapshots are
disposable and do not move an installed tree or write state or targets. Skill and instruction `add` discover choices through the read path when
no names or `all` are supplied, and for `listOnly`. Their discovery uses
disposable mirrors and locks, leaving the scope unchanged. Exact cached commits
can be extracted under an existing mirror lock without fetching. Pending
recovery stops selection discovery before source access. An automatic
single-item addition carries the normalized source ID and exact discovered name
into the writer path separately from user-entered names. Rediscovery must match
that identity or fail with an error asking the caller to retry; its content and
pin can refresh. Explicit names and `all` enter the writer path directly.
Applying captures the complete declaration and ledger baseline under the
admitted locks. One source session links the graph with independent retained pins;
freeze keeps its ledger and source mapping paired through real lowering. Physical
aggregation rejects incompatible contributions and prepares shared native documents
once. The synchronous prepared handle retains these borrowed resources and writer
locks while the consumer renders its report and applies it. Live edit content stays
live; its identity and usable metadata are checked instead of a content pin.

Preparation decides which pins will be created, replaced, kept or deleted.
The report fingerprint binds those decisions, the candidate closure and the
recorded generation of each pin that will move. A combined update can retire
expired pins or shrink an older pin to its verified closure. Filtered updates
prepare pins needed by the selected changes. Restore can recreate a missing
pin even when the deployed target already matches. The active and pending
closures protect authored live-edit links and verified editable directories
from pin deletion and replacement.

Apply revalidates state, targets and source evidence. It acquires required
Git objects and applies a single object-store barrier per mirror before
publishing the retention refs. One transaction stages pin changes, resource
capsules, selected targets, declaration, ledger, receipts and artifact pruning.
Private native outputs can seal final ledger evidence during staging. The
transaction then compares the final ledger to the captured preimage and skips
construction when they match. An equivalent ledger retains its bytes and inode.
A no-change apply returns receipts without an object-store barrier or transaction.

Commit outcome tracking is bound to the combined journal's UUID. Recovering a
separate cache publication cannot claim that the combined generation committed.
An uncertain commit-marker write is classified by validated recovery.
`UpdateApplyError` distinguishes confirmed unchanged and committed generations
from unresolved recovery, including failures during enclosing Git-reference
cleanup. A committed error must not be described as rollback. After process
death the next writer recovers and raises `CoreError.transactionRecovered`;
consumers retry the whole preparation. Previews reject pending recovery without
replay. See [Updates](Updates.md) for the public handle and error contracts.

Git object retention and materialized paths follow separate ledger edges.
Empty groups retain objects without creating pin
directories. Legacy self-contained Antigravity inputs retain their recorded
Git provenance and protect existing refs while replaying from the embedded
bytes. New Antigravity freezes use the same coordinate-only Git records as
other instruction targets. Filtered updates preserve an equivalent legacy
ledger when its rendered contributions and the selected state are unchanged.
The pending reference marker includes both deployed and pending generations
until recovery has selected a consistent ledger.

Both doctors inspect cached objects, local Git refs or remote ref advertisements
without fetching or populating caches. Local Git status disables optional locks
to avoid index refresh writes. Skill doctor reports pending recovery as a
`DoctorCheck` with ID `pending-recovery` and warning status. An unresolved
transaction uses `unresolved-transaction` and lists retained recovery locations.
It also reports missing installs, changed content and broken links, newer
matching Git resolutions and uncommitted changes in selected local source paths.
Instruction doctor verifies each locked input, including nested includes and
prompt inputs, separately from deployed output drift. Each ordinary target
uses its own input health to decide whether to inspect Markdown links.
`install` restores all recorded recipients and modes without changing lock
bytes. The consuming CLI controls presentation and user interaction.

## Ledger composition interfaces

`LedgerFreeze.freezeWithSources` returns the ledger and its ephemeral source map
from one linked result. Native lowering consumes that paired result inside the
source session. `LedgerReplay.withPreparedLowerings` seals artifact identities and
keeps all acquired resources alive through its callback. `withLockedResources`
replays a locked candidate with the same resource lifetime. Borrowed URLs never
escape into public reports or outlive a prepared handle's synchronous closure.
The production renderer table is explicit and format-versioned. Tests supply
separate renderers without registering production fallback behavior.

`StateStore.loadLedger()` returns the complete public ledger model without resolving sources or recovering transactions. `loadResolved()` returns the derived skill/instruction summary for domain consumers; it is never a persisted state format.
