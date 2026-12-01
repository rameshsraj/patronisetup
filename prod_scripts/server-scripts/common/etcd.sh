#!/usr/bin/env bash
# etcd.sh - etcd functions used by the etcd-node-01/02/03 scripts.
# Each member script passes its own member name and IP. The member list (initial-cluster)
# is generated from the same three configured IPs on every member, so all three members
# always form ONE cluster.

etcd_validate_config() {
  require_ip ETCD_NODE_01_IP ETCD_NODE_02_IP ETCD_NODE_03_IP
  require_distinct ETCD_NODE_01_IP ETCD_NODE_02_IP ETCD_NODE_03_IP
  require_port ETCD_CLIENT_PORT ETCD_PEER_PORT
  [[ "$ETCD_CLIENT_PORT" != "$ETCD_PEER_PORT" ]] || die "ETCD_CLIENT_PORT and ETCD_PEER_PORT must be different" 2
  require_version ETCD_VERSION
  require_path ETCD_BIN_DIR ETCD_CONF_DIR ETCD_DATA_DIR
  require_name ETCD_CLUSTER_TOKEN
  require_yes_no ETCD_TLS_ENABLED
  [[ -z "${ETCD_SOURCE_PATH:-}" ]] || require_path ETCD_SOURCE_PATH
  if [[ "$ETCD_TLS_ENABLED" == yes ]]; then
    require_path ETCD_CA_FILE ETCD_CERT_FILE ETCD_KEY_FILE
  fi
}

etcd_scheme() { if [[ "$ETCD_TLS_ENABLED" == yes ]]; then echo https; else echo http; fi; }

etcd_initial_cluster() {
  local s
  s="$(etcd_scheme)"
  echo "etcd-node-01=$s://$ETCD_NODE_01_IP:$ETCD_PEER_PORT,etcd-node-02=$s://$ETCD_NODE_02_IP:$ETCD_PEER_PORT,etcd-node-03=$s://$ETCD_NODE_03_IP:$ETCD_PEER_PORT"
}

etcd_endpoints() {
  local s
  s="$(etcd_scheme)"
  echo "$s://$ETCD_NODE_01_IP:$ETCD_CLIENT_PORT,$s://$ETCD_NODE_02_IP:$ETCD_CLIENT_PORT,$s://$ETCD_NODE_03_IP:$ETCD_CLIENT_PORT"
}

# etcdctl_run ARGS... : etcdctl with cluster endpoints (or $PGHA_ETCD_ENDPOINT) and TLS options.
# (Not ETCDCTL_ENDPOINTS: etcdctl reads that variable itself and rejects it together with --endpoints.)
etcdctl_run() {
  local tls=()
  [[ "$ETCD_TLS_ENABLED" == yes ]] && tls=(--cacert="$ETCD_CA_FILE" --cert="$ETCD_CERT_FILE" --key="$ETCD_KEY_FILE")
  "$ETCD_BIN_DIR/etcdctl" --endpoints="${PGHA_ETCD_ENDPOINT:-$(etcd_endpoints)}" \
    --dial-timeout=3s --command-timeout=5s "${tls[@]}" "$@"
}

etcd_installed_version() {
  "$ETCD_BIN_DIR/etcd" --version 2>/dev/null | awk '/^etcd Version:/ {print $3}'
}

