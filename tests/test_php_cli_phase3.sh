#!/usr/bin/env bash
set -euo pipefail

# Phase 3 CLI coverage for the PHP rewrite: `create --dry-run` (primary +
# replica), `values` (conf fixture), and `upgrade` discovery + revision apply
# (Sql::applyRevisions driven against a sandbox socket). No root/systemd is
# needed: the dry-run, values, and discovery paths never provision; the apply
# path uses the sandbox (like the existing revision-apply test).

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EMA_PHP="$REPO_ROOT/bin/ema.php"

fail() { echo "FAIL: $1" >&2; exit 1; }

FIXTURE="$(mktemp -d /tmp/ema_test_phase3_XXXXXX)"
sandbox_key="test-D01B9X95PUIWQ60Q"

cleanup() {
    if [[ -d "$FIXTURE/var/sandbox/$sandbox_key" ]]; then
        (cd "$FIXTURE" && php "$EMA_PHP" stop "var/sandbox/$sandbox_key" >/dev/null 2>&1) || true
    fi
    rm -rf "$FIXTURE"
}
trap cleanup EXIT

cd "$FIXTURE"

# --- fixtures -----------------------------------------------------------------
mkdir -p pkg/demo-1F2E3D4C5B6A7980 srv/test-D01B9X95PUIWQ60Q
cat > pkg/demo-1F2E3D4C5B6A7980/default.php <<'PHP'
<?php
return new \Ema\Config\PackageConfig();
PHP
cat > pkg/demo-1F2E3D4C5B6A7980/upgrade.sql <<'SQL'
CREATE TABLE IF NOT EXISTS items_table (id INT);
SQL
cat > srv/test-D01B9X95PUIWQ60Q/default.php <<'PHP'
<?php
return new \Ema\Config\DatabaseConfig(
    dbname: 'test',
    dependencies: ['demo-1F2E3D4C5B6A7980'],
);
PHP
cat > srv/test-D01B9X95PUIWQ60Q/upgrade.sql <<'SQL'
CREATE DATABASE {{dbname}};
SQL

# --- 1. create --dry-run (primary) -------------------------------------------
out="$(php "$EMA_PHP" create srv/test-D01B9X95PUIWQ60Q --dry-run)"
echo "$out" | grep -Fq 'CREATE DATABASE test' || fail "create --dry-run missing bootstrap SQL"
echo "$out" | grep -Fq 'CREATE TABLE IF NOT EXISTS items_table' || fail "create --dry-run missing schema SQL"
echo "$out" | grep -Fq 'SET FOREIGN_KEY_CHECKS=0' || fail "create --dry-run missing FK guard"
[[ ! -d "$FIXTURE/var/sandbox" ]] || fail "create --dry-run had side effects"

# --- 2. create --dry-run (replica) -------------------------------------------
mkdir -p srv/replica-B0ABCDEF12345678 snap etc
cat > srv/replica-B0ABCDEF12345678/default.php <<'PHP'
<?php
return new \Ema\Config\DatabaseConfig(
    dbname: 'test',
    type: 'replica',
    replica_of: 'test',
    replica_ssl_verify_server_cert: true,
);
PHP
cat > snap/mariadb_backup_info <<'SQL'
binlog filename 'mariadb-bin.000001'
binlog position '1234'
SQL
cat > etc/router.ini <<'INI'
[mariadb:test]
SERVER=localhost
PORT=3306
DBNAME=test
INI

replica_out="$(php "$EMA_PHP" create srv/replica-B0ABCDEF12345678 --from-snapshot snap --dry-run)"
echo "$replica_out" | grep -Fq 'Replica build (dry-run):' || fail "replica dry-run missing header"
echo "$replica_out" | grep -Fq "MASTER_HOST='localhost', MASTER_PORT=3306" || fail "replica dry-run missing MASTER endpoint"
echo "$replica_out" | grep -Fq "MASTER_LOG_FILE='mariadb-bin.000001', MASTER_LOG_POS=1234" || fail "replica dry-run missing resume coord"
echo "$replica_out" | grep -Fq 'MASTER_SSL_VERIFY_SERVER_CERT=1' || fail "replica dry-run missing ssl verify posture"

# --- 3. values ----------------------------------------------------------------
confdir="$FIXTURE/conf"
mkdir -p "$confdir/test"
cat > "$confdir/test/my.cnf" <<'CNF'
[mysqld]
port = 3307
CNF
values_out="$(EMA_PROD_CONF_DIR="$confdir" EMA_PROD_BASE="$FIXTURE/base" EMA_SERVER=localhost php "$EMA_PHP" values test)"
echo "$values_out" | grep -Fq '[mariadb:test]' || fail "values missing section header"
echo "$values_out" | grep -Fq 'SERVER=localhost' || fail "values missing SERVER"
echo "$values_out" | grep -Fq 'PORT=3307' || fail "values missing PORT"
echo "$values_out" | grep -Fq 'DBNAME=test' || fail "values missing DBNAME"

# --- 4. upgrade discovery -----------------------------------------------------
# Only an empty graph (no packages, no revisions) is "nothing to do" — and
# upgrade never provisions.
mkdir -p srv/empty-A0A0A0A0A0A0A0A0
cat > srv/empty-A0A0A0A0A0A0A0A0/default.php <<'PHP'
<?php
return new \Ema\Config\DatabaseConfig(dbname: 'empty');
PHP
upgrade_none="$(php "$EMA_PHP" upgrade srv/empty-A0A0A0A0A0A0A0A0)"
echo "$upgrade_none" | grep -Fq 'No pending changes.' || fail "upgrade no-changes message wrong"
[[ ! -d "$FIXTURE/var/sandbox" ]] || fail "upgrade had side effects"

