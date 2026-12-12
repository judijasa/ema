# `ema upgrade` as the single post-create schema verb — Plan & Progress

Date: 2026-12-12
Repos: ema (this repo).

Derived from the 2026-12-11 cross-repo coordination artifact
`_my_notes_/meta-plan-upgrade-schema-packages.md` (ema, php_daas_framework,
simox, simox_cnf). This is the per-repo plan for ema.

## Decision

Make `ema upgrade` the single verb for every post-create schema change — new
schema packages, updates to existing objects, and destructive changes (both via
`rev/`) — while `ema create` stays first-time provisioning only. Schema
packages become **apply-once, tracked in `ema_revision`**, so the destructive
`CREATE OR REPLACE` convention is replaced by plain `CREATE` (`IF NOT EXISTS`
stays an optional, non-destructive guard — same collision tradeoff as doric).

### Why this is a data-safety fix, not just a convenience

`CREATE OR REPLACE TABLE` is destructive: re-running it drops and recreates the
table, losing its rows. Today `ema create` is create-only ("refuses when the
database already exists") precisely to avoid that re-run. Once `upgrade` starts
applying schema packages, it must never re-run `OR REPLACE` against a live
database — so packages move to plain `CREATE` + tracking, and live databases
are migrated by **backfilling** `ema_revision`, never by re-running the SQL.

This mirrors doric with the hazard inverted: doric's `IF NOT EXISTS` was
non-destructive, so migration was automatic (the first `upgrade` no-ops the
existing packages into the ledger); ema's `OR REPLACE` is destructive, so
migration must backfill instead. No database is dropped.

## Scope: PHP only (the Bash implementation is retired)

ema now has a single implementation:

- **PHP `bin/ema.php` + `src/Cli/*`** — the typed CLI, exercised by
  `tests/run.sh` (`test_revision_scaffold.sh`, `test_revision_apply.sh`,
  `test_mdb_prompt.sh`, `test_php_cli_phase3.sh`).
- **`ema`** (repo root) — a three-line launcher (`exec php bin/ema.php "$@"`)
  and the Composer `bin` entry, so consumers keep the stable `ema` name.

The 2549-line Bash implementation this plan originally mirrored was retired in
commit 34d730c ("Retire the Bash ema; delegate to the PHP CLI via a thin
launcher"), so the Bash half of the original lockstep scope is dropped: every
change below lands in PHP only, and the shell tests exercise it through the
`ema` launcher. The meta-plan's "`Sql`" is `src/Cli/Support/Sql.php`.

## Mechanism & data ownership

| Artifact | Owner | Role |
|---|---|---|
| `create` / `upgrade` / tracking code | ema | apply new packages + revisions, record guids in `ema_revision` |
| `ema_revision` (guid, name, applied_at) | target DB | checklist of applied package + revision guids |
| `pkg/*/upgrade.sql`, `srv/*/upgrade.sql` | each repo | plain `CREATE` (optional `IF NOT EXISTS`), never `OR REPLACE` |

Reuse `ema_revision` unchanged (no schema change): `guid VARCHAR(16)` +
`name VARCHAR(255)` already fit both. Package guid = the trailing 16 chars of a
`<name>-<GUID>` ref (`substr($ref, -16)`); revision guid = the trailing 16 chars
of a `<date>-<name>-R0<GUID>` ref (`substr($rev, -16)`). New `ema schema`
packages carry an `S0` prefix (16 chars total), legacy packages a plain 16-char
hex guid — both fit.

## Tracking model

`ema_revision` (DDL unchanged):

```sql
CREATE TABLE IF NOT EXISTS ema_revision (
    guid       VARCHAR(16)  NOT NULL,
    name       VARCHAR(255) NOT NULL,
    applied_at TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (guid)
);
```

- Packages record `name = <name>-<GUID>` (e.g. `items-2A3B4C5D6E7F8091`).
- Revisions record `name = <date>-<name>-R0<GUID>` (e.g. `2026-10-26-items-R0…`).
- **Track after success only**: run the DDL, then INSERT the row. A mid-way
  failure leaves the guid unrecorded → the package/revision is re-runnable
  (same contract as today's `applyRevisions`).

## Apply modes

| verb | behavior |
|---|---|
| `create` (fresh) | bootstrap + apply schema packages **per-package, tracking each guid**; revisions not applied |
| `upgrade` (existing) | verify consistency, then apply **new schema packages first** (guids absent from `ema_revision`), **then pending revisions**; skip recorded |
| `sandbox` (dev) | schema-only, **untracked** — unchanged (disposable, create-only) |

Sandbox stays untracked (`Connection::applyPkgGraph` → concatenated
`buildSchemaSql`, no `ema_revision`) — consistent with `test_revision_apply.sh`'s
"`sandbox build did not create ema_revision`" assertion. Its always-fresh
database makes plain `CREATE` safe there.

`upgrade` applies packages before revisions: a brand-new package may define a
table a pending revision then alters.

## Changes

### PHP — `src/Cli` + `bin/ema.php`

- [x] `src/Cli/Support/Sql.php` — added `applySchemaPackages(Connection, string
      $dbname, list<string> $packages, bool $verbose)`: ensures `ema_revision`,
      then per topo-ordered package, skips if `substr($pkg, -16)` is recorded,
      else runs that package's `upgrade.sql` wrapped in
      `SET FOREIGN_KEY_CHECKS=0;` … `=1;` with `{{dbname}}` filled, then
      INSERTs the tracking row. The `ema_revision` DDL moved into a shared
      `ensureTrackingTable()` (plus an `appliedGuids()` read and a `fkWrapped()`
      helper shared with `buildSchemaSql`); `applyRevisions()` now uses the same
      three. A package with no `upgrade.sql` (a grouping package such as
      `demo`) is still recorded, so it is not re-walked on every upgrade.
      `baselineRevisions()` records the reachable revision chain (guid only, no
      DDL) — `create` uses it to leave a fresh database's ledger at the revision
      head.
- [x] `src/Cli/Command/Upgrade.php` — discovers **packages** via
      `build_dependency_graph_roots($defs['dependencies'])->topological_sort()`
      and **revisions** via
      `build_revision_graph_roots($defs['dependencies'])->topological_sort()`;
      early-returns only when both are empty ("No pending changes."); verifies
      consistency with `verifyUpgradeConsistency`, then applies
      `applySchemaPackages` then `applyRevisions`; the "Schema packages are NOT
      applied" wording is gone from the help text and docblock.
- [x] `src/Cli/Command/Create.php` — primary path only (replica path restores a
      snapshot, never applies packages): the single `buildSchemaSql` +
      `runRootSql` apply is replaced by `applySchemaPackages` (the package list
      is computed once via `build_dependency_graph_roots($deps)`), then
      `baselineRevisions` records the revision chain (computed once via
      `build_revision_graph_roots($deps)`) without running DDL. `buildSchemaSql`
      is kept for `--dry-run`, which also lists the baselined revisions. Help
      text updated: the "There is no reapply/upgrade surface" wording is
      replaced by a pointer to `ema upgrade` and the plain-`CREATE` rule, plus
      the baseline-at-create note.
- [x] `src/Cli/Command/Revision.php` — always scaffolds an empty `upgrade.sql`
      (the first-revision verbatim copy of the package's `upgrade.sql` is
      gone); help text updated.
- [x] `src/Cli/Support/Connection.php` — `applyPkgGraph()` docblock no longer
      claims `CREATE OR REPLACE`: it is the untracked, disposable-sandbox apply.
      Added `dumpSchema()` (a `--no-data` `mariadb-dump` with the root/sudo
      fallback) for the consistency gate's structural clone.
- [x] `src/Cli/Support/Sql.php` — added `verifyUpgradeConsistency()`: when there
      are pending revisions, it builds a fresh schema from the packages on one
      scratch database and, on another, replays the pending revisions over a
      structural clone of the existing database, then diffs the two
      structure-only `mariadb-dump` outputs after normalizing out volatile
      values (see `normalizeDump()`). Divergence (an unmirrored revision, or a
      drifted database) throws and refuses the upgrade; the scratch databases
      are always dropped, and the real database is never mutated.
- [x] `src/Cli/Help.php` — `upgrade` summary line →
      "Apply pending schema packages & revisions to an existing database".

### Bash — `ema` (shipped)

- [x] **Not applicable** — retired in 34d730c. `ema` is now a thin launcher over
      `bin/ema.php`, so `_cmd_create` / `_cmd_upgrade` / `_cmd_revision` /
      `_apply_revisions` / `show_help` no longer exist. The launcher needed no
      change: it forwards `"$@"` and the PHP CLI carries every behavior above.

### Package conversion

- [x] `pkg/items-2A3B4C5D6E7F8091/upgrade.sql` — `CREATE OR REPLACE TABLE items`
      → `CREATE TABLE items` (plain; tracking makes the re-run guard
      unnecessary).
- [x] `pkg/demo-1F2E3D4C5B6A7980/` — no `upgrade.sql` (a grouping package with
      only a dependency on `items`); nothing to convert.
- [x] `srv/test-D01B9X95PUIWQ60Q/upgrade.sql` — untouched: it is the database
      bootstrap (`CREATE OR REPLACE DATABASE`), not a schema package.

### Docs

- [x] `README.md` — Revisions section: `ema_revision` tracks packages +
      revisions; `upgrade` applies new packages then revisions; `ema revision`
      no longer copies the package's `upgrade.sql`; a package's `upgrade.sql` is
      plain `CREATE`, never `CREATE OR REPLACE`. Lifecycle section: a schema
      change no longer means "delete + recreate" — new packages apply via
      `ema upgrade`. Command-reference rows for `revision` and `upgrade`.

## Tests

- [x] `tests/test_php_cli_phase3.sh` — `upgrade` on an empty graph prints
      "No pending changes." (and never provisions); a graph with a package but
      no prod instance still refuses with the no-instance error; the sandbox
      build creates no `ema_revision`; the create-path mirror applies the
      package then baselines the revision (2 rows, `rev_check` absent — no DDL
      ran) and asserts the baseline name; `applyRevisions` then records the
      revision on the existing database (package + revision); a second pass over
      both is a silent no-op; `revision` scaffolds an empty `upgrade.sql`.
- [x] `tests/test_revision_scaffold.sh` — the first-revision assertion flipped:
      `rev1/upgrade.sql` is empty, not a copy of the package's DDL.
- [x] `tests/test_revision_apply.sh` — unchanged; it keeps the sandbox
      "no `ema_revision` / no revision SQL" assertions and drives
      `applyRevisions` (its rev1 `upgrade.sql` is written by the test, so the
      empty-scaffold change does not affect it).
- [x] `tests/test_upgrade_consistency.sh` — a package `items_table (id)`, a
      pending revision `ALTER … ADD COLUMN name`, and a recorded package guid
      (the `create` mirror). With the package still at `(id)` the gate refuses
      (message contains "inconsistent", the real database and ledger are
      untouched, scratch databases are dropped); after mirroring `name` in the
      package's `CREATE`, the gate passes — and still never applies the
      revision to the real database.
- [x] `tests/run.sh` — green: all five scripts pass through the `ema` launcher.
- [x] `vendor/bin/phpstan analyse` (level max) — clean.

## Resolved decisions

- **Tracking** — reuse `ema_revision` for packages and revisions; no schema
  change (`guid VARCHAR(16)`, `name VARCHAR(255)` already fit both).
- **Guard** — `IF NOT EXISTS` is the only non-destructive re-run guard in
  MariaDB; `OR REPLACE` is dropped from schema packages.
- **`rev/` is DDL-only** — a revision carries `CREATE` / `ALTER` / `DROP`
  (schema change) only; data migrations (`INSERT` / `UPDATE` / `DELETE`) are not
  schema changes and are never registered in `rev/`. The package/revision
  consistency diff therefore compares structure, not data.
- **Track-after-success** — INSERT the tracking row only after the package DDL
  succeeds (mirrors `applyRevisions`); a mid-way failure leaves it re-runnable.
- **Order** — `upgrade`: packages first, then revisions (a new table may be
  referenced by a pending revision).
- **Sandbox** — stays schema-only + untracked (disposable, create-only).
- **`create` + revisions** — `create` applies and records the packages, then
  **baselines** the reachable revision chain: each revision guid is recorded in
  `ema_revision` without running its DDL, because the packages already encode
  the post-revision shape. A fresh database is at the revision head when
  `create` returns — no immediate `upgrade`, no backfill. This makes the
  "revision is mirrored by the equivalent package change" policy a hard
  contract: a revision not reflected in a package is silently missing from a
  fresh database.
- **Pre-upgrade consistency gate** — when there are pending revisions, `upgrade`
  verifies on two scratch databases that a fresh package build equals the
  existing database with the pending revisions applied. The comparison is a
  structure-only `mariadb-dump` diff (tables, columns, indexes, foreign keys,
  views, triggers, routines and events — never data) with volatile values
  normalized out by `Sql::normalizeDump()` (`AUTO_INCREMENT`, the dump
  account's `DEFINER`, event `STARTS`/`ENDS`) and `ema_revision` excluded via
  `--ignore-table` at clone time. Divergence — an unmirrored revision, or a
  drifted database — refuses the upgrade before anything is applied; the
  scratch databases are always dropped and the real database is never touched
  during the check. The blacklist is MariaDB-version-sensitive: a new volatile
  token introduced by a MariaDB upgrade surfaces as a spurious refusal (the
  gate fails closed), so review and extend the blacklist after upgrading.
- **"No pending changes." scope** — an empty graph is the only case decidable
  without connecting; once a package is in the graph, `upgrade` must reach the
  database to know whether its guid is recorded (it still never provisions).

## Open items

- **Live-DB migration** — ema has no live databases of its own to backfill (its
  `pkg/` are demo/test fixtures). The backfill SQL for real databases (`simo`)
  lives in simox's per-repo plan, not here.
- **`create` dry-run shape** — dry-run keeps the concatenated `buildSchemaSql`
  output; the real apply goes per-package. DDL content is identical (only the
  FK-guard wrapping differs per package). Revisit only if dry-run must be
  byte-identical to the real apply.
- **Bash/PHP cut-over** — resolved: the cut-over landed in 34d730c, before this
  plan, so there is no longer a second implementation to keep in lockstep.
