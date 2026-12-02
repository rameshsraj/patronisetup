#!/usr/bin/env bash
# deploy.sh - MASTER deployment script for the PostgreSQL HA cluster (seven servers).
# Run on the ADMINISTRATION SERVER after configure.sh. Everything below happens automatically:
#   1. loads and validates pgha.conf (IPs, credentials, software sources) and generates the
#      per-role configuration files (plus TLS certificates when TLS is enabled without own files)
#   2. SSH: checks every server and installs this server's SSH key with the configured password
#      when key login does not work yet. When SSH cannot be set up the script STOPS with
#      "set up SSH and re-run" (exit code 4) - no software is installed anywhere
#   3. pre-flight on every server: root/sudo, OS, systemd, VIP interface, internet access for
#      every component that has no local software source, PostgreSQL binary/data directories
#   4. copies to each server ONLY its role scripts (server-scripts/), configuration, software and
#      certificates and runs the setup scripts over SSH, one server at a time, in this order:
#      etcd-node-01/02/03 -> postgres-primary -> postgres-secondary -> haproxy-node-01/02
#      -> keepalived-master -> keepalived-backup
#   5. verifies the cluster end-to-end: etcd quorum, Patroni, replication, HAProxy, VIP, SQL via VIP
# Re-running is safe: completed steps are detected and validated again, data is never re-initialised.
#
# Usage: bash deploy.sh [--config FILE] [--yes] [--validate-only] [--adopt-existing]
#   --adopt-existing  explicit maintenance authorization to migrate a healthy standalone pair;
#                     requires PG_REPLICATION_CONFIGURED=yes and PG_STANDALONE_SERVICE.
#                     Fence application writes first. Never initdb, clone or reset the DCS.
#   --config FILE     configuration file (default: prod_scripts/pgha.conf, created by configure.sh)
#   --yes             do not ask for the final confirmation before deploying
#   --validate-only   stop after the SSH and pre-flight checks (only the SSH key is installed)
# Logs: prod_scripts/logs/deploy-<timestamp>/ (deploy.log, steps/NN-*.log, summary.txt)
# Exit codes: 0 success, 1 step or verification failed, 2 configuration error,
#             3 cancelled, 4 SSH access could not be set up
set -Eeuo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PROD="$HERE/server-scripts"
# shellcheck source=/dev/null
source "$PROD/common/logging.sh"
source "$PROD/common/validation.sh"
source "$PROD/common/network-check.sh"
source "$PROD/common/postgres.sh"
source "$HERE/lib/sources.sh"
source "$HERE/lib/deployment-report.sh"

usage() { sed -n '2,/^set /{/^#/s/^# \{0,1\}//p}' "$0"; }

CONFIG="$HERE/pgha.conf"
ASSUME_YES=0
VALIDATE_ONLY=0
ADOPT_EXISTING=0
ADOPTION_COMPLETE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --config) CONFIG="${2:?--config requires a file}"; shift 2 ;;
    --yes) ASSUME_YES=1; shift ;;
    --validate-only) VALIDATE_ONLY=1; shift ;;
    --adopt-existing) ADOPT_EXISTING=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown argument: $1 (see --help)" 2 ;;
  esac
done

