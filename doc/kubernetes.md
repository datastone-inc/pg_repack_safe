# Kubernetes and managed services

pg_repack_safe needs what [installation.md](installation.md#requirements)
lists on any platform: the library preloaded on the primary and on every
server that replays its WAL, the replicas restarted with a new build before
the primary, and the extension created in each database where
`REPACK (CONCURRENTLY)` runs. This page shows how to meet those requirements
with two Kubernetes operators, and what is left on a managed service.

## CloudNativePG

CloudNativePG mounts an extension from its own image, read-only, next to
the PostgreSQL image (its "image volume extensions"). pg_repack_safe
publishes that image:

```text
ghcr.io/datastone-inc/pg_repack_safe:<version>-19-<distro>
```

`<version>` is the library's version (`1.0.0`), an image that is never
replaced once published, or its first two parts (`1.0`), which names the
highest `1.0.x` release; `<distro>` is the Debian release of the
PostgreSQL image, `trixie` or `bookworm`. The image holds the library, the
control file, the install scripts and the licence, for `amd64` and `arm64`.
Its label `ca.datastone.pg_repack_safe.postgresql.version` names the
PostgreSQL release the library was compiled against. A published image
keeps that library while the tag of the PostgreSQL image moves to each new
minor release, so `images.yml` tests the published image this page names
on the PostgreSQL image of the day, once a week.

It needs:

- PostgreSQL 19, from a `ghcr.io/cloudnative-pg/postgresql` image of the
  same Debian release;
- CloudNativePG 1.27 or later;
- Kubernetes 1.35 or later, or 1.33 and 1.34 with the `ImageVolume`
  feature gate on, and containerd 2.1 or later (or CRI-O 1.31 or later) on
  the nodes.

It is tested with CloudNativePG 1.31.0 on kind 0.33.0 (Kubernetes 1.37)
by `packaging/cnpg/test/e2e.sh`, which deploys the two manifests on this
page.

### A cluster

<!-- packaging/cnpg/cluster.yaml -->
```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: pg19
spec:
  instances: 2
  imageName: ghcr.io/cloudnative-pg/postgresql:19-minimal-trixie
  postgresql:
    parameters:
      hot_standby_feedback: "on"
    shared_preload_libraries:
      - pg_repack_safe
    extensions:
      - name: pg_repack_safe
        image:
          reference: ghcr.io/datastone-inc/pg_repack_safe:1.0.0-19-trixie
  storage:
    size: 1Gi
---
apiVersion: postgresql.cnpg.io/v1
kind: Database
metadata:
  name: pg19-app
spec:
  cluster:
    name: pg19
  name: app
  owner: app
  extensions:
    - name: pg_repack_safe
      ensure: present
```

- `extensions` mounts the image on every instance and points
  `dynamic_library_path` and `extension_control_path` at it.
  It does not load the library: `shared_preload_libraries` does. Add
  `pg_repack_safe` to any libraries already listed there.
- `hot_standby_feedback` is the setting
  [installation.md](installation.md#configuring-the-servers) recommends on
  every hot standby. CloudNativePG gives each replica of the cluster a
  physical replication slot (`e2e.sh`, check 3). A replica cluster streams
  without one (`pgbasebackup/cmd.go` in CloudNativePG 1.31.0 passes no slot
  name to `UpdateReplicaConfiguration`), so its feedback holds the
  primary's cleanup back only while it is connected
  ([standbys.md](standbys.md)).
- The `Database` resource creates the extension in `app`. A superuser can
  instead run `CREATE EXTENSION pg_repack_safe;` in each database.

Adding the extension, or changing its image, restarts every instance:
CloudNativePG restarts the replicas first and the primary last, the order
an upgrade needs ([installation.md](installation.md#verifying-the-installation)).
With `primaryUpdateStrategy: supervised` the primary waits for you instead.

### Checking each instance

The guard is in force only where `repack_safe.status()` returns `t`. Check
it on every instance, in each database with the extension:

```bash
for pod in $(kubectl get pods -l cnpg.io/cluster=pg19 -o name)
do
  kubectl exec "$pod" -c postgres -- psql -X -At -d app \
    -c 'SELECT repack_safe.status()'
done
```

and the library's version with:

```sql
SELECT module_name, version FROM pg_get_loaded_modules()
WHERE module_name = 'pg_repack_safe';
```

### Clusters that replay this cluster's WAL

Every server that replays WAL with a `REPACK (CONCURRENTLY)` in it must
preload the library. Without it, replay stops with "resource manager with
ID 149 not registered" at the first `REPACK (CONCURRENTLY)` record it
reaches. It reaches none when it starts from a checkpoint whose redo point
lies between a repack's swap and its commit, and that server then runs
without the guard and without an error
([limits.md](limits.md#if-the-requirements-are-not-met)).
In CloudNativePG that is each `Cluster` made from this one, which therefore
lists the same `extensions` and `shared_preload_libraries`:

- a replica cluster (`replica.enabled`), such as this one, copied with
  `pg_basebackup` and kept up to date by streaming:

  <!-- packaging/cnpg/replica-cluster.yaml -->
  ```yaml
  apiVersion: postgresql.cnpg.io/v1
  kind: Cluster
  metadata:
    name: pg19-replica
  spec:
    instances: 1
    imageName: ghcr.io/cloudnative-pg/postgresql:19-minimal-trixie
    postgresql:
      parameters:
        hot_standby_feedback: "on"
      shared_preload_libraries:
        - pg_repack_safe
      extensions:
        - name: pg_repack_safe
          image:
            reference: ghcr.io/datastone-inc/pg_repack_safe:1.0.0-19-trixie
    bootstrap:
      pg_basebackup:
        source: pg19
    replica:
      enabled: true
      source: pg19
    externalClusters:
      - name: pg19
        connectionParameters:
          host: pg19-rw
          user: streaming_replica
          dbname: postgres
          sslmode: verify-full
        sslKey:
          name: pg19-replication
          key: tls.key
        sslCert:
          name: pg19-replication
          key: tls.crt
        sslRootCert:
          name: pg19-ca
          key: ca.crt
    storage:
      size: 1Gi
  ```

- a cluster bootstrapped with `bootstrap.pg_basebackup` or
  `bootstrap.recovery`, including a point-in-time recovery, for as long as
  the WAL it replays holds a `REPACK (CONCURRENTLY)`.

A replica cluster is tested (`e2e.sh`). `bootstrap.recovery` from a
backup is not tested. What follows is read from CloudNativePG's source at
v1.31.0:

- The recovery replays its WAL in an init container of the instance's own
  pod (`AddBootstrapInitContainer` in `pkg/specs/pods.go`, and
  `ConfigureInstanceAfterRestore` in `pkg/management/postgres/restore.go`,
  which starts PostgreSQL and waits for the end of recovery).
- That container mounts the extension images the `Cluster` lists
  (`createInstanceInitContainer` in `pkg/specs/jobs.go`).
- The configuration it replays with has the `Cluster`'s
  `shared_preload_libraries`, and the `dynamic_library_path` of its
  `extensions` (`createPostgresqlConfiguration` in
  `pkg/management/postgres/configuration.go`).

A `Cluster` that lists the extension and the library therefore replays
with the library preloaded. One that lists neither stops at the first
`REPACK (CONCURRENTLY)` record it replays, with the error above, and one
that replays none, because of the redo point described above, finishes
without the guard.
<!-- TODO(dsharpe 2026-12-21): test bootstrap.recovery from a backup with
     WAL that holds a REPACK (CONCURRENTLY), in e2e.sh. -->

### Upgrading the extension image

A new build of the extension is a new `image.reference`. Change it in this
order, the one [installation.md](installation.md#verifying-the-installation)
gives for an upgrade and `e2e.sh` follows:

1. on each `Cluster` that replays this cluster's WAL, such as
   `pg19-replica`;
2. on this cluster, where CloudNativePG restarts the replicas first and the
   primary last;
3. last, when the release brings a new extension version, the extension's
   `version` in the `Database` resource, or `ALTER EXTENSION pg_repack_safe
   UPDATE` in each database.

CloudNativePG runs `ALTER EXTENSION ... UPDATE` only when the `Database`
resource names a `version` that differs from the installed one
(`updateDatabaseExtension` in
`internal/management/controller/database_controller_sql.go`, v1.31.0). The
manifest above names none, so the operator does not update the extension.
A `version` set there is applied when the resource changes, whichever
build the replicas and the replica clusters run.

Nothing refuses another order. CloudNativePG orders the restarts within
one `Cluster`, and the extension on a primary cannot see which build a
cluster that replays its WAL runs. What another order leads to:

- A cluster that replays this one's WAL with an older build of the same
  major version (`1.x.y`) replays and checks reads as it did before, without
  the fixes of the newer build. The WAL record's format does not change
  within a major version ([development.md](development.md#releasing)), and
  replaying it changes nothing (`pgRepackSafeRedo`).
- A server that still runs the older build after the extension is updated
  reads SQL objects of a later extension version, which a library does not
  support. Where the update changed the definition of the record table,
  that server refuses each read it checks and each `REPACK (CONCURRENTLY)`
  with "cannot use the record table of extension"
  (`checkRecordTableDefinition`). No test covers that refusal for a
  changed definition.

## Zalando Postgres Operator (Spilo)

**Not supported yet.** The Zalando Postgres Operator runs Spilo images,
and Zalando publishes none with PostgreSQL 19 (operator v2.0.3 defaults to
`ghcr.io/zalando/spilo-17:4.1-p2`). Spilo's own build with
`PGVERSION=19` does not complete either. Checked on 2026-12-21 at Spilo
commit `785c888`, the build stops because four packages it installs do
not exist for 19 on apt.postgresql.org:

- `postgresql-19-first-last-agg`
- `postgresql-19-pgl-ddl-deploy`
- `postgresql-19-pglogical-ticker`
- `timescaledb-2-oss-postgresql-19`

`packaging/spilo/Dockerfile` adds pg_repack_safe to a Spilo image with
PostgreSQL 19 once one exists. It builds the library on Spilo's base,
Ubuntu 22.04, against PostgreSQL from apt.postgresql.org, and copies it into
the image:

```bash
docker build -f packaging/spilo/Dockerfile \
    --build-arg SPILO_IMAGE=<your spilo-19 image> -t spilo-19-repack-safe .
```

Then, in the `postgresql` resource:

- Set `dockerImage` to that image.
- Set `postgresql.parameters.shared_preload_libraries`. A value set there
  replaces Spilo's own list (`bg_mon,pg_stat_statements,pgextwlist,...`)
  instead of adding to it. Run `SHOW shared_preload_libraries;` on a
  running pod first, and set that list with `pg_repack_safe` added.
- Use the same image for every cluster that replays this one's WAL: a
  clone, a standby cluster, a restore.
- Check `repack_safe.status()` on every pod, as for
  [CloudNativePG](#checking-each-instance).

None of this is tested.
<!-- TODO(dsharpe 2026-12-21): once a Spilo image with PostgreSQL 19 exists,
     test packaging/spilo/Dockerfile with the operator in CI and drop the
     "Not supported yet" above. -->

## Managed services

Amazon RDS, Google Cloud SQL and other managed services load only the
extensions they offer, and none offers pg_repack_safe. What that leaves,
and the server setting that turns `REPACK (CONCURRENTLY)` off where the
provider exposes it, are in [limits.md](limits.md#on-a-managed-service).
