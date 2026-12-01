#!/usr/bin/env bash
# Isolated tests: run from a read-only repo mount in each existing node image.
# No target-server changes. Repository fixtures are unit tests, not EDB install evidence.
set -Eeuo pipefail
PS="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
passed=0
pass() { passed=$((passed + 1)); printf 'PASS %02d %s\n' "$passed" "$*"; }
source "$PS/server-scripts/common/validation.sh"
source "$PS/lib/media-bundle.sh"
source "$PS/server-scripts/common/package-manager.sh"
source "$PS/lib/platform-policy.sh"
die() { echo "$*" >&2; exit "${2:-1}"; }
log_info() { :; }; log_ok() { :; }; log_warn() { :; }

platform_require_rocky_simulation
pass 'actual image is Rocky 9 x86_64 (simulation only)'
if platform_require_production; then echo 'FAIL Rocky accepted as RHEL'; exit 1; fi
pass 'actual image rejected by strict RHEL policy'
printf 'ID=rhel\nVERSION_ID="9.6"\n' > "$T/os"
platform_validate rhel9 "$T/os" x86_64
pass 'RHEL 9 minor fixture accepted'
if platform_validate rhel9 "$T/os" aarch64; then exit 1; fi
pass 'architecture mismatch rejected'

# Real configure + role generation, no mocked filesystem or package content.
base=(--non-interactive
  ETCD_NODE_01_IP=192.0.2.11 ETCD_NODE_02_IP=192.0.2.12 ETCD_NODE_03_IP=192.0.2.13
  PG_PRIMARY_IP=192.0.2.21 PG_SECONDARY_IP=192.0.2.22
  HAPROXY_NODE_01_IP=192.0.2.31 HAPROXY_NODE_02_IP=192.0.2.32 VIP=192.0.2.100
  PG_SOURCE= PATRONI_SOURCE= ETCD_SOURCE= HAPROXY_SOURCE= KEEPALIVED_SOURCE=
  PG_VERSION=17 PG_BIN_DIR=/usr/pgsql-17/bin PG_DATA_DIR=/pg/data PG_WAL_DIR=/pg/log)
bash "$PS/configure.sh" --config "$T/default.conf" "${base[@]}" > "$T/config.log" 2>&1 || { cat "$T/config.log"; exit 1; }
grep -qx "BINARIES_AVAILABLE='no'" "$T/default.conf"
grep -qx "YUM_ONLY='yes'" "$T/default.conf"
grep -qx "PG_INSTALLED_BOTH='no'" "$T/default.conf"
grep -qx "PG_REPLICATION_CONFIGURED='no'" "$T/default.conf"
pass 'new configuration defaults to No and YUM-only'
bash "$PS/configure.sh" --config "$T/paths.conf" "${base[@]}" \
  PG_VERSION= PG_BIN_DIR= PG_DATA_DIR= PG_WAL_DIR= > "$T/paths.log" 2>&1 || { cat "$T/paths.log"; exit 1; }
grep -qx "PG_VERSION='18'" "$T/paths.conf"
grep -qx "PG_BIN_DIR='/usr/edb/as18/bin'" "$T/paths.conf"
grep -qx "PG_DATA_DIR='/pg/data'" "$T/paths.conf"
grep -qx "PG_WAL_DIR='/pg/log/activelogs'" "$T/paths.conf"
pass 'EDB18 binary/data/WAL defaults applied when no paths supplied'
bash "$PS/configure.sh" --config "$T/paths.conf" --non-interactive \
  PG_BIN_DIR=/opt/existing/bin PG_DATA_DIR=/srv/existing/data PG_WAL_DIR=/srv/existing/wal > "$T/override.log" 2>&1
bash "$PS/configure.sh" --config "$T/paths.conf" --non-interactive > "$T/preserve.log" 2>&1
grep -qx "PG_BIN_DIR='/opt/existing/bin'" "$T/paths.conf"
grep -qx "PG_DATA_DIR='/srv/existing/data'" "$T/paths.conf"
grep -qx "PG_WAL_DIR='/srv/existing/wal'" "$T/paths.conf"
pass 'custom existing paths preserved across reconfiguration'
bash "$PS/server-scripts/configuration/collect-infrastructure-config.sh" --non-interactive \
  --env-file "$T/default.conf" --output-dir "$T/roles" > "$T/roles.log" 2>&1 || { cat "$T/roles.log"; exit 1; }
for role in postgres-primary postgres-secondary etcd-node-01 etcd-node-02 etcd-node-03; do
  grep -qx "YUM_ONLY='yes'" "$T/roles/$role.env"
