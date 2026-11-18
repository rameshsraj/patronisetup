#!/usr/bin/env bash
# pgha-docker.sh - Docker test environment for the PostgreSQL HA cluster.
# Seven Rocky Linux 9 containers with systemd act as the seven servers; each receives ONLY
# its own role scripts, configuration file and certificates, and the REAL production scripts
# are executed in the documented order. app-client simulates an application (VIP only).
#
# Usage (Linux shell or Git Bash on Windows):
#   bash docker/pgha-docker.sh up              build images, start empty servers
#   bash docker/pgha-docker.sh config          generate configuration + test TLS certificates
#   bash docker/pgha-docker.sh deploy          distribute files and run all production scripts
#   bash docker/pgha-docker.sh all             up + config + deploy
#   bash docker/pgha-docker.sh status          cluster, etcd, HAProxy and VIP status
#   bash docker/pgha-docker.sh stop|start      stop/start all containers (data is kept)
#   bash docker/pgha-docker.sh destroy --confirm   remove containers, volumes, generated files
set -Eeuo pipefail
export MSYS_NO_PATHCONV=1

HERE="$(cd "$(dirname "$0")" && { pwd -W 2>/dev/null || pwd; })"
ROOT="$(cd "$HERE/.." && { pwd -W 2>/dev/null || pwd; })"
PROD="$ROOT/production"
ENV_FILE="$HERE/docker-cluster.env"
GEN="$HERE/.generated"
CONF="$GEN/config"
TLS="$GEN/tls"
REMOTE_DIR="/opt/pgha"
NODES=(etcd-node-01 etcd-node-02 etcd-node-03 pg-node-01 pg-node-02 haproxy-node-01 haproxy-node-02)
# shellcheck source=/dev/null
source "$ENV_FILE"

log() { printf '%s [docker] %s\n' "$(date '+%H:%M:%S')" "$*"; }
die() { log "ERROR: $1"; exit "${2:-1}"; }
dc() { docker compose -f "$HERE/docker-compose.yml" --env-file "$ENV_FILE" "$@"; }

check_line_endings() {
  local f bad=""
  while IFS= read -r f; do
    [[ "$(tr -dc '\r' < "$ROOT/$f" | wc -c)" -eq 0 ]] || bad+="$f"$'\n'
  done < <(cd "$ROOT" && find production docker tests -type f ! -path '*/.generated/*' ! -path '*/reports/*' 2>/dev/null)
  [[ -z "$bad" ]] || die "Files with Windows (CRLF) line endings - convert to LF first:
$bad" 2
}

cmd_up() {
  check_line_endings
  dc build
  dc up -d
  local n state
  for n in "${NODES[@]}"; do
    state="$(docker exec "pgha-$n" timeout 120 systemctl is-system-running --wait 2>/dev/null || true)"
    [[ "$state" == running || "$state" == degraded ]] || die "systemd in pgha-$n is not ready (state: $state)"
    log "pgha-$n: systemd $state"
  done
}

# -------------------------------------------------------------- configuration and certificates
cmd_config() {
  local input
  mkdir -p "$CONF"
  input="$(mktemp)"
  # Reuse previously generated secrets; values from docker-cluster.env always win.
  [[ -f "$CONF/cluster.env" ]] && cat "$CONF/cluster.env" > "$input"
  cat "$ENV_FILE" >> "$input"
  bash "$PROD/configuration/collect-infrastructure-config.sh" --non-interactive --env-file "$input" --output-dir "$CONF"
  rm -f "$input"
  [[ -f "$TLS/ca.crt" ]] || make_test_certificates
}

