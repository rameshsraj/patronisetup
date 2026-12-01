#!/usr/bin/env bash
# Existing Docker simulation only: read-only VIP queries or report rendering.
set -Eeuo pipefail
case "${1:-}" in
  vip)
    source /opt/pgha/configuration/postgres-primary.env
    : "${HAPROXY_WRITE_PORT:=5000}" "${HAPROXY_READ_PORT:=5001}" "${VIP:=172.30.80.100}"
    export PGPASSWORD="$PG_SUPERUSER_PASSWORD" PGCONNECT_TIMEOUT=5
    for port in "$HAPROXY_WRITE_PORT" "$HAPROXY_READ_PORT"; do
      output="$(timeout 20 "$PG_BIN_DIR/psql" -XAt -v ON_ERROR_STOP=1 -h "$VIP" -p "$port" -U "$PG_OS_USER" -d postgres -c "SELECT inet_server_addr() || ' in_recovery=' || pg_is_in_recovery()")"
      printf 'VIP %s:%s -> %s\n' "$VIP" "$port" "$output"
      if [[ "$port" == "$HAPROXY_WRITE_PORT" ]]; then [[ "$output" == *in_recovery=false ]]; else [[ "$output" == *in_recovery=true ]]; fi
    done ;;
  render)
    source /workspace/prod_scripts/lib/deployment-report.sh
    RUN_DIR=/evidence; PHASE=read-only-report-test; VALIDATE_ONLY=0
    NODES=(etcd-node-01 etcd-node-02 etcd-node-03 pg-node-01 pg-node-02 haproxy-node-01 haproxy-node-02)
    declare -A IP_OF=([etcd-node-01]=172.30.80.11 [etcd-node-02]=172.30.80.12 [etcd-node-03]=172.30.80.13 [pg-node-01]=172.30.80.21 [pg-node-02]=172.30.80.22 [haproxy-node-01]=172.30.80.31 [haproxy-node-02]=172.30.80.32)
    declare -A ROLES_OF=([etcd-node-01]=etcd [etcd-node-02]=etcd [etcd-node-03]=etcd [pg-node-01]=postgres-primary [pg-node-02]=postgres-secondary [haproxy-node-01]='haproxy keepalived' [haproxy-node-02]='haproxy keepalived')
    SUMMARY=('READ-ONLY report test of an existing Docker cluster; NOT a deployment' 'No installation, service restart, failover or failback performed')
    REPORT_OBSERVATION_ONLY=yes
    VIP=172.30.80.100; PG_BIN_DIR=/opt/postgresql/17/bin; PG_DATA_DIR=/pgdata/17/data; PG_WAL_DIR=/pgdata/17/wal
    PG_VERSION=17; PG_PORT=5432; PG_OS_USER=postgres; ETCD_TLS_ENABLED=yes; PG_SSL_ENABLED=yes
    write_initial_report
    write_final_report 0 ;;
  *) exit 2 ;;
esac