done
pass 'YUM-only propagated to every PG/etcd role'
before="$(sha256sum "$T/default.conf")"
if bash "$PS/configure.sh" --config "$T/reject.conf" "${base[@]}" BINARIES_AVAILABLE=no PG_SOURCE=/bad > "$T/reject.log" 2>&1; then exit 1; fi
[[ ! -e "$T/reject.conf" && "$(sha256sum "$T/default.conf")" == "$before" ]]
pass 'contradictory inputs rejected without modifying existing configuration'

bash "$PS/configure.sh" --config "$T/existing.conf" "${base[@]}" \
  PG_INSTALLED_BOTH=yes PG_SOURCE=/does-not-exist > "$T/existing.log" 2>&1 || { cat "$T/existing.log"; exit 1; }
grep -qx "PG_SOURCE=''" "$T/existing.conf"
grep -q 'Skipping PostgreSQL download/binary source' "$T/existing.log"
pass 'installed on both skips PostgreSQL source validation and clears stale media'
bash "$PS/configure.sh" --config "$T/replication.conf" "${base[@]}" \
  --env-file "$T/default.conf" PG_INSTALLED_BOTH=no PG_REPLICATION_CONFIGURED=yes PG_SOURCE=/does-not-exist > "$T/replication.log" 2>&1 || { cat "$T/replication.log"; exit 1; }
grep -qx "PG_INSTALLED_BOTH='yes'" "$T/replication.conf"
grep -qx "PG_SOURCE=''" "$T/replication.conf"
pass 'existing replication implies installed on both and skips PG media'
if bash "$PS/configure.sh" --config "$T/missing-secret.conf" "${base[@]}" \
  --env-file "$T/default.conf" PG_REPLICATION_CONFIGURED=yes PG_SUPERUSER_PASSWORD= > "$T/missing-secret.log" 2>&1; then exit 1; fi
grep -q 'current credential' "$T/missing-secret.log"
[[ ! -e "$T/missing-secret.conf" ]]
pass 'existing replication never silently generates replacement credentials'
bash "$PS/configure.sh" --config "$T/default.conf" --non-interactive > "$T/rerun.log" 2>&1 || { cat "$T/rerun.log"; exit 1; }
grep -qx "YUM_ONLY='yes'" "$T/default.conf"
pass 'repeat configure preserves explicit repository-only policy'
if (source "$PS/server-scripts/common/postgres.sh"; PG_BIN_DIR=/missing; PG_VERSION=17; PG_EDITION=community; PG_INSTALLED_BOTH=yes
    pg_check_deployed_paths() { :; }; pg_report_existing_installations() { :; }
    pg_detect_source() { echo 'UNEXPECTED DOWNLOAD'; exit 99; }; pg_install) > "$T/missing-bin.log" 2>&1; then exit 1; fi
grep -q 'refusing download or installation' "$T/missing-bin.log"
! grep -q 'UNEXPECTED DOWNLOAD' "$T/missing-bin.log"
pass 'missing binary with installed=yes blocks before any download'

mkdir -p "$T/bundle/postgresql" "$T/bundle/patroni" "$T/bundle/haproxy" "$T/bundle/keepalived"
BINARY_SOURCE_DIR="$T/bundle"; BINARY_SOURCE_HOST=''; PG_SOURCE=''; PATRONI_SOURCE=''; ETCD_SOURCE=''; HAPROXY_SOURCE=''; KEEPALIVED_SOURCE=''
media_bundle_prepare
[[ "$PG_SOURCE" == "$T/bundle/postgresql" && "$PATRONI_SOURCE" == "$T/bundle/patroni" && "$KEEPALIVED_SOURCE" == "$T/bundle/keepalived" ]]
pass 'bundle component mapping'
PG_SOURCE=/explicit
media_bundle_prepare
[[ "$PG_SOURCE" == /explicit ]]
pass 'explicit source preserved'
ln -s /etc/passwd "$T/bundle/unsafe"
if media_bundle_prepare; then exit 1; fi
pass 'symlink bundle rejected'
rm "$T/bundle/unsafe"
BINARY_SOURCE_DIR=/; if media_bundle_prepare; then exit 1; fi
pass 'root bundle rejected'

