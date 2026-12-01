#!/usr/bin/env bash
# Read-only runtime checks for declared existing replication. No shared initialization
# (which can install prerequisites), no credentials/config sources, no database writes.
# Args: BIN DATA WAL OS_USER PORT PEER_IP MAJOR [SOCKET_DIR]
set -Eeuo pipefail
bin="${1:?}"; data="${2:?}"; wal="${3:?}"; user="${4:?}"; port="${5:?}"
peer="${6:?}"; major="${7:?}"; socket="${8:-/run/postgresql}"
fail() { printf 'FAIL|%s\n' "$*" >&2; exit 3; }
[[ "$peer" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ && "$port" =~ ^[0-9]+$ && "$major" =~ ^[0-9]+$ ]] || fail 'Invalid inspection arguments'
server="$bin/postgres"
[[ "$bin" != /usr/edb/as*/bin ]] || server="$bin/edb-postgres"
[[ -x "$bin/psql" && -x "$server" ]] || fail 'Existing PostgreSQL binaries missing'
[[ -f "$data/PG_VERSION" && "$(cat "$data/PG_VERSION")" == "$major" ]] || fail 'Data directory/version mismatch'
[[ -L "$data/pg_wal" && -d "$wal" && "$(realpath -e "$data/pg_wal")" == "$(realpath -e "$wal")" ]] || fail 'Existing WAL path differs; no relocation attempted'
sql() { timeout 20 runuser -u "$user" -- env PGCONNECT_TIMEOUT=5 PGOPTIONS='-c statement_timeout=10000' \
  "$bin/psql" -XAtq -v ON_ERROR_STOP=1 -h "$socket" -p "$port" -d postgres -c "$1"; }
actual_data="$(sql 'SHOW data_directory')" || fail 'Cannot query existing database through peer-authenticated Unix socket'
[[ "$(realpath -e "$actual_data")" == "$(realpath -e "$data")" ]] || fail 'Connected to a different PostgreSQL data directory'
version="$(sql 'SHOW server_version_num')" || fail 'Cannot query runtime version'
[[ "$version" =~ ^[0-9]+$ && "$((version / 10000))" == "$major" ]] || fail 'Running server major version differs'
system_id="$(sql 'SELECT system_identifier FROM pg_control_system()')" || fail 'Cannot query system identifier'
recovery="$(sql 'SELECT pg_is_in_recovery()')" || fail 'Cannot query recovery state'
case "$recovery" in
  f)
    healthy="$(sql "SELECT EXISTS (SELECT 1 FROM pg_stat_replication WHERE client_addr = '$peer'::inet AND state = 'streaming')")" || fail 'Cannot query WAL senders'
    role=primary ;;
  t)
    healthy="$(sql "SELECT NOT pg_is_wal_replay_paused() AND EXISTS (SELECT 1 FROM pg_stat_wal_receiver WHERE sender_host = '$peer' AND status = 'streaming' AND last_msg_receipt_time > now() - interval '60 seconds')")" || fail 'Cannot query WAL receiver'
    role=standby ;;
  *) fail 'Unrecognized runtime recovery state' ;;
esac
[[ "$healthy" == t ]] || fail "No healthy streaming connection to configured peer $peer (IP-based connection expected)"
# Machine-readable output is deliberately limited to validated runtime fields.
[[ "$system_id" =~ ^[0-9]+$ ]] || fail 'Invalid runtime system identifier'
printf 'STATE|%s|%s|%s\n' "$system_id" "$role" "$version"