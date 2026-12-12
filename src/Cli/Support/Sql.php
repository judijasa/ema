<?php

namespace Ema\Cli\Support;

use Ema\Cli\Error;
use Ema\Config\DatabaseConfig;

/**
 * SQL builders: the schema/sandbox concatenation (buildSchemaSql), the srv and
 * synthesized bootstraps, and the tracked per-package/per-revision apply paths
 * (applySchemaPackages / applyRevisions). Each builder writes the generated SQL
 * to <outfile>; schema/package lookup uses sort_schemas.php in-process (no jq).
 */
final class Sql
{
    /**
     * Topo-sort the package graph rooted at $rootPkgs, concatenate each
     * package's upgrade.sql, wrap it in FK guards, and fill {{dbname}}. This is
     * the single-shot, untracked build: `create --dry-run` prints it and the
     * sandbox applies it (a disposable database, so re-running is safe). Real
     * databases go through applySchemaPackages, which records each guid.
     *
     * @param list<string> $rootPkgs
     */
    public static function buildSchemaSql(string $dbname, string $outfile, array $rootPkgs): void
    {
        $graph = \build_dependency_graph_roots($rootPkgs);
        $schemas = $graph->topological_sort();

        $sql = '';
        foreach ($schemas as $schema) {
            $dir = \find_package($schema);
            if ($dir === null) {
                throw new Error("schema package '$schema' not found");
            }
            if (is_file("$dir/upgrade.sql")) {
                $content = file_get_contents("$dir/upgrade.sql");
                if ($content !== false) {
                    $sql .= $content . "\n";
                }
            }
        }

        self::write($outfile, self::fkWrapped($dbname, $sql));
    }

    /**
     * Read srv/<name>-<GUID>/upgrade.sql and fill {{dbname}}/{{charset}}/
     * {{collation}} from default.php defaults.
     */
    public static function buildSrvBootstrapSql(string $srvDir, string $outfile): void
    {
        try {
            $config = require "$srvDir/default.php";
        } catch (\Throwable $e) {
            throw new Error("$srvDir/default.php: " . $e->getMessage());
        }
        if (!$config instanceof DatabaseConfig) {
            throw new Error("$srvDir/default.php must return an \\Ema\\Config\\DatabaseConfig");
        }
        $template = file_get_contents("$srvDir/upgrade.sql");
        if ($template === false) {
            throw new Error("cannot read $srvDir/upgrade.sql");
        }
        $out = str_replace(
            ['{{dbname}}', '{{charset}}', '{{collation}}'],
            [$config->dbname, $config->charset, $config->collation],
            $template,
        );
        self::write($outfile, $out);
    }

    /**
     * Synthesize a default bootstrap for a pkg/ sandbox (no srv package): a
     * default database with the given charset/collation. Database DDL only.
     */
    public static function buildSynthBootstrapSql(
        string $dbname,
        string $charset,
        string $collation,
        string $outfile,
    ): void {
        $out = "SET check_constraint_checks = OFF;\n"
            . "DROP DATABASE IF EXISTS $dbname;\n"
            . "CREATE OR REPLACE DATABASE $dbname\n"
            . "COMMENT 'ema $dbname database'\n"
            . "CHARACTER SET = '$charset'\n"
            . "COLLATE = '$collation';\n";
        self::write($outfile, $out);
    }

