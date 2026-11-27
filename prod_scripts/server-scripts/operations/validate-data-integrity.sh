#!/usr/bin/env bash
# validate-data-integrity.sh
# Run on either PostgreSQL server, as root. Read-only.
# Compares table contents between the current primary and the replica: waits until the replica
# has replayed the primary's current WAL position, then compares row count and an
# order-independent checksum of every row for each table. Run it when the tables are not being
# modified (e.g. after a test or during a maintenance window) - concurrent writes can cause
# expected differences. Large tables are read completely.
# Usage: sudo bash validate-data-integrity.sh --database DB [--tables schema.t1,schema.t2] [--config FILE]
#        (default: all user tables of DB)
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/../common/common.sh"
source "$PGHA_ROOT/common/postgres.sh"

pgha_init "postgres-primary|postgres-secondary" "$@"
db=""; tables=""
set -- "${PGHA_ARGS[@]}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --database) db="${2:-}"; shift 2 ;;
    --tables) tables="${2:-}"; shift 2 ;;
    *) die "Unknown option: $1 (see --help)" 2 ;;
  esac
done
[[ "$db" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "--database <name> is required (letters, digits, _)" 2
[[ -z "$tables" || "$tables" =~ ^[A-Za-z0-9_.,]+$ ]] || die "--tables must be a comma-separated list of [schema.]table names" 2
pg_validate_config
pg_this_node

leader="$(dcs_leader_key)"
[[ -n "$leader" ]] || die "The cluster has no leader" 1
leader_ip="$(member_ip "$leader")"
if [[ "$leader" == "$PG_PRIMARY_HOSTNAME" ]]; then replica="$PG_SECONDARY_HOSTNAME"; else replica="$PG_PRIMARY_HOSTNAME"; fi
replica_ip="$(member_ip "$replica")"
[[ "$(patroni_status_code "$replica_ip" replica)" == 200 ]] || die "Replica $replica is not healthy - cannot compare" 1
log_info "Primary: $leader ($leader_ip)   Replica: $replica ($replica_ip)   Database: $db"

lsn="$(pg_sql_remote "$leader_ip" "SELECT pg_current_wal_lsn()" "$db")"
replayed() { [[ "$(pg_sql_remote "$replica_ip" "SELECT pg_wal_lsn_diff(pg_last_wal_replay_lsn(), '$lsn') >= 0" "$db")" == t ]]; }
wait_until 60 "replica replayed primary WAL position $lsn" replayed || die "Replica did not catch up - cannot compare" 1

if [[ -z "$tables" ]]; then
  tables="$(pg_sql_remote "$leader_ip" "SELECT string_agg(format('%I.%I', schemaname, relname), ',' ORDER BY 1) FROM pg_stat_user_tables" "$db")"
fi
[[ -n "$tables" ]] || die "No user tables found in database $db" 1

log_step "Comparing tables"
for t in ${tables//,/ }; do
  q="SELECT count(*) || ' rows, checksum ' || coalesce(md5(string_agg(md5(x::text), '' ORDER BY md5(x::text))), 'n/a') FROM $t x"
  p="$(pg_sql_remote "$leader_ip" "$q" "$db" 2>&1 || true)"
  r="$(pg_sql_remote "$replica_ip" "$q" "$db" 2>&1 || true)"
  log_info "$t  primary: $p"
  log_info "$t  replica: $r"
  check "$t identical on primary and replica" test "$p" == "$r"
done
finish_checks
