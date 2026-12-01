#!/usr/bin/env bash
# Client SQL and read-only node probes. For nodes this file is supplied on stdin;
# it is NOT installed on or bind-mounted over an existing server configuration.
set -Eeuo pipefail
umask 077
mode=${1:?}; shift
case "$mode" in
  vip|router)
    unset PGHOSTADDR PGSERVICE PGSERVICEFILE
    if [[ $mode == router ]]; then
      [[ ${1:?} == 172.30.81.31 || $1 == 172.30.81.32 ]]
      # Connect to each HA node but verify the certified VIP hostname/IP, not the
      # HA host IP (which is intentionally not a PostgreSQL certificate SAN).
      export PGHOSTADDR=$1
      shift
    fi
    port=${1:?}; sql=${2:?}
    [[ $port == 5000 || $port == 5001 ]]
    source /test-config/pgha.conf
    [[ ${VIP:-} == 172.30.81.100 && ${PG_OS_USER:-} == enterprisedb ]]
    export PGPASSWORD="$PG_SUPERUSER_PASSWORD" PGCONNECT_TIMEOUT=3
    export PGSSLMODE=verify-full PGSSLROOTCERT=/test-config/ca.crt
    export PGOPTIONS='-c statement_timeout=3000 -c lock_timeout=2000'
    exec timeout --kill-after=1 8 /usr/edb/as18/bin/psql -XAtq -w -v ON_ERROR_STOP=1 \
      -h 172.30.81.100 -p "$port" -U enterprisedb -d postgres -c "$sql"
    ;;
  node-sql|pg-state)
    sql=${1:-}
    if [[ $mode == pg-state ]]; then
      sql="SELECT pg_is_in_recovery(),current_setting('transaction_read_only'),system_identifier,(SELECT timeline_id FROM pg_control_checkpoint()) FROM pg_control_system();"
    fi
    rc=0
    result=$(timeout --kill-after=1 8 runuser -u enterprisedb -- env PGCONNECT_TIMEOUT=3 \
      PGOPTIONS='-c statement_timeout=3000 -c lock_timeout=2000' \
      /usr/edb/as18/bin/psql -XAtq -w -v ON_ERROR_STOP=1 -h /run/postgresql -p 5432 -d postgres -c "$sql" 2>/dev/null) || rc=$?
    if [[ $mode == node-sql ]]; then printf '%s\n' "$result"; exit "$rc"; fi
    if (( rc == 0 )); then
      printf '%s\n' "$result"
    elif ps -eo comm=,stat= | awk '$1 ~ /^(postgres|edb-postgres)$/ && $2 !~ /^Z/ {found=1} END {exit !found}'; then
      echo UNKNOWN
    else
      # Observed process absence, not STONITH or a durable fencing guarantee.
      echo PROCESS_ABSENT
    fi
    ;;
  pg-meta)
    # Read only safe fields, not complete YAML or REST configuration/credentials.
    case "${1:?}" in
      172.30.81.21) source /opt/pgha/configuration/postgres-primary.env ;;
      172.30.81.22) source /opt/pgha/configuration/postgres-secondary.env ;;
      *) exit 2 ;;
    esac
    [[ $CLUSTER_NAME == pgha-edb18-test && $PG_PRIMARY_IP == 172.30.81.21 && $PG_SECONDARY_IP == 172.30.81.22 ]]
    [[ $ETCD_NODE_01_IP == 172.30.81.11 && $ETCD_NODE_02_IP == 172.30.81.12 && $ETCD_NODE_03_IP == 172.30.81.13 ]]
    [[ $PG_PORT == 5432 && $PATRONI_REST_PORT == 8008 && $ETCD_CLIENT_PORT == 2379 ]]
    [[ $PG_OS_USER == enterprisedb && $PG_BIN_DIR == /usr/edb/as18/bin && $PG_DATA_DIR == /pg/data && $PG_WAL_DIR == /pg/log/activelogs ]]
    [[ $PATRONI_INSTALL_DIR == /opt/patroni && $PATRONI_CONF_DIR == /etc/patroni && $PG_SSL_ENABLED == yes && $ETCD_TLS_ENABLED == yes ]]
    exec /opt/edb/patroni/venv/bin/python - "$1" <<'PY'
import json, sys, urllib.request, yaml
with open('/etc/patroni/patroni.yml') as f:
    local = yaml.safe_load(f)
ip = sys.argv[1]
assert ip in ('172.30.81.21', '172.30.81.22')
assert local['scope'] == 'pgha-edb18-test'
assert local['restapi']['connect_address'] == ip + ':8008'
assert local['postgresql']['connect_address'] == ip + ':5432'
hosts = local['etcd3']['hosts']
if isinstance(hosts, str):
  hosts = hosts.split(',')
assert set(hosts) == {'172.30.81.11:2379', '172.30.81.12:2379', '172.30.81.13:2379'}
with urllib.request.urlopen('http://' + ip + ':8008/config', timeout=3) as r:
    dynamic = json.load(r)
