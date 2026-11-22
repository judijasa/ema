#!/usr/bin/env bash
set -euo pipefail

# `ema mdb` names the interactive client's prompt: the instance for a prod
# section (--prompt='<instance>> '), `sandbox` for a sandbox instance
# (--prompt='sandbox> '). A stub client prints its argv, so no server is
# needed.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EMA_PHP="$REPO_ROOT/bin/ema.php"
EMA_BASH="$REPO_ROOT/ema"

fail() { echo "FAIL: $1" >&2; exit 1; }

FIXTURE="$(mktemp -d /tmp/ema_test_mdb_prompt_XXXXXX)"
cleanup() { rm -rf "$FIXTURE"; }
trap cleanup EXIT

cd "$FIXTURE"
mkdir -p pkg etc stubs prod/test

cat > stubs/mariadb <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@"
SH
chmod +x stubs/mariadb

# A prod section this host owns (its instance dir exists), so `mdb` takes the
# section's socket as root and needs no DBUSER.
cat > etc/reuter.ini <<'INI'
[mariadb:test]
SERVER=localhost
PORT=3306
DBNAME=test
MYSQL_UNIX_PORT=/tmp/ema-test.sock
INI

check_cli() {
    local label="$1" out
    shift
    # stdin is never a terminal: an interactive sandbox shell would ask to
    # remove the instance and block waiting for an answer.
    out="$(PATH="$FIXTURE/stubs:$PATH" EMA_PROD_BASE="$FIXTURE/prod" "$@" mdb test </dev/null)" \
        || fail "$label: ema mdb test failed"
    grep -Fxq -- '--prompt=test> ' <<<"$out" \
        || fail "$label: instance prompt arg missing (client argv: $out)"
}

check_cli php php "$EMA_PHP"
check_cli bash "$EMA_BASH"

# A sandbox instance names itself `sandbox`, not the instance.
mkdir -p var/sandbox/test-D01B9X95PUIWQ60Q
cat > var/sandbox/test-D01B9X95PUIWQ60Q/reuter.ini <<'INI'
[mariadb:test]
SERVER=localhost
PORT=0
DBNAME=test
MYSQL_UNIX_PORT=/tmp/ema-test-sandbox.sock
INI

check_sandbox() {
    local label="$1" out
    shift
    out="$(PATH="$FIXTURE/stubs:$PATH" EMA_TARGET=sandbox "$@" mdb test </dev/null)" \
        || fail "$label: EMA_TARGET=sandbox ema mdb test failed"
    grep -Fxq -- '--prompt=sandbox> ' <<<"$out" \
        || fail "$label: sandbox prompt arg missing (client argv: $out)"
}

check_sandbox php php "$EMA_PHP"
check_sandbox bash "$EMA_BASH"

echo "ok: ema mdb prompts with the instance name (prod) or sandbox (sandbox)"
