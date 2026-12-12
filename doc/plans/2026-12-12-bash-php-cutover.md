# Bash → PHP cut-over — Plan & Progress

Date: 2026-12-12

## Objective

Complete the deferred Bash→PHP cut-over: make `bin/ema.php` + `src/Cli/*` the
**sole** shipped implementation, and retire the 2549-line Bash `ema`. The stable
entry names — `vendor/bin/ema` (Composer) and the in-tree `ema` (dev shell) —
must keep working, now delegating to the PHP CLI through a thin launcher.

This is prerequisite work: the schema-packages feature
(`2026-12-12-upgrade-schema-packages.md`) then lands PHP-only, dropping its Bash
checklist.

## Background & Motivation

- `dee7517` (2026-10-26) landed the full typed PHP rewrite in one commit; the
  cut-over was explicitly deferred ("decide whether `bin/ema.php` becomes the
  shipped `vendor/bin/ema` shim ... Not part of Phase 3").
- Since then Bash + PHP have been maintained in lockstep
  (`3613ac7`, `d67a668`, `51f9600`, `d0217eb`) with no divergence — pure drag.
- The PHP rewrite removes the `jq` runtime dependency: `src/Cli` uses
  `sort_schemas.php` in-process; `jq` is consumed only by the Bash `ema`.

## Scope & Impact

Changed:
- `ema` (repo root) — Bash implementation → thin launcher.
- `flake.nix` — drop `jqPkg` (no longer used).
- `README.md` — "in-tree `ema` script" wording.
- `tests/test_revision_apply.sh` — rewrite to drive the PHP path.
- `tests/test_mdb_prompt.sh` — drop the redundant Bash-parity branch.
- `tests/run.sh` — add `test_php_cli_phase3.sh`, keep rewritten scripts.
- New plan doc (this file).

Unchanged (already complete/correct):
- `bin/ema.php` + `src/Cli/*` (all 15 verbs, self-locating entry).
- `composer.json` (`bin` already `["ema", "bin/dev/init-cluster.sh"]`).
- `bin/dev/init-cluster.sh`, `pkg/`, `srv/`.
- `bin/dev/shell-enter.sh` — its `./ema stop -q` and `$PWD`-on-PATH keep working.

Consumer impact: `vendor/bin/ema` and `vendor/bin/init-cluster.sh` names are
unchanged. The only behavioral removals are the test-only `EMA_SOURCE_ONLY=1`
source hook and the `jq` dependency.

## Proposed Solution (chosen: Option A — thin launcher)

Replace the Bash `ema` with a launcher that `exec`s `bin/ema.php`, keeping the
`ema` filename so the Composer proxy name is stable:

```bash
#!/usr/bin/env bash
# Thin launcher for the typed PHP CLI (bin/ema.php + src/Cli).
#
# `ema` is the only executable entry point shipped to consumers (Composer's
# `vendor/bin/ema` symlinks here). It exists solely to keep that stable entry
# NAME while delegating to bin/ema.php, which self-locates src/ from __FILE__.
# Keeping this file named `ema` (no extension) preserves the Composer bin proxy
# name; bin/ema.php keeps its .php extension for editor/phpstan ergonomics.
exec php "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/bin/ema.php" "$@"
```

Why it works:
- In-tree: `BASH_SOURCE[0]` = `./ema` → `readlink -f` → repo root → `bin/ema.php`.
- Via Composer: `vendor/bin/ema` symlink → `readlink -f` resolves to
  `vendor/judijasa/ema/ema` → package root → `bin/ema.php`.
- `bin/ema.php` self-locates `src/` from `__FILE__`, so no `EMA_LIB` export is
  required.

## Alternatives Considered

- **B (rename `bin/ema.php` → `ema`):** zero Bash, single PHP entry. Rejected:
  loses the `.php` extension (editor/phpstan auto-detection), and every
  `bin/ema.php` reference in tests/docs must move.
- **PHP shim (`ema` requires `bin/ema.php`):** no Bash, but an indirect
  `require` and still a second file. Launcher is simpler and matches
  `bin/ema.php`'s own header comment ("the shim execs this file").

## Implementation Steps

1. **`ema`** — replace the Bash implementation with the launcher above. Verify
   the exec bit is preserved (`chmod +x ema` if needed).
2. **`flake.nix`** — remove `jqPkg = pkgs.jq;` and its use in `commonPackages`.
3. **`README.md`** — "Standalone template usage": "the in-tree `ema` script and
   `src/`" → "the in-tree `ema` launcher, `bin/ema.php`, and `src/`".
4. **`tests/test_revision_apply.sh`** — rewrite to drive the PHP path. Drop
   `EMA_SOURCE_ONLY=1 source "$EMA"` and the Bash helpers; assert the same
   invariants through `bin/ema.php` / `Sql::applyRevisions` against a sandbox
   socket (sandbox build does NOT create `ema_revision`, does NOT apply revision
   SQL). Remove the `jq` dependency in the test.
5. **`tests/test_mdb_prompt.sh`** — remove the `EMA_BASH` / `check_cli bash` /
   `check_sandbox bash` branches; keep the checks driven via `$REPO_ROOT/ema`
   (now the launcher) so the shipped entry point is still exercised.
6. **`tests/test_revision_scaffold.sh`** — no assertion change (works via the
   launcher); optionally update the `EMA` variable comment. The revision-copy →
   empty flip belongs to the schema-packages feature, NOT this task.
7. **`tests/run.sh`** — final list: `test_revision_scaffold.sh`,
   `test_revision_apply.sh` (rewritten), `test_mdb_prompt.sh`,
   `test_php_cli_phase3.sh`.

## Verification & Testing

- `vendor/bin/phpstan analyse --no-progress` (level max) — clean (no PHP edits,
  but confirms baseline).
- `tests/run.sh` — green (now PHP-under-the-hood).
- `tests/test_php_cli_phase3.sh` — green.
- Manual smoke (dev shell): `nix develop`, then `ema --help`, `ema status`,
  `ema inspect`, `ema sandbox pkg/demo-1F2E3D4C5B6A7980 -n`,
  `ema stop -q`, `EMA_TARGET=sandbox ema mdb test`.
- Composer packaging smoke: in a temp consumer, `composer install` (VCS repo
  pointing at this repo), verify `vendor/bin/ema` resolves to the PHP CLI and
  `vendor/bin/init-cluster.sh` exists.
- **Parity gap (flagged, not a code change):** replica `create --from-snapshot`
  is untested in PHP (needs sudo + systemd + `mariadb-backup`). Do a read-only
  parity review of `Create::createReplica()` vs the retired `_cmd_create_replica`;
  accept documented risk or log a follow-up.

## Migration & Rollback

- No data/DB migration — this is a dev-tool cut-over.
- Rollback: `git revert` the commit; the Bash `ema` is restored from history.
- Consumers: entry names unchanged; behavior parity is the acceptance criterion.
  The only removals are `EMA_SOURCE_ONLY` (test-only) and `jq`.

## Follow-on

After this cut-over lands, trim the Bash checklist from
`doc/plans/2026-12-12-upgrade-schema-packages.md` (the feature becomes
PHP-only) and proceed with that plan.

## Status

Complete (2026-12-12). All steps landed and verified: launcher works in-tree
and through a Composer consumer (`vendor/bin/ema`), `jq` dropped from
`flake.nix`, phpstan clean, `tests/run.sh` green (4 scripts, now including
`test_php_cli_phase3.sh`). Replica parity review (read-only): `Create::createReplica()`
is a faithful port of the retired `_cmd_create_replica()` — no code gaps found;
the path remains unexercised at runtime (needs sudo + systemd + `mariadb-backup`),
kept as a documented risk.