etcd_install() {
  if [[ -x "$ETCD_BIN_DIR/etcd" ]]; then
    local installed
    installed="$(etcd_installed_version)"
    [[ "$installed" == "$ETCD_VERSION" ]] || die "etcd $installed is already installed in $ETCD_BIN_DIR but ETCD_VERSION=$ETCD_VERSION. Upgrading etcd is a maintenance operation and is not done by this script" 3
    log_ok "etcd $installed is already installed in $ETCD_BIN_DIR - nothing to install"
  elif [[ "${YUM_ONLY:-no}" == yes && -z "${ETCD_SOURCE_PATH:-}" ]]; then
    pkg_install_exact etcd "$ETCD_VERSION"
    local binary source_binary
    for binary in etcd etcdctl etcdutl; do
      source_binary="$(pkg_find_executable etcd "$binary")" || die "Cannot locate $binary in approved etcd package" 2
      pkg_link_executable etcd "$source_binary" "$ETCD_BIN_DIR/$binary"
    done
    [[ "$(etcd_installed_version)" == "$ETCD_VERSION" ]] || die 'Repository etcd binary version mismatch' 1
  else
    local arch name work
    case "$ARCH" in
      x86_64) arch=amd64 ;;
      aarch64) arch=arm64 ;;
      *) die "Unsupported CPU architecture for etcd: $ARCH" 2 ;;
    esac
    name="etcd-v${ETCD_VERSION}-linux-${arch}"
    pkg_install tar gzip
    work="$(mktemp -d)"
    if [[ -n "${ETCD_SOURCE_PATH:-}" ]]; then
      [[ -f "$ETCD_SOURCE_PATH" ]] || die "ETCD_SOURCE_PATH=$ETCD_SOURCE_PATH does not exist on this server" 2
      log_info "Installing etcd from local archive $ETCD_SOURCE_PATH"
      cp "$ETCD_SOURCE_PATH" "$work/$name.tar.gz"
      if [[ -f "$(dirname "$ETCD_SOURCE_PATH")/SHA256SUMS" ]]; then
        cp "$(dirname "$ETCD_SOURCE_PATH")/SHA256SUMS" "$work/SHA256SUMS"
      else
        log_warn "No SHA256SUMS file next to $ETCD_SOURCE_PATH - checksum cannot be verified"
      fi
    else
      local url="https://github.com/etcd-io/etcd/releases/download/v${ETCD_VERSION}"
      log_info "Downloading $url/$name.tar.gz"
      curl -fsSL --retry 3 -o "$work/$name.tar.gz" "$url/$name.tar.gz"
      curl -fsSL --retry 3 -o "$work/SHA256SUMS" "$url/SHA256SUMS"
    fi
    if [[ -f "$work/SHA256SUMS" ]]; then
      (cd "$work" && grep " $name.tar.gz\$" SHA256SUMS | sha256sum -c -) || die "Checksum verification of $name.tar.gz failed" 1
      log_ok "Checksum verified"
    fi
    tar -xzf "$work/$name.tar.gz" -C "$work"
    install -d -m 0755 "$ETCD_BIN_DIR"
    install -m 0755 "$work/$name/etcd" "$work/$name/etcdctl" "$work/$name/etcdutl" "$ETCD_BIN_DIR/"
    rm -rf "$work"
    [[ "$(etcd_installed_version)" == "$ETCD_VERSION" ]] || die "Installed etcd does not report version $ETCD_VERSION" 1
    log_ok "Installed etcd $ETCD_VERSION into $ETCD_BIN_DIR"
  fi
  ensure_user etcd "$ETCD_DATA_DIR" /sbin/nologin
  "$ETCD_BIN_DIR/etcdctl" version | sed -n 1p
}

