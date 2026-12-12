#!/usr/bin/env bash
set -euo pipefail

# Regression fixture for the dump-normalization blacklist in the upgrade
# consistency gate. A populated AUTO_INCREMENT counter is runtime DML state
# (it changes on INSERT), not schema an author declares in pkg/, so a fresh
# package build (counter=1) and the live clone (counter=N) must still compare
# equal — i.e. `Sql::normalizeDump()` strips it. If a new volatile value ever
# escapes the blacklist, this gate fails loudly instead of passing.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EMA_PHP="$REPO_ROOT/bin/ema.php"

fail() { echo "FAIL: $1" >&2; exit 1; }

FIXTURE="$(mktemp -d /tmp/ema_test_volatile_XXXXXX)"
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
CREATE TABLE IF NOT EXISTS counter (
    id  INT NOT NULL AUTO_INCREMENT,
    val INT,
    PRIMARY KEY (id)
);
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
ALTER TABLE counter ADD COLUMN extra VARCHAR(5);
SQL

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
check($packages === [$pkg], 'unexpected package graph');
check(count($revisions) === 1, 'expected 1 revision, got ' . count($revisions));

// Simulate `ema create`: record the applied package guid (no revision DDL).
\Ema\Cli\Support\Sql::applySchemaPackages($conn, 'test', $packages, false);

// Bump the live AUTO_INCREMENT counter via DML: runtime state, not schema.
$conn->runRootEval('test', 'INSERT INTO counter (val) VALUES (1);');
$conn->runRootEval('test', 'DELETE FROM counter;');
check(
    trim($conn->runRootEval('test', "SELECT AUTO_INCREMENT FROM information_schema.TABLES WHERE TABLE_SCHEMA='test' AND TABLE_NAME='counter';")) === '2',
    'AUTO_INCREMENT counter not bumped (expected 2)'
);

// Mirror the revision in the package so desired/actual otherwise agree.
$pkgDir = \find_package($pkg);
check($pkgDir !== null, 'package dir not found');
file_put_contents("$pkgDir/upgrade.sql",
    "CREATE TABLE IF NOT EXISTS counter (\n    id  INT NOT NULL AUTO_INCREMENT,\n    val INT,\n    extra VARCHAR(5),\n    PRIMARY KEY (id)\n);\n");

// The gate must NOT falsely refuse: AUTO_INCREMENT=1 (fresh) vs =2 (live) is
// normalized out by the blacklist.
try {
    \Ema\Cli\Support\Sql::verifyUpgradeConsistency($conn, 'test', $rootPkgs, $packages, $revisions);
} catch (\Ema\Cli\Error $e) {
    fwrite(STDERR, "FAIL: false refusal from AUTO_INCREMENT drift: " . $e->getMessage() . "\n");
    exit(1);
}
check(
    trim($conn->runRootEval('', "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME LIKE 'ema_diff_%';")) === '0',
    'scratch databases leaked after consistent check'
);
PHP

echo "PASS: dump normalization (populated AUTO_INCREMENT counter is stripped, no false refusal)"
