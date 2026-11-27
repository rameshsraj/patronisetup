#!/usr/bin/env bash
# check-replication.sh
# Run on either PostgreSQL server (pg-node-01 or pg-node-02), as root. Read-only.
# Shows and checks streaming replication from the CURRENT leader to the replica, whichever
# node has which role: sender state (pg_stat_replication), replication slot, WAL receiver
# on the replica, receive/replay lag and timeline.
# Usage: sudo bash check-replication.sh [--config FILE]
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/../common/common.sh"
source "$PGHA_ROOT/common/postgres.sh"

pgha_init "postgres-primary|postgres-secondary" "$@"
no_extra_args
pg_validate_config
pg_this_node

leader="$(dcs_leader_key)"
[[ -n "$leader" ]] || die "The cluster has no leader" 1
leader_ip="$(member_ip "$leader")" || die "Unknown leader '$leader'" 1
if [[ "$leader" == "$PG_PRIMARY_HOSTNAME" ]]; then replica="$PG_SECONDARY_HOSTNAME"; else replica="$PG_PRIMARY_HOSTNAME"; fi
replica_ip="$(member_ip "$replica")"
slot="$(tr '[:upper:]' '[:lower:]' <<< "$replica" | sed 's/[^a-z0-9_]/_/g')"
log_info "Leader: $leader ($leader_ip)   Replica: $replica ($replica_ip)"

log_step "Leader: WAL senders"
pg_sql_remote "$leader_ip" "SELECT application_name, client_addr, state, sync_state, sent_lsn, replay_lsn,
  pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) AS replay_lag_bytes, reply_time FROM pg_stat_replication" || true
log_step "Leader: replication slots"
pg_sql_remote "$leader_ip" "SELECT slot_name, slot_type, active, restart_lsn, wal_status FROM pg_replication_slots" || true
log_step "Replica: WAL receiver"
pg_sql_remote "$replica_ip" "SELECT status, sender_host, slot_name, received_tli, flushed_lsn, pg_last_wal_replay_lsn() AS replay_lsn,
  latest_end_time FROM pg_stat_wal_receiver" || true

lag="$(pg_sql_remote "$leader_ip" "SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) FROM pg_stat_replication WHERE application_name = '$replica'" || true)"
log_info "Replay lag: ${lag:-unknown} bytes (maximum_lag_on_failover: $PATRONI_MAX_LAG_ON_FAILOVER)"

log_step "Checks"
check "Leader $leader is primary (GET /primary = 200)" test "$(patroni_status_code "$leader_ip" primary)" == 200
check "Replica $replica is healthy (GET /replica = 200)" test "$(patroni_status_code "$replica_ip" replica)" == 200
check "Leader sends WAL to $replica (state streaming)" test "$(pg_sql_remote "$leader_ip" "SELECT state FROM pg_stat_replication WHERE application_name = '$replica'")" == streaming
check "Replication slot $slot is active on the leader" test "$(pg_sql_remote "$leader_ip" "SELECT active FROM pg_replication_slots WHERE slot_name = '$slot'")" == t
check "WAL receiver on $replica is streaming" test "$(pg_sql_remote "$replica_ip" "SELECT status FROM pg_stat_wal_receiver")" == streaming
check "Replica and leader are on the same timeline" test "$(pg_sql_remote "$replica_ip" "SELECT received_tli FROM pg_stat_wal_receiver")" == "$(pg_sql_remote "$leader_ip" "SELECT timeline_id FROM pg_control_checkpoint()")"
check "Replay lag <= maximum_lag_on_failover" test "${lag%.*}" -le "$PATRONI_MAX_LAG_ON_FAILOVER"
finish_checks