# etcd_configure MEMBER_NAME MEMBER_IP
etcd_configure() {
  local name="$1" ip="$2" s tls_block="" config_changed
  s="$(etcd_scheme)"
  [[ -x "$ETCD_BIN_DIR/etcd" ]] || die "etcd is not installed in $ETCD_BIN_DIR (installation step incomplete)" 2
  id etcd >/dev/null 2>&1 || die "OS user 'etcd' missing (installation step incomplete)" 2

  install -d -m 0700 -o etcd -g etcd "$ETCD_DATA_DIR"
  if [[ -d "$ETCD_DATA_DIR/member" ]]; then
    log_warn "Existing etcd member data found in $ETCD_DATA_DIR - preserved. etcd ignores the initial-cluster settings for an existing member."
  fi

  if [[ "$ETCD_TLS_ENABLED" == yes ]]; then
    require_file ETCD_CA_FILE ETCD_CERT_FILE ETCD_KEY_FILE
    chown etcd:etcd "$ETCD_KEY_FILE"
    chmod 600 "$ETCD_KEY_FILE"
    local f
    for f in "$ETCD_CA_FILE" "$ETCD_CERT_FILE" "$ETCD_KEY_FILE"; do
      runuser -u etcd -- test -r "$f" || die "$f is not readable by the etcd user (check file and directory permissions)" 2
    done
    tls_block="client-transport-security:
  cert-file: '$ETCD_CERT_FILE'
  key-file: '$ETCD_KEY_FILE'
  trusted-ca-file: '$ETCD_CA_FILE'
  client-cert-auth: true
peer-transport-security:
  cert-file: '$ETCD_CERT_FILE'
  key-file: '$ETCD_KEY_FILE'
  trusted-ca-file: '$ETCD_CA_FILE'
  client-cert-auth: true"
  fi

  install_content "$ETCD_CONF_DIR/etcd.conf.yml" 0640 root:etcd <<EOF
# etcd member $name - managed by the pgha etcd scripts.
# The member list below is identical on all three members (one cluster).
name: '$name'
data-dir: '$ETCD_DATA_DIR'
listen-peer-urls: '$s://$ip:$ETCD_PEER_PORT'
listen-client-urls: '$s://$ip:$ETCD_CLIENT_PORT'
initial-advertise-peer-urls: '$s://$ip:$ETCD_PEER_PORT'
advertise-client-urls: '$s://$ip:$ETCD_CLIENT_PORT'
initial-cluster: '$(etcd_initial_cluster)'
initial-cluster-token: '$ETCD_CLUSTER_TOKEN'
# 'new' is only used when the data directory is empty (first start of this member).
initial-cluster-state: 'new'
logger: zap
log-level: info
$tls_block
EOF
  config_changed=$PGHA_FILE_CHANGED

  install_content /etc/systemd/system/etcd.service 0644 root:root <<EOF
[Unit]
Description=etcd member $name (pgha)
Documentation=https://etcd.io/docs/
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
User=etcd
Group=etcd
ExecStart=$ETCD_BIN_DIR/etcd --config-file $ETCD_CONF_DIR/etcd.conf.yml
Restart=on-failure
RestartSec=5
# A member reports "ready" only after it has joined the quorum: no start timeout.
TimeoutStartSec=0
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
  [[ $PGHA_FILE_CHANGED == 1 ]] && systemctl daemon-reload

  firewalld_allow_ports "$ETCD_CLIENT_PORT/tcp" "$ETCD_PEER_PORT/tcp"

  if [[ $config_changed == 1 ]] && systemctl is-active --quiet etcd; then
    log_warn "etcd is running with the previous configuration. Apply it with 'systemctl restart etcd' (one member at a time, only while the other two members are healthy)."
  fi
}

etcd_endpoint_healthy() {
  PGHA_ETCD_ENDPOINT="$1" etcdctl_run endpoint health >/dev/null 2>&1
}

# etcd_start MEMBER_NAME MEMBER_IP
etcd_start() {
  local name="$1" ip="$2" state
  [[ -f /etc/systemd/system/etcd.service && -f "$ETCD_CONF_DIR/etcd.conf.yml" ]] || die "etcd is not configured (configuration step incomplete)" 2
  systemctl enable --quiet etcd
  if systemctl is-active --quiet etcd; then
    log_info "etcd is already running"
  else
    log_info "Starting etcd member $name"
    systemctl start --no-block etcd
  fi
  if wait_until 60 "etcd member $name is healthy" etcd_endpoint_healthy "$(etcd_scheme)://$ip:$ETCD_CLIENT_PORT"; then
    return 0
  fi
  state="$(systemctl is-active etcd || true)"
  if [[ "$state" == activating ]]; then
    log_warn "etcd member $name is running and waiting for the other members (quorum needs 2 of 3)."
    log_warn "Run the setup script on the next member, then re-run it here to validate this member."
    return 0
  fi
  journalctl -u etcd -n 40 --no-pager || true
  die "etcd member $name failed to start (state: $state)" 1
}

