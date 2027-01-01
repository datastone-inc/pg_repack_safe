# Copyright (c) 2026 dataStone Inc.
# SPDX-License-Identifier: MIT
#
# pg_dump against REPACK (CONCURRENTLY).
#
# pg_dump reads every table under one REPEATABLE READ snapshot. A table that
# REPACK (CONCURRENTLY) rewrites and commits after that snapshot was taken,
# but before pg_dump locks the table, is dumped with no rows on stock
# PostgreSQL 19: pg_dump exits 0 and the dump silently lacks the table's data.
#
# With pg_repack_safe preloaded and created, the cases marked "GUARDED"
# expect pg_dump to fail with the reader guard's error instead. pg_dump reads
# the table with COPY ... TO stdout (pg_dump.c, dumpTableData_copy), which scans the table
# without the executor (copyto.c, DoCopyTo and CopyRelationTo), so these cases are
# caught by the COPY check in the ProcessUtility hook. pg_dump prints only
# the primary message, so the SQLSTATE is not pinned here.
#
# The cases marked "NOT GUARDED" pin what the extension leaves as it is: a
# pg_dump behind TRUNCATE or a rewriting ALTER TABLE dumps no rows.

use strict;
use warnings FATAL => 'all';

use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use FindBin;
use lib $FindBin::RealBin;
use RepackSafeTest;
use IPC::Run;

my $rows = 5;

my $node = preloadedNode('main');
$node->start;

$node->safe_psql('postgres', qq{
    CREATE EXTENSION pg_repack_safe;
    CREATE TABLE customers (id int PRIMARY KEY, name text NOT NULL);
    INSERT INTO customers SELECT g, 'customer ' || g FROM generate_series(1, $rows) g;
});

my $repack_sql = 'REPACK (CONCURRENTLY) customers USING INDEX customers_pkey;';
my $guard_error = qr/cannot read table "customers" with this snapshot/;

# Number of data rows of a table (customers unless named) in a plain-format,
# data-only dump.
sub dumpedRows
{
    my ($dump, $table) = @_;
    $table //= 'customers';
    my ($copy) = $dump =~ /^COPY public\.$table .*? FROM stdin;\n(.*?)^\\\.$/ms;
    die "no COPY block for $table in dump:\n$dump" unless defined $copy;
    my @lines = split /\n/, $copy;
    return scalar @lines;
}

sub dumpArgs
{
    return ('pg_dump', '--data-only', '--table=customers',
        '--dbname=' . $node->connstr('postgres'), @_);
}

# Control: a dump with no concurrent REPACK holds every row.
{
    my ($out, $err) = run_command([dumpArgs()]);
    is(dumpedRows($out), $rows, 'control: dump without concurrent REPACK has all rows');
}

# Case 1: pg_dump --snapshot with a snapshot exported before REPACK starts.
# This is how a dump is made consistent with a logical replication slot or
# with other dumps. The exporting transaction never reads customers, so it
# holds no lock that would make REPACK wait.
{
    my $holder = $node->background_psql('postgres');
    $holder->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
    my $snapshot = $holder->query_safe('SELECT pg_export_snapshot()');
    chomp $snapshot;

    $node->safe_psql('postgres', $repack_sql);

    my ($out, $err) = ('', '');
    my $ok = IPC::Run::run([dumpArgs("--snapshot=$snapshot")],
        '>', \$out, '2>', \$err);
    ok(!$ok, 'GUARDED: pg_dump with a pre-REPACK exported snapshot fails');

    # The retry the error asks for: a dump with its own, newer snapshot.
    my ($retry) = run_command([dumpArgs()]);
    is(dumpedRows($retry), $rows,
        'GUARDED: exported snapshot: pg_dump run again dumps every row');
    like($err, $guard_error,
        'GUARDED: exported snapshot: pg_dump reports the guard error');

    $holder->query_safe('COMMIT');
    $holder->quit;
}

