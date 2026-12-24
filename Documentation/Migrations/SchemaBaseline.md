# Pre-1.0 schema cutover

The current binary reads a single version 1 format for ledgers, checkout state,
materialization receipts, source reservations and transaction journals. Keep
the previous binary available until verification succeeds.

1. Pause automatic updates, hooks and other writers. Check both
   `transaction.json` and `transaction.new` in `~/.agents/` and in every
   active project's `.agent/`, including linked checkouts. Recover any pending
   transaction with its writing binary. Stop if either file remains.
2. Inventory every managed native container from the old `installed.json` and
   `agents.resolved` files. Record original paths and device and inode numbers.
   Keep the declarations, source archives and retained objects intact. Suspend
   cache pruning through verification or rollback.
3. Create a private quarantine directory on each affected filesystem, outside
   the managed trees. Use same-filesystem renames (`mv`) to preserve device and
   inode identity. Keep a mapping of original paths to unique quarantine paths
   and verify identities after each move. Move all of the following when present.

   - `~/.agents/agents.resolved`, `~/.agents/cache/installed.json`,
     `~/.agents/materializations.json`, `~/.agents/cursor-host-plugins.json`
     and `~/.agents-source-recovery/`.
   - Each host's `.agents-native/*/receipt` and each project's
     `.agent/agents.resolved`, `.agent/cache/installed.json` and
     `.agent/materializations.json`.
   - All inventoried managed container directories, including managed entries
     in `~/.cursor/plugins/local/` and `<project>/.agents/local-plugins/`.
     Leave unmanaged siblings in place.
4. Install the new release. Run `agents update` or `agents install` in each
   scope to regenerate state and establish ownership. Verify with `agents doctor`
   in every scope. Check user plugin sync with
   `agents plugin sync --scope user --apply`, run `agents doctor --scope user`
   and verify a fresh linked checkout's post-checkout hook.
5. On failure, stop writers, resolve any new pending journal with its writing
   binary and set aside newly created state and containers separately. Restore
   the previous binary and rename every quarantined item back to its original
   path on the same filesystem. Verify device and inode identities and run
   `agents doctor` with that binary to confirm restored ownership in every scope.

Resume writers only after verification. Delete quarantine data only after the
cutover or rollback has been verified.
