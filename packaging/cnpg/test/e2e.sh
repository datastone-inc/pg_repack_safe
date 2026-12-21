#!/usr/bin/env bash
# Copyright (c) 2026 dataStone Inc.
# SPDX-License-Identifier: MIT
#
# End-to-end test of the CloudNativePG extension image on a kind cluster.
#
# Deploys packaging/cnpg/cluster.yaml (a primary and a replica) with the image
# under test and checks, in order:
#   1. the guard is in force on every instance (repack_safe.status()) and
#      runs the expected library version;
#   2. demo/1_report.sql: a transaction whose snapshot is older than a
#      REPACK (CONCURRENTLY) fails with SQLSTATE 40001 when it reads the
#      repacked table;
#   3. the replica replays the REPACK's WAL record, and reads the table;
#   4. packaging/cnpg/replica-cluster.yaml, copied with pg_basebackup,
#      replays a later REPACK and has the guard in force;
#   5. an upgrade in the order doc/kubernetes.md gives: the extension image
#      is changed on pg19-replica first, whose instance restarts with the
#      guard in force, then on pg19, which restarts its replica before its
#      primary, each once.
#
# The run stops before deploying when the kind cluster already holds pg19,
# pg19-replica or pg19-app: an unchanged manifest would leave their pods on
# the image of the run that made them.
#
# Usage: packaging/cnpg/test/e2e.sh
#   DISTRO         Debian release of the PostgreSQL and extension images,
#                  trixie (default) or bookworm
#   SOURCE         the checkout to build the extension from (default: this
#                  one); a release tag older than packaging/ is built with
#                  this checkout's Dockerfile and tests
#   IMAGE          image to test; unset: build packaging/cnpg/Dockerfile for
#                  DISTRO from SOURCE and load it into kind. A registry
#                  image is pulled by the kind node itself.
#   CNPG_VERSION   CloudNativePG operator release (default 1.31.0)
#   CNPG_SHA256    SHA-256 of that release's manifest, cnpg-<version>.yaml
#                  (default: that of 1.31.0)
#   KIND_CLUSTER   kind cluster name (default pg-repack-safe-e2e); created
#                  if missing, and then deleted afterwards. A cluster that
#                  already exists is used and kept.
#   KEEP           1: keep the kind cluster this run created
#   E2E_NO_PRELOAD 1: deploy without shared_preload_libraries. Check 1 must
#                  then fail; this shows the test can fail.
#
# Needs docker, kind and kubectl on PATH.

set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
source=$(cd "${SOURCE:-$repo}" && pwd)
cnpgVersion=${CNPG_VERSION:-1.31.0}
cnpgSha256=${CNPG_SHA256:-8c21ba315125dc9b32f7c7e91dd25afd417b13865d5d4b1fd924b3387a404520}
kindCluster=${KIND_CLUSTER:-pg-repack-safe-e2e}
distro=${DISTRO:-trixie}
repoImage=ghcr.io/datastone-inc/pg_repack_safe
upgradeImage="$repoImage:e2e-upgrade"
expectedVersion=$(sed -n 's/^#define PG_REPACK_SAFE_VERSION "\(.*\)"/\1/p' \
    "$source/src/pg_repack_safe.c")
work=$(mktemp -d)
created=0

# Every kubectl call names the kind cluster's context, so the caller's
# current context is neither used nor changed.
kubectl()
{
  command kubectl --context "kind-$kindCluster" "$@"
}

# diagnose: print the state of the clusters and their pods. Its output is
# for the reader of a failed run, so a command that fails here is skipped.
diagnose()
{
  printf '\n=== State at the failure\n'
  kubectl get clusters.postgresql.cnpg.io,pods -o wide || true
  kubectl describe clusters.postgresql.cnpg.io || true
  kubectl get events --sort-by=.lastTimestamp | tail -n 40 || true
  kubectl logs -l cnpg.io/podRole=instance -c postgres --tail=60 \
    --prefix || true
}

