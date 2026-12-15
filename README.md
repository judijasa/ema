# ema

Package manager for MariaDB.

## Connectivity and machine mode

`ema` resolves a database to its `[mariadb:<instance>]` section (the section header is
`mariadb:<instance>`; `DBNAME` names the schema it serves). `EMA_TARGET` is a **binary
flag** telling ema whether the
connection is a sandbox database or a prod database — it is *not* a
connection-file selector:

- `EMA_TARGET=sandbox`: the connection is a per-instance sandbox, one
  `var/sandbox/<name>-<guid>/router.ini` per database.
- `EMA_TARGET` unset or `prod` (default): the connection file is `ROUTER_INI`
  (fallback `etc/router.ini`; copy `etc/router.ini.template` to create it).

The flag decides where the one **dbname-addressed** verb looks: `ema mdb
<db>` takes nothing but a database name, so it picks between the per-instance
sandbox ini and the prod file — along with the CLI client user (`root` for
sandboxes, `DBUSER`/`$USER` for prod). Nothing else consults it. Verbs that are
inherently one side resolve their own target: `ema sandbox` (build) loads its
instance's ini, `ema create` / `ema values` always operate on the prod instance,
and `ema start` / `stop` / `restart` / `gc` operate on `var/sandbox/` by
construction. Verbs that address an instance **by path** need no flag either:
`var/sandbox/<name>-<guid>/` is the sandbox namespace and `$EMA_PROD_BASE/<db>`
the prod one, so the side falls out of the path — `ema status` prints both sides
and is where those paths come from. Unset/empty means prod, matching the app
layer's convention, so dev machines set `EMA_TARGET=sandbox` explicitly — the
dev shell no longer exports it (sandbox is opt-in). ema never reads `.env`
itself, so the running shell needs the value in scope (`set -a; . .env`).

Each sandbox owns its MariaDB instance (its own datadir/socket/pid/port under
`var/sandbox/<name>-<guid>/`), which keeps disposable databases isolated —
recreating a sandbox can never collide with pre-existing instance state. ema
provisions **schema only**: its bootstrap emits database DDL (create the
database with its charset/collation) and applies schema-package dependencies;
it never creates users or grants. User and service-account provisioning is
consumer policy and runs as a separate operation in the consumer's own repo.
Sandboxes are create-only: `ema sandbox <target>` refuses when the instance
already exists (`ema gc var/sandbox/<name>-<guid>` first, then rebuild).

Connections use the selected section's `MYSQL_UNIX_PORT` (local socket) when
the section defines one (sandboxes do), otherwise `SERVER`/`PORT` (TCP). The
section is authoritative: an exported `MYSQL_UNIX_PORT` in the shell does not
override a section that lacks the key. Prod sections carry no socket key: on
the prod DB host `ema mdb <name>` derives the instance's socket
(`$EMA_PROD_BASE/<name>/mysql.sock`) and connects as root over it, while the
app layer keeps reading `.env` and stays on TCP.

`ema mdb <db>` follows its section to the instance: when the prod instance
exists on this host (`$EMA_PROD_BASE/<db>/`, the path `ema status` prints) the
section's socket is used as root; when it does not, the section's
`SERVER`/`PORT` is used over TCP as `DBUSER` (required off-host), with `DBPASS`
forwarded to the client as `MYSQL_PWD` when set. Without `DBPASS` the password
is the client's own business: `MYSQL_PWD` and `~/.my.cnf` are honoured. ema
itself never prompts, never reaches an off-host instance as root and opens no
SSH path, so a section whose instance lives elsewhere — e.g. a primary's
`SERVER`/`PORT`-only section recorded on the replica host — is reachable from any
host that holds it. See `doc/system/mariadb-remote.md`.

Prod databases get their own MariaDB instance, named after the package:
`ema create srv/<name>-<GUID>` provisions it (datadir/socket, an auto-picked
TCP port, started under the host's `mariadb@<instance>` systemd unit) and then
creates the database and applies its schema. On success it emits the
`[mariadb:<instance>]` connectivity section (`SERVER`/`PORT`/`DBNAME` —
the header is mariadb:<instance>, `DBNAME` the schema it serves) for the operator to
record in the consumer's manual router.ini; `ema values <instance>` re-prints
those values (recovery). The transport (e.g. ZeroTier) is whatever `SERVER`
resolves to.

Each instance's `[mysqld]` block also carries the host-level `ssl-ca` (and,
optionally, `ssl-crl`) when `etc/ema.default.conf` or the optional
`etc/ema.conf` override sets one — the CA the server verifies client
certificates against, plus the CRL it checks them against, i.e. the server half
of a `REQUIRE X509` service account and its revocation (the committed
`etc/ema.default.conf` ships the `ssl-ca` fallback; `EMA_SSL_CA`/`EMA_SSL_CRL`
override both). Unset leaves the instance on plain TCP, and ema records the
paths only — it never copies certificate bytes. See `doc/system/host-ssl-ca.md`.