# etcd_validate MEMBER_NAME MEMBER_IP
etcd_validate() {
  local name="$1" ip="$2" failures=0 healthy=0 ep members line status_json leader key value
  local state
  state="$(systemctl is-active etcd || true)"
  [[ "$state" == active ]] || die "etcd service is '$state' (activating = waiting for quorum: start the other members first)" 1
  log_ok "etcd service is active ($(etcd_installed_version))"

  members="$(etcdctl_run member list)" || die "Cannot read the etcd member list" 1
  echo "$members"
  [[ "$(grep -c . <<< "$members")" == 3 ]] || { log_error "Expected 3 members in the cluster"; failures=$((failures + 1)); }
  line="$(grep ", $name, " <<< "$members" || true)"
  if [[ "$line" == *", started, "* && "$line" == *"://$ip:$ETCD_PEER_PORT"* ]]; then
    log_ok "This member ($name, $ip) is registered and started"
  else
    log_error "This member ($name, $ip) is missing or not started in the member list"
    failures=$((failures + 1))
  fi

  for ep in $(etcd_endpoints | tr ',' ' '); do
    if etcd_endpoint_healthy "$ep"; then
      log_ok "Healthy: $ep"; healthy=$((healthy + 1))
    else
      log_warn "NOT healthy: $ep"
    fi
  done
  if (( healthy >= 2 )); then
    log_ok "Quorum available: $healthy of 3 members healthy (quorum = 2)"
  else
    log_error "NO QUORUM: only $healthy of 3 members healthy"
    failures=$((failures + 1))
  fi

  etcdctl_run endpoint status -w table || true
  status_json="$(etcdctl_run endpoint status -w json 2>/dev/null || true)"
  leader="$(json_get "$status_json" "next((e['Endpoint'] for e in d if e['Status']['leader'] == e['Status']['header']['member_id']), '')")"
  if [[ -n "$leader" ]]; then
    log_ok "Raft leader: $leader"
  else
    log_error "No Raft leader found"
    failures=$((failures + 1))
  fi

  # Persistence/replication check: write a key through this member, read it back from every healthy member.
  key="/pgha-validation/$name"
  value="$(date +%s)-$RANDOM"
  if PGHA_ETCD_ENDPOINT="$(etcd_scheme)://$ip:$ETCD_CLIENT_PORT" etcdctl_run put "$key" "$value" >/dev/null; then
    for ep in $(etcd_endpoints | tr ',' ' '); do
      etcd_endpoint_healthy "$ep" || continue
      if [[ "$(PGHA_ETCD_ENDPOINT="$ep" etcdctl_run get "$key" --print-value-only)" == "$value" ]]; then
        log_ok "Test key replicated to $ep"
      else
        log_error "Test key NOT readable from $ep"; failures=$((failures + 1))
      fi
    done
    etcdctl_run del "$key" >/dev/null || true
  else
    log_error "Write test through this member failed"; failures=$((failures + 1))
  fi

  if [[ -d "$ETCD_DATA_DIR/member/wal" && -d "$ETCD_DATA_DIR/member/snap" ]]; then
    log_ok "Data directory contains persistent WAL and snapshot data ($ETCD_DATA_DIR/member)"
  else
    log_error "No persistent member data in $ETCD_DATA_DIR/member"; failures=$((failures + 1))
  fi

  (( failures == 0 )) || die "Validation failed: $failures problem(s) found" 1
  log_ok "etcd member $name validated"
}