REMOTE_DIR="/opt/pgha"
MEDIA_DIR="$REMOTE_DIR/media"
# deploy.sh may run on one of the cluster servers (e.g. the PostgreSQL primary); it overwrites
# $REMOTE_DIR there, so prod_scripts itself must live somewhere else
case "$(cd "$HERE" && pwd -P)/" in
  "$REMOTE_DIR"/*) die "prod_scripts is inside $REMOTE_DIR, which deploy.sh replaces on every server - clone it elsewhere (e.g. /root/patronisetup)" 2 ;;
esac
GEN="$HERE/generated"
CONF_OUT="$GEN/config"
TLS_DIR="$GEN/tls"
NODES=(etcd-node-01 etcd-node-02 etcd-node-03 pg-node-01 pg-node-02 haproxy-node-01 haproxy-node-02)
declare -A IPVAR_OF=(
  [etcd-node-01]=ETCD_NODE_01_IP [etcd-node-02]=ETCD_NODE_02_IP [etcd-node-03]=ETCD_NODE_03_IP
  [pg-node-01]=PG_PRIMARY_IP [pg-node-02]=PG_SECONDARY_IP
  [haproxy-node-01]=HAPROXY_NODE_01_IP [haproxy-node-02]=HAPROXY_NODE_02_IP)
declare -A ROLES_OF=(
  [etcd-node-01]=etcd-node-01 [etcd-node-02]=etcd-node-02 [etcd-node-03]=etcd-node-03
  [pg-node-01]=postgres-primary [pg-node-02]=postgres-secondary
  [haproxy-node-01]="haproxy-node-01 keepalived-master" [haproxy-node-02]="haproxy-node-02 keepalived-backup")
declare -A IP_OF=() SUDO_OF=()

# ---------------------------------------------------------------- logging of this run
umask 077
RUN_DIR="$HERE/logs/deploy-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$RUN_DIR/steps"
exec > >(tee -a "$RUN_DIR/deploy.log") 2>&1
TEE_PID=$!
SUMMARY=()
PHASE="start"

write_summary() {   # EXIT_CODE
  local node
  {
    echo "PostgreSQL HA deployment - $(date '+%Y-%m-%d %H:%M:%S')"
    echo "Administration server : $(hostname)"
    echo "Configuration         : $CONFIG"
    echo "Result                : $([[ $1 == 0 ]] && echo SUCCESS || echo "FAILED (exit code $1, phase: $PHASE)")"
    echo
    echo "Servers:"
    for node in "${NODES[@]}"; do
      printf '  %-16s %-16s %s\n' "$node" "${IP_OF[$node]:-?}" "${ROLES_OF[$node]}"
    done
    echo
    echo "Steps:"
    if [[ ${#SUMMARY[@]} -gt 0 ]]; then printf '  %s\n' "${SUMMARY[@]}"; else echo "  (none executed)"; fi
    echo
    echo "Observed installed versions (not requested configuration versions):"
    if [[ -s "$RUN_DIR/installed-versions.txt" ]]; then
      cat "$RUN_DIR/installed-versions.txt"
    else
      echo "  Not collected: deployment/verification did not reach inventory."
    fi
    if [[ $1 == 0 && $VALIDATE_ONLY == 0 ]]; then
      echo
      echo "Application endpoints (through the VIP):"
      echo "  read/write : ${VIP:-?}:${HAPROXY_WRITE_PORT:-5000}"
      echo "  read-only  : ${VIP:-?}:${HAPROXY_READ_PORT:-5001}"
    fi
  } > "$RUN_DIR/summary.txt"
}

finish() {
  local rc=$?
  trap - ERR
  write_summary "$rc"
  write_final_report "$rc"
  if [[ $rc -eq 0 ]]; then
    log_ok "===== deploy.sh finished successfully - summary: $RUN_DIR/summary.txt"
  else
    log_error "===== deploy.sh FAILED (exit code $rc, phase: $PHASE) - logs: $RUN_DIR"
  fi
  log_info "Connectivity and data-flow report: $RUN_DIR/final-report.md"
  exec 1>&- 2>&-
  wait "$TEE_PID" 2>/dev/null
  exit "$rc"
}
trap finish EXIT
trap 'log_error "Command failed at line $LINENO: $BASH_COMMAND"' ERR

# ---------------------------------------------------------------- 1. configuration
load_config() {
  PHASE="configuration"
  log_step "Configuration"
  [[ -f "$CONFIG" ]] || die "Configuration file $CONFIG not found. Create it with: bash $HERE/configure.sh" 2
  local mode v
  mode="$(stat -c %a "$CONFIG")"
  [[ "$mode" == 600 || "$mode" == 400 ]] || die "$CONFIG contains passwords and must have mode 600 (found $mode): chmod 600 $CONFIG" 2
  # shellcheck source=/dev/null
  source "$CONFIG"
  : "${SSH_USER:=root}" "${SSH_PASSWORD:=}" "${SSH_PORT:=22}" "${SSH_IDENTITY:=$HOME/.ssh/id_ed25519}"
  : "${SSH_CLEAR_PASSWORD:=yes}" "${PG_SOURCE:=}" "${PATRONI_SOURCE:=}" "${ETCD_SOURCE:=}"
  : "${HAPROXY_SOURCE:=}" "${KEEPALIVED_SOURCE:=}" "${TLS_SOURCE_DIR:=}" "${PG_INSTALL_PREFIX:=}"
  : "${PG_SSL_ENABLED:=no}" "${ETCD_TLS_ENABLED:=no}" "${ETCD_VERSION:=3.6.16}" "${PG_VERSION:=18}" "${PATRONI_VERSION:=4.1.5}"
  : "${PG_BIN_DIR:=/usr/edb/as18/bin}" "${PG_DATA_DIR:=/pg/data}" "${PG_WAL_DIR:=/pg/log/activelogs}"
  pg_validate_edition_config
  : "${YUM_ONLY:=yes}"
  is_yes_no "$YUM_ONLY" || die 'YUM_ONLY must be yes or no' 2
  : "${PG_INSTALLED_BOTH:=no}" "${PG_REPLICATION_CONFIGURED:=no}"
  is_yes_no "$PG_INSTALLED_BOTH" && is_yes_no "$PG_REPLICATION_CONFIGURED" || die 'Existing PostgreSQL answers must be yes or no' 2
  [[ "$PG_REPLICATION_CONFIGURED" != yes ]] || PG_INSTALLED_BOTH=yes
  : "${PG_STANDALONE_SERVICE:=}"
  if (( ADOPT_EXISTING )); then
    [[ "$PG_REPLICATION_CONFIGURED" == yes && "$PG_STANDALONE_SERVICE" =~ ^[A-Za-z0-9][A-Za-z0-9_.@-]*\.service$ && "$PG_STANDALONE_SERVICE" != *patroni* ]] \
      || die 'Adoption requires existing replication and an explicit non-Patroni PG_STANDALONE_SERVICE (.service)' 2
  fi
  if [[ "$PG_INSTALLED_BOTH" == yes ]]; then
    [[ -z "$PG_SOURCE" ]] || die 'Existing PostgreSQL selected: clear PG_SOURCE with configure.sh; no installation source is used' 2
  fi
  for v in "${IPVAR_OF[@]}" VIP; do
    is_ipv4 "${!v:-}" || die "$v is missing or invalid in $CONFIG - run configure.sh" 2
  done
  # Saved paths win; defaults are only used when missing. Never migrate existing data.
  local problem
  problem="$(pg_bin_dir_problem "$PG_BIN_DIR" "$PG_SOURCE" "$PG_VERSION")" || die "PG_BIN_DIR: $problem - set it with configure.sh" 2
  problem="$(pg_dir_problem PG_DATA_DIR "$PG_DATA_DIR" "$PG_BIN_DIR")" || die "PG_DATA_DIR: $problem - set it with configure.sh" 2
  problem="$(pg_dir_problem PG_WAL_DIR "$PG_WAL_DIR" "$PG_BIN_DIR" PG_DATA_DIR "$PG_DATA_DIR")" || die "PG_WAL_DIR: $problem - set it with configure.sh" 2
  [[ -z "$PG_INSTALL_PREFIX" || "$PG_INSTALL_PREFIX" == "${PG_BIN_DIR%/bin}" ]] \
    || die "PG_INSTALL_PREFIX=$PG_INSTALL_PREFIX does not match PG_BIN_DIR=$PG_BIN_DIR - remove PG_INSTALL_PREFIX from $CONFIG (it is derived from PG_BIN_DIR)" 2
  PG_INSTALL_PREFIX="${PG_BIN_DIR%/bin}"
  for v in PG_SUPERUSER_PASSWORD PG_REPLICATION_PASSWORD PATRONI_RESTAPI_PASSWORD KEEPALIVED_AUTH_PASS ETCD_CLUSTER_TOKEN; do
    [[ -n "${!v:-}" ]] || die "$v is empty in $CONFIG - run configure.sh (it generates missing passwords)" 2
  done
  [[ "$SSH_USER" =~ ^[A-Za-z_][A-Za-z0-9._@-]{0,63}$ ]] || die "Invalid SSH_USER: $SSH_USER" 2
  is_port "$SSH_PORT" || die "Invalid SSH_PORT: $SSH_PORT" 2
  for node in "${NODES[@]}"; do IP_OF[$node]="${!IPVAR_OF[$node]}"; done
  log_ok "Loaded $CONFIG"

  local tools=(ssh ssh-keygen tar openssl awk sed grep sha256sum) missing=() t
  for t in "${tools[@]}"; do command -v "$t" >/dev/null 2>&1 || missing+=("$t"); done
  [[ ${#missing[@]} -eq 0 ]] || die "Missing tools on this administration server: ${missing[*]} (dnf install openssh-clients openssl tar)" 2
}

# NAME|KIND|COMPONENT|LABEL|DOWNLOAD_FROM
SOURCES=(
  "PG_SOURCE|pg|postgresql|PostgreSQL|PGDG repository (download.postgresql.org)"
  "PATRONI_SOURCE|wheels|patroni|Patroni|PyPI (pypi.org)"
  "ETCD_SOURCE|etcd|etcd|etcd|GitHub releases (github.com/etcd-io/etcd)"
  "HAPROXY_SOURCE|rpm|haproxy|HAProxy|dnf repositories of the servers"
  "KEEPALIVED_SOURCE|rpm|keepalived|Keepalived|dnf repositories of the servers"
)

# Every configured path is checked again here (it may have been moved, deleted or replaced since
# configure.sh ran) - before any server is contacted.
check_sources() {
  log_step "Software sources"
  local entry name kind comp label from arg problem bad=0
  for entry in "${SOURCES[@]}"; do
    IFS='|' read -r name kind comp label from <<< "$entry"
    case "$name" in
      PG_SOURCE) arg="$PG_VERSION"; label="PostgreSQL $PG_VERSION" ;;
      PATRONI_SOURCE) arg="$PATRONI_VERSION"; label="Patroni $PATRONI_VERSION" ;;
      ETCD_SOURCE) arg="$ETCD_VERSION"; label="etcd $ETCD_VERSION" ;;
      *) arg="$comp" ;;
    esac
    if [[ "$name" == PG_SOURCE && "$PG_INSTALLED_BOTH" == yes ]]; then
      log_info 'PostgreSQL: reuse existing binaries on BOTH servers; download disabled'
      continue
    fi
    if [[ -n "${!name}" ]]; then
      problem="$(source_problem "$kind" "${!name}" "$arg")" || true
      if [[ -n "$problem" ]]; then log_error "$name: $problem"; bad=1; continue; fi
      log_ok "$(printf '%-16s local copy  : %s (content verified)' "$label" "${!name}")"
    else
      if [[ "$YUM_ONLY" == yes || ( "$name" == PG_SOURCE && "$PG_EDITION" == edb ) || ( "$name" == PATRONI_SOURCE && "$PATRONI_RPM_PACKAGE" == edb-patroni ) ]]; then
        from='approved YUM/DNF repositories (no upstream fallback)'
      fi
      log_info "$(printf '%-16s download    : %s' "$label" "$from")"
    fi
  done
  if [[ -n "$TLS_SOURCE_DIR" ]]; then
    problem="$(source_problem tls "$TLS_SOURCE_DIR" "$(tls_required_files "$PG_SSL_ENABLED" "$ETCD_TLS_ENABLED")")" || true
    if [[ -n "$problem" ]]; then log_error "TLS_SOURCE_DIR: $problem"; bad=1; fi
  fi
  (( bad == 0 )) || die "Correct the software source(s) above with configure.sh - nothing was changed on any server" 2
}

remote_media() { printf '%s/%s/%s' "$MEDIA_DIR" "$1" "$(basename "$2")"; }   # COMPONENT LOCAL_PATH

generate_role_configs() {
  PHASE="configuration"
  log_step "Generating the configuration file of every server role"
  local overrides=() pg_path="" wheel_path="" etcd_path=""
  [[ -n "$PG_SOURCE" ]] && pg_path="$(remote_media postgresql "$PG_SOURCE")"
  [[ -n "$PATRONI_SOURCE" ]] && wheel_path="$(remote_media patroni "$PATRONI_SOURCE")"
  [[ -n "$ETCD_SOURCE" ]] && etcd_path="$(remote_media etcd "$ETCD_SOURCE")"
  overrides=("PG_SOURCE_PATH=$pg_path" "PATRONI_WHEEL_DIR=$wheel_path" "ETCD_SOURCE_PATH=$etcd_path"
    "PG_INSTALL_PREFIX=$PG_INSTALL_PREFIX" "PG_BIN_DIR=$PG_BIN_DIR" "PG_DATA_DIR=$PG_DATA_DIR" "PG_WAL_DIR=$PG_WAL_DIR"
    "PG_EDITION=$PG_EDITION" "PG_EXACT_VERSION=$PG_EXACT_VERSION" "PATRONI_RPM_PACKAGE=$PATRONI_RPM_PACKAGE")
  mkdir -p "$CONF_OUT"
  chmod 700 "$GEN" "$CONF_OUT"
  if ! bash "$PROD/configuration/collect-infrastructure-config.sh" --non-interactive --env-file "$CONFIG" \
       --output-dir "$CONF_OUT" "${overrides[@]}" > "$RUN_DIR/collect-config.log" 2>&1; then
    grep -E '\[(ERROR|WARN)' "$RUN_DIR/collect-config.log" || cat "$RUN_DIR/collect-config.log"
    die "Configuration is not valid - correct it with configure.sh" 2
  fi
  grep -E '\[WARN' "$RUN_DIR/collect-config.log" || true
  # Final values for all roles (ports, certificate paths, PG_BIN_DIR, ...).
  # shellcheck source=/dev/null
  source "$CONF_OUT/cluster.env"
  log_ok "Role configuration files written to $CONF_OUT"
  prepare_tls
}

# ---------------------------------------------------------------- TLS certificates
TLS_FROM=""

issue_cert() {   # NAME COMMON_NAME SUBJECT_ALT_NAMES EXTENDED_KEY_USAGE
  [[ -f "$TLS_DIR/$1.crt" && -f "$TLS_DIR/$1.key" ]] && return 0
  openssl req -new -newkey rsa:3072 -nodes -keyout "$TLS_DIR/$1.key" -subj "/CN=$2" -out "$TLS_DIR/$1.csr" 2>/dev/null
  printf 'subjectAltName=%s\nextendedKeyUsage=%s\nkeyUsage=critical,digitalSignature,keyEncipherment\nbasicConstraints=CA:FALSE\n' \
    "$3" "$4" > "$TLS_DIR/$1.ext"
  openssl x509 -req -in "$TLS_DIR/$1.csr" -CA "$TLS_DIR/ca.crt" -CAkey "$TLS_DIR/ca.key" -CAcreateserial -days 825 \
    -sha256 -extfile "$TLS_DIR/$1.ext" -out "$TLS_DIR/$1.crt" 2>/dev/null
  rm -f "$TLS_DIR/$1.csr" "$TLS_DIR/$1.ext"
  log_ok "Issued certificate $1.crt (CN=$2)"
}

prepare_tls() {
  local needed problem
  needed="$(tls_required_files "$PG_SSL_ENABLED" "$ETCD_TLS_ENABLED")"
  [[ -n "$needed" ]] || { log_info "TLS disabled for PostgreSQL and etcd - no certificates needed"; return 0; }
  if [[ -n "$TLS_SOURCE_DIR" ]]; then
    problem="$(source_problem tls "$TLS_SOURCE_DIR" "$needed")" || true
    [[ -z "$problem" ]] || die "TLS_SOURCE_DIR: $problem" 2
    TLS_FROM="$TLS_SOURCE_DIR"
    log_ok "Using the certificates in $TLS_SOURCE_DIR"
    return 0
  fi
  TLS_FROM="$TLS_DIR"
  mkdir -p "$TLS_DIR"
  chmod 700 "$TLS_DIR"
  if [[ ! -f "$TLS_DIR/ca.crt" ]]; then
    log_warn "TLS_SOURCE_DIR is empty: creating an internal certificate authority in $TLS_DIR"
    openssl req -x509 -new -newkey rsa:3072 -nodes -days 3650 -sha256 -subj "/CN=pgha-$CLUSTER_NAME-ca" \
      -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
      -keyout "$TLS_DIR/ca.key" -out "$TLS_DIR/ca.crt" 2>/dev/null
  else
    log_info "Reusing the internal certificate authority in $TLS_DIR (delete the directory to recreate it)"
  fi
  issue_cert server "$PG_PRIMARY_HOSTNAME" \
    "DNS:$PG_PRIMARY_HOSTNAME,DNS:$PG_SECONDARY_HOSTNAME,DNS:localhost,IP:$PG_PRIMARY_IP,IP:$PG_SECONDARY_IP,IP:$VIP,IP:127.0.0.1" serverAuth
  issue_cert etcd etcd \
    "DNS:etcd-node-01,DNS:etcd-node-02,DNS:etcd-node-03,DNS:localhost,IP:$ETCD_NODE_01_IP,IP:$ETCD_NODE_02_IP,IP:$ETCD_NODE_03_IP,IP:127.0.0.1" serverAuth,clientAuth
  issue_cert etcd-client patroni \
    "DNS:$PG_PRIMARY_HOSTNAME,DNS:$PG_SECONDARY_HOSTNAME,IP:$PG_PRIMARY_IP,IP:$PG_SECONDARY_IP" clientAuth
  openssl verify -CAfile "$TLS_DIR/ca.crt" "$TLS_DIR/server.crt" "$TLS_DIR/etcd.crt" "$TLS_DIR/etcd-client.crt" >/dev/null \
    || die "Generated certificates do not verify against the internal CA" 1
  log_ok "Internal CA and certificates ready in $TLS_DIR"
}

# ---------------------------------------------------------------- 2. SSH
SSH_OPTS=()
build_ssh_opts() {
  SSH_OPTS=(-p "$SSH_PORT" -i "$SSH_IDENTITY" -o IdentitiesOnly=yes -o BatchMode=yes
    -o PreferredAuthentications=publickey -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no
    -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=15
    -o ServerAliveCountMax=8 -o LogLevel=ERROR)
}

key_login_ok() { [[ -f "$SSH_IDENTITY" ]] && ssh "${SSH_OPTS[@]}" "$SSH_USER@$1" true < /dev/null > /dev/null 2>&1; }

# rexec NODE COMMAND : runs COMMAND with bash as root on NODE (sudo -n for a non-root SSH user).
# stdin is forwarded to the remote command.
rexec() { ssh "${SSH_OPTS[@]}" "$SSH_USER@${IP_OF[$1]}" "${SUDO_OF[$1]:-} bash -c $(printf '%q' "$2")"; }

ssh_fail() {
  log_error "$1"
  log_error "SSH access is not set up. Set up SSH from this server ($(hostname)) to all seven servers as '$SSH_USER'"
  log_error "(key-based login; e.g. bash $PROD/configuration/setup-passwordless-ssh.sh), then re-run: bash $HERE/deploy.sh"
  exit 4
}

setup_ssh() {
  PHASE="ssh"
  log_step "SSH connectivity ($SSH_USER, port $SSH_PORT, key $SSH_IDENTITY)"
  build_ssh_opts
  local node unreachable=() need_key=() failed=() access
  for node in "${NODES[@]}"; do
    if tcp_check "${IP_OF[$node]}" "$SSH_PORT" 5; then
      log_ok "[$node] ${IP_OF[$node]}:$SSH_PORT reachable"
    else
      log_error "[$node] ${IP_OF[$node]}:$SSH_PORT NOT reachable"
      unreachable+=("$node")
    fi
  done
  [[ ${#unreachable[@]} -eq 0 ]] || ssh_fail "SSH port $SSH_PORT is not reachable on: ${unreachable[*]} (server down, sshd stopped, firewall or routing)"

  for node in "${NODES[@]}"; do key_login_ok "${IP_OF[$node]}" || need_key+=("$node"); done
  if [[ ${#need_key[@]} -gt 0 ]]; then
    log_info "Key login does not work yet on: ${need_key[*]}"
    [[ -n "$SSH_PASSWORD" ]] || ssh_fail "No SSH_PASSWORD configured to install the SSH key on: ${need_key[*]} (set it with configure.sh)"
    log_info "Installing the SSH key with the configured password (server-scripts/configuration/setup-passwordless-ssh.sh)"
    PGHA_SSH_PASSWORD="$SSH_PASSWORD" bash "$PROD/configuration/setup-passwordless-ssh.sh" --non-interactive \
      --env-file "$CONFIG" --user "$SSH_USER" --ssh-port "$SSH_PORT" --identity "$SSH_IDENTITY" < /dev/null \
      || ssh_fail "The SSH key could not be installed automatically (wrong password, password login disabled or host key mismatch - see above)"
    for node in "${NODES[@]}"; do key_login_ok "${IP_OF[$node]}" || failed+=("$node"); done
    [[ ${#failed[@]} -eq 0 ]] || ssh_fail "Key login still does not work on: ${failed[*]}"
  fi
  log_ok "Key-based SSH login works on all seven servers"

  for node in "${NODES[@]}"; do
    access="$(ssh "${SSH_OPTS[@]}" "$SSH_USER@${IP_OF[$node]}" \
      'if [ "$(id -u)" = 0 ]; then echo root; elif sudo -n true 2>/dev/null; then echo sudo; else echo none; fi' < /dev/null 2>/dev/null)" || access=none
    case "$access" in
      root) SUDO_OF[$node]="" ;;
      sudo) SUDO_OF[$node]="sudo -n" ;;
      *) failed+=("$node") ;;
    esac
  done
  [[ ${#failed[@]} -eq 0 ]] || ssh_fail "'$SSH_USER' has no root access (root login or passwordless sudo) on: ${failed[*]}"
  log_ok "Root access: $([[ "$SSH_USER" == root ]] && echo 'root login' || echo "passwordless sudo for $SSH_USER")"

  if [[ "$SSH_CLEAR_PASSWORD" == yes && -n "$SSH_PASSWORD" ]]; then
    local tmp
    tmp="$(mktemp "$CONFIG.XXXXXX")"
    sed "s/^SSH_PASSWORD=.*/SSH_PASSWORD=''/" "$CONFIG" > "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$CONFIG"
    SSH_PASSWORD=""
    log_ok "SSH key login works everywhere - SSH_PASSWORD removed from $CONFIG (SSH_CLEAR_PASSWORD=yes)"
  fi
}

