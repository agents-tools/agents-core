# Unified plugin declarations

A plugin has one identity in the component graph. The mode determines whether
the host loads a plugin or the linker expands selected members. A marketplace
`pluginId` implies `mode: host`. A bundle with `source` and `path` requires
explicit `mode: host` or `mode: components` so author intent survives migration.
Groups, conditions, producer exports and source selection use the same linker.
Marketplace IDs carry declaring-source provenance without a resource pin.
External bundles use frozen resources in `agents.resolved`.

## Execution and ownership

| Host | Scope | Publication |
| --- | --- | --- |
| Antigravity | project | Register a live workspace path for `source: "."` or copy an external bundle read-only under `.agents/local-plugins/` and register it in `.agents/plugins.json`. Marketplace IDs require user scope. |
| Cursor | project | Edit the selected JSONC setting for a catalog ID or a Git bundle at its locked commit. |
| Cursor | user | Publish a local bundle and bind its physical directory and tree digest to a receipt. |
| Gemini CLI | user | Publish the extension directory under `~/.gemini/extensions/`. |
| Claude Code | user, project, local | Use the vendor marketplace and the selected enablement scope. |
| Codex | user, project | Use vendor installation and scoped configuration. Project cleanup retires the project toggle and preserves the global cache. |
| Antigravity | user | Use the vendor validation, installation, enablement and OAuth lifecycle. |

Install, update apply and plugin sync apply publish file changes and retire
owned outputs with checkout state in one `FileTransaction`. A global disable
can coexist with project enablement in Codex and project or local enablement
in Claude Code. The [configuration boundary](ConfigurationApplication.md)
keeps vendor commands out of plain install. Only explicit plugin sync or
install with `--sync-plugins` reconciles vendor state. Removing a declaration
leaves vendor installations unmanaged and visible in `plugin list`. Uninstall
requires an explicit cleanup request. Host plugins remain executable inputs
for organization policy.

## Migration

`agents manifest migrate` preserves implicit component expansion by writing
`mode: components` and converts host registrations to `mode: host`. Cursor
user bundles and Gemini CLI user extensions retain their host directories.
A standalone Claude bundle requires a verified matching marketplace entry.
Without one, migration stops before writing the declaration or changing
ownership. Supply a marketplace mapping or explicitly select component
expansion after reviewing the members.