# Unit fixtures exercise repository transaction guards without installing packages.
if ! (rpm() { echo 'etcd|3.6.16'; }; dnf() { echo 'FAIL unnecessary DNF' >&2; exit 99; }; pkg_install_exact etcd 3.6.16); then exit 1; fi
pass 'matching installed RPM skips DNF'
if (rpm() { echo 'etcd|3.5.0'; }; dnf() { exit 99; }; pkg_install_exact etcd 3.6.16); then exit 1; fi
pass 'different installed RPM blocked'
if (rpm() { :; }; dnf() { return 1; }; pkg_install_exact etcd 3.6.16); then exit 1; fi
pass 'unavailable repository package fails without fallback'
(
  rpm() { if [[ "$1" == -qa ]]; then :; else printf '3.6.16'; fi; }
  dnf() { printf '%s\n' "$*" >> "$T/dnf.calls"; }
  pkg_install_exact etcd 3.6.16
)
grep -qxF -- '-y --setopt=gpgcheck=1 --setopt=*.gpgcheck=1 --setopt=localpkg_gpgcheck=1 install etcd-3.6.16' "$T/dnf.calls"
pass 'pinned RPM transaction enforces GPG signatures (fixture)'
(
  dnf() {
    printf '%s\n' "$*" >> "$T/provider.calls"
    [[ "$*" == '-q provides /usr/bin/test-tool' ]]
  }
  pkg_require_available /usr/bin/test-tool
)
grep -qx -- '-q provides /usr/bin/test-tool' "$T/provider.calls"
pass 'missing named package resolves through a file capability (fixture)'
if (rpm() { return 1; }; dnf() { echo 'UNEXPECTED DNF'; exit 99; }; pkg_install haproxy) > "$T/rpm-failure.log" 2>&1; then exit 1; fi
grep -q 'Cannot inspect installed RPM database' "$T/rpm-failure.log"
! grep -q 'UNEXPECTED DNF' "$T/rpm-failure.log"
pass 'RPM database failure blocks before repository/install commands'

if bash "$PS/server-scripts/operations/installed-versions.sh" wrong-role > "$T/inventory.log" 2>&1; then exit 1; fi
pass 'inventory rejects unknown role'
if bash "$PS/server-scripts/operations/installed-versions.sh" pg-node-01 /missing /missing > "$T/inventory.log" 2>&1; then exit 1; fi
grep -q NOT_INSTALLED "$T/inventory.log"
pass 'missing required binary reported as failure, not configured version'
bash "$PS/server-scripts/operations/installed-versions.sh" all > "$T/inventory-all.log"
cat "$T/inventory-all.log"
pass 'read-only discovery inventory completes'
(
  source "$PS/lib/deployment-report.sh"
  RUN_DIR="$T/report"; mkdir -p "$RUN_DIR/topology"
  NODES=(pg-node-01); declare -A IP_OF=([pg-node-01]=192.0.2.21) ROLES_OF=([pg-node-01]=postgres-primary)
  CLUSTER_NAME=test-report; PG_BIN_DIR=/usr/edb/as18/bin; PG_DATA_DIR=/pg/data; PG_WAL_DIR=/pg/log/activelogs
  PG_SUPERUSER_PASSWORD=DO_NOT_LEAK_DATABASE_SECRET
  SSH_PASSWORD=DO_NOT_LEAK_SSH_SECRET; ETCD_CLUSTER_TOKEN=DO_NOT_LEAK_TOKEN
  PG_SOURCE='https://user:DO_NOT_LEAK_MEDIA_SECRET@example.invalid/file'
  SUMMARY=('SKIP existing database'); VALIDATE_ONLY=0; PHASE=reporting
  write_initial_report
  write_final_report 1
  grep -q 'FAILED / INCOMPLETE' "$RUN_DIR/final-report.md"
  grep -q 'NOT COLLECTED' "$RUN_DIR/final-report.md"
  ! grep -Rq 'DO_NOT_LEAK' "$RUN_DIR"
  printf 'Observed UTC: fixture\nPostgreSQL: standby\n' > "$RUN_DIR/topology/pg-node-01.txt"
  printf 'write port 5000 -> 192.0.2.22 in_recovery=false\n' > "$RUN_DIR/vip-connectivity.txt"
  write_final_report 0
  grep -q 'COMPLETED' "$RUN_DIR/final-report.md"
  grep -q 'PostgreSQL: standby' "$RUN_DIR/final-report.md"
  grep -q '192.0.2.22 in_recovery=false' "$RUN_DIR/final-report.md"
  grep -q 'physical WAL streaming' "$RUN_DIR/final-report.md"
  grep -q 'NOT run' "$RUN_DIR/final-report.md"
  VALIDATE_ONLY=1; write_final_report 0
  grep -q 'VALIDATION ONLY' "$RUN_DIR/final-report.md"
)
pass 'initial/final reports redact secrets and distinguish failure, validation and observed roles'
printf 'RESULT: %s tests passed; not an EDB installation/replication acceptance run\n' "$passed"