p = local.get('postgresql', {})
assert not p.get('remove_data_directory_on_rewind_failure', False)
assert not p.get('remove_data_directory_on_diverged_timelines', False)
for key in ('remove_data_directory_on_rewind_failure', 'remove_data_directory_on_diverged_timelines'):
  assert not dynamic.get('postgresql', {}).get(key, False)
print(json.dumps(dict(name=local['name'], scope=local['scope'],
    ttl=dynamic.get('ttl', 30), loop_wait=dynamic.get('loop_wait', 10),
    failsafe=dynamic.get('failsafe_mode', False))))
PY
    ;;
  etcd)
    role=${1:?}; ip=${2:?}; action=${3:?}
    case "$role:$ip" in
      etcd-node-01:172.30.81.11|etcd-node-02:172.30.81.12|etcd-node-03:172.30.81.13) ;;
      *) exit 2 ;;
    esac
    [[ $action == status || $action == health ]]
    source "/opt/pgha/configuration/$role.env"
    [[ ${ETCD_TLS_ENABLED:-} == yes ]]
    export ETCDCTL_API=3
    exec timeout --kill-after=1 8 /usr/local/bin/etcdctl \
      --endpoints="https://$ip:2379" --cacert="$ETCD_CA_FILE" \
      --cert="$ETCD_CERT_FILE" --key="$ETCD_KEY_FILE" \
      --dial-timeout=3s --command-timeout=5s --write-out=json endpoint "$action"
    ;;
  policy)
    file=/etc/keepalived/keepalived.conf
    policy=preempt
    if grep -Eq '^[[:space:]]*nopreempt([[:space:]]|$)' "$file"; then policy=nopreempt; fi
    priority=$(awk '$1=="priority" {print $2}' "$file")
    [[ $priority =~ ^[0-9]+$ ]]
    printf '%s|%s\n' "$policy" "$priority"
    ;;
  service-state)
    case "${1:?}" in
      pg-node-01|pg-node-02) systemctl is-active --quiet patroni ;;
      etcd-node-01|etcd-node-02|etcd-node-03) systemctl is-active --quiet etcd ;;
      haproxy-node-01|haproxy-node-02)
        # A survivor VIP alone does not establish that the restored peer is healthy.
        for service in haproxy keepalived; do
          systemctl is-active --quiet "$service"
          ps -C "$service" -o stat= | awk '$1 !~ /^Z/ {live=1} END {exit !live}'
        done
        ;;
      *) exit 2 ;;
    esac
    ;;
  dcs-check|dcs-block|dcs-unblock)
    chain=${1:?}
    [[ $chain =~ ^PHA_[0-9a-f]{16}$ ]]
    if command -v nft >/dev/null; then
      if [[ $mode == dcs-check ]]; then
        nft list tables >/dev/null
        if nft list table inet "$chain" >/dev/null 2>&1; then exit 2; fi
      elif [[ $mode == dcs-block ]]; then
        if nft list table inet "$chain" >/dev/null 2>&1; then exit 2; fi
        # 'create' fails atomically on collision; 'add table' can be idempotent.
        nft create table inet "$chain"
        trap 'nft delete table inet "$chain"' ERR
        nft add chain inet "$chain" out '{ type filter hook output priority -5; policy accept; }'
        nft add rule inet "$chain" out ip daddr '{ 172.30.81.11, 172.30.81.12, 172.30.81.13 }' tcp dport 2379 reject
        trap - ERR
      else
        nft list tables >/dev/null
        if nft list table inet "$chain" >/dev/null 2>&1; then nft delete table inet "$chain"; fi
      fi
      exit 0
    fi
    command -v iptables >/dev/null
    if [[ $mode == dcs-check ]]; then
      iptables -w 2 -S OUTPUT >/dev/null
      if iptables -w 2 -S "$chain" >/dev/null 2>&1; then exit 2; fi
    elif [[ $mode == dcs-block ]]; then
      # Never touch INPUT, FORWARD, Docker chains, peer traffic or unrelated IPs.
      if iptables -w 2 -S "$chain" >/dev/null 2>&1; then exit 2; fi
      iptables -w 2 -N "$chain"
      trap 'iptables -w 2 -D OUTPUT -j "$chain" 2>/dev/null || true; iptables -w 2 -F "$chain"; iptables -w 2 -X "$chain"' ERR
      for ip in 172.30.81.11 172.30.81.12 172.30.81.13; do
        iptables -w 2 -A "$chain" -p tcp -d "$ip" --dport 2379 -j REJECT
      done
      iptables -w 2 -I OUTPUT 1 -j "$chain"
      trap - ERR
    else
      iptables -w 2 -S OUTPUT >/dev/null
      if iptables -w 2 -S "$chain" >/dev/null 2>&1; then
        if iptables -w 2 -C OUTPUT -j "$chain" 2>/dev/null; then iptables -w 2 -D OUTPUT -j "$chain"; fi
        iptables -w 2 -F "$chain"
        iptables -w 2 -X "$chain"
      fi
    fi
    ;;
  *) exit 2 ;;
esac