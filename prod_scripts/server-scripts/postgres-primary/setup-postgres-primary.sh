#!/usr/bin/env bash
# setup-postgres-primary.sh
# Run ONLY on the PostgreSQL primary server (pg-node-01), as root, after the etcd cluster is
# running. Safe to re-run (idempotent); an existing database is never re-initialized.
#   pre-flight    - etcd quorum. The cluster state in etcd decides the mode, BEFORE any change:
#                     cluster NOT in etcd -> NEW cluster (bootstrap). Refused (exit 3) when a
#                       leader exists, Patroni runs on either PostgreSQL node, or the data or
#                       WAL directory is not empty. Requires --authorize-bootstrap or typing the
#                       cluster name (--yes does NOT authorize a bootstrap).
#                     cluster in etcd     -> EXISTING member: Patroni is started only when the
#                       local data belongs to this cluster (system id check).
#   1/6 install PostgreSQL - asks for version, local source, paths, port and OS user (defaults
#                   from the config file; changed answers are saved). PG_SOURCE_PATH empty ->
#                   PGDG repository; set -> local RPMs, source code or prebuilt binaries.
#   2/6 configure PostgreSQL - postgresql.base.conf (authentication, SSL/TLS, WAL archiving,
#                   logging) and pg_hba.conf; directory permissions, OS limits, SELinux,
#                   firewalld. Existing files are backed up before they change.
#   3/6 install Patroni - Python virtual environment (PATRONI_INSTALL_DIR) and patroni.service.
#                   Offline: PATRONI_WHEEL_DIR with the required wheel files.
#   4/6 configure Patroni - patroni.yml (scope, etcd endpoints, REST API, paths, replication,
#                   bootstrap and failover settings), checked with "patroni --validate-config".
#   5/6 bootstrap (new cluster: Patroni runs initdb, takes the leader lock, creates the
#                   replication user) or start the existing member.
#   6/6 validate  - role-aware: the current leader is validated as primary, otherwise as
#                   streaming replica of the leader (correct after a failover as well).
# Config: production/configuration/postgres-primary.env
# Usage:  sudo bash setup-postgres-primary.sh [--authorize-bootstrap] [--config FILE] [--yes]
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/../common/common.sh"
source "$PGHA_ROOT/common/postgres.sh"

pgha_init postgres-primary "$@"
authorized=0
for arg in "${PGHA_ARGS[@]}"; do
  case "$arg" in
    --authorize-bootstrap) authorized=1 ;;
    *) die "Unknown option: $arg (see --help)" 2 ;;
  esac
done
require_ip PG_PRIMARY_IP
require_local_ip "$PG_PRIMARY_IP" "$PG_PRIMARY_HOSTNAME (PostgreSQL primary)"

log_step "PostgreSQL installation settings"
ask_values \
  "PG_VERSION|PostgreSQL major version" \
  "PG_SOURCE_PATH|Local PostgreSQL source: RPM dir/file, source code or binaries ('none' = package repository)" \
  "PG_INSTALL_PREFIX|Installation prefix" \
  "PG_BIN_DIR|Binary directory" \
  "PG_DATA_DIR|Data directory" \
  "PG_WAL_DIR|WAL directory" \
  "PG_PORT|PostgreSQL port" \
  "PG_OS_USER|PostgreSQL operating-system user"
pg_validate_config

log_step "Pre-flight safety checks (nothing has been changed yet)"
require_etcd_quorum
if [[ -n "$(dcs_initialize_key)" ]]; then
  mode=member
  log_ok "Cluster '$CLUSTER_NAME' exists in etcd (system id $(dcs_initialize_key), leader: $(dcs_leader_key)) - setting up this node as an EXISTING member, no bootstrap"
