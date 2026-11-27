#!/usr/bin/env bash
# controlled-switchover.sh
# Run on either PostgreSQL server, as root.
# Planned switchover (also used for controlled failback) to the given candidate member using
# Patroni: the current primary is demoted cleanly and the candidate is promoted; the old
# primary continues as a streaming replica. No data directory is rebuilt.
# Preconditions (checked, the script stops with exit code 3 otherwise):
#   - etcd quorum, one healthy leader, the candidate is a healthy streaming replica
#   - replication is caught up (replay lag 0, waits up to 60 s)
# Usage: sudo bash controlled-switchover.sh --candidate <member-name> [--yes] [--config FILE]
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/../common/common.sh"
source "$PGHA_ROOT/common/postgres.sh"

pgha_init "postgres-primary|postgres-secondary" "$@"
candidate=""
set -- "${PGHA_ARGS[@]}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --candidate) candidate="${2:-}"; shift 2 ;;
    *) die "Unknown option: $1 (see --help)" 2 ;;
  esac
done
[[ -n "$candidate" ]] || die "--candidate <member-name> is required ($PG_PRIMARY_HOSTNAME or $PG_SECONDARY_HOSTNAME)" 2
pg_validate_config
pg_this_node
candidate_ip="$(member_ip "$candidate")" || die "Unknown member '$candidate' (expected $PG_PRIMARY_HOSTNAME or $PG_SECONDARY_HOSTNAME)" 2

log_step "Preconditions"
require_etcd_quorum
leader="$(dcs_leader_key)"
[[ -n "$leader" ]] || die "The cluster has no leader - a switchover needs a healthy primary" 3
[[ "$leader" != "$candidate" ]] || { log_ok "$candidate is already the primary - nothing to do"; exit 0; }
leader_ip="$(member_ip "$leader")"
[[ "$(patroni_status_code "$leader_ip" primary)" == 200 ]] || die "Leader $leader is not a healthy primary" 3
log_ok "Current primary: $leader ($leader_ip)"
[[ "$(patroni_status_code "$candidate_ip" replica)" == 200 ]] || die "Candidate $candidate is not a healthy replica" 3
[[ "$(pg_sql_remote "$leader_ip" "SELECT state FROM pg_stat_replication WHERE application_name = '$candidate'")" == streaming ]] || die "Candidate $candidate is not streaming from $leader" 3
log_ok "Candidate $candidate is a healthy streaming replica"
caught_up() { [[ "$(pg_sql_remote "$leader_ip" "SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) FROM pg_stat_replication WHERE application_name = '$candidate'")" == 0 ]]; }
wait_until 60 "replication caught up (replay lag 0 bytes)" caught_up || die "Replication is not caught up - switchover not started" 3
sysid_before="$(dcs_initialize_key)"

confirm "Switch the primary role from $leader to $candidate now?" || die "Switchover cancelled" 3

log_step "Switchover $leader -> $candidate"
start=$(date +%s)
patronictl_run switchover "$CLUSTER_NAME" --leader "$leader" --candidate "$candidate" --force
is_new_primary() { [[ "$(patroni_status_code "$candidate_ip" primary)" == 200 ]]; }
old_is_replica() { [[ "$(patroni_status_code "$leader_ip" replica)" == 200 && "$(json_get "$(patroni_get "$leader_ip" patroni)" "d.get('replication_state')")" == streaming ]]; }
wait_until 120 "$candidate is the new primary" is_new_primary || die "$candidate did not become primary" 1
log_ok "New primary after $(( $(date +%s) - start )) s"
wait_until 180 "$leader is streaming as replica" old_is_replica || die "$leader did not rejoin as replica - see operations/recover-old-primary.sh on $leader" 1

log_step "Verification"
check "etcd leader key is $candidate" test "$(dcs_leader_key)" == "$candidate"
check "$candidate accepts writes" pg_sql_remote "$candidate_ip" "SELECT pg_current_xact_id()"
check "$leader is in recovery (standby)" test "$(pg_sql_remote "$leader_ip" 'SELECT pg_is_in_recovery()')" == t
check "$leader was not rebuilt (same system id $sysid_before)" test "$(pg_sql_remote "$leader_ip" 'SELECT system_identifier FROM pg_control_system()')" == "$sysid_before"
patronictl_run list || true
finish_checks
log_ok "Switchover completed in $(( $(date +%s) - start )) s"