    /**
     * Apply already-topo-sorted schema packages to $dbname, once each, tracked
     * in ema_revision. Packages are applied one at a time (unlike
     * buildSchemaSql's single concatenation) so each guid is recorded only after
     * that package's own DDL succeeds: a mid-way failure leaves the failed
     * package and everything after it unrecorded, hence re-runnable. Prints
     * "Applied <pkg>" per newly applied package; skipped packages are silent
     * unless $verbose.
     *
     * @param list<string> $packages
     */
    public static function applySchemaPackages(Connection $conn, string $dbname, array $packages, bool $verbose): void
    {
        if (count($packages) === 0) {
            return;
        }
        self::ensureTrackingTable($conn, $dbname);
        $appliedGuids = self::appliedGuids($conn, $dbname);

        foreach ($packages as $pkg) {
            if ($pkg === '') {
                continue;
            }
            $guid = substr($pkg, -16);
            if (isset($appliedGuids[$guid])) {
                if ($verbose) {
                    fwrite(STDERR, "skip $pkg (already applied)\n");
                }
                continue;
            }
            $dir = \find_package($pkg);
            if ($dir === null) {
                throw new Error("schema package '$pkg' not found");
            }
            $sql = '';
            if (is_file("$dir/upgrade.sql")) {
                $content = file_get_contents("$dir/upgrade.sql");
                if ($content !== false) {
                    $sql = $content . "\n";
                }
            }
            if ($verbose) {
                fwrite(STDERR, "apply $pkg\n");
            }
            $file = tempnam(sys_get_temp_dir(), 'ema_pkg_');
            if ($file === false) {
                throw new Error('cannot create a temporary file');
            }
            self::write($file, self::fkWrapped($dbname, $sql));
            try {
                $conn->runRootSql($dbname, $file);
            } finally {
                @unlink($file);
            }
            $conn->runRootEval($dbname, "INSERT INTO ema_revision (guid, name) VALUES ('$guid', '$pkg');");
            echo "Applied $pkg\n";
        }
    }

    /**
     * Apply already-topo-sorted revisions to $dbname, once each, tracked in
     * ema_revision: create the tracking table idempotently, skip already-recorded
     * GUIDs, run each pending revision's upgrade.sql, then insert a tracking row.
     * Prints "Applied <rev>" per newly applied revision; skipped revisions are
     * silent unless $verbose.
     *
     * @param list<string> $revisions
     */
    public static function applyRevisions(Connection $conn, string $dbname, array $revisions, bool $verbose): void
    {
        self::ensureTrackingTable($conn, $dbname);
        $appliedGuids = self::appliedGuids($conn, $dbname);

        foreach ($revisions as $rev) {
            if ($rev === '') {
                continue;
            }
            $guid = substr($rev, -16);
            if (isset($appliedGuids[$guid])) {
                if ($verbose) {
                    fwrite(STDERR, "skip $rev (already applied)\n");
                }
                continue;
            }
            $dir = \find_revision_package($rev);
            if ($dir === null) {
                throw new Error("revision '$rev' not found under rev/");
            }
            if ($verbose) {
                fwrite(STDERR, "apply $rev\n");
            }
            $conn->runRootSql($dbname, "$dir/upgrade.sql");
            $conn->runRootEval($dbname, "INSERT INTO ema_revision (guid, name) VALUES ('$guid', '$rev');");
            echo "Applied $rev\n";
        }
    }

    /**
     * Record already-topo-sorted revisions in ema_revision WITHOUT running
     * their DDL. A fresh database's schema is already at the revision head
     * because its packages' upgrade.sql encode the post-revision shape (the
     * policy that every revision is mirrored by the equivalent package change),
     * so `ema create` baselines the reachable revision chain: the ledger is
     * left at head and a later `ema upgrade` finds nothing pending. Skipped
     * guids are silent unless $verbose.
     *
     * @param list<string> $revisions
     */
    public static function baselineRevisions(Connection $conn, string $dbname, array $revisions, bool $verbose): void
    {
        if (count($revisions) === 0) {
            return;
        }
        self::ensureTrackingTable($conn, $dbname);
        $appliedGuids = self::appliedGuids($conn, $dbname);

        foreach ($revisions as $rev) {
            if ($rev === '') {
                continue;
            }
            $guid = substr($rev, -16);
            if (isset($appliedGuids[$guid])) {
                if ($verbose) {
                    fwrite(STDERR, "skip $rev (already recorded)\n");
                }
                continue;
            }
            if (\find_revision_package($rev) === null) {
                throw new Error("revision '$rev' not found under rev/");
            }
            if ($verbose) {
                fwrite(STDERR, "baseline $rev\n");
            }
            $conn->runRootEval($dbname, "INSERT INTO ema_revision (guid, name) VALUES ('$guid', '$rev');");
            $appliedGuids[$guid] = true;
        }
    }