# ---------------------------------------------------------------- 3. pre-flight
q() { printf '%q' "$1"; }

url_check() {   # URL HOW_TO_AVOID -> remote snippet
  printf 'if curl -fsSL --max-time 30 -o /dev/null %s; then ok "internet: %s"; else fail "cannot download %s - %s"; fi\n' \
    "$(q "$1")" "$1" "$1" "$2"
}

# Pre-flight part for the PostgreSQL servers: the configured binary and data directories.
# Nothing is changed - existing software/data that would be refused later is reported now.
pg_paths_preflight() {
  local existing=no
  [[ "$PG_EDITION" == community && -z "$PG_SOURCE" && "$PG_BIN_DIR" != "/usr/pgsql-$PG_VERSION/bin" ]] && existing=yes
  [[ "$PG_INSTALLED_BOTH" != yes ]] || existing=yes
  printf 'bin=%s; data=%s; wal=%s; major=%s; existing=%s; pyml=%s\n' \
    "$(q "$PG_BIN_DIR")" "$(q "$PG_DATA_DIR")" "$(q "$PG_WAL_DIR")" "$(q "$PG_VERSION")" "$existing" \
    "$(q "${PATRONI_CONF_DIR:-/etc/patroni}/patroni.yml")"
  printf 'server=%s; exact=%s\n' "$(q "$(pg_server_binary)")" "$(q "$PG_EXACT_VERSION")"
  cat <<'EOF'
if [ -f "$pyml" ]; then
  hb="$(sed -n "s/^  bin_dir: '\(.*\)'\$/\1/p" "$pyml" | head -n 1)"
  hd="$(sed -n "s/^  data_dir: '\(.*\)'\$/\1/p" "$pyml" | head -n 1)"
  hw="$(sed -n "s/^  - waldir: '\(.*\)'\$/\1/p" "$pyml" | head -n 1)"
  if [ "${hb:-$bin}" != "$bin" ] || [ "${hd:-$data}" != "$data" ] || [ "${hw:-$wal}" != "$wal" ]; then
    fail "this server is already deployed with PG_BIN_DIR=$hb PG_DATA_DIR=$hd PG_WAL_DIR=$hw ($pyml) - the PostgreSQL directories of a deployed cluster cannot be changed by re-deploying; set these values again with configure.sh"
  fi
fi
if [ -x "$server" ]; then
  v="$("$server" --version 2>/dev/null | awk '{print $3}')"
  if [ "${v%%.*}" = "$major" ] && { [ -z "$exact" ] || [ "$v" = "$exact" ]; }; then ok "PostgreSQL $v is already installed in $bin (PG_BIN_DIR) - it is used as is"
  else fail "$server is PostgreSQL ${v:-unknown}, expected major $major exact ${exact:-unspecified} - an existing installation is never replaced"; fi
elif [ "$existing" = yes ]; then
  fail "Required existing PostgreSQL executable $server is missing; no installation is permitted for this configuration"
elif [ -e "$bin" ] && [ ! -d "$bin" ]; then
  fail "$bin (PG_BIN_DIR) exists but is not a directory"
else
  ok "PG_BIN_DIR $bin: PostgreSQL $major will be installed there"
fi
if [ -f "$data/PG_VERSION" ]; then
  dv="$(cat "$data/PG_VERSION")"
  if [ "$dv" = "$major" ]; then echo "INFO|PG_DATA_DIR $data already contains a PostgreSQL $dv database - it is kept, never re-initialised"
  else fail "PG_DATA_DIR $data contains a PostgreSQL $dv database, but PG_VERSION=$major"; fi
elif [ -e "$data" ] && [ ! -d "$data" ]; then
  fail "PG_DATA_DIR $data exists but is not a directory"
elif [ -d "$data" ] && [ -n "$(ls -A "$data" 2>/dev/null)" ]; then
  fail "PG_DATA_DIR $data is not empty and is not a PostgreSQL data directory - use an empty or new directory (files are never deleted)"
elif [ -d "$wal" ] && [ -n "$(ls -A "$wal" 2>/dev/null)" ]; then
  fail "PG_WAL_DIR $wal is not empty, but PG_DATA_DIR $data has no database - use an empty WAL directory"
else
  ok "PG_DATA_DIR $data and PG_WAL_DIR $wal are empty or will be created"
fi
p="$data"; while [ ! -d "$p" ]; do p="$(dirname "$p")"; done
echo "INFO|free space for PG_DATA_DIR: $(df -Ph "$p" | awk 'NR == 2 {print $4 " on " $6}')"
EOF
}