issue_cert() {   # NAME CN SUBJECT_ALT_NAMES EXTENDED_KEY_USAGE
  openssl req -new -newkey rsa:2048 -nodes -keyout "$TLS/$1.key" -subj "/CN=$2" -out "$TLS/$1.csr" 2>/dev/null
  printf 'subjectAltName=%s\nextendedKeyUsage=%s\nkeyUsage=critical,digitalSignature,keyEncipherment\nbasicConstraints=CA:FALSE\n' "$3" "$4" > "$TLS/$1.ext"
  openssl x509 -req -in "$TLS/$1.csr" -CA "$TLS/ca.crt" -CAkey "$TLS/ca.key" -CAcreateserial -days 825 -sha256 \
    -extfile "$TLS/$1.ext" -out "$TLS/$1.crt" 2>/dev/null
  rm -f "$TLS/$1.csr" "$TLS/$1.ext"
}

make_test_certificates() {
  log "Creating TEST certificate authority and certificates in $TLS (not for production)"
  mkdir -p "$TLS"
  openssl req -x509 -new -newkey rsa:2048 -nodes -days 3650 -sha256 -subj "/CN=pgha-test-ca" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout "$TLS/ca.key" -out "$TLS/ca.crt" 2>/dev/null
  issue_cert server "$PG_PRIMARY_HOSTNAME" \
    "DNS:$PG_PRIMARY_HOSTNAME,DNS:$PG_SECONDARY_HOSTNAME,DNS:localhost,IP:$PG_PRIMARY_IP,IP:$PG_SECONDARY_IP,IP:$VIP,IP:127.0.0.1" serverAuth
  issue_cert etcd etcd \
    "DNS:etcd-node-01,DNS:etcd-node-02,DNS:etcd-node-03,DNS:localhost,IP:$ETCD_NODE_01_IP,IP:$ETCD_NODE_02_IP,IP:$ETCD_NODE_03_IP,IP:127.0.0.1" serverAuth,clientAuth
  issue_cert etcd-client patroni "DNS:$PG_PRIMARY_HOSTNAME,DNS:$PG_SECONDARY_HOSTNAME,IP:$PG_PRIMARY_IP,IP:$PG_SECONDARY_IP" clientAuth
  openssl verify -CAfile "$TLS/ca.crt" "$TLS/server.crt" "$TLS/etcd.crt" "$TLS/etcd-client.crt"
}