cleanup()
{
  local status=$?

  if [ "$status" != 0 ] && kind get clusters 2>/dev/null |
    grep -qx "$kindCluster"
  then
    diagnose >&2
  fi
  rm -rf "$work"
  if [ "$created" = 1 ] && [ "${KEEP:-0}" != 1 ]
  then
    kind delete cluster --name "$kindCluster" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

step()
{
  printf '\n=== %s\n' "$1"
}

fail()
{
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

# psqlOn POD DATABASE SQL: one value, unaligned, without headers.
psqlOn()
{
  kubectl exec "$1" -c postgres -- psql -X -At -v ON_ERROR_STOP=1 \
    -d "$2" -c "$3"
}

# waitReplay POD LSN: wait until POD has replayed up to LSN.
waitReplay()
{
  local i

  for i in $(seq 1 60)
  do
    if [ "$(psqlOn "$1" postgres \
      "SELECT pg_wal_lsn_diff(pg_last_wal_replay_lsn(), '$2') >= 0")" = t ]
    then
      return 0
    fi
    sleep 2
  done
  fail "$1 did not replay up to $2"
}

# checkGuard POD: the guard is in force and the library is the expected one.
checkGuard()
{
  local status version

  status=$(psqlOn "$1" app "SELECT repack_safe.status()" 2>&1) || true
  [ "$status" = t ] || fail "$1: repack_safe.status() is not t: $status"
  version=$(psqlOn "$1" app "SELECT version FROM pg_get_loaded_modules()
    WHERE module_name = 'pg_repack_safe'")
  [ "$version" = "$expectedVersion" ] ||
    fail "$1: library version $version, expected $expectedVersion"
  echo "$1: status t, library $version"
}

# applyManifest FILE IMAGE: apply FILE with the extension image replaced
# by IMAGE and the PostgreSQL image by the one for DISTRO. FILE must name
# one extension image and one PostgreSQL image, and the applied manifest
# must name IMAGE and DISTRO's PostgreSQL image.
applyManifest()
{
  local docImage pgImage

  docImage=$(sed -n 's/^ *reference: *//p' "$1")
  [ -n "$docImage" ] && [ "$(printf '%s\n' "$docImage" | wc -l)" = 1 ] ||
    fail "$1 does not name exactly one extension image: $docImage"
  pgImage="ghcr.io/cloudnative-pg/postgresql:19-minimal-$distro"
  sed -e "s|reference: $docImage\$|reference: $2|" \
    -e "s|postgresql:19-minimal-trixie\$|postgresql:19-minimal-$distro|" \
    "$1" > "$work/manifest.yaml"
  [ "$(sed -n 's/^ *reference: *//p' "$work/manifest.yaml")" = "$2" ] ||
    fail "$1: the extension image was not replaced by $2"
  [ "$(sed -n 's/^ *imageName: *//p' "$work/manifest.yaml")" = "$pgImage" ] ||
    fail "$1: the PostgreSQL image was not replaced by $pgImage"
  if [ "${E2E_NO_PRELOAD:-0}" = 1 ]
  then
    sed -i '/shared_preload_libraries:/,+1d' "$work/manifest.yaml"
  fi
  kubectl apply -f "$work/manifest.yaml"
}

startTime()
{
  psqlOn "$1" postgres "SELECT pg_postmaster_start_time()"
}

# patchImage CLUSTER IMAGE: make IMAGE the extension image of CLUSTER.
patchImage()
{
  kubectl patch cluster "$1" --type=json -p "[{\"op\": \"replace\",
    \"path\": \"/spec/postgresql/extensions/0/image/reference\",
    \"value\": \"$2\"}]"
}

# checkImage POD IMAGE: POD mounts IMAGE as its only image volume.
checkImage()
{
  local mounted

  mounted=$(kubectl get pod "$1" \
    -o jsonpath='{.spec.volumes[*].image.reference}')
  [ "$mounted" = "$2" ] || fail "$1 mounts image $mounted, expected $2"
  echo "$1: mounts $2"
}

step "Image"
if [ -z "${IMAGE:-}" ]
then
  image="$repoImage:e2e-19-$distro"
  # The builder stage first, for the PostgreSQL release it compiles
  # against, which the image's label then names (see the Dockerfile).
  docker build -q -f "$repo/packaging/cnpg/Dockerfile" --target builder \
    --build-arg DISTRO="$distro" -t "$repoImage:e2e-builder-$distro" \
    "$source"
  pgVersion=$(docker run --rm "$repoImage:e2e-builder-$distro" \
    /usr/lib/postgresql/19/bin/pg_config --version)
  docker build -q -f "$repo/packaging/cnpg/Dockerfile" \
    --build-arg DISTRO="$distro" --build-arg VERSION="$expectedVersion" \
    --build-arg PG_VERSION="$pgVersion" -t "$image" "$source"
  loadImage=1
else
  image=$IMAGE
  docker pull -q "$image"
  loadImage=0
fi
docker tag "$image" "$upgradeImage"
builtWith=$(docker inspect -f \
  '{{index .Config.Labels "ca.datastone.pg_repack_safe.postgresql.version"}}' \
  "$image")
if [ -z "${IMAGE:-}" ] && [ "$builtWith" != "$pgVersion" ]
then
  fail "the image's label says $builtWith, the build used $pgVersion"
fi
echo "library compiled against: ${builtWith:-not recorded}"

step "kind cluster $kindCluster, CloudNativePG $cnpgVersion"
if ! kind get clusters | grep -qx "$kindCluster"
then
  created=1
  kind create cluster --name "$kindCluster" --wait 120s
fi
if [ "$loadImage" = 1 ]
then
  kind load docker-image --name "$kindCluster" "$image"
fi
kind load docker-image --name "$kindCluster" "$upgradeImage"
curl -sSfLo "$work/cnpg.yaml" \
  "https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/v$cnpgVersion/releases/cnpg-$cnpgVersion.yaml"
echo "$cnpgSha256  $work/cnpg.yaml" | sha256sum -c - >/dev/null ||
  fail "cnpg-$cnpgVersion.yaml does not have SHA-256 $cnpgSha256"
kubectl apply --server-side -f "$work/cnpg.yaml"
kubectl -n cnpg-system rollout status deployment/cnpg-controller-manager \
  --timeout=300s
existing=$(kubectl get clusters.postgresql.cnpg.io/pg19 \
  clusters.postgresql.cnpg.io/pg19-replica \
  databases.postgresql.cnpg.io/pg19-app --ignore-not-found -o name)
[ -z "$existing" ] ||
  fail "kind cluster $kindCluster already holds $(echo $existing); delete them first"

step "Cluster pg19 with $image"
applyManifest "$repo/packaging/cnpg/cluster.yaml" "$image"
kubectl wait cluster/pg19 --for=condition=Ready --timeout=600s
kubectl wait database/pg19-app --for=jsonpath='{.status.applied}'=true \
  --timeout=300s
primary=$(kubectl get cluster pg19 -o jsonpath='{.status.currentPrimary}')
replica=$(kubectl get pods -l cnpg.io/cluster=pg19,cnpg.io/instanceRole=replica \
  -o jsonpath='{.items[0].metadata.name}')
echo "primary $primary, replica $replica"
echo "server: $(psqlOn "$primary" postgres "SELECT version()")"
checkImage "$primary" "$image"
checkImage "$replica" "$image"

step "1. The guard on every instance"
checkGuard "$primary"
checkGuard "$replica"

step "2. An old snapshot reading a repacked table gets 40001"
kubectl exec -i "$primary" -c postgres -- psql -X -q -d app \
  < "$repo/demo/setup.sql"
# The scenario runs the REPACK from a second psql with \!, in the same pod.
kubectl exec -i "$primary" -c postgres -- env PGDATABASE=app \
  psql -X -a -v VERBOSITY=verbose -f - < "$repo/demo/1_report.sql" \
  > "$work/report.out" 2>&1 || true
cat "$work/report.out"
grep -q 'ERROR:  40001: cannot read table "orders"' "$work/report.out" ||
  fail "the old snapshot's read of orders was not refused with 40001"
[ "$(psqlOn "$primary" app "SELECT count(*) FROM repack_safe.rewrites")" -ge 1 ] ||
  fail "REPACK (CONCURRENTLY) wrote no record"

step "3. The replica replays the REPACK"
lsn=$(psqlOn "$primary" postgres "SELECT pg_current_wal_lsn()")
waitReplay "$replica" "$lsn"
[ "$(psqlOn "$replica" app "SELECT count(*) FROM orders")" = 1000 ] ||
  fail "$replica does not read the 1000 orders"
[ "$(psqlOn "$replica" app "SELECT count(*) FROM repack_safe.rewrites")" -ge 1 ] ||
  fail "$replica has no record of the REPACK"
checkGuard "$replica"
[ "$(psqlOn "$replica" postgres "SHOW hot_standby_feedback")" = on ] ||
  fail "$replica runs without hot_standby_feedback"
[ "$(psqlOn "$primary" postgres "SELECT count(*) FROM pg_replication_slots
  WHERE slot_type = 'physical' AND active")" -ge 1 ] ||
  fail "$replica streams without a physical replication slot"

step "4. Replica cluster pg19-replica, from pg_basebackup"
applyManifest "$repo/packaging/cnpg/replica-cluster.yaml" "$image"
kubectl wait cluster/pg19-replica --for=condition=Ready --timeout=600s
psqlOn "$primary" app "REPACK (CONCURRENTLY) customers"
lsn=$(psqlOn "$primary" postgres "SELECT pg_current_wal_lsn()")
replicaCluster=$(kubectl get cluster pg19-replica \
  -o jsonpath='{.status.currentPrimary}')
checkImage "$replicaCluster" "$image"
waitReplay "$replicaCluster" "$lsn"
checkGuard "$replicaCluster"
[ "$(psqlOn "$replicaCluster" app "SELECT count(*) FROM customers")" = 100 ] ||
  fail "$replicaCluster does not read the 100 customers"

step "5. A new extension image: pg19-replica, then pg19"
replicaClusterBefore=$(startTime "$replicaCluster")
patchImage pg19-replica "$upgradeImage"
for i in $(seq 1 150)
do
  replicaClusterNow=$(startTime "$replicaCluster" 2>/dev/null ||
    echo "$replicaClusterBefore")
  [ "$replicaClusterNow" = "$replicaClusterBefore" ] || break
  sleep 4
done
[ "$replicaClusterNow" != "$replicaClusterBefore" ] ||
  fail "$replicaCluster was not restarted"
kubectl wait cluster/pg19-replica --for=condition=Ready --timeout=600s
checkImage "$replicaCluster" "$upgradeImage"
checkGuard "$replicaCluster"
checkImage "$primary" "$image"
checkImage "$replica" "$image"

primaryBefore=$(startTime "$primary")
replicaBefore=$(startTime "$replica")
patchImage pg19 "$upgradeImage"
# primaryNow and replicaNow hold each pod's first start time after the
# patch. A pod that cannot answer during its restart keeps its last value.
# The order of the two restarts is the order of these first start times
# only while each pod restarts once, so a later start time fails the test.
primaryNow=$primaryBefore
replicaNow=$replicaBefore
for i in $(seq 1 150)
do
  primarySeen=$(startTime "$primary" 2>/dev/null || echo "$primaryNow")
  replicaSeen=$(startTime "$replica" 2>/dev/null || echo "$replicaNow")
  [ "$primaryNow" = "$primaryBefore" ] || [ "$primarySeen" = "$primaryNow" ] ||
    fail "$primary was restarted twice: $primaryNow, $primarySeen"
  [ "$replicaNow" = "$replicaBefore" ] || [ "$replicaSeen" = "$replicaNow" ] ||
    fail "$replica was restarted twice: $replicaNow, $replicaSeen"
  primaryNow=$primarySeen
  replicaNow=$replicaSeen
  if [ "$primaryNow" != "$primaryBefore" ] &&
    [ "$replicaNow" != "$replicaBefore" ]
  then
    break
  fi
  sleep 4
done
[ "$primaryNow" != "$primaryBefore" ] || fail "$primary was not restarted"
[ "$replicaNow" != "$replicaBefore" ] || fail "$replica was not restarted"
echo "replica restarted at $replicaNow, primary at $primaryNow"
kubectl wait cluster/pg19 --for=condition=Ready --timeout=600s
[ "$(kubectl get cluster pg19 -o jsonpath='{.status.currentPrimary}')" \
  = "$primary" ] || fail "$primary is no longer the primary"
checkImage "$primary" "$upgradeImage"
checkImage "$replica" "$upgradeImage"
[ "$(startTime "$primary")" = "$primaryNow" ] ||
  fail "$primary was restarted twice"
[ "$(startTime "$replica")" = "$replicaNow" ] ||
  fail "$replica was restarted twice"
[ "$(psqlOn "$primary" postgres "SELECT '$replicaNow'::timestamptz
  < '$primaryNow'::timestamptz")" = t ] ||
  fail "the primary was restarted before the replica"
checkGuard "$primary"
checkGuard "$replica"
psqlOn "$primary" app "REPACK (CONCURRENTLY) customers"
lsn=$(psqlOn "$primary" postgres "SELECT pg_current_wal_lsn()")
waitReplay "$replica" "$lsn"
waitReplay "$replicaCluster" "$lsn"

step "PASS"
