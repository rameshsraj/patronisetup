#!/usr/bin/env bash
# keepalived.sh - Keepalived (VRRP) functions used by the keepalived-master and
# keepalived-backup scripts. Both instances use the SAME virtual router id, VIP, interface
# and authentication; they differ only in state, priority and unicast source/peer address.
# A tracked health-check script puts an instance into FAULT state (VIP released) whenever
# HAProxy is not running or not accepting connections on the write port.

keepalived_validate_config() {
  require_ip VIP HAPROXY_NODE_01_IP HAPROXY_NODE_02_IP
  require_distinct VIP HAPROXY_NODE_01_IP HAPROXY_NODE_02_IP
  require_uint VIP_PREFIX KEEPALIVED_ROUTER_ID KEEPALIVED_PRIORITY_MASTER KEEPALIVED_PRIORITY_BACKUP
  (( VIP_PREFIX >= 1 && VIP_PREFIX <= 32 )) || die "VIP_PREFIX must be 1-32" 2
  (( KEEPALIVED_ROUTER_ID >= 1 && KEEPALIVED_ROUTER_ID <= 255 )) || die "KEEPALIVED_ROUTER_ID must be 1-255" 2
  (( KEEPALIVED_PRIORITY_MASTER > KEEPALIVED_PRIORITY_BACKUP )) || die "KEEPALIVED_PRIORITY_MASTER must be higher than KEEPALIVED_PRIORITY_BACKUP" 2
  (( KEEPALIVED_PRIORITY_MASTER <= 254 && KEEPALIVED_PRIORITY_BACKUP >= 1 )) || die "Keepalived priorities must be 1-254" 2
  require_name VIP_INTERFACE
  require_port HAPROXY_WRITE_PORT
  require_yes_no KEEPALIVED_PREEMPT
  require_path KEEPALIVED_CHECK_SCRIPT KEEPALIVED_CONFIG_PATH
  [[ "$KEEPALIVED_AUTH_PASS" =~ ^[A-Za-z0-9]{1,8}$ ]] || die "KEEPALIVED_AUTH_PASS must be 1-8 letters/digits (VRRP limit)" 2
}

keepalived_install() {
  pkg_install keepalived
  keepalived --version 2>&1 | sed -n 1p
  log_ok "Keepalived installed"
}

# keepalived_configure ROLE(MASTER|BACKUP) SELF_IP PEER_IP PRIORITY NODE_NAME
keepalived_configure() {
  local role="$1" self_ip="$2" peer_ip="$3" priority="$4" name="$5" state preempt_line tmp
  command -v keepalived >/dev/null || die "Keepalived is not installed (installation step incomplete)" 2
  ip link show "$VIP_INTERFACE" >/dev/null 2>&1 || die "Network interface $VIP_INTERFACE does not exist on this server" 2
  ip -o -4 addr show dev "$VIP_INTERFACE" | awk '{print $4}' | cut -d/ -f1 | grep -xF "$self_ip" >/dev/null || die "$self_ip is not configured on interface $VIP_INTERFACE" 2

  # With preemption the higher-priority MASTER takes the VIP back automatically when it is
  # healthy again. Without preemption (keepalived requires state BACKUP for 'nopreempt')
  # the VIP stays where it is until that node fails or an administrator moves it.
  if [[ "$KEEPALIVED_PREEMPT" == yes ]]; then
    state="$role"; preempt_line="# preemption enabled (default)"
  else
    state=BACKUP; preempt_line="nopreempt"
  fi

  install_content "$KEEPALIVED_CHECK_SCRIPT" 0755 root:root <<EOF
#!/bin/bash
# Keepalived health check (pgha): success only when HAProxy runs and accepts connections
# on the PostgreSQL write port. Failure puts this node into FAULT state (VIP released).
/usr/bin/systemctl is-active --quiet haproxy || exit 1
exec /usr/bin/timeout 2 /bin/bash -c '</dev/tcp/127.0.0.1/$HAPROXY_WRITE_PORT'
EOF
  command -v restorecon >/dev/null 2>&1 && restorecon "$KEEPALIVED_CHECK_SCRIPT" 2>/dev/null || true

  tmp="$(mktemp)"
  cat > "$tmp" <<EOF
# Keepalived on $name ($role) - managed by the pgha keepalived-$(tr '[:upper:]' '[:lower:]' <<< "$role") scripts.
global_defs {
    router_id $name
    script_user root
    enable_script_security
}

vrrp_script chk_haproxy {
    script "$KEEPALIVED_CHECK_SCRIPT"
    interval 2
    timeout 3
    fall 2
    rise 2
}

vrrp_instance PGHA_VIP {
    state $state
    interface $VIP_INTERFACE
    virtual_router_id $KEEPALIVED_ROUTER_ID
    priority $priority
    advert_int 1
    $preempt_line
    unicast_src_ip $self_ip
    unicast_peer {
        $peer_ip
    }
    authentication {
        auth_type PASS
        auth_pass $KEEPALIVED_AUTH_PASS
    }
    virtual_ipaddress {
        $VIP/$VIP_PREFIX dev $VIP_INTERFACE
    }
    track_script {
        chk_haproxy
    }
}
EOF
  if ! keepalived -t -f "$tmp" >/dev/null 2>&1; then
    keepalived -t -f "$tmp" || true
    rm -f "$tmp"
    die "The generated Keepalived configuration is invalid (see above)" 1
  fi
  log_ok "Generated configuration is valid (keepalived -t)"
  install_content "$KEEPALIVED_CONFIG_PATH" 0600 root:root < "$tmp"
  rm -f "$tmp"

  if [[ "$KEEPALIVED_CONFIG_PATH" != /etc/keepalived/keepalived.conf ]]; then
    install_content /etc/sysconfig/keepalived 0644 root:root <<EOF
KEEPALIVED_OPTIONS="-D -f $KEEPALIVED_CONFIG_PATH"
EOF
  fi
  if firewalld_active; then
    firewall-cmd --quiet --permanent --add-rich-rule="rule family=ipv4 source address=$peer_ip protocol value=vrrp accept"
    firewall-cmd --quiet --reload
    log_ok "firewalld: VRRP from $peer_ip allowed"
  else
    log_info "firewalld is not running - ensure VRRP (IP protocol 112) between $self_ip and $peer_ip is allowed"
  fi
}