preflight_script() {   # NODE -> remote bash script printing OK|..., FAIL|..., INFO|... lines
  local node="$1" p arch
  cat <<'EOF'
ok() { echo "OK|$*"; }
fail() { echo "FAIL|$*"; }
. /etc/os-release 2>/dev/null || true
case " ${ID:-} ${ID_LIKE:-} " in
  *" rhel "*|*" centos "*|*" fedora "*) ok "OS: ${PRETTY_NAME:-unknown}" ;;
  *) fail "unsupported OS ${PRETTY_NAME:-unknown} (RHEL/Rocky/Alma/Oracle Linux 8-10 required)" ;;
esac
case "${VERSION_ID%%.*}" in 8|9|10) ;; *) fail "unsupported OS version ${VERSION_ID:-unknown}" ;; esac
if [ -d /run/systemd/system ]; then ok "systemd running"; else fail "systemd is not running (PID 1)"; fi
command -v dnf >/dev/null 2>&1 || fail "dnf not found"
command -v tar >/dev/null 2>&1 || dnf -y -q install tar >/dev/null 2>&1 || true
if command -v tar >/dev/null 2>&1; then ok "tar available"; else fail "tar is missing and could not be installed"; fi
command -v curl >/dev/null 2>&1 || dnf -y -q install curl >/dev/null 2>&1 || true
command -v curl >/dev/null 2>&1 || fail "curl is missing and could not be installed"
echo "INFO|hostname $(hostname), $(uname -m), $(nproc) CPU, $(free -m 2>/dev/null | awk '/^Mem:/{print $2" MB RAM"}')"
EOF
  case "$node" in
    etcd-*)
      if [[ -n "$ETCD_SOURCE" ]]; then
        arch=x86_64; [[ "$ETCD_SOURCE" == *arm64.tar.gz ]] && arch=aarch64
        printf 'if [ "$(uname -m)" = %s ]; then ok "CPU architecture matches %s"; else fail "CPU is $(uname -m) but ETCD_SOURCE is for %s"; fi\n' \
          "$arch" "$(basename "$ETCD_SOURCE")" "$arch"
      elif [[ "$YUM_ONLY" == yes ]]; then
        printf 'if [ -x %s/etcd ] || dnf -q list etcd-%s >/dev/null 2>&1; then ok "etcd repository/binary available"; else fail "approved YUM/DNF repositories lack etcd-%s"; fi\n' \
          "$(q "${ETCD_BIN_DIR:-/usr/local/bin}")" "$ETCD_VERSION" "$ETCD_VERSION"
      else
        url_check "https://github.com/etcd-io/etcd/releases/download/v$ETCD_VERSION/SHA256SUMS" "set ETCD_SOURCE in pgha.conf or allow internet access"
      fi ;;
    pg-*)
      if [[ "$YUM_ONLY" == yes || "$PG_EDITION" == edb ]]; then
        if [[ -z "$PG_SOURCE" ]]; then
          local pg_package="postgresql${PG_VERSION}-server"
          [[ "$PG_EDITION" != edb ]] || pg_package="edb-as${PG_VERSION}-server"
          [[ -z "$PG_EXACT_VERSION" ]] || pg_package+="-$PG_EXACT_VERSION"
          printf 'if [ -x %s ]; then ok "Existing PostgreSQL binary found"; elif dnf -q list --available %s >/dev/null 2>&1; then ok "Repository package %s located (installation safety checks still required)"; else fail "approved YUM/DNF repositories lack %s; configure the approved vendor repository"; fi\n' "$(q "$(pg_server_binary)")" "$(q "$pg_package")" "$pg_package" "$pg_package"
        fi
        if [[ -z "$PATRONI_SOURCE" ]]; then
          local patroni_packages="$PATRONI_RPM_PACKAGE-$PATRONI_VERSION"
          [[ "$PATRONI_RPM_PACKAGE" != patroni ]] || patroni_packages+=' python3-etcd python3-psycopg2'
          printf 'if [ ! -x %s/bin/patroni ]; then for pkg in %s; do if dnf -q list "$pkg" >/dev/null 2>&1; then ok "repository package $pkg available"; else fail "approved YUM/DNF repositories lack $pkg"; fi; done; fi\n' "$(q "${PATRONI_INSTALL_DIR:-/opt/patroni}")" "$patroni_packages"
        fi
      else
        [[ -n "$PG_SOURCE" || "$PG_BIN_DIR" != "/usr/pgsql-$PG_VERSION/bin" ]] \
          || url_check "https://download.postgresql.org/pub/repos/yum/reporpms/" "set PG_SOURCE in pgha.conf or allow internet access"
        if [[ "$PATRONI_RPM_PACKAGE" == edb-patroni ]]; then
          printf 'dnf -q list edb-patroni-%s >/dev/null 2>&1 || fail "approved repositories lack requested edb-patroni"\n' "$(q "$PATRONI_VERSION")"
        else
          [[ -n "$PATRONI_SOURCE" ]] || url_check "https://pypi.org/simple/patroni/" "set PATRONI_SOURCE in pgha.conf or allow internet access"
        fi
      fi
      pg_paths_preflight
      if [[ "$PG_EDITION" == edb ]]; then
        # Reuse the read-only RPM plan/guards so preflight and installation cannot
        # disagree about package identities or the vendor executable.
        printf 'PG_EDITION=edb; PG_VERSION=%s; PG_EXACT_VERSION=%s; PG_BIN_DIR=%s; OS_MAJOR="${VERSION_ID%%%%.*}"; ARCH="$(uname -m)"\n' \
          "$(q "$PG_VERSION")" "$(q "$PG_EXACT_VERSION")" "$(q "$PG_BIN_DIR")"
        if (( ADOPT_EXISTING )); then printf 'adopt_unit=%s\n' "$(q "$PG_STANDALONE_SERVICE")"; fi
        declare -f pg_server_binary pg_package_service pg_guard_package_service pg_guard_fresh_install \
          pg_edb_repository_plan pg_verify_edb_rpms patroni_guard_vendor_units
        cat <<'EOF'
