#!/usr/bin/env bash
# recover-old-primary.sh
# Run on the FORMER primary after a failover (either PostgreSQL server), as root.
# Default (no options) - non-destructive rejoin:
#   inspects the node (Patroni state, pg_controldata state/timeline, system id), never runs
#   initdb and never deletes data, then starts Patroni (or restarts it when the node is stuck
#   in 'starting'). Patroni rejoins the node as a replica
#   of the current leader and runs pg_rewind when the timelines diverged (use_pg_rewind).
#   If the rejoin is not possible, the script stops and the data directory is left unchanged.
# --resync --confirm-resync <this-member> - controlled replica synchronization (last resort):
#   only when a healthy leader exists and this node is NOT the leader. The current data and WAL
#   directories are RENAMED (kept as *.pre-resync-<timestamp>, never deleted), then Patroni
#   clones a fresh copy from the leader (pg_basebackup). Requires free space for a full copy.
# Usage: sudo bash recover-old-primary.sh [--resync --confirm-resync <member>] [--config FILE]
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/../common/common.sh"
source "$PGHA_ROOT/common/postgres.sh"

pgha_init "postgres-primary|postgres-secondary" "$@"
resync=0; confirm_name=""
set -- "${PGHA_ARGS[@]}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --resync) resync=1; shift ;;
    --confirm-resync) confirm_name="${2:-}"; shift 2 ;;
    *) die "Unknown option: $1 (see --help)" 2 ;;
  esac
done
pg_validate_config
pg_this_node

is_streaming_replica() {
  local body
  body="$(patroni_get "$ME_IP" patroni)"
  [[ "$(json_get "$body" "d.get('role')")" == replica && "$(json_get "$body" "d.get('replication_state')")" == streaming ]]
}

log_step "Cluster state"
require_etcd_quorum
leader="$(dcs_leader_key)"
cluster_sysid="$(dcs_initialize_key)"
[[ -n "$leader" ]] || die "The cluster has no leader. Recover a primary first (start Patroni on the node with the newest data)." 1
[[ "$leader" != "$ME_NAME" ]] || { log_ok "$ME_NAME is the current leader - nothing to recover"; exit 0; }
leader_ip="$(member_ip "$leader")"
[[ "$(patroni_status_code "$leader_ip" primary)" == 200 ]] || die "Leader $leader is not a healthy primary - not recovering against it" 1
leader_tl="$(json_get "$(patroni_get "$leader_ip" patroni)" "d.get('timeline')")"
log_ok "Current leader: $leader ($leader_ip), timeline $leader_tl, cluster system id $cluster_sysid"

log_step "State of this node ($ME_NAME)"
log_info "patroni.service: $(systemctl is-active patroni || true)"
if pg_data_initialized; then
  "$PG_BIN_DIR/pg_controldata" "$PG_DATA_DIR" | grep -E "Database system identifier|Database cluster state|Latest checkpoint's TimeLineID|Latest checkpoint location|Time of latest checkpoint" || true
  local_sysid="$(pg_local_sysid)"
  [[ "$local_sysid" == "$cluster_sysid" ]] || die "Local data belongs to a different cluster (system id $local_sysid) - not touched" 3
else
  log_warn "$PG_DATA_DIR is not initialized"
fi
if systemctl is-active --quiet patroni && is_streaming_replica; then
  log_ok "$ME_NAME already runs as a streaming replica of $leader - nothing to recover"
  patronictl_run list
  exit 0
fi