### The `srv/<name>-<GUID>/default.php` definition

A database package's `default.php` **returns a typed config object** — the
**default** definition: dbname, charset/collation and the schema-package
`dependencies`. The type is `Ema\Config\DatabaseConfig` (`src/Config/`): the
constructor signature is the field/default list, and the cross-field
constraints (replica keys, binlog retention) are asserted in it, so a
mis-shaped definition fails at load time instead of being read as an empty
default. Types are also checked statically by PHPStan (`composer install`,
then `vendor/bin/phpstan analyse` — also wired into the pre-commit hook). Dev
and prod share one emit path: `ema sandbox srv/<name>-<GUID>` (dev) and
`ema create srv/<name>-<GUID>` (prod) both read the same default; the
connection file (`ROUTER_INI` / `etc/router.ini`, or the per-instance
`var/sandbox/.../router.ini`) supplies the machine-local endpoint. There are
no secrets in ema: `default.php` holds no passwords, and the connection file
carries endpoint keys only.

```php
return new \Ema\Config\DatabaseConfig(
    dbname: 'test',
    dependencies: ['demo-1F2E3D4C5B6A7980'],
);
```

The sibling `upgrade.sql` is the database bootstrap, with
`{{dbname}}`/`{{charset}}`/`{{collation}}` placeholders filled from
`default.php` defaults. Schema only — users/grants are consumer policy and
never appear in a database package.

### Read replicas