if (
  die() { fail "$1"; exit "${2:-1}"; }
  if [ "${adopt_unit:-}" != "$(pg_package_service)" ]; then pg_guard_package_service; fi
  patroni_guard_vendor_units
  if [ -x "$(pg_server_binary)" ]; then pg_verify_edb_rpms
  else pg_guard_fresh_install; pg_edb_repository_plan; fi
); then ok 'EDB RPM and service safety checks passed'
else fail 'EDB RPM/service preflight failed; no automatic replacement is permitted'; fi
EOF
      fi ;;
    haproxy-*)
      printf 'if ip -o -4 addr show dev %s 2>/dev/null | awk "{print \\$4}" | cut -d/ -f1 | grep -qxF %s; then ok "%s is configured on %s"; else fail "%s is not configured on interface %s (VIP_INTERFACE)"; fi\n' \
        "$(q "$VIP_INTERFACE")" "$(q "${IP_OF[$node]}")" "${IP_OF[$node]}" "$VIP_INTERFACE" "${IP_OF[$node]}" "$VIP_INTERFACE"
      for p in $([[ -z "$HAPROXY_SOURCE" ]] && echo haproxy socat) $([[ -z "$KEEPALIVED_SOURCE" ]] && echo keepalived); do
        printf 'if rpm -q %s >/dev/null 2>&1 || timeout 300 dnf -q list %s >/dev/null 2>&1; then ok "dnf: %s available"; else fail "dnf cannot find %s - configure the repositories or set its *_SOURCE in pgha.conf"; fi\n' \
          "$p" "$p" "$p" "$p"
      done ;;
  esac
}

