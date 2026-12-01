#!/usr/bin/env bash
# Read-only report probe. No common.sh initialization, downloads, writes, restarts,
# connection strings, credentials, command lines or raw configuration in output.
# Args: ROLE SELF_IP PG_BIN PG_USER PG_PORT REST_PORT VIP INTERFACE ETCD_PORT
#       ETCD_TLS CA CLIENT_CERT CLIENT_KEY
set -Eeuo pipefail
role="${1:?}"; self="${2:?}"; bin="${3:?}"; user="${4:?}"; pgport="${5:?}"
rest="${6:?}"; vip="${7:?}"; interface="${8:?}"; etcdport="${9:?}"
tls="${10:-no}"; ca="${11:-}"; cert="${12:-}"; key="${13:-}"
printf 'Observed UTC: %s\nHostname: %s\n' "$(date -u +%FT%TZ)" "$(hostname)"
service() { local state; state="$(systemctl is-active "$1" 2>/dev/null)" || true; printf 'Service %s: %s\n' "$1" "${state:-unknown}"; }
sql() { timeout 20 runuser -u "$user" -- env PGCONNECT_TIMEOUT=5 PGOPTIONS='-c statement_timeout=10000' \
  "$bin/psql" -XAtq -v ON_ERROR_STOP=1 -h /run/postgresql -p "$pgport" -d postgres -c "$1"; }
case "$role" in
  pg-node-0[12])
    service patroni
    sql "SELECT 'PostgreSQL: ' || json_build_object('role',CASE WHEN pg_is_in_recovery() THEN 'standby' ELSE 'primary' END,'server_version',current_setting('server_version'),'data_directory',current_setting('data_directory'),'port',current_setting('port'),'wal_level',current_setting('wal_level'),'synchronous_standby_names',current_setting('synchronous_standby_names'),'system_identifier',(SELECT system_identifier::text FROM pg_control_system()))::text"
    data="$(sql 'SHOW data_directory')"
    printf 'Actual pg_wal target: %s\n' "$(readlink -e "$data/pg_wal")"
    sql "SELECT 'WAL sender: ' || json_build_object('application_name',application_name,'client_addr',client_addr,'state',state,'sync_state',sync_state,'sent_lsn',sent_lsn,'replay_lsn',replay_lsn,'byte_gap',pg_wal_lsn_diff(sent_lsn,replay_lsn))::text FROM pg_stat_replication"
    sql "SELECT 'WAL receiver: ' || json_build_object('status',status,'sender_host',sender_host,'sender_port',sender_port,'slot_name',slot_name,'flushed_lsn',flushed_lsn,'latest_end_lsn',latest_end_lsn,'last_message',last_msg_receipt_time)::text FROM pg_stat_wal_receiver"
    sql "SELECT 'Slot: ' || json_build_object('name',slot_name,'type',slot_type,'active',active,'restart_lsn',restart_lsn)::text FROM pg_replication_slots"
    for endpoint in primary replica; do
      code="$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' "http://$self:$rest/$endpoint")" || exit 1
      printf 'Patroni role endpoint /%s: HTTP %s\n' "$endpoint" "$code"
    done ;;
  haproxy-node-0[12])
    service haproxy; service keepalived
    addresses="$(ip -o -4 addr show dev "$interface")"
    if awk '{print $4}' <<< "$addresses" | cut -d/ -f1 | grep -qxF "$vip"; then
      printf 'VIP %s: OWNED on %s\n' "$vip" "$interface"
    else printf 'VIP %s: NOT OWNED on %s\n' "$vip" "$interface"; fi
    printf 'HAProxy runtime backends (proxy, server, status, current sessions):\n'
    stats="$(printf 'show stat\n' | timeout 10 socat - UNIX-CONNECT:/var/lib/haproxy/stats)"
    awk -F, '$1 == "postgres_write" || $1 == "postgres_read" {print $1 ", " $2 ", " $18 ", " $5}' <<< "$stats" ;;
  etcd-node-0[123])
    service etcd
    args=(); scheme=http
    if [[ "$tls" == yes ]]; then scheme=https; args=(--cacert "$ca" --cert "$cert" --key "$key"); fi
    # /health returns no secrets; do not dump etcd keys or a certificate/private key.
    health="$(curl -fsS --max-time 8 "${args[@]}" "$scheme://$self:$etcdport/health")"
    printf 'Local etcd client endpoint: %s://%s:%s; health: %s\n' "$scheme" "$self" "$etcdport" "$health"
    grep -Eq '"health"[[:space:]]*:[[:space:]]*"?true"?' <<< "$health" ;;
  *) echo 'Unknown report role' >&2; exit 2 ;;
esac