    /**
     * Create the ema_revision tracking table idempotently. Shared by both apply
     * paths: it is the checklist of applied schema-package and revision guids
     * (a package guid is the trailing 16 chars of its <name>-<GUID> ref, a
     * revision guid the trailing 16 chars of its <date>-<name>-R0<GUID> ref).
     */
    private static function ensureTrackingTable(Connection $conn, string $dbname): void
    {
        $tracking = tempnam(sys_get_temp_dir(), 'ema_upgrade_');
        if ($tracking === false) {
            throw new Error('cannot create a temporary file');
        }
        self::write(
            $tracking,
            "CREATE TABLE IF NOT EXISTS ema_revision (\n"
            . "    guid       VARCHAR(16)  NOT NULL,\n"
            . "    name       VARCHAR(255) NOT NULL,\n"
            . "    applied_at TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,\n"
            . "    PRIMARY KEY (guid)\n"
            . ");\n",
        );
        try {
            $conn->runRootSql($dbname, $tracking);
        } finally {
            @unlink($tracking);
        }
    }

    /**
     * The guids already recorded in ema_revision, as a set.
     *
     * @return array<string, true>
     */
    private static function appliedGuids(Connection $conn, string $dbname): array
    {
        $rows = $conn->runRootEval($dbname, 'SELECT guid FROM ema_revision;');
        $guids = [];
        foreach (preg_split('/\r?\n/', $rows) ?: [] as $guid) {
            if ($guid !== '') {
                $guids[$guid] = true;
            }
        }
        return $guids;
    }

    /** Wrap DDL in the FK guard pair and fill the {{dbname}} placeholder. */
    private static function fkWrapped(string $dbname, string $sql): string
    {
        return "SET FOREIGN_KEY_CHECKS=0;\n"
            . str_replace('{{dbname}}', $dbname, $sql)
            . "SET FOREIGN_KEY_CHECKS=1;\n";
    }

    /**
     * Verify, on scratch databases, that the schema packages and the pending
     * revisions describe the same head before `upgrade` mutates anything: a
     * fresh build from the packages (`desired`) must equal the existing
     * database with the pending revisions applied on top (`actual`). This is
     * the structural mirror of the policy that every revision is reflected by
     * the equivalent package change — if they diverge, the upgrade is refused
     * with a named diff. Runs only when there is pending revision DDL; the
     * real database is never mutated.
     *
     * @param list<string> $rootPkgs   dependency roots for the fresh build
     * @param list<string> $packages   topo-sorted schema packages
     * @param list<string> $revisions  topo-sorted revisions
     */
    public static function verifyUpgradeConsistency(
        Connection $conn,
        string $dbname,
        array $rootPkgs,
        array $packages,
        array $revisions,
    ): void {
        self::ensureTrackingTable($conn, $dbname);
        $applied = self::appliedGuids($conn, $dbname);

        $pendingRevisions = [];
        foreach ($revisions as $rev) {
            if ($rev !== '' && !isset($applied[substr($rev, -16)])) {
                $pendingRevisions[] = $rev;
            }
        }
        if (count($pendingRevisions) === 0) {
            return;
        }

        $desiredDb = self::scratchDatabase($conn, 'ema_diff_new_');
        $actualDb = self::scratchDatabase($conn, 'ema_diff_old_');
        try {
            $desired = self::desiredSignature($conn, $desiredDb, $rootPkgs);
            self::cloneSchema($conn, $dbname, $actualDb);

            foreach ($packages as $pkg) {
                if ($pkg === '' || isset($applied[substr($pkg, -16)])) {
                    continue;
                }
                $dir = \find_package($pkg);
                if ($dir === null) {
                    throw new Error("schema package '$pkg' not found");
                }
                if (is_file("$dir/upgrade.sql")) {
                    $content = file_get_contents("$dir/upgrade.sql");
                    if ($content !== false) {
                        self::applyScratchSql($conn, $actualDb, $content . "\n");
                    }
                }
            }

            foreach ($pendingRevisions as $rev) {
                $dir = \find_revision_package($rev);
                if ($dir === null) {
                    throw new Error("revision '$rev' not found under rev/");
                }
                $conn->runRootSql($actualDb, "$dir/upgrade.sql");
            }

            $actual = self::schemaSignature($conn, $actualDb);
            if ($desired !== $actual) {
                throw new Error(
                    "schema packages and pending revisions are inconsistent — refusing to upgrade.\n"
                    . self::diffSignature($desired, $actual),
                );
            }
        } finally {
            self::dropDatabase($conn, $desiredDb);
            self::dropDatabase($conn, $actualDb);
        }
    }

