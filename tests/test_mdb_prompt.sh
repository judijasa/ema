#!/usr/bin/env bash
set -euo pipefail

# `ema mdb` names the interactive client's prompt: the instance for a prod
# section (--prompt='<instance>> '), `sandbox` for a sandbox instance
# (--prompt='sandbox> '). A stub client prints its argv, so no server is
# needed. Driven through the shipped `ema` entry (the launcher → PHP CLI).

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EMA="$REPO_ROOT/ema"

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

# A prod section this host owns (its instance dir exists), so `mdb` derives
# the instance's socket from the base dir (no MYSQL_UNIX_PORT in the section)
# and needs no DBUSER.
cat > etc/router.ini <<'INI'
[mariadb:test]
SERVER=localhost
PORT=3306
DBNAME=test
INI

check_cli() {
    local out
    # stdin is never a terminal: an interactive sandbox shell would ask to
    # remove the instance and block waiting for an answer.
    out="$(PATH="$FIXTURE/stubs:$PATH" EMA_PROD_BASE="$FIXTURE/prod" "$@" mdb test </dev/null)" \
        || fail "ema mdb test failed"
    grep -Fxq -- '--prompt=test> ' <<<"$out" \
        || fail "instance prompt arg missing (client argv: $out)"
    grep -Fxq -- "--socket=$FIXTURE/prod/test/mysql.sock" <<<"$out" \
        || fail "derived socket arg missing (client argv: $out)"
}

check_cli "$EMA"

# A sandbox instance names itself `sandbox`, not the instance.
mkdir -p var/sandbox/test-D01B9X95PUIWQ60Q
cat > var/sandbox/test-D01B9X95PUIWQ60Q/router.ini <<'INI'
[mariadb:test]
SERVER=localhost
PORT=0
DBNAME=test
MYSQL_UNIX_PORT=/tmp/ema-test-sandbox.sock
INI

check_sandbox() {
    local out
    out="$(PATH="$FIXTURE/stubs:$PATH" EMA_TARGET=sandbox "$@" mdb test </dev/null)" \
        || fail "EMA_TARGET=sandbox ema mdb test failed"
    grep -Fxq -- '--prompt=sandbox> ' <<<"$out" \
        || fail "sandbox prompt arg missing (client argv: $out)"
}

check_sandbox "$EMA"

echo "ok: ema mdb prompts with the instance name (prod) or sandbox (sandbox)"
