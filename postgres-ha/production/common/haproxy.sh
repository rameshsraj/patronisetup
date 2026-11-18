#!/usr/bin/env bash
# haproxy.sh - HAProxy functions used by the haproxy-node-01 and haproxy-node-02 scripts.
# Both HAProxy servers get an identical PostgreSQL routing configuration:
#   HAPROXY_WRITE_PORT -> the node whose Patroni REST API answers GET /primary with 200
#   HAPROXY_READ_PORT  -> nodes answering GET /replica with 200 (healthy streaming replicas)
# Writes are therefore never routed to a standby.

HAPROXY_STATS_SOCKET="/var/lib/haproxy/stats"

haproxy_validate_config() {
  require_ip HAPROXY_NODE_01_IP HAPROXY_NODE_02_IP PG_PRIMARY_IP PG_SECONDARY_IP
  require_distinct HAPROXY_NODE_01_IP HAPROXY_NODE_02_IP PG_PRIMARY_IP PG_SECONDARY_IP
  require_name PG_PRIMARY_HOSTNAME PG_SECONDARY_HOSTNAME
  require_port HAPROXY_WRITE_PORT HAPROXY_READ_PORT PG_PORT PATRONI_REST_PORT
  [[ "$HAPROXY_WRITE_PORT" != "$HAPROXY_READ_PORT" ]] || die "HAPROXY_WRITE_PORT and HAPROXY_READ_PORT must differ" 2
  require_path HAPROXY_CONFIG_PATH
}

haproxy_install() {
  pkg_install haproxy socat
  haproxy -v | sed -n 1p
  log_ok "HAProxy installed"
}

haproxy_render_config() {
  local name="$1"
  cat <<EOF
# HAProxy configuration on $name - managed by the pgha HAProxy scripts.
# Identical PostgreSQL routing on haproxy-node-01 and haproxy-node-02.
# Health checks use the Patroni REST API (port $PATRONI_REST_PORT) of each PostgreSQL node.

global
    log /dev/log local0
    user haproxy
    group haproxy
    daemon
    stats socket $HAPROXY_STATS_SOCKET mode 660 level operator

defaults
    mode tcp
    log global
    option tcplog
    retries 2
    timeout connect 4s
    timeout client 30m
    timeout server 30m
    timeout check 5s

# Read/write traffic: only the current Patroni leader (GET /primary returns 200).
listen postgres_write
    bind *:$HAPROXY_WRITE_PORT
    option httpchk GET /primary
    http-check expect status 200
    default-server inter 3s fall 3 rise 2 on-marked-down shutdown-sessions
    server $PG_PRIMARY_HOSTNAME $PG_PRIMARY_IP:$PG_PORT check port $PATRONI_REST_PORT
    server $PG_SECONDARY_HOSTNAME $PG_SECONDARY_IP:$PG_PORT check port $PATRONI_REST_PORT

# Read-only traffic: healthy streaming replicas only (GET /replica returns 200).
listen postgres_read
    bind *:$HAPROXY_READ_PORT
    balance roundrobin
    option httpchk GET /replica
    http-check expect status 200
    default-server inter 3s fall 3 rise 2 on-marked-down shutdown-sessions
    server $PG_PRIMARY_HOSTNAME $PG_PRIMARY_IP:$PG_PORT check port $PATRONI_REST_PORT
    server $PG_SECONDARY_HOSTNAME $PG_SECONDARY_IP:$PG_PORT check port $PATRONI_REST_PORT
EOF
}

