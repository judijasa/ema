#!/usr/bin/env bash
set -euo pipefail

# Upgrade consistency gate (PHP): before applying pending revisions, `upgrade`
# verifies on scratch databases that a fresh package build equals the existing
# database with the pending revisions applied. An inconsistent revision (not
# mirrored by the equivalent package change) is refused, nothing is applied,
# and the scratch databases are dropped.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EMA_PHP="$REPO_ROOT/bin/ema.php"

fail() { echo "FAIL: $1" >&2; exit 1; }

FIXTURE="$(mktemp -d /tmp/ema_test_consistency_XXXXXX)"
sandbox_key="test-D01B9X95PUIWQ60Q"
pkg="items-2A3B4C5D6E7F8091"

cleanup() {
    if [[ -d "$FIXTURE/var/sandbox/$sandbox_key" ]]; then
        (cd "$FIXTURE" && php "$EMA_PHP" stop "var/sandbox/$sandbox_key" >/dev/null 2>&1) || true
    fi
    rm -rf "$FIXTURE"
}
trap cleanup EXIT

cd "$FIXTURE"

# --- fixtures -----------------------------------------------------------------
mkdir -p "pkg/$pkg" "srv/$sandbox_key"
cat > "pkg/$pkg/default.php" <<'PHP'
<?php
return new \Ema\Config\PackageConfig();
PHP
cat > "pkg/$pkg/upgrade.sql" <<'SQL'
CREATE TABLE IF NOT EXISTS items_table (id INT);
SQL
cat > "srv/$sandbox_key/default.php" <<'PHP'
<?php
return new \Ema\Config\DatabaseConfig(
    dbname: 'test',
    dependencies: ['items-2A3B4C5D6E7F8091'],
);
PHP
cat > "srv/$sandbox_key/upgrade.sql" <<'SQL'
CREATE DATABASE {{dbname}};
SQL

# --- build the sandbox (schema-only, untracked) ------------------------------
php "$EMA_PHP" sandbox "srv/$sandbox_key" -n -q >/dev/null
[[ -d "var/sandbox/$sandbox_key" ]] || fail "no sandbox instance built"

# --- scaffold one revision (the pending delta) --------------------------------
php "$EMA_PHP" revision "pkg/$pkg" >/dev/null
rev1="$(find rev -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | head -1)"
[[ -n "$rev1" ]] || fail "revision scaffold produced no dir"
cat > "rev/$rev1/upgrade.sql" <<'SQL'
ALTER TABLE items_table ADD COLUMN name VARCHAR(10);
SQL

apply_out="$(
    PKG="$pkg" EMA_LIB="$REPO_ROOT/src" php <<'PHP'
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

$pkg = getenv('PKG');
$sock = 'var/sandbox/test-D01B9X95PUIWQ60Q/mysql.sock';
$conn = \Ema\Cli\Support\Connection::forUnixSocket($sock);
$conn->mariadbArgs();

$rootPkgs = [$pkg];
$packages = \build_dependency_graph_roots($rootPkgs)->topological_sort();
$revisions = \build_revision_graph_roots($rootPkgs)->topological_sort();
check($packages === [$pkg], 'unexpected package graph: ' . implode(' ', $packages));
check(count($revisions) === 1, 'expected 1 revision, got ' . count($revisions));

// Simulate `ema create`: record the applied package guid (no revision DDL).
\Ema\Cli\Support\Sql::applySchemaPackages($conn, 'test', $packages, false);
check(trim($conn->runRootEval('test', 'SELECT COUNT(*) FROM ema_revision;')) === '1', 'package guid not recorded');

// --- INCONSISTENT: package still has only `id`, revision ADDs `name`. -------
$refused = false;
try {
    \Ema\Cli\Support\Sql::verifyUpgradeConsistency($conn, 'test', $rootPkgs, $packages, $revisions);
} catch (\Ema\Cli\Error $e) {
    $refused = true;
    check(strpos($e->getMessage(), 'inconsistent') !== false, 'unexpected refusal message: ' . $e->getMessage());
}
check($refused, 'inconsistent revision was not refused');
check(trim($conn->runRootEval('', "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME LIKE 'ema_diff_%';")) === '0', 'scratch databases leaked after refused check');
check(trim($conn->runRootEval('test', "SHOW COLUMNS FROM items_table LIKE 'name';")) === '', 'real database mutated by the refused check');
check(trim($conn->runRootEval('test', 'SELECT COUNT(*) FROM ema_revision;')) === '1', 'real ledger mutated by the refused check');

// --- CONSISTENT: mirror the revision in the package, re-check. --------------
$pkgDir = \find_package($pkg);
check($pkgDir !== null, 'package dir not found');
file_put_contents("$pkgDir/upgrade.sql", "CREATE TABLE IF NOT EXISTS items_table (id INT, name VARCHAR(10));\n");

\Ema\Cli\Support\Sql::verifyUpgradeConsistency($conn, 'test', $rootPkgs, $packages, $revisions);
check(trim($conn->runRootEval('', "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME LIKE 'ema_diff_%';")) === '0', 'scratch databases leaked after consistent check');
check(trim($conn->runRootEval('test', "SHOW COLUMNS FROM items_table LIKE 'name';")) === '', 'verification applied the revision to the real database');
check(trim($conn->runRootEval('test', 'SELECT COUNT(*) FROM ema_revision;')) === '1', 'verification recorded the revision in the real ledger');
PHP
)"

echo "$apply_out" | grep -Fq "Applied $pkg" || fail "applySchemaPackages printed no 'Applied' line (got: '$apply_out')"

echo "PASS: upgrade consistency (refuse inconsistent, allow mirrored, no mutation, scratch cleanup)"