# A graph with a package (pending or already recorded — unknown before
# connecting) but no prod instance must refuse, never provision.
upgrade_err="$(php "$EMA_PHP" upgrade srv/test-D01B9X95PUIWQ60Q 2>&1 || true)"
echo "$upgrade_err" | grep -Fq "no prod instance for 'test'" || fail "upgrade missing no-instance error"

# Scaffold one revision so the graph has a pending revision too.
php "$EMA_PHP" revision pkg/demo-1F2E3D4C5B6A7980 >/dev/null
rev_dir="$(find rev -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | head -1)"
[[ -n "$rev_dir" ]] || fail "revision scaffold produced no dir"
[[ ! -s "rev/$rev_dir/upgrade.sql" ]] || fail "revision scaffold copied the package's upgrade.sql"

# --- 5. upgrade apply (Sql::applySchemaPackages + applyRevisions) ------------
cat > "rev/$rev_dir/upgrade.sql" <<'SQL'
CREATE TABLE IF NOT EXISTS rev_check (n INT);
INSERT INTO rev_check (n) VALUES (1);
SQL

# The sandbox build is schema-only + untracked (revisions skipped).
php "$EMA_PHP" sandbox srv/test-D01B9X95PUIWQ60Q -n -q >/dev/null
[[ -d "var/sandbox/$sandbox_key" ]] || fail "sandbox build did not create the instance"

apply_out="$(
    EMA_LIB="$REPO_ROOT/src" php <<'PHP'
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
check(trim($conn->runRootEval('test', "SHOW TABLES LIKE 'ema_revision';")) === '', "sandbox build created ema_revision");

$packages = \build_dependency_graph_roots(['demo-1F2E3D4C5B6A7980'])->topological_sort();
check($packages === ['demo-1F2E3D4C5B6A7980'], "unexpected package order: " . implode(' ', $packages));

$revisions = \build_revision_graph_roots(['demo-1F2E3D4C5B6A7980'])->topological_sort();
check(count($revisions) === 1, "expected 1 revision, got " . count($revisions));
$revName = $revisions[0];
$revGuid = substr($revName, -16);

// Mirror `ema create` on a fresh database: bootstrap, then the tracked
// per-package apply records each guid, then the revision chain is baselined
// (recorded without running DDL).
$conn->runRootEval('', 'CREATE DATABASE create_check;');
\Ema\Cli\Support\Sql::applySchemaPackages($conn, 'create_check', $packages, false);
\Ema\Cli\Support\Sql::baselineRevisions($conn, 'create_check', $revisions, false);
check(trim($conn->runRootEval('create_check', "SHOW TABLES LIKE 'items_table';")) === 'items_table', "create-path apply did not create the package's table");
check(trim($conn->runRootEval('create_check', 'SELECT COUNT(*) FROM ema_revision;')) === '2', "create path did not record the baseline revision (package + revision)");
check(trim($conn->runRootEval('create_check', "SELECT name FROM ema_revision WHERE guid = '$revGuid';")) === $revName, "create-path baseline revision name wrong");
check(trim($conn->runRootEval('create_check', "SHOW TABLES LIKE 'rev_check';")) === '', "create path ran the revision's DDL (rev_check present)");

// `ema upgrade` applies new packages first, then pending revisions.
\Ema\Cli\Support\Sql::applySchemaPackages($conn, 'test', $packages, false);
check(trim($conn->runRootEval('test', 'SELECT COUNT(*) FROM ema_revision;')) === '1', "package guid not tracked in ema_revision");

\Ema\Cli\Support\Sql::applyRevisions($conn, 'test', $revisions, false);

check(trim($conn->runRootEval('test', 'SELECT COUNT(*) FROM ema_revision;')) === '2', "ema_revision row count != 2 (package + revision)");
check(trim($conn->runRootEval('test', 'SELECT name FROM ema_revision WHERE guid = \'1F2E3D4C5B6A7980\';')) === 'demo-1F2E3D4C5B6A7980', "package tracking name wrong");
check(trim($conn->runRootEval('test', 'SELECT n FROM rev_check;')) === '1', "rev_check value wrong");

// apply-once idempotency: re-running both paths is a silent no-op.
\Ema\Cli\Support\Sql::applySchemaPackages($conn, 'test', $packages, false);
\Ema\Cli\Support\Sql::applyRevisions($conn, 'test', $revisions, false);
check(trim($conn->runRootEval('test', 'SELECT COUNT(*) FROM ema_revision;')) === '2', "ema_revision row count changed on re-run");
PHP
)"

echo "$apply_out" | grep -Fq "Applied demo-1F2E3D4C5B6A7980" || fail "applySchemaPackages printed no 'Applied' line (got: '$apply_out')"
echo "$apply_out" | grep -Fq "Applied $rev_dir" || fail "applyRevisions printed no 'Applied' line (got: '$apply_out')"
# create_check package + test package + revision; the second pass adds nothing.
applied_lines="$(echo "$apply_out" | grep -c '^Applied ')"
[[ "$applied_lines" -eq 3 ]] || fail "unexpected apply count $applied_lines (want 3) — re-apply was not a no-op"

echo "PASS: phase3 CLI (create dry-run, values, upgrade discovery + apply)"