preflight() {
  PHASE="pre-flight"
  log_step "Pre-flight checks on the servers"
  local node out line problems=()
  for node in "${NODES[@]}"; do
    if ! out="$(rexec "$node" "$(preflight_script "$node")" < /dev/null 2>&1)"; then
      problems+=("$node: pre-flight could not run: ${out##*$'\n'}")
      continue
    fi
    while IFS= read -r line; do
      case "$line" in
        OK\|*) log_ok "[$node] ${line#OK|}" ;;
        INFO\|*) log_info "[$node] ${line#INFO|}" ;;
        FAIL\|*) log_error "[$node] ${line#FAIL|}"; problems+=("$node: ${line#FAIL|}") ;;
      esac
    done <<< "$out"
  done
  if [[ ${#problems[@]} -gt 0 ]]; then
    printf '  %s\n' "${problems[@]}"
    die "${#problems[@]} pre-flight problem(s) - correct them and re-run deploy.sh (nothing was installed)" 1
  fi
  log_ok "Pre-flight checks passed on all seven servers"
  if [[ "$PG_REPLICATION_CONFIGURED" == yes ]]; then verify_existing_replication; fi
}

# Validate actual topology, not a yes/no answer. Roles can legitimately have switched.
verify_existing_replication() {
  local node peer out marker sysid role version reference='' primary_count=0 standby_count=0 inspection_unit=''
  if (( ADOPT_EXISTING && ! ADOPTION_COMPLETE )); then inspection_unit="$PG_STANDALONE_SERVICE"; fi
  for node in pg-node-01 pg-node-02; do
    peer="$PG_SECONDARY_IP"; [[ "$node" != pg-node-02 ]] || peer="$PG_PRIMARY_IP"
    if (( ADOPT_EXISTING && ! ADOPTION_COMPLETE )); then
      rexec "$node" "systemctl is-active --quiet $(q "$PG_STANDALONE_SERVICE") && ! systemctl is-active --quiet patroni && test ! -e $(q "$PATRONI_CONF_DIR/patroni.yml")" < /dev/null \
        || die "[$node] Adoption requires the declared standalone service active and no existing Patroni configuration; partial migrations need manual inspection" 3
    else
      rexec "$node" 'systemctl is-active --quiet patroni' < /dev/null \
        || die "[$node] Existing replication is standalone. Set PG_STANDALONE_SERVICE and use --adopt-existing during an approved maintenance window; no PostgreSQL changes made" 3
    fi
    out="$(rexec "$node" "bash -s -- $(q "$PG_BIN_DIR") $(q "$PG_DATA_DIR") $(q "$PG_WAL_DIR") $(q "$PG_OS_USER") $(q "$PG_PORT") $(q "$peer") $(q "$PG_VERSION") $(q /run/postgresql) $(q "$inspection_unit")" \
      < "$PROD/operations/inspect-existing-postgres.sh")" || die "[$node] Existing replication could not be verified; no PostgreSQL changes made" 3
    [[ "$out" == STATE\|* && "$out" != *$'\n'* ]] || die "[$node] Invalid inspection response" 3
    IFS='|' read -r marker sysid role version <<< "$out"
    [[ "$marker" == STATE ]] || die 'Invalid runtime inspection marker' 3
    [[ -z "$reference" || "$reference" == "$sysid" ]] || die 'PostgreSQL system identifiers differ; refusing deployment' 3
    reference="$sysid"
    if (( ADOPT_EXISTING )); then
      [[ "$node:$role" == pg-node-01:primary || "$node:$role" == pg-node-02:standby ]] || die 'Adoption requires the configured initial primary/standby to match actual roles' 3
    fi
    case "$role" in primary) primary_count=$((primary_count + 1)) ;; standby) standby_count=$((standby_count + 1)) ;; *) die 'Invalid runtime role' 3 ;; esac
    log_ok "[$node] Existing $role, system identifier $sysid, version_num $version: streaming verified"
  done
  [[ "$primary_count" == 1 && "$standby_count" == 1 ]] || die 'Expected exactly one primary and one streaming standby' 3
  EXISTING_SYSTEM_ID="$reference"
}

# ---------------------------------------------------------------- 4. distribution and execution
adopt_existing_pair() {
  local node checkpoint command
  # Both checks must pass before installing Patroni or stopping either database.
  verify_existing_replication
  for node in pg-node-01 pg-node-02; do
    command="bash $REMOTE_DIR/operations/adopt-postgres.sh --yes --authorize-adoption check $(q "$EXISTING_SYSTEM_ID") $(q "$PG_STANDALONE_SERVICE")"
    run_step "$node" 'adoption: check standalone ownership, credentials and empty DCS' "$command"
  done
  for node in pg-node-01 pg-node-02; do
    run_step "$node" 'adoption: install Patroni and preserve original configuration' \
      "bash $REMOTE_DIR/operations/adopt-postgres.sh --yes --authorize-adoption prepare $(q "$EXISTING_SYSTEM_ID") $(q "$PG_STANDALONE_SERVICE")"
  done
  run_step pg-node-01 'adoption: stop standalone primary (applications must be fenced)' \
    "bash $REMOTE_DIR/operations/adopt-postgres.sh --yes --authorize-adoption stop $(q "$EXISTING_SYSTEM_ID") $(q "$PG_STANDALONE_SERVICE")"
  checkpoint="$(rexec pg-node-01 "LC_ALL=C $(q "$PG_BIN_DIR/pg_controldata") $(q "$PG_DATA_DIR")" < /dev/null | awk -F: '/Latest checkpoint location/ {gsub(/ /, "", $2); print $2}')"
  [[ "$checkpoint" =~ ^[0-9A-F]+/[0-9A-F]+$ ]] || die 'Could not read primary shutdown checkpoint; keep applications fenced' 3
  run_step pg-node-02 'adoption: replay shutdown checkpoint and stop standalone standby' \
    "bash $REMOTE_DIR/operations/adopt-postgres.sh --yes --authorize-adoption stop $(q "$EXISTING_SYSTEM_ID") $(q "$PG_STANDALONE_SERVICE")" "$checkpoint"
  for node in pg-node-01 pg-node-02; do
    run_step "$node" 'adoption: start Patroni against existing database only' \
      "bash $REMOTE_DIR/operations/adopt-postgres.sh --yes --authorize-adoption start $(q "$EXISTING_SYSTEM_ID") $(q "$PG_STANDALONE_SERVICE")"
  done
  ADOPTION_COMPLETE=1
  verify_existing_replication
  for node in pg-node-01 pg-node-02; do
    run_step "$node" 'adoption: validate preserved member and enable failover participation' \
      "bash $REMOTE_DIR/operations/adopt-postgres.sh --yes --authorize-adoption finish $(q "$EXISTING_SYSTEM_ID") $(q "$PG_STANDALONE_SERVICE")"
  done
  SUMMARY+=('ADOPTED existing standalone pair: original system identifier, data/WAL directories and credentials preserved; no initdb or clone')
}