# haproxy_configure NODE_NAME
haproxy_configure() {
  local name="$1" tmp
  command -v haproxy >/dev/null || die "HAProxy is not installed (installation step incomplete)" 2
  tmp="$(mktemp)"
  haproxy_render_config "$name" > "$tmp"
  haproxy -c -f "$tmp" || { rm -f "$tmp"; die "The generated HAProxy configuration is invalid (see above)" 1; }
  log_ok "Generated configuration is valid (haproxy -c)"
  install_content "$HAPROXY_CONFIG_PATH" 0644 root:root < "$tmp"
  rm -f "$tmp"

  if [[ "$HAPROXY_CONFIG_PATH" != /etc/haproxy/haproxy.cfg ]]; then
    install_content /etc/systemd/system/haproxy.service.d/pgha.conf 0644 root:root <<EOF
[Service]
Environment="CONFIG=$HAPROXY_CONFIG_PATH"
EOF
    [[ $PGHA_FILE_CHANGED == 1 ]] && systemctl daemon-reload
  fi

  if selinux_enforcing; then
    setsebool -P haproxy_connect_any 1
    log_ok "SELinux: haproxy_connect_any enabled (ports $HAPROXY_WRITE_PORT/$HAPROXY_READ_PORT, $PG_PORT, $PATRONI_REST_PORT)"
  fi
  firewalld_allow_ports "$HAPROXY_WRITE_PORT/tcp" "$HAPROXY_READ_PORT/tcp"
}

# haproxy_validate NODE_NAME : configuration and backend reachability (before/after start).
haproxy_validate() {
  local name="$1" ip primaries=0 code
  [[ -f "$HAPROXY_CONFIG_PATH" ]] || die "$HAPROXY_CONFIG_PATH not found (configuration step incomplete)" 2
  check "HAProxy configuration is valid (haproxy -c -f $HAPROXY_CONFIG_PATH)" haproxy -c -q -f "$HAPROXY_CONFIG_PATH"
  check "Configuration routes to $PG_PRIMARY_IP:$PG_PORT" grep -q "$PG_PRIMARY_IP:$PG_PORT" "$HAPROXY_CONFIG_PATH"
  check "Configuration routes to $PG_SECONDARY_IP:$PG_PORT" grep -q "$PG_SECONDARY_IP:$PG_PORT" "$HAPROXY_CONFIG_PATH"
  for ip in "$PG_PRIMARY_IP" "$PG_SECONDARY_IP"; do
    check "PostgreSQL port reachable: $ip:$PG_PORT" tcp_check "$ip" "$PG_PORT"
    check "Patroni REST API reachable: $ip:$PATRONI_REST_PORT" tcp_check "$ip" "$PATRONI_REST_PORT"
    code="$(http_status "http://$ip:$PATRONI_REST_PORT/primary")"
    log_info "  GET http://$ip:$PATRONI_REST_PORT/primary -> $code   /replica -> $(http_status "http://$ip:$PATRONI_REST_PORT/replica")"
    [[ "$code" == 200 ]] && primaries=$((primaries + 1))
  done
  check "Exactly one PostgreSQL node reports itself as primary (found $primaries)" test "$primaries" -eq 1
}

# haproxy_backend_status : prints "<proxy> <server> <status>" lines from the stats socket.
haproxy_backend_status() {
  echo "show stat" | socat stdio "unix-connect:$HAPROXY_STATS_SOCKET" | awk -F, '$1 ~ /^postgres_/ && $2 != "FRONTEND" && $2 != "BACKEND" {print $1, $2, $18}'
}

haproxy_start() {
  [[ -f "$HAPROXY_CONFIG_PATH" ]] || die "$HAPROXY_CONFIG_PATH not found (configuration step incomplete)" 2
  haproxy -c -q -f "$HAPROXY_CONFIG_PATH" || die "Configuration invalid - not (re)starting HAProxy" 1
  systemctl enable --quiet haproxy
  if systemctl is-active --quiet haproxy; then
    systemctl reload haproxy
    log_ok "HAProxy reloaded with the validated configuration"
  else
    systemctl start haproxy
    log_ok "HAProxy started"
  fi
  wait_until 20 "HAProxy listens on ports $HAPROXY_WRITE_PORT and $HAPROXY_READ_PORT" \
    bash -c "ss -Htln 'sport = :$HAPROXY_WRITE_PORT' | grep -q . && ss -Htln 'sport = :$HAPROXY_READ_PORT' | grep -q ." \
    || die "HAProxy is not listening" 1
  write_backend_up() { [[ "$(haproxy_backend_status | awk '$1 == "postgres_write" && $3 == "UP"' | wc -l)" == 1 ]]; }
  wait_until 30 "exactly one PostgreSQL server UP in the write backend" write_backend_up || die "No (or more than one) write backend UP" 1
  log_info "Backend status:"
  haproxy_backend_status
}