vip_local() { ip -o -4 addr show dev "$VIP_INTERFACE" | grep -wF "$VIP/$VIP_PREFIX" >/dev/null; }

keepalived_last_state() {
  journalctl -u keepalived --no-pager -o cat 2>/dev/null | grep -oE 'Entering (MASTER|BACKUP|FAULT) STATE' | tail -1 || true
}

keepalived_start() {
  [[ -f "$KEEPALIVED_CONFIG_PATH" ]] || die "$KEEPALIVED_CONFIG_PATH not found (configuration step incomplete)" 2
  keepalived -t -f "$KEEPALIVED_CONFIG_PATH" >/dev/null 2>&1 || die "Configuration invalid - not (re)starting Keepalived" 1
  systemctl enable --quiet keepalived
  if systemctl is-active --quiet keepalived; then
    systemctl reload keepalived
    log_ok "Keepalived reloaded"
  else
    systemctl start keepalived
    log_ok "Keepalived started"
  fi
  wait_until 15 "Keepalived reports a VRRP state" bash -c "journalctl -u keepalived --no-pager -o cat | grep -qE 'Entering (MASTER|BACKUP|FAULT) STATE'" || true
  log_info "VRRP state: $(keepalived_last_state); VIP $VIP on this server: $(vip_local && echo yes || echo no)"
}

# keepalived_validate ROLE(MASTER|BACKUP)
keepalived_validate() {
  local role="$1" healthy=0
  check "keepalived.service is active" systemctl is-active --quiet keepalived
  check "keepalived.service is enabled at boot" systemctl is-enabled --quiet keepalived
  check "Configuration is valid (keepalived -t)" keepalived -t -f "$KEEPALIVED_CONFIG_PATH"
  check "Health-check script exists and is root-owned" test -x "$KEEPALIVED_CHECK_SCRIPT" -a -O "$KEEPALIVED_CHECK_SCRIPT"
  "$KEEPALIVED_CHECK_SCRIPT" && healthy=1
  log_info "Local HAProxy health (check script): $([[ $healthy == 1 ]] && echo healthy || echo UNHEALTHY)"
  log_info "VRRP state: $(keepalived_last_state)"
  if [[ $healthy == 0 ]]; then
    check "Unhealthy HAProxy -> VIP must NOT be on this server" bash -c "! ip -o -4 addr show dev $VIP_INTERFACE | grep -wqF '$VIP/$VIP_PREFIX'"
  elif [[ "$role" == MASTER && "$KEEPALIVED_PREEMPT" == yes ]]; then
    check "MASTER with healthy HAProxy holds the VIP $VIP" wait_until 15 "VIP $VIP on this server" vip_local
  else
    log_info "VIP on this server: $(vip_local && echo yes || echo no)"
  fi
  check "VIP $VIP accepts connections on port $HAPROXY_WRITE_PORT" wait_until 15 "VIP $VIP:$HAPROXY_WRITE_PORT reachable" tcp_check "$VIP" "$HAPROXY_WRITE_PORT"
  finish_checks
}