else
  mode=bootstrap
  log_info "Cluster '$CLUSTER_NAME' does not exist in etcd - checking that a NEW cluster may be created here"
  leader="$(dcs_leader_key)"
  [[ -z "$leader" ]] || die "etcd already holds a leader for '$CLUSTER_NAME' ($leader). Refusing to bootstrap." 3
  systemctl is-active --quiet patroni && die "Patroni is already running on this server. Refusing to bootstrap." 3
  [[ "$(patroni_status_code "$PG_SECONDARY_IP" patroni)" == 200 ]] && die "Patroni is running on the secondary ($PG_SECONDARY_IP). Refusing to bootstrap." 3
  if pg_data_initialized; then
    die "$PG_DATA_DIR already contains a PostgreSQL database cluster. An existing database is NEVER re-initialized. See docs/troubleshooting.md (lost etcd state)." 3
  fi
  dir_empty "$PG_DATA_DIR" || die "$PG_DATA_DIR is not empty. Refusing to initialize." 3
  dir_empty "$PG_WAL_DIR" || die "$PG_WAL_DIR is not empty. Refusing to initialize." 3
  log_ok "No cluster, no leader, Patroni not running, data and WAL directories empty"
  if [[ $authorized == 0 ]]; then
    [[ -t 0 ]] || die "Creating a new cluster requires --authorize-bootstrap" 3
    read -r -p "Type the cluster name '$CLUSTER_NAME' to initialize a NEW cluster on this server: " answer
    [[ "$answer" == "$CLUSTER_NAME" ]] || die "Bootstrap not authorized" 3
  fi
  log_info "Initial bootstrap authorized"
fi

log_step "1/6 Install PostgreSQL $PG_VERSION"
pg_install
log_step "2/6 Configure PostgreSQL"
pg_configure primary
log_step "3/6 Install Patroni $PATRONI_VERSION"
patroni_install
log_step "4/6 Configure Patroni member $PG_PRIMARY_HOSTNAME"
patroni_configure "$PG_PRIMARY_HOSTNAME" "$PG_PRIMARY_IP" primary

if [[ $mode == bootstrap ]]; then
  log_step "5/6 Bootstrap the new cluster '$CLUSTER_NAME' on $PG_PRIMARY_HOSTNAME"
  # Re-check right before the bootstrap: nothing may have appeared during steps 1-4.
  [[ -z "$(dcs_initialize_key)" && -z "$(dcs_leader_key)" ]] || die "Cluster '$CLUSTER_NAME' appeared in etcd during the setup. Bootstrap stopped; re-run this script." 3
  pg_data_initialized && die "$PG_DATA_DIR was initialized during the setup. Bootstrap stopped." 3
  is_primary() { [[ "$(patroni_status_code "$PG_PRIMARY_IP" primary)" == 200 ]]; }
  systemctl start patroni
  if ! wait_until 180 "$PG_PRIMARY_HOSTNAME is the Patroni leader (primary)" is_primary; then
    journalctl -u patroni -n 60 --no-pager || true
    systemctl stop patroni || true
    die "Bootstrap did not complete. Patroni was stopped; see the log above." 1
  fi
  systemctl enable --quiet patroni
  log_ok "patroni.service enabled at boot"
  check "etcd initialize key matches the local system id" test "$(dcs_initialize_key)" == "$(pg_local_sysid)"
  check "Data checksums enabled" test "$(pg_sql_local 'SHOW data_checksums')" == on
  check "WAL directory is $PG_WAL_DIR" test "$(readlink -f "$PG_DATA_DIR/pg_wal")" == "$(readlink -f "$PG_WAL_DIR")"
  finish_checks
else
  log_step "5/6 Start the existing member $PG_PRIMARY_HOSTNAME"
  [[ $authorized == 1 ]] && log_info "--authorize-bootstrap ignored: the cluster already exists"
  patroni_start_existing_member "$PG_PRIMARY_IP"
fi

log_step "6/6 Validate"
pg_this_node
pg_validate_member
log_ok "$PG_PRIMARY_HOSTNAME setup complete. Next: setup-postgres-secondary.sh on $PG_SECONDARY_HOSTNAME"