STEP_NO=0
# run_step NODE TITLE REMOTE_COMMAND [STDIN_TEXT]
run_step() {
  local node="$1" title="$2" cmd="$3" input="${4:-}" log start rc
  STEP_NO=$((STEP_NO + 1))
  log="$RUN_DIR/steps/$(printf '%02d' "$STEP_NO")-$node-$(printf '%s' "$title" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-60).log"
  LAST_STEP_LOG="$log"
  log_step "Step $STEP_NO: [$node ${IP_OF[$node]}] $title"
  start=$SECONDS
  if rexec "$node" "$cmd" < <(printf '%s\n' "$input") 2>&1 | tee "$log"; then rc=0; else rc=${PIPESTATUS[0]}; fi
  SUMMARY+=("$(printf '%-4s %3d  %-16s %-58s %5ss' "$([[ $rc == 0 ]] && echo OK || echo FAIL)" "$STEP_NO" "$node" "$title" $((SECONDS - start)))")
  if [[ $rc -ne 0 ]]; then
    log_error "Step $STEP_NO FAILED on $node (exit code $rc): $title"
    log_error "Step log: $log - server logs: /var/log/pgha/ on ${IP_OF[$node]}"
    if (( ADOPT_EXISTING )); then
      log_error 'Adoption stopped: keep application writes fenced and inspect the saved phase on BOTH PG nodes. Do not reset DCS, clone, or restart standalone services. Partial adoption is not automatically retried.'
    else
      log_error "Fix the cause and re-run deploy.sh; completed steps are detected and validated again safely."
    fi
    exit 1
  fi
}

run_script() {   # NODE SCRIPT [ARGS...]
  local node="$1" script="$2"
  shift 2
  run_step "$node" "$script $*" "bash $REMOTE_DIR/$script --yes $*"
}

push_media() {   # NODE COMPONENT LOCAL_PATH
  local node="$1" comp="$2" src="$3" dir base extra=()
  [[ -n "$src" ]] || return 0
  dir="$(dirname "$src")"
  base="$(basename "$src")"
  [[ "$comp" == etcd && -f "$dir/SHA256SUMS" ]] && extra=(SHA256SUMS)
  log_info "[$node] copying $comp software from $src"
  tar -C "$dir" -cf - "$base" "${extra[@]}" | rexec "$node" \
    "install -d -m 0755 $(q "$MEDIA_DIR/$comp") && tar -C $(q "$MEDIA_DIR/$comp") --no-same-owner -xf - && chown -R root:root $(q "$MEDIA_DIR/$comp")"
}

push_cert() {   # NODE CERT_FILE_NAME REMOTE_PATH
  local node="$1" file="$TLS_FROM/$2" dest="$3" mode=0644
  [[ "$2" == *.key ]] && mode=0600
  rexec "$node" "set -e; t=\$(mktemp); cat > \"\$t\"
if [ -e $(q "$dest") ]; then
  if [ \"\$(sha256sum < \"\$t\" | cut -c1-64)\" != \"\$(sha256sum < $(q "$dest") | cut -c1-64)\" ]; then
    echo 'WARNING: $dest already exists with different content - kept unchanged'
  fi
else
  install -d -m 0755 \"\$(dirname $(q "$dest"))\"
  install -m $mode -o root -g root \"\$t\" $(q "$dest")
  echo 'installed $dest'
fi
rm -f \"\$t\"" < "$file"
}

push_node() {   # NODE : scripts, role configuration, software and certificates
  local node="$1" roles="${ROLES_OF[$1]}" r
  if [[ "$node" == pg-* && "$PG_REPLICATION_CONFIGURED" == yes && "$ADOPT_EXISTING" == 0 ]]; then
    log_info "[$node] Verified existing replication: skipping scripts, media, credentials and configuration distribution"
    return 0
  fi
  log_info "[$node] copying server scripts for role(s): $roles"
  # shellcheck disable=SC2086
  tar -C "$PROD" -cf - common operations $roles | rexec "$node" \
    "install -d -m 0755 $REMOTE_DIR/configuration && tar -C $REMOTE_DIR --no-same-owner -xf - && chown -R root:root $REMOTE_DIR && chmod -R go-w $REMOTE_DIR"
  for r in $roles; do
    rexec "$node" "umask 077 && cat > $REMOTE_DIR/configuration/$r.env.new && chown root:root $REMOTE_DIR/configuration/$r.env.new && chmod 600 $REMOTE_DIR/configuration/$r.env.new && mv -f $REMOTE_DIR/configuration/$r.env.new $REMOTE_DIR/configuration/$r.env" \
      < "$CONF_OUT/$r.env"
  done
  case "$node" in
    etcd-*)
      push_media "$node" etcd "$ETCD_SOURCE"
      if [[ "$ETCD_TLS_ENABLED" == yes ]]; then
        push_cert "$node" ca.crt "$ETCD_CA_FILE"
        push_cert "$node" etcd.crt "$ETCD_CERT_FILE"
        push_cert "$node" etcd.key "$ETCD_KEY_FILE"
      fi ;;
    pg-*)
      push_media "$node" postgresql "$PG_SOURCE"
      push_media "$node" patroni "$PATRONI_SOURCE"
      if [[ "$PG_SSL_ENABLED" == yes ]]; then
        push_cert "$node" ca.crt "$PG_SSL_CA_FILE"
        push_cert "$node" server.crt "$PG_SSL_CERT_FILE"
        push_cert "$node" server.key "$PG_SSL_KEY_FILE"
      fi
      if [[ "$ETCD_TLS_ENABLED" == yes ]]; then
        push_cert "$node" ca.crt "$ETCD_CA_FILE"
        push_cert "$node" etcd-client.crt "$ETCD_CLIENT_CERT_FILE"
        push_cert "$node" etcd-client.key "$ETCD_CLIENT_KEY_FILE"
      fi ;;
    haproxy-*)
      push_media "$node" haproxy "$HAPROXY_SOURCE"
      push_media "$node" keepalived "$KEEPALIVED_SOURCE" ;;
  esac
  log_ok "[$node] files in place under $REMOTE_DIR"
}

install_local_rpms() {   # NODE COMPONENT LOCAL_SOURCE
  [[ -n "$3" ]] || return 0
  local rpath
  rpath="$(remote_media "$2" "$3")"
  run_step "$1" "install $2 from the local RPM source" \
    "if [ -d $(q "$rpath") ]; then set -- $(q "$rpath")/*.rpm; else set -- $(q "$rpath"); fi; dnf -y install \"\$@\""
}

confirm_deploy() {
  local node answer
  echo
  echo "Deployment plan - cluster '$CLUSTER_NAME', VIP $VIP:"
  for node in "${NODES[@]}"; do printf '  %-16s %-16s %s\n' "$node" "${IP_OF[$node]}" "${ROLES_OF[$node]}"; done
  echo
  echo "PostgreSQL $PG_VERSION on pg-node-01 and pg-node-02:"
  echo "  edition / exact      : $PG_EDITION / ${PG_EXACT_VERSION:-legacy major only}"
  if [[ "$PG_EDITION" == edb ]]; then
    echo "  programs (PG_BIN_DIR) : $PG_BIN_DIR - pinned signed EDB RPM set from preconfigured repositories"
  else
    echo "  programs (PG_BIN_DIR) : $PG_BIN_DIR - $(pg_bin_dir_note "$PG_BIN_DIR" "$PG_SOURCE" "$PG_VERSION")"
  fi
  echo "  data (PG_DATA_DIR)    : $PG_DATA_DIR"
  echo "  WAL (PG_WAL_DIR)      : $PG_WAL_DIR"
  echo "  require existing PG  : $PG_INSTALLED_BOTH"
  echo "  preserve replication : $PG_REPLICATION_CONFIGURED (without --adopt-existing, skips PostgreSQL/Patroni setup)"
  echo "  adopt standalone     : $ADOPT_EXISTING (explicit controlled restart; no initdb, clone or password rotation)"
  echo
  [[ $ASSUME_YES == 1 ]] && { log_info "Confirmation: --yes"; return 0; }
  [[ -t 0 ]] || die "Confirmation required - run interactively or add --yes" 3
  read -r -p "Install and configure the cluster on these seven servers now? Type 'yes': " answer
  [[ "$answer" == yes ]] || die "Cancelled - nothing was installed" 3
}