# Case 2: a plain pg_dump that starts while REPACK (CONCURRENTLY) is running.
# pg_dump takes its snapshot, then queues for ACCESS SHARE on customers behind
# REPACK's ACCESS EXCLUSIVE request at the swap. REPACK commits, pg_dump gets
# the lock and reads the new table with its older snapshot. To make the
# interleaving deterministic, a third session holds ACCESS SHARE on customers
# so REPACK stalls at the swap until that session commits.
{
    my $blocker = $node->background_psql('postgres');
    $blocker->query_safe('BEGIN');
    $blocker->query_safe('SELECT count(*) FROM customers');

    my $repacker = $node->background_psql('postgres');
    $repacker->query_until(qr/repack_started/,
        "\\echo repack_started\n$repack_sql\n");

    # REPACK queues for its swap.
    waitForLockRequest($node, 'customers', 'AccessExclusiveLock');

    my ($out, $err) = ('', '');
    my $dump = IPC::Run::start([dumpArgs()], '>', \$out, '2>', \$err);

    # pg_dump queues behind it.
    waitForLockRequest($node, 'customers', 'AccessShareLock');

    $blocker->query_safe('COMMIT');
    $blocker->quit;

    $dump->finish;
    isnt($dump->result(0), 0,
        'GUARDED: pg_dump started during REPACK fails');
    like($err, $guard_error,
        'GUARDED: concurrent: pg_dump reports the guard error');

    $repacker->quit;
}

# Case 3: a plain pg_dump that already holds its lock on customers when
# REPACK (CONCURRENTLY) asks for ACCESS EXCLUSIVE. REPACK waits for the
# dump, and the dump holds every row. pg_dump locks every table before it
# dumps any data (pg_dump.c, getTables) and dumps dump_first before
# customers, in name order. Nothing reads pg_dump's output while it dumps dump_first, which is
# larger than the pipe and the socket buffers, so pg_dump stops there with
# its backend waiting to send. A backend in that state does not absorb the
# barrier with which the first logical slot enables logical decoding
# (logicalctl.c, EnableLogicalDecoding), and REPACK would wait for it
# before copying anything, so a slot that exists before the dump starts
# keeps logical decoding enabled.
{
    $node->safe_psql('postgres', q{
        CREATE TABLE dump_first (id int, filler text);
        INSERT INTO dump_first
            SELECT g, repeat('x', 200) FROM generate_series(1, 200000) g;
        SELECT pg_create_logical_replication_slot('keep_logical', 'pgoutput');
    });

    my ($out, $err) = ('', '');
    my $dump = IPC::Run::start([dumpArgs('--table=dump_first')],
        '>', \$out, '2>', \$err);
    $node->poll_query_until('postgres', q{
        SELECT EXISTS (SELECT 1 FROM pg_stat_activity
                       WHERE wait_event = 'ClientWrite'
                         AND query LIKE 'COPY public.dump_first %')
    }) or die 'pg_dump did not stop while dumping dump_first';
    is($node->safe_psql('postgres', q{
            SELECT count(*) FROM pg_locks
            WHERE relation = 'customers'::regclass
              AND mode = 'AccessShareLock' AND granted}),
        '1', 'lock held: pg_dump holds ACCESS SHARE on customers');

    my $repacker = $node->background_psql('postgres');
    $repacker->query_until(qr/repack_started/,
        "\\echo repack_started\n$repack_sql\n");
    waitForLockRequest($node, 'customers', 'AccessExclusiveLock');

    $dump->finish;
    is($dump->result(0), 0, 'lock held: pg_dump exits 0') or diag($err);
    is(dumpedRows($out), $rows, 'lock held: the dump holds every row');

    $node->poll_query_until('postgres', q{
        SELECT NOT EXISTS (SELECT 1 FROM pg_locks
                           WHERE relation = 'customers'::regclass
                             AND mode = 'AccessExclusiveLock')
    }) or die 'REPACK did not finish after the dump';
    $repacker->quit;
    $node->safe_psql('postgres', q{
        SELECT pg_drop_replication_slot('keep_logical');
        DROP TABLE dump_first;
    });
}

# TRUNCATE and a rewriting ALTER TABLE are not guarded (README, "What
# pg_repack_safe does not guarantee"). A plain pg_dump that starts while
# either holds its ACCESS EXCLUSIVE lock queues behind it with a snapshot
# already taken. When the command's transaction commits, pg_dump reads the
# table with that snapshot: it exits 0 and the dump holds no rows, with the
# extension loaded as without it. Each call runs one such command against a
# table of its own and returns pg_dump's exit status, output and errors.
sub dumpBehindWriter
{
    my ($table, $writerSql) = @_;

    $node->safe_psql('postgres', qq{
        CREATE TABLE $table (id int PRIMARY KEY);
        INSERT INTO $table SELECT generate_series(1, $rows);
    });

    my $writer = $node->background_psql('postgres');
    $writer->query_safe('BEGIN');
    $writer->query_safe($writerSql);

    my ($out, $err) = ('', '');
    my $dump = IPC::Run::start(['pg_dump', '--data-only', "--table=$table",
            '--dbname=' . $node->connstr('postgres')],
        '>', \$out, '2>', \$err);
    waitForLockRequest($node, $table, 'AccessShareLock');

    $writer->query_safe('COMMIT');
    $writer->quit;

    $dump->finish;
    return ($dump->result(0), $out, $err);
}

