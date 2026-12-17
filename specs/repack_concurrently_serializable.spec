# Copyright (c) 2026 dataStone Inc.
# SPDX-License-Identifier: MIT
#
# REPACK (CONCURRENTLY) and write skew between SERIALIZABLE transactions
# (BUG #20055,
# https://www.postgresql.org/message-id/20055-741c92db1cae5055%40postgresql.org).
#
# Each of two transactions reads the table the other one inserts into, so no
# serial order allows both to commit. t2 inserts into a and commits, a is
# repacked, then t1 reads a with a snapshot older than t2's commit. The
# repacked row carries the REPACK's transaction ID instead of t2's, so stock
# PostgreSQL 19 does not find the conflict with t2 (heapam.c,
# HeapCheckForSerializableConflictOut): t1 reads a correct 0, both commit, and
# each table holds one row. With pg_repack_safe t1's read of a is an error.
#
# Controls, where PostgreSQL itself raises the serialization failure:
# - the same steps with no repack, and with a plain REPACK, which keeps the
#   rows' transaction IDs;
# - the reader of a commits before the REPACK (CONCURRENTLY), and an older
#   transaction then inserts into a. The guard does not check an INSERT's
#   target. The conflict is found because the REPACK moves the predicate locks
#   on a and its indexes to the whole table before the swap (repack.c,
#   rebuild_relation_finish_concurrent). Run with a sequential scan, and with
#   an index scan, which locks only a page of the index.

setup
{
    CREATE EXTENSION IF NOT EXISTS pg_repack_safe;
    CREATE TABLE a (id int PRIMARY KEY);
    CREATE TABLE b (id int PRIMARY KEY);
}

teardown
{
    DROP TABLE a, b;
}

session t1
step t1_begin   { BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT count(*) AS b FROM b; }
step t1_index   { SET LOCAL enable_seqscan = off; SET LOCAL enable_bitmapscan = off; }
step t1_read    { SELECT count(*) AS a FROM a; }
step t1_readkey { SELECT count(*) AS a FROM a WHERE id = 1; }
step t1_insert  { INSERT INTO b VALUES (1); }
step t1_commit  { COMMIT; }

session t2
step t2_begin   { BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT count(*) AS b FROM b; }
step t2_insert  { INSERT INTO a VALUES (1); }
step t2_commit  { COMMIT; }

session repacker
step p_fill     { INSERT INTO a SELECT g FROM generate_series(1001, 3000) g; }
step p_repack   { REPACK (CONCURRENTLY) a; }
step p_plain    { REPACK a; }
step p_locks    { SELECT relation::regclass, locktype FROM pg_locks WHERE mode = 'SIReadLock' AND relation IN ('a'::regclass, 'a_pkey'::regclass) ORDER BY 1, 2; }
step p_check    { SELECT (SELECT count(*) FROM a WHERE id = 1) AS a, (SELECT count(*) FROM b) AS b; }

# Stock: both commit. Expected: t1_read errors.
permutation t1_begin t2_begin t2_insert t2_commit p_repack t1_read t1_insert t1_commit p_check

# Controls: no repack, plain REPACK.
permutation t1_begin t2_begin t2_insert t2_commit t1_read t1_insert t1_commit p_check
permutation t1_begin t2_begin t2_insert t2_commit p_plain t1_read t1_insert t1_commit p_check

# Controls: t1 read a and committed before the repack; t2_insert errors.
permutation t2_begin t1_begin t1_read t1_insert t1_commit p_repack t2_insert t2_commit p_check
permutation p_fill t2_begin t1_begin t1_index t1_readkey t1_insert t1_commit p_locks p_repack p_locks t2_insert t2_commit p_check