deploy() {
  local node i
  PHASE="distribution"
  log_step "Copying scripts, configuration, software and certificates"
  for node in "${NODES[@]}"; do push_node "$node"; done

  PHASE="etcd"
  for i in 01 02 03; do run_script "etcd-node-$i" "etcd-node-$i/setup-etcd-node-$i.sh"; done
  # The first member could not validate while it waited for quorum: validate it again.
  run_script etcd-node-01 etcd-node-01/setup-etcd-node-01.sh

  PHASE="postgresql"
  if (( ADOPT_EXISTING )); then
    adopt_existing_pair
  elif [[ "$PG_REPLICATION_CONFIGURED" == yes ]]; then
    verify_existing_replication
    SUMMARY+=('SKIP PostgreSQL/Patroni installation, configuration, bootstrap and clone: existing streaming replication verified')
  else
    run_script pg-node-01 postgres-primary/setup-postgres-primary.sh --authorize-bootstrap
    run_script pg-node-02 postgres-secondary/setup-postgres-secondary.sh --authorize-clone
  fi

  PHASE="haproxy"
  for i in 01 02; do
    install_local_rpms "haproxy-node-$i" haproxy "$HAPROXY_SOURCE"
    run_script "haproxy-node-$i" "haproxy-node-$i/setup-haproxy-node-$i.sh"
  done

  PHASE="keepalived"
  install_local_rpms haproxy-node-01 keepalived "$KEEPALIVED_SOURCE"
  run_script haproxy-node-01 keepalived-master/setup-keepalived-master.sh
  install_local_rpms haproxy-node-02 keepalived "$KEEPALIVED_SOURCE"
  run_script haproxy-node-02 keepalived-backup/setup-keepalived-backup.sh
}

# ---------------------------------------------------------------- 5. verification
verify() {
  PHASE="verification"
  log_step "Verifying the cluster"
  run_step etcd-node-01 "verify: etcd quorum" "bash $REMOTE_DIR/operations/check-etcd-quorum.sh"
  if [[ "$PG_REPLICATION_CONFIGURED" == yes && "$ADOPTION_COMPLETE" == 0 ]]; then
    verify_existing_replication
  else
    run_step pg-node-01 "verify: Patroni cluster status" "bash $REMOTE_DIR/operations/cluster-status.sh"
    run_step pg-node-01 "verify: streaming replication" "bash $REMOTE_DIR/operations/check-replication.sh"
  fi
  run_step haproxy-node-01 "verify: HAProxy routing" "bash $REMOTE_DIR/operations/check-haproxy.sh"
  run_step haproxy-node-02 "verify: HAProxy routing" "bash $REMOTE_DIR/operations/check-haproxy.sh"
  run_step haproxy-node-01 "verify: Keepalived VIP" "bash $REMOTE_DIR/operations/check-vip.sh"
  run_step haproxy-node-02 "verify: Keepalived VIP" "bash $REMOTE_DIR/operations/check-vip.sh"
  # An application connection through the VIP: the write port must reach the primary and the
  # read port a replica. The password is passed on stdin, never on a command line.
  local psql="timeout 30 $(q "$PG_BIN_DIR/psql") -X -A -t -v ON_ERROR_STOP=1 -h $VIP -U $PG_OS_USER -d postgres"
  run_step pg-node-01 "verify: SQL through the VIP" "set -e
IFS= read -r PGPASSWORD; export PGPASSWORD PGCONNECT_TIMEOUT=10
w=\$($psql -p $HAPROXY_WRITE_PORT -c \"SELECT inet_server_addr() || ' in_recovery=' || pg_is_in_recovery()\")
echo \"write port $HAPROXY_WRITE_PORT -> \$w\"
r=\$($psql -p $HAPROXY_READ_PORT -c \"SELECT inet_server_addr() || ' in_recovery=' || pg_is_in_recovery()\")
echo \"read port  $HAPROXY_READ_PORT -> \$r\"
case \"\$w\" in *in_recovery=false) ;; *) echo 'ERROR: the write port did not reach the primary'; exit 1 ;; esac
case \"\$r\" in *in_recovery=true) ;; *) echo 'ERROR: the read port did not reach a replica'; exit 1 ;; esac" \
    "$PG_SUPERUSER_PASSWORD"
  cp "$LAST_STEP_LOG" "$RUN_DIR/vip-connectivity.txt"
}

# ---------------------------------------------------------------- main
collect_installed_versions() {
  local node out bad=0
  : > "$RUN_DIR/installed-versions.txt"
  for node in "${NODES[@]}"; do
    printf '\nServer: %s (%s)\n' "$node" "${IP_OF[$node]}" | tee -a "$RUN_DIR/installed-versions.txt"
    if ! out="$(rexec "$node" "bash -s -- $(q "$node") $(q "$PG_BIN_DIR") $(q "$PATRONI_INSTALL_DIR") $(q "$ETCD_BIN_DIR")" < "$PROD/operations/installed-versions.sh" 2>&1)"; then
      bad=1
      printf 'INVENTORY FAILED on %s\n' "$node" | tee -a "$RUN_DIR/installed-versions.txt"
    fi
    printf '%s\n' "$out" | tee -a "$RUN_DIR/installed-versions.txt"
  done
  (( bad == 0 )) || die 'Installed-version inventory incomplete; see installed-versions.txt' 1
}

collect_connection_snapshots() {
  local node out bad=0
  PHASE=reporting
  mkdir -p "$RUN_DIR/topology"
  for node in "${NODES[@]}"; do
    log_info "[$node] collecting read-only connectivity snapshot"
    if out="$(rexec "$node" "bash -s -- $(q "$node") $(q "${IP_OF[$node]}") $(q "$PG_BIN_DIR") $(q "$PG_OS_USER") $(q "$PG_PORT") $(q "$PATRONI_REST_PORT") $(q "$VIP") $(q "$VIP_INTERFACE") $(q "$ETCD_CLIENT_PORT") $(q "$ETCD_TLS_ENABLED") $(q "${ETCD_CA_FILE:-}") $(q "${ETCD_CERT_FILE:-}") $(q "${ETCD_KEY_FILE:-}")" \
        < "$PROD/operations/connection-snapshot.sh" 2>&1)"; then
      printf '%s\n' "$out" > "$RUN_DIR/topology/$node.txt"
    else
      bad=1
      printf 'PROBE FAILED — partial observations only\n%s\n' "$out" > "$RUN_DIR/topology/$node.txt"
    fi
  done
  (( bad == 0 )) || die 'Final connectivity report is incomplete; see topology snapshots' 1
}

log_info "===== deploy.sh started on $(hostname) - log directory $RUN_DIR"
load_config
write_initial_report
check_sources
generate_role_configs
write_initial_report
setup_ssh
preflight
if [[ $VALIDATE_ONLY == 1 ]]; then
  log_ok "Validation complete (--validate-only): configuration, SSH and all servers are ready for deployment"
  exit 0
fi
confirm_deploy
deploy
verify
collect_installed_versions
collect_connection_snapshots
PHASE="done"