    /**
     * The desired head: a fresh scratch build from the packages at head.
     *
     * @param list<string> $rootPkgs
     */
    private static function desiredSignature(Connection $conn, string $scratchDb, array $rootPkgs): string
    {
        $sqlFile = tempnam(sys_get_temp_dir(), 'ema_diff_');
        if ($sqlFile === false) {
            throw new Error('cannot create a temporary file');
        }
        try {
            self::buildSchemaSql($scratchDb, $sqlFile, $rootPkgs);
            $conn->runRootSql($scratchDb, $sqlFile);
        } finally {
            @unlink($sqlFile);
        }
        return self::schemaSignature($conn, $scratchDb);
    }

    /** Apply a single package's SQL to a scratch database (FK-wrapped). */
    private static function applyScratchSql(Connection $conn, string $scratchDb, string $sql): void
    {
        $file = tempnam(sys_get_temp_dir(), 'ema_pkg_diff_');
        if ($file === false) {
            throw new Error('cannot create a temporary file');
        }
        self::write($file, self::fkWrapped($scratchDb, $sql));
        try {
            $conn->runRootSql($scratchDb, $file);
        } finally {
            @unlink($file);
        }
    }

    /**
     * A canonical structural signature of <dbname>: one ordered line per object
     * (tables, columns, indexes, foreign keys, views, triggers), compared as
     * text. Excludes the ema_revision tracking table (infrastructure, not
     * schema). Structure only — no data.
     */
    private static function schemaSignature(Connection $conn, string $dbname): string
    {
        $section = function (string $label, string $sql) use ($conn, $dbname): string {
            $sql = str_replace('{db}', $dbname, $sql);
            $rows = trim($conn->runRootEval('', $sql));
            return $label . ($rows === '' ? '' : "\n" . $rows);
        };

        return implode("\n", [
            $section('TABLES', "SELECT TABLE_NAME,TABLE_TYPE,ENGINE,TABLE_COLLATION"
                . " FROM information_schema.TABLES WHERE TABLE_SCHEMA='{db}'"
                . " AND TABLE_NAME<>'ema_revision' ORDER BY TABLE_NAME"),
            $section('COLUMNS', "SELECT TABLE_NAME,ORDINAL_POSITION,COLUMN_NAME,COLUMN_TYPE,IS_NULLABLE,"
                . "IFNULL(HEX(COLUMN_DEFAULT),''),EXTRA,CHARACTER_SET_NAME,COLLATION_NAME"
                . " FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='{db}'"
                . " AND TABLE_NAME<>'ema_revision' ORDER BY TABLE_NAME,ORDINAL_POSITION"),
            $section('INDEXES', "SELECT TABLE_NAME,INDEX_NAME,NON_UNIQUE,SEQ_IN_INDEX,COLUMN_NAME,"
                . "IFNULL(SUB_PART,''),IFNULL(INDEX_TYPE,'') FROM information_schema.STATISTICS"
                . " WHERE TABLE_SCHEMA='{db}' AND TABLE_NAME<>'ema_revision'"
                . " ORDER BY TABLE_NAME,INDEX_NAME,SEQ_IN_INDEX"),
            $section('FKS', "SELECT TABLE_NAME,CONSTRAINT_NAME,COLUMN_NAME,REFERENCED_TABLE_NAME,"
                . "REFERENCED_COLUMN_NAME,ORDINAL_POSITION FROM information_schema.KEY_COLUMN_USAGE"
                . " WHERE TABLE_SCHEMA='{db}' AND REFERENCED_TABLE_NAME IS NOT NULL"
                . " AND TABLE_NAME<>'ema_revision' ORDER BY CONSTRAINT_NAME,ORDINAL_POSITION"),
            $section('VIEWS', "SELECT TABLE_NAME,HEX(VIEW_DEFINITION) FROM information_schema.VIEWS"
                . " WHERE TABLE_SCHEMA='{db}' ORDER BY TABLE_NAME"),
            $section('TRIGGERS', "SELECT TRIGGER_NAME,EVENT_MANIPULATION,EVENT_OBJECT_TABLE,"
                . "ACTION_TIMING,HEX(ACTION_STATEMENT) FROM information_schema.TRIGGERS"
                . " WHERE TRIGGER_SCHEMA='{db}' ORDER BY TRIGGER_NAME"),
        ]);
    }