{
    my ($status, $out, $err) = dumpBehindWriter('truncated', qq{
        TRUNCATE truncated;
        INSERT INTO truncated SELECT generate_series(1, $rows);
    });
    is($status, 0, 'NOT GUARDED: pg_dump behind TRUNCATE exits 0')
        or diag($err);
    is(dumpedRows($out, 'truncated'), 0,
        'NOT GUARDED: pg_dump behind TRUNCATE dumps no rows');
    is($node->safe_psql('postgres', 'SELECT count(*) FROM truncated'), $rows,
        'NOT GUARDED: the truncated and refilled table holds every row');
}

{
    my ($status, $out, $err) = dumpBehindWriter('altered', q{
        ALTER TABLE altered
            ADD COLUMN ts timestamptz DEFAULT clock_timestamp();
    });
    is($status, 0,
        'NOT GUARDED: pg_dump behind a rewriting ALTER TABLE exits 0')
        or diag($err);
    is(dumpedRows($out, 'altered'), 0,
        'NOT GUARDED: pg_dump behind a rewriting ALTER TABLE dumps no rows');
    is($node->safe_psql('postgres', 'SELECT count(*) FROM altered'), $rows,
        'NOT GUARDED: the altered table holds every row');
}

# A dump of the whole database leaves the records behind: their relation
# OIDs and transaction IDs mean nothing in another database
# (doc/installation.md, "Dump and Restore").
{
    isnt($node->safe_psql('postgres',
            'SELECT count(*) FROM repack_safe.rewrites'),
        '0', 'the record table holds records');
    my ($out, $err) = run_command(
        [ 'pg_dump', '--dbname=' . $node->connstr('postgres') ]);
    like($out, qr/^CREATE EXTENSION IF NOT EXISTS pg_repack_safe\b/m,
        'a full dump creates the extension');
    unlike($out, qr/repack_safe.rewrites/,
        'a full dump does not carry the records');
}

# The table itself is intact; only the dumps above were wrong.
is($node->safe_psql('postgres', 'SELECT count(*) FROM customers'), $rows,
    'customers still holds every row');

$node->stop;

# Stock PostgreSQL 19, without the library: case 1 again. pg_dump succeeds
# and the dump holds no rows of customers. Restored, the dump gives an empty
# table without an error, so nothing between the dump and the restore says
# that the backup lacks the table's data.
{
    my $stock = preloadedNode('stock', libraries => '');
    $stock->start;
    $stock->safe_psql('postgres', qq{
        CREATE TABLE customers (id int PRIMARY KEY, name text NOT NULL);
        INSERT INTO customers SELECT g, 'customer ' || g FROM generate_series(1, $rows) g;
        CREATE DATABASE restored;
    });

    my $holder = $stock->background_psql('postgres');
    $holder->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
    my $snapshot = $holder->query_safe('SELECT pg_export_snapshot()');
    chomp $snapshot;

    $stock->safe_psql('postgres', $repack_sql);

    my ($out, $err) = ('', '');
    my $ok = IPC::Run::run(['pg_dump', '--data-only', '--table=customers',
            '--dbname=' . $stock->connstr('postgres'), "--snapshot=$snapshot"],
        '>', \$out, '2>', \$err);
    ok($ok, 'STOCK: pg_dump with a pre-REPACK exported snapshot exits 0')
        or diag($err);
    is(dumpedRows($out), 0, 'STOCK: the dump holds no rows of customers');

    $holder->query_safe('COMMIT');
    $holder->quit;

    $stock->safe_psql('restored',
        'CREATE TABLE customers (id int PRIMARY KEY, name text NOT NULL)');
    my ($restoreOut, $restoreErr) = ('', '');
    my $restored = IPC::Run::run(['psql', '-X', '-q', '-v', 'ON_ERROR_STOP=1',
            '--dbname=' . $stock->connstr('restored')],
        '<', \$out, '>', \$restoreOut, '2>', \$restoreErr);
    ok($restored, 'STOCK: the dump restores without an error')
        or diag($restoreErr);
    is($stock->safe_psql('restored', 'SELECT count(*) FROM customers'), '0',
        'STOCK: the restored customers table is empty');
    is($stock->safe_psql('postgres', 'SELECT count(*) FROM customers'), $rows,
        'STOCK: the source table still holds every row');

    $stock->stop;
}

done_testing();
