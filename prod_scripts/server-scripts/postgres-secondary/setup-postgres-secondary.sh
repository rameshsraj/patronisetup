#!/usr/bin/env bash
# setup-postgres-secondary.sh
# Run ONLY on the PostgreSQL secondary server (pg-node-02), as root, after the primary is set
# up. Safe to re-run (idempotent). Never bootstraps a new cluster and never runs initdb.
#   pre-flight    - etcd quorum; the cluster must exist in etcd (else exit 3). Mode, decided
#                   BEFORE any change:
#                     Patroni running or data present -> EXISTING member: never re-cloned;
#                       Patroni is started only when the local system id matches the cluster.
#                     data and WAL directories empty  -> CLONE from the primary (pg_basebackup).
#                       Requires --authorize-clone or an interactive confirmation.
#                     anything else (unexpected files) -> refused (exit 3).
#   1/6 install PostgreSQL - same options as the primary. Use the SAME major version and build:
#                   physical streaming replication requires binary-compatible servers.
#   2/6 configure PostgreSQL - identical to the primary, so either node can become primary.
#   3/6 install Patroni
#   4/6 configure Patroni - patroni.yml for member PG_SECONDARY_HOSTNAME.
#   5/6 clone: primary healthy and leader, network, replication login and system id, major
#                   version; start Patroni, wait until streaming. Or start the existing member.
#   6/6 validate  - role-aware: WAL receiver, slot, lag and a marker row written on the leader
#                   and read here (or the primary checks when this node is the current leader).
# Config: production/configuration/postgres-secondary.env
# Usage:  sudo bash setup-postgres-secondary.sh [--authorize-clone] [--config FILE] [--yes]
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/../common/common.sh"
source "$PGHA_ROOT/common/postgres.sh"

pgha_init postgres-secondary "$@"
authorized=0
for arg in "${PGHA_ARGS[@]}"; do
  case "$arg" in
    --authorize-clone) authorized=1 ;;
    *) die "Unknown option: $arg (see --help)" 2 ;;
  esac
done
require_ip PG_SECONDARY_IP
require_local_ip "$PG_SECONDARY_IP" "$PG_SECONDARY_HOSTNAME (PostgreSQL secondary)"

log_step "PostgreSQL installation settings"
ask_values \
  "PG_VERSION|PostgreSQL major version (must match the primary)" \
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
cluster_sysid="$(dcs_initialize_key)"
[[ -n "$cluster_sysid" ]] || die "Cluster '$CLUSTER_NAME' is not initialized in etcd. Run setup-postgres-primary.sh on $PG_PRIMARY_HOSTNAME first." 3
log_ok "Cluster '$CLUSTER_NAME' exists in etcd (system id $cluster_sysid, leader: $(dcs_leader_key))"
if systemctl is-active --quiet patroni || pg_data_initialized; then
  mode=member
  log_info "This node already has Patroni running or data - setting it up as an EXISTING member (never re-cloned)"
elif dir_empty "$PG_DATA_DIR" && dir_empty "$PG_WAL_DIR"; then
  mode=clone
  log_info "$PG_DATA_DIR is empty - it will be cloned from $PG_PRIMARY_HOSTNAME with pg_basebackup"
  if [[ $authorized == 0 ]]; then
    [[ -t 0 ]] || die "Cloning the primary into $PG_DATA_DIR requires --authorize-clone" 3
    confirm "Clone the primary into $PG_DATA_DIR?" || die "Clone not authorized" 3
  fi
  log_info "Cloning authorized"
else
  die "$PG_DATA_DIR or $PG_WAL_DIR contains unexpected files. Investigate before joining." 3
fi

log_step "1/6 Install PostgreSQL $PG_VERSION"
pg_install
log_step "2/6 Configure PostgreSQL"
pg_configure secondary
log_step "3/6 Install Patroni $PATRONI_VERSION"
patroni_install
log_step "4/6 Configure Patroni member $PG_SECONDARY_HOSTNAME"
patroni_configure "$PG_SECONDARY_HOSTNAME" "$PG_SECONDARY_IP" secondary

if [[ $mode == clone ]]; then
  log_step "5/6 Clone from the primary and join the cluster"
  [[ "$(patroni_status_code "$PG_PRIMARY_IP" primary)" == 200 ]] || die "$PG_PRIMARY_HOSTNAME ($PG_PRIMARY_IP) is not a healthy primary (GET /primary != 200). Join stopped." 1
  leader="$(dcs_leader_key)"
  [[ "$leader" == "$PG_PRIMARY_HOSTNAME" ]] || die "The cluster leader is '${leader:-none}', expected $PG_PRIMARY_HOSTNAME. Join stopped." 3
  require_tcp "primary PostgreSQL" "$PG_PRIMARY_IP" "$PG_PORT"
  require_tcp "primary Patroni REST API" "$PG_PRIMARY_IP" "$PATRONI_REST_PORT"
  identify="$(PGPASSWORD="$PG_REPLICATION_PASSWORD" PGCONNECT_TIMEOUT=5 "$PG_BIN_DIR/psql" -X -A -t \
    "host=$PG_PRIMARY_IP port=$PG_PORT user=$PG_REPLICATION_USER dbname=postgres replication=true" \
    -c "IDENTIFY_SYSTEM")" || die "Replication connection as $PG_REPLICATION_USER to $PG_PRIMARY_IP:$PG_PORT failed (password, pg_hba or SSL)" 1
  [[ "${identify%%|*}" == "$cluster_sysid" ]] || die "The primary reports system id ${identify%%|*}, etcd has $cluster_sysid" 3
  log_ok "Replication login works; primary system id ${identify%%|*}, timeline $(cut -d'|' -f2 <<< "$identify")"
  primary_major="$(pg_sql_remote "$PG_PRIMARY_IP" "SHOW server_version_num")"
  [[ "$((primary_major / 10000))" == "$PG_VERSION" ]] || die "Primary runs PostgreSQL $((primary_major / 10000)), this node has $PG_VERSION" 3
  # Re-check right before the clone: nothing may have appeared in the directories.
  dir_empty "$PG_DATA_DIR" && dir_empty "$PG_WAL_DIR" || die "$PG_DATA_DIR or $PG_WAL_DIR is no longer empty. Clone stopped." 3

  is_streaming_replica() {
    local body
    body="$(patroni_get "$PG_SECONDARY_IP" patroni)"
    [[ "$(json_get "$body" "d.get('role')")" == replica && "$(json_get "$body" "d.get('replication_state')")" == streaming ]]
  }
  systemctl start patroni
  log_info "Initial copy progress: journalctl -u patroni -f"
  if ! wait_until 1800 "$PG_SECONDARY_HOSTNAME runs as a streaming replica" is_streaming_replica; then
    journalctl -u patroni -n 60 --no-pager || true
    die "The node did not become a streaming replica. Patroni is left running for diagnosis (see log above)." 1
  fi
  systemctl enable --quiet patroni
  log_ok "patroni.service enabled at boot"
  [[ "$(pg_local_sysid)" == "$cluster_sysid" ]] || die "Local system id $(pg_local_sysid) does not match the cluster ($cluster_sysid)" 1
else
  log_step "5/6 Start the existing member $PG_SECONDARY_HOSTNAME"
  [[ $authorized == 1 ]] && log_info "--authorize-clone ignored: this node already has data"
  patroni_start_existing_member "$PG_SECONDARY_IP"
fi

log_step "6/6 Validate"
pg_this_node
pg_validate_member
log_ok "$PG_SECONDARY_HOSTNAME setup complete"
