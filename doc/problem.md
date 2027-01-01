# The problem in detail

PostgreSQL 19's `REPACK (CONCURRENTLY)` rewrites a table without blocking
reads or writes. In 19.0 its reference page carries this warning, under
["Notes on Concurrent Operation"](https://www.postgresql.org/docs/19/sql-repack.html#SQL-REPACK-NOTES-ON-CONCURRENTLY):

> [!WARNING]
> `REPACK` with the `CONCURRENTLY` option is not MVCC-safe. After the
> repacking transaction commits, the table will appear empty to concurrent
> transactions, if they are using a snapshot taken before repacking started.
> See [Section 13.6](https://www.postgresql.org/docs/19/mvcc-caveats.html)
> for more details.

In practice, after it commits, a transaction whose snapshot was taken
before it committed, and which had not yet touched the table, reads the
table as **empty**. Nothing raises an error. The same happens to `pg_dump`
(a dump with the table's rows missing), to cursors, and to logical
replication's initial table copy (a subscriber that never gets the table's
existing rows).

> [!IMPORTANT]
> **The 19.0 warning understates who is affected.** It names only snapshots
> taken before the repack *started*. A snapshot taken while the repack
> runs, before it commits, also reads the table as empty. Section 13.6,
> "Caveats", has it right. On the `REL_19_STABLE` branch, for 19.1, the
> warning says "a snapshot taken before the repacking transaction
> committed. That includes a snapshot taken while `REPACK` was running"
> ([d61e1390145](https://git.postgresql.org/gitweb/?p=postgresql.git;a=commit;h=d61e1390145)).
> This extension covers both cases (`t/001_repack_pg_dump.pl` tests a
> `pg_dump` that starts while the repack waits for its final lock).

`REPACK (CONCURRENTLY)` is built on the
[pg_squeeze](https://github.com/cybertec-postgresql/pg_squeeze) extension,
not on [pg_repack](https://reorg.github.io/pg_repack/), and both of those
tools have the same caveat: pg_squeeze
documents it, pg_repack does not. Using an extension is a choice, but in
core it was a known trade-off, made for performance and simplicity with a
plan to fix it later. The REPACK (CONCURRENTLY) command's history and its
sources are in [doc/research/history.md](research/history.md).

## The demo

`demo/demo.sh` runs four small scenarios on a throwaway PostgreSQL 19
server, first without the extension and then with it. It needs only the
PostgreSQL 19 binaries and this extension installed, and it touches no
existing server.

```bash
make install
demo/demo.sh
```

The first scenario is a report that reads `customers`, then `orders`, in one
transaction, while another session repacks `orders` in between. The table
holds 1000 orders worth 10000.00, and the repack changes none of them, so
the right answer is `1000 | 10000.00`. On stock PostgreSQL 19 the report is
told there are no orders:

```text
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT count(*) AS customers FROM customers;
 customers
-----------
       100

-- Meanwhile another session repacks orders.
\! psql -X -q -c "REPACK (CONCURRENTLY) orders"

SELECT count(*) AS orders, sum(amount) AS revenue FROM orders;
 orders | revenue
--------+---------
      0 |
```

With pg_repack_safe, the same statement fails, and the report, run again in
a new transaction, gets the right answer:

```text
SELECT count(*) AS orders, sum(amount) AS revenue FROM orders;
ERROR:  cannot read table "orders" with this snapshot
DETAIL:  REPACK (CONCURRENTLY) rewrote the table after the snapshot was
taken, and row visibility for older snapshots was not preserved.
HINT:  Retry the transaction.
COMMIT;
ROLLBACK

-- The report is retried.
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT count(*) AS customers FROM customers;
 customers
-----------
       100

SELECT count(*) AS orders, sum(amount) AS revenue FROM orders;
 orders | revenue
--------+----------
   1000 | 10000.00

COMMIT;
```

The next two scenarios show an `UPDATE` that reports `UPDATE 0` for ten
matching rows, and a `DELETE` of a customer's orders that removes none of
them before the customer itself is deleted. With the extension both get the
same error.

**The last scenario is `pg_dump`, and it is the one most likely to bite.**
You do not have to choose `REPEATABLE READ` to be exposed: `pg_dump` runs in
a `REPEATABLE READ` transaction of its own. On stock PostgreSQL 19 the dump
succeeds, and the table's rows are missing from it:

```text
pg_dump --data-only --table=orders --snapshot=... > orders.dump
pg_dump exit status: 0
rows in the dump: 0
```

That dump is a backup that cannot restore the table. It is not corrupt in a
way anything detects: the exit status is 0, and the file is well-formed,
with an empty data section where the table's rows belong. Backup jobs and
monitoring report success. The loss shows only when someone restores the
backup and notices (or NOT!) that the restored table is empty, and by then
the source rows may have changed and the older backups that held them may
have been rotated out.

With pg_repack_safe the dump fails instead. A failed backup is noticed and
run again; a silently incomplete one is not:

```text
pg_dump: error: query failed: ERROR:  cannot read table "orders" with this snapshot
DETAIL:  REPACK (CONCURRENTLY) rewrote the table after the snapshot was
taken, and row visibility for older snapshots was not preserved.
HINT:  Retry the transaction.
pg_dump: detail: Query was: COPY public.orders (id, customer_id, amount, status) TO stdout;
pg_dump exit status: 1
rows in the dump: 0

-- The dump is run again, with a snapshot of its own.
pg_dump --data-only --table=orders > orders.dump
pg_dump exit status: 0
rows in the dump: 1000
```

The demo fixes the timing with an exported snapshot (`--snapshot`).
`t/001_repack_pg_dump.pl` tests that case and a plain `pg_dump` with the
extension. On stock PostgreSQL it tests that the incomplete dump restores
without an error, as an empty table.

### Which dumps are exposed

`pg_dump` takes its snapshot first and locks the tables it dumps after
that, one after the other (`pg_dump.c`, `getTables`). A table is dumped
without its rows when `REPACK (CONCURRENTLY)` commits on it between the
snapshot and the lock:

- **A dump that asks for its lock on the table while the repack holds or
  waits for its final lock.** The request queues behind the repack's
  `ACCESS EXCLUSIVE` request. The repack waits for every transaction
  already reading the table, so this state lasts as long as the longest of
  them:

  ```text
  s1: BEGIN;
  s1: SELECT count(*) FROM orders;
  s2: REPACK (CONCURRENTLY) orders;                     -- waits for s1
  $ pg_dump --data-only --table=orders > orders.dump    # waits for s2
  s1: COMMIT;
  pg_dump exits with status 0, and orders.dump has no rows
  ```

- **A dump with `--snapshot`**, when the repack commits at any time after
  the snapshot was taken and before `pg_dump` locks the table. Nothing has
  to wait, and the window is as long as the snapshot is old.

A table that `pg_dump` has locked before the repack asks for its final
lock is dumped with every row, and the repack waits for the dump
(`t/001_repack_pg_dump.pl`, case 3). That does not make a dump safe to
start while a repack is still copying: `pg_dump` can wait for its lock on
one table while the repack finishes on a table it has not locked yet, and
that table is then dumped without its rows.

With pg_repack_safe every dump that would lack a table's rows fails with
the error above: the check compares the dump's snapshot with the repack's
commit, whatever the dump waited for (`t/001_repack_pg_dump.pl`, cases 1
and 2).

`TRUNCATE` and the rewriting forms of `ALTER TABLE` empty a dump in the
same two ways, and **pg_repack_safe does not guard them**. They hold
`ACCESS EXCLUSIVE` from their first moment until their transaction commits,
so a plain dump that asks for its lock in that time is exposed:

```text
s2: BEGIN;
s2: TRUNCATE orders;
s2: INSERT INTO orders SELECT generate_series(1, 1000);
$ pg_dump --data-only --table=orders > orders.dump    # waits for s2
s2: COMMIT;
pg_dump exits with status 0, and orders.dump has no rows
```

The same happens with `ALTER TABLE orders ADD COLUMN ts timestamptz DEFAULT
clock_timestamp()` in place of the `TRUNCATE` and `INSERT`.
`t/001_repack_pg_dump.pl` pins both with the extension loaded. PostgreSQL's
`pg_dump` reference page does not mention any of this; a documentation
patch that adds it is
[under review](https://commitfest.postgresql.org/patch/7739/).

`t/018_demo.pl` runs the demo and checks every one of these outputs.