if [[ $resync == 0 ]]; then
  log_step "Rejoining $ME_NAME as replica (no data is deleted)"
  pg_data_initialized || die "No local data. A rebuild from the leader is required: rerun with --resync --confirm-resync $ME_NAME" 3
  rejoin_since="$(date '+%Y-%m-%d %H:%M:%S')"
  if ! systemctl is-active --quiet patroni; then
    systemctl start patroni
  else
    state="$(patroni_state "$ME_IP")"
    case "$state" in
      starting|"start failed"|crashed|stopped)
        # A replica stuck here (e.g. diverged timeline) is re-checked by Patroni on start: pg_rewind.
        log_info "Patroni runs but $ME_NAME is '$state' - restarting Patroni so it re-checks the timeline (no data is deleted)"
        systemctl restart patroni ;;
      *) log_info "Patroni runs, state '$state' - waiting" ;;
    esac
  fi
  if wait_until 300 "$ME_NAME streams from $leader" is_streaming_replica; then
    if journalctl -u patroni --since "$rejoin_since" --no-pager -o cat | grep -i "pg_rewind" >/dev/null; then
      log_info "Patroni used pg_rewind to resynchronize the diverged timeline"
    fi
    systemctl enable --quiet patroni
    check "PostgreSQL is in recovery (standby)" test "$(pg_sql_local 'SELECT pg_is_in_recovery()')" == t
    check "System id unchanged ($cluster_sysid)" test "$(pg_local_sysid)" == "$cluster_sysid"
    check "On the leader's timeline ($leader_tl)" test "$(json_get "$(patroni_get "$ME_IP" patroni)" "d.get('timeline')")" == "$leader_tl"
    patronictl_run list
    finish_checks
    exit 0
  fi
  journalctl -u patroni -n 60 --no-pager || true
  die "Automatic rejoin failed (for example pg_rewind was not possible). The data directory was NOT changed. If a rebuild is acceptable run: recover-old-primary.sh --resync --confirm-resync $ME_NAME" 1
fi

log_step "Controlled resynchronization of $ME_NAME from $leader"
if [[ "$confirm_name" != "$ME_NAME" ]]; then
  [[ -t 0 ]] || die "--resync requires --confirm-resync $ME_NAME" 3
  read -r -p "Type the member name '$ME_NAME' to rename its data directory and rebuild it from $leader: " answer
  [[ "$answer" == "$ME_NAME" ]] || die "Resync not confirmed" 3
fi
needed="$(pg_sql_remote "$leader_ip" "SELECT sum(pg_database_size(oid)) FROM pg_database")"
free="$(df --output=avail -B1 "$(dirname "$PG_DATA_DIR")" | tail -1)"
log_info "Database size on leader: $needed bytes; free space: $free bytes"
(( free > needed * 11 / 10 )) || die "Not enough free space for a full copy (need about $(( needed * 11 / 10 )) bytes)" 3

systemctl stop patroni || true
if runuser -u "$PG_OS_USER" -- "$PG_BIN_DIR/pg_ctl" status -D "$PG_DATA_DIR" >/dev/null 2>&1; then
  runuser -u "$PG_OS_USER" -- "$PG_BIN_DIR/pg_ctl" stop -D "$PG_DATA_DIR" -m fast
fi
stamp="$(date +%Y%m%d%H%M%S)"
for d in "$PG_DATA_DIR" "$PG_WAL_DIR"; do
  if [[ -d "$d" ]] && ! dir_empty "$d"; then
    mv "$d" "$d.pre-resync-$stamp"
    log_ok "Preserved: $d.pre-resync-$stamp"
  fi
  install -d -m 0700 -o "$PG_OS_USER" -g "$PG_OS_USER" "$d"
done
selinux_label_dir "$PG_DATA_DIR" postgresql_db_t
selinux_label_dir "$PG_WAL_DIR" postgresql_db_t
systemctl start patroni
log_info "Copy progress: journalctl -u patroni -f"
wait_until 1800 "$ME_NAME streams from $leader after the rebuild" is_streaming_replica || die "Rebuild did not complete - see journalctl -u patroni" 1
systemctl enable --quiet patroni
check "System id matches the cluster" test "$(pg_local_sysid)" == "$cluster_sysid"
patronictl_run list
finish_checks
log_warn "Previous data kept in $PG_DATA_DIR.pre-resync-$stamp (and WAL directory) - remove manually after verification"
