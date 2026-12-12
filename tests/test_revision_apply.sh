#!/usr/bin/env bash
set -euo pipefail

# Revision apply coverage (PHP): the sandbox build is schema-only (revisions
# skipped, no ema_revision); `Sql::applyRevisions` then applies pending
# revisions in topo order, once each, tracked in ema_revision, idempotently.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EMA="$REPO_ROOT/ema"

fail() { echo "FAIL: $1" >&2; exit 1; }

FIXTURE="$(mktemp -d /tmp/ema_test_apply_XXXXXX)"
sandbox_key="test-D01B9X95PUIWQ60Q"

cleanup() {
    if [[ -d "$FIXTURE/var/sandbox/$sandbox_key" ]]; then
        (cd "$FIXTURE" && "$EMA" stop "var/sandbox/$sandbox_key" >/dev/null 2>&1) || true
    fi
    rm -rf "$FIXTURE"
}
trap cleanup EXIT

cd "$FIXTURE"

# --- fixtures -----------------------------------------------------------------
mkdir -p pkg/items-2A3B4C5D6E7F8091 srv/test-D01B9X95PUIWQ60Q
cat > pkg/items-2A3B4C5D6E7F8091/default.php <<'PHP'
<?php
return new \Ema\Config\PackageConfig();
PHP
cat > pkg/items-2A3B4C5D6E7F8091/upgrade.sql <<'SQL'
CREATE TABLE IF NOT EXISTS items_table (id INT);
SQL
cat > srv/test-D01B9X95PUIWQ60Q/default.php <<'PHP'
<?php
return new \Ema\Config\DatabaseConfig(
    dbname: 'test',
    dependencies: ['items-2A3B4C5D6E7F8091'],
);
PHP
# The srv bootstrap creates the database the schema packages apply into; the
# sandbox build fills {{dbname}} from default.php before running it.
cat > srv/test-D01B9X95PUIWQ60Q/upgrade.sql <<'SQL'
CREATE DATABASE {{dbname}};
SQL

# --- scaffold two chained revisions (rev2 depends on rev1's table) ------------
"$EMA" revision pkg/items-2A3B4C5D6E7F8091 >/dev/null
rev1="$(find rev -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | head -1)"
cat > "rev/$rev1/upgrade.sql" <<'SQL'
CREATE TABLE IF NOT EXISTS rev_check (n INT);
SQL

"$EMA" revision pkg/items-2A3B4C5D6E7F8091 >/dev/null
rev2="$(find rev -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | grep -vx "$rev1" | head -1)"
cat > "rev/$rev2/upgrade.sql" <<'SQL'
INSERT INTO rev_check (n) VALUES (2);
SQL

# --- build the sandbox (schema-only; revisions must NOT be applied) -----------
"$EMA" sandbox srv/test-D01B9X95PUIWQ60Q -n -q >/dev/null
[[ -d "var/sandbox/$sandbox_key" ]] || fail "no sandbox instance built"

# --- schema applied, revisions skipped, then discover + apply + idempotency ---
apply_out="$(
    REV1="$rev1" REV2="$rev2" EMA_LIB="$REPO_ROOT/src" php <<'PHP'
<?php
$lib = getenv('EMA_LIB');
require "$lib/sort_schemas.php";
require "$lib/Cli/Error.php";
require "$lib/Cli/Support/Process.php";
require "$lib/Cli/Support/Connection.php";
require "$lib/Cli/Support/Sql.php";

function check($cond, $msg) {
    if (!$cond) { fwrite(STDERR, "FAIL: $msg\n"); exit(1); }
}

$sock = 'var/sandbox/test-D01B9X95PUIWQ60Q/mysql.sock';
$conn = \Ema\Cli\Support\Connection::forUnixSocket($sock);
$conn->mariadbArgs();

check($conn->databaseExists('test'), "database 'test' missing after sandbox build");
check(trim($conn->runRootEval('test', "SHOW TABLES LIKE 'items_table';")) === 'items_table', "sandbox build did not apply the schema");
check(trim($conn->runRootEval('test', "SHOW TABLES LIKE 'ema_revision';")) === '', "sandbox build created ema_revision");
check(trim($conn->runRootEval('test', "SHOW TABLES LIKE 'rev_check';")) === '', "sandbox build applied revision SQL");

$revisions = \build_revision_graph_roots(['items-2A3B4C5D6E7F8091'])->topological_sort();
check(count($revisions) === 2, "expected 2 revisions, got " . count($revisions));
check($revisions[0] === getenv('REV1') && $revisions[1] === getenv('REV2'), "unexpected revision order: " . implode(' ', $revisions));

\Ema\Cli\Support\Sql::applyRevisions($conn, 'test', $revisions, false);

check(trim($conn->runRootEval('test', 'SELECT COUNT(*) FROM ema_revision;')) === '2', "ema_revision row count != 2");
check(trim($conn->runRootEval('test', 'SELECT n FROM rev_check;')) === '2', "rev_check value wrong (rev2 ran out of order or not at all)");

// apply-once idempotency: re-running is a silent no-op.
\Ema\Cli\Support\Sql::applyRevisions($conn, 'test', $revisions, false);
check(trim($conn->runRootEval('test', 'SELECT COUNT(*) FROM ema_revision;')) === '2', "ema_revision row count changed on re-run");
PHP
)"

echo "$apply_out" | grep -Fq "Applied $rev1" || fail "rev1 not applied (got: '$apply_out')"
echo "$apply_out" | grep -Fq "Applied $rev2" || fail "rev2 not applied (got: '$apply_out')"

# Second apply must be silent (no extra "Applied" lines).
[[ "$(echo "$apply_out" | grep -c '^Applied ')" -eq 2 ]] || fail "second apply was not a no-op"

echo "PASS: revision apply (schema-skip, ordering, tracking, idempotency)"
