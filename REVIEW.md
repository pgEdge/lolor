# Reviewing a change to lolor

lolor replaces PostgreSQL large objects with an implementation that logical
replication can carry. It renames the `pg_catalog` large object functions for
the whole database and installs its own, stores the data, the metadata and
the comments in `lolor.pg_largeobject`, `lolor.pg_largeobject_metadata` and
`lolor.pg_largeobject_description`, generates OIDs that carry the
`lolor.node` number so nodes never collide, guards its own drop, and ships
migration from and to native large objects plus the extension upgrade
scripts. It must be preloaded and is not trusted. A mistake here corrupts
user files silently, breaks every large object call in a database, or leaves
a database that can neither drop nor upgrade the extension, which is why the
bar is high. Review a change assuming it has a defect until you have checked
the places one would hide.

## How to run a review

- On demand, in a Claude Code session: `/lolor-commit-review`. It reads the
  staged change and reviews it against this file.
- As a pre-commit gate: the `lolor-commit-review` skill installs a git hook
  (`.claude/skills/lolor-commit-review/scripts/install-hook.sh`) that hands
  the reviewer the staged change and the committed copy of this file. It is
  opt-in and off by default; enable it with `git config --global
  lolor.commitReview true`, or for one commit with `LOLOR_REVIEW=on`.
  `LOLOR_REVIEW=skip` bypasses one commit while it is on.
- By hand: work through the checklist below against the diff and the code
  around every hunk.

This file is the one place the checklist lives. The skill under
`.claude/skills/lolor-commit-review` holds only the hook mechanics and the
output format the hook parses.

A diff alone is not enough. It rarely shows the lock, the transaction state,
the snapshot or the `#if PG_VERSION_NUM` branch that decides whether the
change is right, so open the functions around each hunk before judging it.

## What to check, in this order

1. **Correctness against PostgreSQL semantics.** lolor mirrors core's
   `inv_api.c` and `be-fsstubs.c`. For every call into core and every copied
   piece of core logic, check the real contract in the versions lolor
   supports (16 and later): locks held and released, catalog versus
   transaction snapshot, `CommandCounterIncrement()` before a read that must
   see an own write, memory context lifetime, `ereport` levels, and anything
   that differs between majors. A change that is right on 17 and wrong on 16
   is wrong.
2. **Large object data integrity.** Page numbering, `LOBLKSIZE` boundaries,
   partial last pages, writes past the end, `lo_truncate` and the 64-bit
   variants, seeks past the end, reads of a hole, and concurrent writers to
   one object. Anything that can return the wrong bytes, drop a chunk, or
   leave metadata that disagrees with the data is critical.
3. **Descriptor and transaction state.** Open descriptors across COMMIT,
   ABORT and subtransaction abort (the xact and subxact callbacks), the
   relcache invalidation callback, snapshots registered for read
   descriptors, and anything done on a relation after it was closed.
4. **OIDs, ownership and privileges.** New OIDs must embed `lolor.node` and
   must not collide with native large objects or across nodes. Owner, ACL
   and comment handling must match what the native functions do, including
   `lo_compat_privileges` and the server-file functions, which are superuser
   or role gated. Objects in lolor storage have no `pg_shdepend` rows, so a
   path that depends on them, or adds them, needs `check_orphans()` and
   `fix_orphans()` to stay right. A missing check is high; a privilege
   escalation is critical.
5. **Switching between the native and the lolor functions.** The renames in
   `pg_catalog` affect every session in the database. Check `enable()` and
   `disable()`, the no-other-sessions rule and `lolor.allow_other_sessions`,
   the lock that the large object calls and the switch share, the check that
   a session still calls the functions in use, the preload requirement, and
   the match between the loaded library and the installed version. Nothing
   may let a session read or write the store that is no longer in use.
6. **Drop.** The drop guard, the refusal while objects remain in lolor
   storage or while the lolor tables are replicated, and
   `lolor.allow_unsafe_drop` with the restore of the native names. After any
   drop path the native `lo_*` functions must work again.
7. **Migration.** `migrate_from_native()` and `migrate_to_native()` in both
   directions: owners, ACLs and comments kept, OIDs kept, nothing left in
   both stores or in neither, the locks and the slot check, and the rule
   that migration is local to a node and is not replicated. Check what
   happens when it fails midway, and when two nodes hold different objects
   under one OID.
8. **Install and upgrade.** A new release needs a new
   `lolor--<old>--<new>.sql`, listed in the Makefile with the other
   scripts, a `default_version` bump in `lolor.control`, and a release
   note. A change to a script that was released is a defect. The upgrade path from every
   released version must reach the same objects as a fresh install, and the
   dump, restore and `pg_upgrade` paths the TAP tests cover must still work.
9. **Replication.** The lolor tables must stay replicable: primary keys,
   nothing written outside them that a subscriber would need, nothing that
   assumes the OID exists on the other node before the metadata row
   arrives, and nothing that runs from an apply worker when it must run
   only from a client session. Streaming replication and promotion of a
   standby count too.
10. **Version guards.** Every `#if PG_VERSION_NUM` branch: is the code
    reachable on that version at all, does the other branch still compile,
    and is a renamed core symbol handled on every major it changed in.
11. **Tests.** A fix without a test that fails before it and passes after it
    is incomplete unless the commit says why none is possible. The
    regression test is `sql/lolor.sql` with `expected/lolor.out`; the TAP
    tests live in `t/` with a number no other test uses and are run through
    perltidy. Check that the test exercises the changed path and does not
    depend on timing.
12. **Project conventions.** Comments short, factual, PostgreSQL style, no em
    dashes anywhere in code, comments, SQL, tests, docs or messages.
    pgindent layout. Commit subject: one capitalized line ending with a
    period, prefixed `Issue (#N): ` when it fixes a GitHub issue, body in
    plain paragraphs explaining the problem and the fix, no attribution
    trailers (no `Co-Authored-By`, no "Generated with"). User-visible
    changes documented in `README.md` and under `docs/`.
13. **Scope.** Changes mixed into the commit that the message does not cover.

## How to judge

Be concrete and adversarial. For each finding, show the line, state what
happens (the sequence of events, the input, the version), and what the
consequence is. "Could be a problem" is not a finding; "on PG 16 this reads
the metadata row with the catalog snapshot after the same transaction
updated it, so the owner check sees the old owner" is. If you reject, say
exactly what change or evidence would make you approve. If you approve, say
what you checked and found sound, because an approval with no evidence is
the same as not reviewing.

Do not pad. Do not list style nits ahead of correctness. Do not soften a
rejection because the change is small, the author is senior, or the commit
message sounds confident. Do not approve to be agreeable.

## Verdict

Report a single `APPROVE` or `REJECT`, a one or two sentence summary, the
findings most severe first (file:line, what happens, consequence, fix), what
you checked and found sound, and whether the commit message is accurate.

Severity: critical = corrupted or lost large object data, a privilege
escalation, a database where large object calls or DROP EXTENSION no longer
work; high = a backend crash, a wrong result on some supported version or
configuration, a broken upgrade or migration path; medium = correctness that
needs an unusual condition, or a test that proves nothing; low = convention.

Reject on any finding of medium severity or above, on a fix with no test and
no stated reason, and on a commit message that misstates what the change
does. Approve only when you have opened the surrounding code for every hunk.