# -------------------------------------------------------------- distribution
# distribute NODE "ROLE..." "CERT_FILE..." : copies production/common, production/operations,
# the role directories, the role configuration files and the listed certificates (only when
# not present yet - existing certificates and their ownership are never replaced).
distribute() {
  local node="$1" roles="$2" certs="$3" c="pgha-$1" r
  log "[$node] distributing scripts for: $roles"
  # shellcheck disable=SC2086
  (cd "$PROD" && tar -cf - common operations $roles) | docker exec -i "$c" bash -c \
    "mkdir -p $REMOTE_DIR/configuration && tar -C $REMOTE_DIR --no-same-owner -xf - && chown -R root:root $REMOTE_DIR && chmod -R go-w $REMOTE_DIR"
  for r in $roles; do
    docker exec -i "$c" bash -c "umask 077 && cat > $REMOTE_DIR/configuration/$r.env" < "$CONF/$r.env"
  done
  [[ -n "$certs" ]] || return 0
  # shellcheck disable=SC2086
  (cd "$TLS" && tar -cf - $certs) | docker exec -i "$c" bash -c \
    "mkdir -p /root/pgha-tls-new && tar -C /root/pgha-tls-new --no-same-owner -xf - && install -d -m 0755 /etc/pgha/tls &&
     for f in /root/pgha-tls-new/*; do
       t=/etc/pgha/tls/\$(basename \$f); [ -e \$t ] && continue
       case \$f in *.key) install -m 0600 -o root -g root \$f \$t ;; *) install -m 0644 -o root -g root \$f \$t ;; esac
     done; rm -rf /root/pgha-tls-new"
}

# run NODE SCRIPT [ARGS...] : runs one production script on a server exactly as an operator would.
run() {
  local node="$1" script="$2"
  shift 2
  log "[$node] >>> $script $*"
  docker exec "pgha-$node" bash "$REMOTE_DIR/$script" --yes "$@" || die "$script failed on $node (exit code $?)"
}

cmd_deploy() {
  local i pg_certs="" etcd_certs=""
  check_line_endings
  [[ -f "$CONF/cluster.env" ]] || cmd_config
  [[ "$PG_SSL_ENABLED" == yes ]] && pg_certs="ca.crt server.crt server.key"
  [[ "$ETCD_TLS_ENABLED" == yes ]] && { pg_certs="${pg_certs:-ca.crt} etcd-client.crt etcd-client.key"; etcd_certs="ca.crt etcd.crt etcd.key"; }

  log "===== etcd cluster"
  for i in 01 02 03; do
    distribute "etcd-node-$i" "etcd-node-$i" "$etcd_certs"
    run "etcd-node-$i" "etcd-node-$i/setup-etcd-node-$i.sh"
  done
  # The first member could not validate while it waited for quorum: re-run its setup script.
  run etcd-node-01 etcd-node-01/setup-etcd-node-01.sh

  log "===== postgres-primary (pg-node-01)"
  distribute pg-node-01 postgres-primary "$pg_certs"
  run pg-node-01 postgres-primary/setup-postgres-primary.sh --authorize-bootstrap
  log "===== postgres-secondary (pg-node-02)"
  distribute pg-node-02 postgres-secondary "$pg_certs"
  run pg-node-02 postgres-secondary/setup-postgres-secondary.sh --authorize-clone

  log "===== HAProxy"
  distribute haproxy-node-01 "haproxy-node-01 keepalived-master" ""
  distribute haproxy-node-02 "haproxy-node-02 keepalived-backup" ""
  run haproxy-node-01 haproxy-node-01/setup-haproxy-node-01.sh
  run haproxy-node-02 haproxy-node-02/setup-haproxy-node-02.sh

  log "===== Keepalived"
  run haproxy-node-01 keepalived-master/setup-keepalived-master.sh
  run haproxy-node-02 keepalived-backup/setup-keepalived-backup.sh

  log "===== Application connectivity through the VIP"
  # shellcheck source=/dev/null
  source "$CONF/cluster.env"
  docker exec -e PGPASSWORD="$PG_SUPERUSER_PASSWORD" pgha-app-client psql -X -A -t -h "$VIP" -p "$HAPROXY_WRITE_PORT" -U "$PG_OS_USER" -d postgres \
    -c "SELECT 'write port -> ' || inet_server_addr() || ' in_recovery=' || pg_is_in_recovery()" || die "No database connection through the VIP"
  docker exec -e PGPASSWORD="$PG_SUPERUSER_PASSWORD" pgha-app-client psql -X -A -t -h "$VIP" -p "$HAPROXY_READ_PORT" -U "$PG_OS_USER" -d postgres \
    -c "SELECT 'read port  -> ' || inet_server_addr() || ' in_recovery=' || pg_is_in_recovery()" || die "No read-only connection through the VIP"
  log "Deployment completed"
}

cmd_status() {
  docker exec pgha-pg-node-01 bash "$REMOTE_DIR/operations/cluster-status.sh" || true
  docker exec pgha-etcd-node-01 bash "$REMOTE_DIR/operations/check-etcd-quorum.sh" || true
  docker exec pgha-haproxy-node-01 bash "$REMOTE_DIR/operations/check-haproxy.sh" || true
  docker exec pgha-haproxy-node-01 bash "$REMOTE_DIR/operations/check-vip.sh" || true
  docker exec pgha-haproxy-node-02 bash "$REMOTE_DIR/operations/check-vip.sh" || true
}

case "${1:-}" in
  up) cmd_up ;;
  config) cmd_config ;;
  deploy) cmd_deploy ;;
  all) cmd_up; cmd_config; cmd_deploy ;;
  status) cmd_status ;;
  stop) dc stop ;;
  start) dc start ;;
  destroy)
    [[ "${2:-}" == --confirm ]] || die "destroy removes all containers, data volumes and generated files - add --confirm" 3
    dc down -v --remove-orphans
    rm -rf "$GEN" ;;
  *) sed -n '2,/^set /{/^#/s/^# \{0,1\}//p}' "$0"; exit 2 ;;
esac