A database package may instead declare `type: 'replica'` with
`replica_of: <primary>` (the primary's instance) and `dbname: <primary's
schema>`. `ema create srv/<name>-<GUID> --from-snapshot <path>` then restores
the primary's shipped snapshot and attaches the replica over a low-priv
`replication` account — no schema apply, `read_only=1`. The replica serves the
primary's schema under its own name (no `replicate-rewrite-db`), so its `dbname`
must equal the primary package's `dbname` — a plain schema name both instances
share (the naming convention lives in `doc/system/replica-bootstrap.md`). The
manual bootstrap that precedes it is documented in that same file.

A replica package may opt into verifying the primary's server certificate with
`replica_ssl_verify_server_cert: true`. The key is replica-only (a
primary package never sets it) and defaults off: ema emits
`MASTER_SSL_VERIFY_SERVER_CERT=0` unless it is set, because the primary's
certificate is the self-signed one MariaDB generates until a consumer
provisions a CA, and verifying a self-signed certificate fails the IO thread.
Only the server-identity check is toggled — the replication channel stays
TLS-encrypted either way.

A primary package opts into binary logging with `$db['binlog'] = true`: `ema
create` then writes `log_bin` + `binlog_format=ROW` + `expire_logs_days` to the
instance `my.cnf` — a replication source (or a point-in-time-recovery/CDC
source) with no post-build edit. Binlog retention is ema-owned and sized per
package via `$db['binlog_expire_days']` (default 7 days). Without `binlog` the
primary stays binlog-free, and a replica build needs the one-time hand edit
first (see `doc/system/replica-bootstrap.md`).

## Revisions (`rev/`)

A revision is an **imperative, one-shot** schema change (DDL only) that mutates
an already-materialized database: `rev/<date>-<name>-R0<GUID>/` holding a
`default.php` (returning a typed `RevisionConfig`) and an `upgrade.sql` of
`CREATE` / `ALTER` / `DROP` statements. Data migrations (`INSERT` / `UPDATE` /
`DELETE`) are **not** schema changes and are never registered in `rev/`.
Revisions and schema packages are the two halves of one story: `ema create`
applies the packages
once (recording each guid) and baselines the reachable revisions (recording
each guid without running DDL, since the packages already encode the change);
`ema upgrade` applies the packages added since, then the pending revisions —
both tracked, so neither ever re-runs against a live database.

A revision is registered by wiring it into the migrated schema package: that
package's `default.php` `dependencies` holds the revision **head** (the newest
revision of that package), and each revision's own `dependencies` chains the
immediately prior revision. Ordering is by `dependencies`, never by the date in
the folder name (the `<date>` is a human label only).

`ema revision pkg/<name>-<GUID>` scaffolds `rev/<date>-<name>-R0<GUID>/`
(a `default.php` returning `RevisionConfig` plus an empty `upgrade.sql` for the
operator's DDL), chains it to the package's current head, and rewires the
package's `default.php` to point at the new head (the prior head is removed).
The `upgrade.sql` always starts empty: the package's own DDL is applied directly
by `ema create`/`ema upgrade`, so copying it into a revision would duplicate it.
The `R0<GUID>` is a fresh GUID, not the migrated package's `S0<GUID>`.

`ema upgrade srv/<name>-<GUID>` (existing database) is the single post-create
schema verb: it applies the **schema packages** whose guid is not yet recorded,
then the **pending revisions**, in dependency order, each exactly once. It
creates the tracking table `ema_revision` idempotently (the `ema_` prefix is
reserved), topo-sorts both graphs, runs each unrecorded package's or revision's
`upgrade.sql`, and inserts a tracking row keyed by its guid — packages before
revisions, since a new package may define a table a pending revision then
alters. A recorded package is never re-run, which is why a package's
`upgrade.sql` is plain `CREATE` (optionally `IF NOT EXISTS`) and never the
destructive `CREATE OR REPLACE`: re-running that would drop the table and its
rows. `ema create` applies and records the packages once and baselines the
reachable revisions — it records each revision's guid without running its DDL,
on the assumption that the packages already encode the post-revision shape. A
fresh database is therefore at the revision head the moment `create` returns:
no immediate `upgrade`, no backfill. This makes the policy a hard contract — a
revision whose change is not mirrored in its package is silently missing from a
fresh database. `ema upgrade` enforces that contract before applying anything:
it builds a fresh schema from the packages on one scratch database and, on
another, replays the pending revisions over a structural clone of the existing
database, then diffs the two structure-only `mariadb-dump` outputs (tables,
columns, indexes, foreign keys, views, triggers, routines and events — never
data). Volatile, history-derived values (`AUTO_INCREMENT`, the dump account's
`DEFINER`, and event `STARTS`/`ENDS` timestamps) are normalized out before the
diff, and the `ema_revision` ledger is excluded, so the comparison is a pure
schema diff. If they diverge (an unmirrored revision, or a drifted database),
the upgrade is refused and nothing is applied. The scratch databases are always
dropped, and the real database is never touched during the check.

The volatile-value blacklist is MariaDB-version-sensitive and lives in
`Sql::normalizeDump()` (precise, anchored patterns only): a new volatile token
introduced by a MariaDB upgrade surfaces there as a spurious refusal — the gate
fails closed, never silently passes — so after upgrading MariaDB, review that
blacklist and extend it for any new runtime value the dump now emits.

```sql
CREATE TABLE IF NOT EXISTS ema_revision (
    guid       VARCHAR(16)  NOT NULL,
    name       VARCHAR(255) NOT NULL,
    applied_at TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (guid)
);
```

One row per applied schema package (`name = <name>-<GUID>`, e.g.
`items-2A3B4C5D6E7F8091`) or revision (`name = <date>-<name>-R0<GUID>`), keyed
by the trailing 16-char guid of its ref. The row is inserted only after that
package/revision's DDL succeeds, so a mid-way failure leaves it re-runnable.

A database built by an ema that predates this ledger has its tables but no
`ema_revision` rows, so the first `ema upgrade` would collide on plain
`CREATE`. Migrate it with a one-time **backfill**: `INSERT` the guids of the
packages already applied into `ema_revision`. No DDL is re-run and no database
is dropped.

`rev/` is local-only, like `srv/` — consumer-owned data, never shipped through
Composer.

## Command reference

Shell and database lifecycle (each sandbox owns its instance under `var/sandbox/`):

| Command | Purpose |
|---|---|
| `ema sandbox srv/<name>-<GUID>` | Build a disposable per-instance sandbox for a database package (dev) |
| `ema sandbox pkg/<pkg>-<GUID>` | Build a disposable sandbox for a schema package (synthesized db) |
| `ema create srv/<name>-<GUID>` | Provision the instance + create a prod database from a package (no users/grants) |
| `ema values <instance>` | Print a prod instance's connectivity section (recovery) |
| `ema mdb <db> [args...]` | Open a MariaDB shell against a database's section (on the instance's host: its socket; off-host: TCP as `DBUSER`) |
| `ema start` / `ema stop` / `ema restart` | Start/stop/restart sandbox instance(s), addressed by `var/sandbox/<name>-<GUID>` path (sandbox instances only) |
| `ema status` | List local sandbox and prod instances: up/down, age, path |
| `ema gc [<path>]` | Remove stopped sandbox instance(s) under `var/sandbox/` (sandbox instances only) |

Schema packages:

| Command | Purpose |
|---|---|
| `ema schema <name>` | Create a new schema package in `pkg/` |
| `ema database <name>` | Create an `srv/<name>-<GUID>/` package (default definition) |
| `ema inspect <root-pkg>` | Show the schema dependency graph (wrapper over `src/sort_schemas.php`) |
| `ema deps <root-pkg>` | List schema packages in topological order |
| `ema revision pkg/<name>-<GUID>` | Scaffold a one-shot revision in `rev/` (empty `upgrade.sql`) and rewire the package's revision head |
| `ema upgrade srv/<name>-<GUID>` | Apply pending schema packages, then revisions, to an existing database, once each (tracked) |

Every command supports `--help`. Flags share one parser with `EMA_*` env
fallbacks: `-f/--force` (`EMA_FORCE`), `-q/--quiet` (`EMA_QUIET`),
`-v/--verbose` (`EMA_VERBOSE`), `-n/--no-shell` (`EMA_NO_SHELL`); short
flags bundle (`-nq`). Flags are declared per verb, so `-n` is the no-shell
flag where a verb opens a shell (`ema sandbox`) and the `--dry-run` alias
where a verb provisions (`ema create`).

## Lifecycle & destruction safety

`ema sandbox` builds a disposable sandbox and then opens a MariaDB shell on
it; pass `-n/--no-shell` to print `EMA_TARGET=sandbox ema mdb <db>`
instead. When an interactive sandbox shell exits — the one `ema sandbox`
opens, or a later `EMA_TARGET=sandbox ema mdb <db>` — ema asks whether to
remove the instance (default: remove). Answering yes stops the server and
deletes the whole `var/sandbox/<name>-<guid>/` directory; answering no keeps
it. Non-terminal stdin (pipes, CI) and scripted `mdb` invocations (`-e`,
redirected SQL) never prompt. Raw SQL over a built sandbox uses stdin
redirection — `ema mdb <db> < file.sql` — there is no dedicated `apply` verb.

Both creation verbs are **create-only**: the destructive bootstrap (create
instance + database) runs once, and re-running against an existing target
refuses — `ema gc var/sandbox/<name>-<guid>` first, then recreate.
`ema sandbox <target>` refuses when the sandbox instance already exists.
`ema create srv/<name>-<GUID>` is the prod counterpart (it never consults
`EMA_TARGET`): it refuses when the database already exists (checked via
`information_schema.SCHEMATA`), and provisions the instance (datadir/socket,
auto-picked port, started under the host's `mariadb@<instance>` unit) before
creating the database and applying its schema.
On success it prints the `[mariadb:<instance>]` section values (`SERVER`/`PORT`/
`DBNAME`) to record in router.ini (see `ema values
<instance>`). `ema create -n`/`--dry-run` prints the SQL that would
run (bootstrap + dependency graph in topological order) without provisioning
or running it. The data-preserving path is `ema upgrade
srv/<name>-<GUID>`, which applies the schema packages added since `create`
(recording each guid) and then the pending `rev/` revisions to an existing
database (see Revisions) — a schema change never means delete + recreate.

Destructive operations are deliberately narrow — ema destroys sandbox
instances and nothing else:

- `ema gc` removes **stopped** sandbox instances (`ema stop` first) under
  `var/sandbox/`; running instances are skipped. With a path
  (`ema gc var/sandbox/<name>-<guid>`) only that instance is considered, and a
  running one is refused.
- `ema start` / `stop` / `restart` manage sandbox instance servers only, and
  address one instance by its `var/sandbox/<name>-<guid>` path. Prod instances
  are provisioned by `ema create` and run under systemd (`mariadb@<db>`); there
  are no prod lifecycle verbs.
- Deleting a prod database is a deliberate SQL action — there is no `ema drop`.
  Run `DROP DATABASE` over the section's socket/TCP (`ema mdb <db>` as root,
  or any client). ema never removes a prod instance (`$EMA_PROD_BASE/<db>/`, its
  `my.cnf`, its `mariadb@<db>` unit).

## Standalone template usage

This repo is dual-role. It is a **tool consumed** by other projects —
consumers `require judijasa/ema` via Composer, which provides both the
`ema` CLI and `init-cluster.sh` (the isolated MariaDB dev-init) at
`vendor/bin/` — and it is also a **standalone, forkable template** that behaves like
its own consumer: the `ema sandbox` workflow runs from inside this repo
exactly as it would in a consumer, with only the data being this repo's own
(`pkg/`, `srv/`, `var/sandbox/`, `etc/router.ini`).

The one structural difference vs. an external consumer: ema does not consume
itself through Composer — its Makefile and shell invoke the local copies
(the in-tree `ema` launcher, `bin/ema.php`, and `src/`); `bin/dev/init-cluster.sh` is also
shipped (via Composer `bin`) for consumers' own data-dir init. **ema owns the mechanism
(the CLI and the MariaDB dev-init); the consumer (or this repo, standalone)
owns the data and policy.**

### Standalone dev init

1. Clone, enter the dev shell, and build the `test` database sandbox (nix
   provides the toolchain; `ema sandbox` initializes its own per-instance
   MariaDB, then applies the database bootstrap + schema dependencies — no
   composer, no `.env`, no machines.ini, no git-hooks):

   ```bash
   git clone <repo> ema
   cd ema
   nix develop
   ema sandbox srv/test-D01B9X95PUIWQ60Q -n
   ```

2. Or build a schema-package sandbox (a synthesized default database + the
   package's dependency graph):

   ```bash
   ema sandbox pkg/demo-1F2E3D4C5B6A7980 -n
   ```

Inspect the result interactively:

```bash
EMA_TARGET=sandbox ema mdb test
SHOW TABLES;
```

`ema sandbox` is deliberately simpler than a consumer's: it needs no
`composer install`, no `.env` (it reads the per-instance
`var/sandbox/<name>-<guid>/router.ini` or `$ROUTER_INI` / `etc/router.ini`,
never `.env`), no machines.ini, and no git-hooks. The reusable pieces are the
`ema` CLI (which initializes and runs each sandbox) and, optionally, the raw
data-dir init `init-cluster.sh`.

## Reuse contract (for consumers)

ema is a plain Composer package (`judijasa/ema`). A consumer adds a VCS
`repositories` entry for this repo and `require`s it (directly, or
transitively through an intermediate package):

```json
{
    "repositories": [
        { "type": "vcs", "url": "<ema git url>" }
    ],
    "require": {
        "judijasa/ema": "dev-main"
    }
}
```

Composer installs two reusable artifacts at `vendor/bin/`:

| Artifact | Purpose |
|---|---|
| `ema` | the MariaDB package-manager CLI |
| `init-cluster.sh` | the isolated MariaDB data-dir init (`mariadb-install-db` only — no daemon; `ema sandbox` starts instances), fully parameterized (data-dir/pid-file/socket) |

`ema sandbox` initializes each sandbox's own datadir inline, so the normal
path is just `ema sandbox <target>`; `init-cluster.sh` remains shipped as
the raw data-dir primitive behind that step. Everything else (`.env`
generation, `composer install` order, git-hooks) is consumer policy and
stays in the consumer.

### Schema package lookup (multi-provider)

`ema inspect` / `ema deps` / `ema sandbox` resolve a schema package
(`<name>-<GUID>`) across, in order:

1. the consumer's local `pkg/` (read + write — `ema schema` writes only here);
2. ema's own `pkg/`;
3. every installed Composer package that ships a `pkg/` subdirectory
   (discovered via `vendor/composer/installed.php`).

GUIDs make a match across roots unambiguous, so a consumer can depend on
schema packages shipped by *any* installed provider — not just ema — and ema
can arrive transitively.

### One-way direction (ema is the terminal provider)

ema's `pkg/` packages serve as **dependencies of schema packages shipped by
other repos**. Every cross-repo dependency edge points *into* ema: ema never
depends on another repo's `pkg/`, and its `composer.json` carries no
`require`/`require-dev`/`repositories` entries for sibling repos — it only
ships `pkg/`. This is structural, not asserted: ema requires nothing
external, so a consumer can depend on ema without ema depending back.

Consumers declare `judijasa/ema` directly and reference its packages by
`<name>-<GUID>`; the multi-provider lookup above resolves them from the
installed package's `pkg/` without ema knowing any specific provider's name.
