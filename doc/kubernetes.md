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

`<version>` is the library's version (`1.0.0`) or its first two parts
(`1.0`, the latest build of `1.0`); `<distro>` is the Debian release of the
PostgreSQL image, `trixie` or `bookworm`. The image holds the library, the
control file, the install scripts and the licence, for `amd64` and `arm64`.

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
  every hot standby. CloudNativePG gives each replica a physical
  replication slot.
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
preload the library, or its replay stops with "resource manager with ID 149
not registered" ([limits.md](limits.md#if-the-requirements-are-not-met)).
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
backup is not: CloudNativePG replays the WAL there in a job of its own, and
whether that job mounts the extension image has not been checked. If it
does not, the recovery stops at the first `REPACK (CONCURRENTLY)` record
with the error above; it does not finish without the guard.
<!-- TODO(dsharpe 2026-12-21): test bootstrap.recovery from a backup with
     WAL that holds a REPACK (CONCURRENTLY), in e2e.sh. -->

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