    /** Clone the structure of $fromDb into the (empty) $toDb scratch database. */
    private static function cloneSchema(Connection $conn, string $fromDb, string $toDb): void
    {
        $dump = $conn->dumpSchema($fromDb);
        if (trim($dump) === '') {
            return;
        }
        $file = tempnam(sys_get_temp_dir(), 'ema_clone_');
        if ($file === false) {
            throw new Error('cannot create a temporary file');
        }
        self::write($file, "SET FOREIGN_KEY_CHECKS=0;\n" . $dump . "SET FOREIGN_KEY_CHECKS=1;\n");
        try {
            $conn->runRootSql($toDb, $file);
        } finally {
            @unlink($file);
        }
    }

    private static function scratchDatabase(Connection $conn, string $prefix): string
    {
        $name = $prefix . bin2hex(random_bytes(6));
        $conn->runRootEval('', "CREATE DATABASE $name;");
        return $name;
    }

    private static function dropDatabase(Connection $conn, string $name): void
    {
        $conn->runRootEval('', "DROP DATABASE IF EXISTS $name;");
    }

    /** A human-readable line diff of two structural signatures. */
    private static function diffSignature(string $desired, string $actual): string
    {
        $d = array_values(array_filter(preg_split('/\r?\n/', $desired) ?: [], fn(string $l): bool => $l !== ''));
        $a = array_values(array_filter(preg_split('/\r?\n/', $actual) ?: [], fn(string $l): bool => $l !== ''));
        $onlyDesired = array_values(array_diff($d, $a));
        $onlyActual = array_values(array_diff($a, $d));

        $lines = ['only in the package build (' . count($onlyDesired) . '):'];
        foreach (array_slice($onlyDesired, 0, 10) as $line) {
            $lines[] = '  - ' . str_replace("\t", ' | ', $line);
        }
        $lines[] = 'only after applying revisions (' . count($onlyActual) . '):';
        foreach (array_slice($onlyActual, 0, 10) as $line) {
            $lines[] = '  + ' . str_replace("\t", ' | ', $line);
        }
        return implode("\n", $lines);
    }

    private static function write(string $outfile, string $content): void
    {
        if (file_put_contents($outfile, $content) === false) {
            throw new Error("cannot write $outfile");
        }
    }
}
