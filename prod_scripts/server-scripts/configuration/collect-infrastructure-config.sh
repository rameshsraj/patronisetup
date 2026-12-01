#!/usr/bin/env bash
# collect-infrastructure-config.sh
# Run on the ADMINISTRATION WORKSTATION (not on the cluster servers); root is not required.
# Collects and validates all infrastructure settings and generates one configuration file per
# server role. Distribute ONLY the matching file to each server (see docs/server-wise-installation.md).
#
# Value sources (later wins): built-in defaults < --env-file FILE < KEY=VALUE arguments.
# Interactive mode asks for every value not given as KEY=VALUE (Enter keeps the shown default).
# Empty passwords, the etcd cluster token and the VRRP password are generated randomly.
#
# Usage:
#   bash collect-infrastructure-config.sh [--env-file FILE] [--output-dir DIR] [--non-interactive]
#                                         [--check-connectivity] [--ssh-port N] [KEY=VALUE ...]
# Output (mode 600, contains secrets):
#   DIR/cluster.env              all values (keep on the workstation only)
#   DIR/postgres-primary.env     -> pg-node-01        DIR/postgres-secondary.env -> pg-node-02
#   DIR/etcd-node-0{1,2,3}.env   -> etcd-node-0{1,2,3}
#   DIR/haproxy-node-01.env + DIR/keepalived-master.env -> haproxy-node-01
#   DIR/haproxy-node-02.env + DIR/keepalived-backup.env -> haproxy-node-02
# Default DIR: production/configuration/generated
set -Eeuo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
source "$HERE/../common/logging.sh"
source "$HERE/../common/validation.sh"
source "$HERE/../common/security.sh"
source "$HERE/../common/network-check.sh"
source "$HERE/../common/postgres.sh"

# NAME|TYPE|ONLY_WHEN_YES|DESCRIPTION|DEFAULT
FIELDS=(
  "YUM_ONLY|yesno||Use approved YUM/DNF repositories for missing software (no = legacy upstream sources)|yes"
  "PG_INSTALLED_BOTH|yesno||Require existing PostgreSQL binaries on both machines (never download PostgreSQL)|no"
  "CLUSTER_NAME|name||Patroni cluster name (scope)|pgha-cluster"
  "PG_PRIMARY_HOSTNAME|name||PostgreSQL primary hostname (Patroni member name)|pg-node-01"
  "PG_PRIMARY_IP|ip||PostgreSQL primary server IP|"
  "PG_SECONDARY_HOSTNAME|name||PostgreSQL secondary hostname (Patroni member name)|pg-node-02"
  "PG_SECONDARY_IP|ip||PostgreSQL secondary server IP|"
  "PG_VERSION|major||PostgreSQL major version|18"
  "PG_PORT|port||PostgreSQL port|5432"
  "PATRONI_REST_PORT|port||Patroni REST API port|8008"
  "PG_SOURCE_PATH|optpath||Local PostgreSQL source on the PG servers (empty = repository for selected edition)|"
  "PG_INSTALL_PREFIX|path||PostgreSQL installation directory (prefix)|"
  "PG_BIN_DIR|path||PostgreSQL binary directory|"
  "PG_EDITION|edition||PostgreSQL edition: community or edb (default derived from binary path)|"
  "PG_EXACT_VERSION|exactversion||Exact PostgreSQL version (EDB default 18.7.0; community empty = legacy major only)|"
  "PG_DATA_DIR|path||PostgreSQL data directory|"
  "PG_WAL_DIR|path||PostgreSQL WAL directory (outside the data directory)|"
  "PG_OS_USER|name||PostgreSQL operating-system user (also the database superuser name)|postgres"
  "PG_LOCALE|locale||Database locale used by initdb|C.UTF-8"
  "PG_SUPERUSER_PASSWORD|secret||Database superuser password (empty = generate)|"
  "PG_REPLICATION_USER|name||Replication username|replicator"
  "PG_REPLICATION_PASSWORD|secret||Replication password (empty = generate)|"
  "PG_SSL_ENABLED|yesno||Enable PostgreSQL SSL/TLS (certificates must exist on both PG servers)|no"
  "PG_SSL_CERT_FILE|path|PG_SSL_ENABLED|PostgreSQL server certificate file|/etc/pgha/tls/server.crt"
  "PG_SSL_KEY_FILE|path|PG_SSL_ENABLED|PostgreSQL server private key file|/etc/pgha/tls/server.key"
  "PG_SSL_CA_FILE|path|PG_SSL_ENABLED|PostgreSQL CA certificate file|/etc/pgha/tls/ca.crt"
  "PG_ARCHIVE_ENABLED|yesno||Enable WAL archiving (archive_mode)|no"
  "PG_ARCHIVE_COMMAND|command|PG_ARCHIVE_ENABLED|archive_command (no single quotes)|"
  "PATRONI_VERSION|version||Patroni version|4.1.5"
  "PATRONI_RPM_PACKAGE|patronipackage||Repository Patroni package: patroni or edb-patroni (default based on edition)|"
  "PATRONI_INSTALL_DIR|path||Patroni installation directory (Python virtual environment)|/opt/patroni"
  "PATRONI_CONF_DIR|path||Patroni configuration directory|/etc/patroni"
  "PATRONI_WHEEL_DIR|optpath||Local Python wheel directory for offline Patroni installation (empty = PyPI)|"
  "PATRONI_RESTAPI_USER|name||Patroni REST API username (protects switchover/restart endpoints)|patroni"
  "PATRONI_RESTAPI_PASSWORD|secret||Patroni REST API password (empty = generate)|"
  "PATRONI_TTL|uint||Leader lock TTL in seconds|30"
  "PATRONI_LOOP_WAIT|uint||Patroni loop_wait in seconds|10"
  "PATRONI_RETRY_TIMEOUT|uint||Patroni retry_timeout in seconds|10"
  "PATRONI_MAX_LAG_ON_FAILOVER|uint||maximum_lag_on_failover in bytes|1048576"
  "PATRONI_SYNCHRONOUS_MODE|yesno||Synchronous replication (no = asynchronous)|no"
  "ETCD_NODE_01_IP|ip||etcd-node-01 IP|"
  "ETCD_NODE_02_IP|ip||etcd-node-02 IP|"
  "ETCD_NODE_03_IP|ip||etcd-node-03 IP|"
  "ETCD_CLIENT_PORT|port||etcd client port|2379"
  "ETCD_PEER_PORT|port||etcd peer port|2380"
  "ETCD_VERSION|version||etcd version|3.6.16"
  "ETCD_SOURCE_PATH|optpath||Local etcd release archive on the etcd servers (empty = download from GitHub)|"
  "ETCD_BIN_DIR|path||etcd binary directory|/usr/local/bin"
  "ETCD_CONF_DIR|path||etcd configuration directory|/etc/etcd"
  "ETCD_DATA_DIR|path||etcd data directory|/var/lib/etcd"
  "ETCD_CLUSTER_TOKEN|name||etcd initial cluster token (empty = generate)|"
  "ETCD_TLS_ENABLED|yesno||Enable etcd TLS (client and peer, mutual certificate authentication)|no"
  "ETCD_CA_FILE|path|ETCD_TLS_ENABLED|etcd CA certificate file (etcd and PG servers)|/etc/pgha/tls/ca.crt"
  "ETCD_CERT_FILE|path|ETCD_TLS_ENABLED|etcd member certificate file (each etcd server)|/etc/pgha/tls/etcd.crt"
  "ETCD_KEY_FILE|path|ETCD_TLS_ENABLED|etcd member private key file (each etcd server)|/etc/pgha/tls/etcd.key"
  "ETCD_CLIENT_CERT_FILE|path|ETCD_TLS_ENABLED|etcd client certificate file (each PG server)|/etc/pgha/tls/etcd-client.crt"
  "ETCD_CLIENT_KEY_FILE|path|ETCD_TLS_ENABLED|etcd client private key file (each PG server)|/etc/pgha/tls/etcd-client.key"
  "HAPROXY_NODE_01_IP|ip||haproxy-node-01 IP|"
  "HAPROXY_NODE_02_IP|ip||haproxy-node-02 IP|"
  "HAPROXY_WRITE_PORT|port||HAProxy read/write port|5000"
  "HAPROXY_READ_PORT|port||HAProxy read-only port|5001"
  "HAPROXY_CONFIG_PATH|path||HAProxy configuration file|/etc/haproxy/haproxy.cfg"
  "VIP|ip||Application virtual IP (VIP) managed by Keepalived|"
  "VIP_PREFIX|prefix||VIP subnet prefix length|24"
  "VIP_INTERFACE|name||Network interface for the VIP (same name on both HAProxy servers)|eth0"
  "KEEPALIVED_ROUTER_ID|routerid||VRRP virtual router id (unique on the network segment)|51"
  "KEEPALIVED_PRIORITY_MASTER|priority||VRRP priority of haproxy-node-01 (MASTER)|150"
  "KEEPALIVED_PRIORITY_BACKUP|priority||VRRP priority of haproxy-node-02 (BACKUP)|100"
  "KEEPALIVED_AUTH_PASS|vrrppass||VRRP authentication password, 1-8 letters/digits (empty = generate)|"
  "KEEPALIVED_PREEMPT|yesno||VIP returns to the MASTER automatically when it is healthy again (preemption)|yes"
  "KEEPALIVED_CHECK_SCRIPT|path||Keepalived HAProxy health-check script location|/usr/libexec/keepalived/pgha_check_haproxy.sh"
  "KEEPALIVED_CONFIG_PATH|path||Keepalived configuration file|/etc/keepalived/keepalived.conf"
)

PG_VARS=(YUM_ONLY PG_INSTALLED_BOTH CLUSTER_NAME PG_PRIMARY_HOSTNAME PG_PRIMARY_IP PG_SECONDARY_HOSTNAME PG_SECONDARY_IP PG_VERSION PG_EDITION PG_EXACT_VERSION PATRONI_RPM_PACKAGE
  PG_PORT PATRONI_REST_PORT PG_SOURCE_PATH PG_INSTALL_PREFIX PG_BIN_DIR PG_DATA_DIR PG_WAL_DIR PG_OS_USER
  PG_LOCALE PG_SUPERUSER_PASSWORD PG_REPLICATION_USER PG_REPLICATION_PASSWORD PG_SSL_ENABLED
  PG_SSL_CERT_FILE PG_SSL_KEY_FILE PG_SSL_CA_FILE PG_ARCHIVE_ENABLED PG_ARCHIVE_COMMAND PATRONI_VERSION
  PATRONI_INSTALL_DIR PATRONI_CONF_DIR PATRONI_WHEEL_DIR PATRONI_RESTAPI_USER PATRONI_RESTAPI_PASSWORD
  PATRONI_TTL PATRONI_LOOP_WAIT PATRONI_RETRY_TIMEOUT PATRONI_MAX_LAG_ON_FAILOVER PATRONI_SYNCHRONOUS_MODE
  ETCD_NODE_01_IP ETCD_NODE_02_IP ETCD_NODE_03_IP ETCD_CLIENT_PORT ETCD_TLS_ENABLED ETCD_CA_FILE
  ETCD_CLIENT_CERT_FILE ETCD_CLIENT_KEY_FILE HAPROXY_NODE_01_IP HAPROXY_NODE_02_IP)
ETCD_VARS=(YUM_ONLY ETCD_NODE_01_IP ETCD_NODE_02_IP ETCD_NODE_03_IP ETCD_CLIENT_PORT ETCD_PEER_PORT ETCD_VERSION
  ETCD_SOURCE_PATH ETCD_BIN_DIR ETCD_CONF_DIR ETCD_DATA_DIR ETCD_CLUSTER_TOKEN ETCD_TLS_ENABLED
  ETCD_CA_FILE ETCD_CERT_FILE ETCD_KEY_FILE)
HAPROXY_VARS=(PG_PRIMARY_HOSTNAME PG_PRIMARY_IP PG_SECONDARY_HOSTNAME PG_SECONDARY_IP PG_PORT
  PATRONI_REST_PORT HAPROXY_NODE_01_IP HAPROXY_NODE_02_IP HAPROXY_WRITE_PORT HAPROXY_READ_PORT
  HAPROXY_CONFIG_PATH)
KEEPALIVED_VARS=(VIP VIP_PREFIX VIP_INTERFACE KEEPALIVED_ROUTER_ID KEEPALIVED_PRIORITY_MASTER
  KEEPALIVED_PRIORITY_BACKUP KEEPALIVED_AUTH_PASS KEEPALIVED_PREEMPT KEEPALIVED_CHECK_SCRIPT
  KEEPALIVED_CONFIG_PATH HAPROXY_NODE_01_IP HAPROXY_NODE_02_IP HAPROXY_WRITE_PORT)

# ---------------------------------------------------------------- arguments
ENV_FILE=""
OUT_DIR="$HERE/generated"
INTERACTIVE=1
CHECK_CONNECTIVITY=0
SSH_PORT=22
declare -A FIXED=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file) ENV_FILE="${2:?--env-file requires a file}"; shift 2 ;;
    --output-dir) OUT_DIR="${2:?--output-dir requires a directory}"; shift 2 ;;
    --non-interactive) INTERACTIVE=0; shift ;;
    --check-connectivity) CHECK_CONNECTIVITY=1; shift ;;
    --ssh-port) SSH_PORT="${2:?--ssh-port requires a port}"; shift 2 ;;
    -h|--help) sed -n '2,/^set /{/^#/s/^# \{0,1\}//p}' "$0"; exit 0 ;;
    *=*) FIXED["${1%%=*}"]=1; printf -v "${1%%=*}" '%s' "${1#*=}"; shift ;;
    *) die "Unknown argument: $1 (see --help)" 2 ;;
  esac
done
[[ $INTERACTIVE == 1 && ! -t 0 ]] && die "No terminal available - use --non-interactive" 2

# Command-line values must not be overwritten by the env file: remember them first.
declare -A CLI_VALUE=()
for key in "${!FIXED[@]}"; do CLI_VALUE[$key]="${!key}"; done
if [[ -n "$ENV_FILE" ]]; then
  [[ -f "$ENV_FILE" ]] || die "Env file not found: $ENV_FILE" 2
  # shellcheck source=/dev/null
  source "$ENV_FILE"
  log_info "Loaded values from $ENV_FILE"
fi
for key in "${!CLI_VALUE[@]}"; do printf -v "$key" '%s' "${CLI_VALUE[$key]}"; done

# ---------------------------------------------------------------- field handling
default_for() {   # NAME STATIC_DEFAULT
  case "$1" in
    PG_INSTALL_PREFIX)
      if [[ "${PG_BIN_DIR:-}" == /*/bin ]]; then echo "${PG_BIN_DIR%/bin}"
      elif [[ "${PG_EDITION:-}" == community || "${PG_VERSION:-18}" != 18 ]]; then echo "/usr/pgsql-$PG_VERSION"
      else echo /usr/edb/as18; fi ;;
    PG_BIN_DIR) echo "$PG_INSTALL_PREFIX/bin" ;;
    PG_EDITION)
      case "$PG_BIN_DIR" in /usr/edb/as*/bin) echo edb ;; *) echo community ;; esac ;;
    PG_EXACT_VERSION) [[ "$PG_EDITION" != edb ]] || echo 18.7.0; return 0 ;;
    PATRONI_RPM_PACKAGE)
      if [[ "$PG_EDITION" == edb ]]; then echo edb-patroni; else echo patroni; fi ;;
    PG_DATA_DIR) echo /pg/data ;;
    PG_WAL_DIR) echo /pg/log/activelogs ;;
    *) echo "$2" ;;
  esac
}

valid_value() {   # TYPE VALUE
  local v="$2"
  case "$1" in
    name)     is_name "$v" ;;
    ip)       is_ipv4 "$v" ;;
    port)     is_port "$v" ;;
    major)    [[ "$v" =~ ^[0-9]+$ ]] ;;
    version)  is_version "$v" ;;
    edition)  [[ "$v" == community || "$v" == edb ]] ;;
    exactversion) [[ -z "$v" || "$v" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] ;;
    patronipackage) [[ "$v" == patroni || "$v" == edb-patroni ]] ;;
    path)     is_abs_path "$v" ;;
    optpath)  [[ -z "$v" ]] || is_abs_path "$v" ;;
    uint)     is_uint "$v" ;;
    yesno)    is_yes_no "$v" ;;
    secret)   is_secret "$v" ;;
    vrrppass) [[ "$v" =~ ^[A-Za-z0-9]{1,8}$ ]] ;;
    prefix)   is_uint "$v" && (( v >= 1 && v <= 32 )) ;;
    routerid) is_uint "$v" && (( v >= 1 && v <= 255 )) ;;
    priority) is_uint "$v" && (( v >= 1 && v <= 254 )) ;;
    locale)   [[ "$v" =~ ^[A-Za-z0-9._@-]+$ ]] ;;
    command)  [[ -n "$v" && "$v" != *"'"* && "$v" != *$'\n'* ]] ;;
    *) return 1 ;;
  esac
}

generated_value() {   # NAME TYPE -> prints a generated value for secrets/tokens, else nothing
  case "$2" in
    secret) generate_secret 24 ;;
    vrrppass) generate_secret 8 ;;
    name) [[ "$1" == ETCD_CLUSTER_TOKEN ]] && echo "pgha-etcd-$(generate_secret 12)" ;;
  esac
  return 0
}

for field in "${FIELDS[@]}"; do
  IFS='|' read -r name type only_when desc static_default <<< "$field"
  if [[ -n "$only_when" && "${!only_when:-no}" != yes ]]; then
    printf -v "$name" '%s' "${!name:-$static_default}"   # kept for later, not validated
    continue
  fi
  current="${!name-}"
  [[ -z "$current" ]] && current="$(default_for "$name" "$static_default")"
  if [[ $INTERACTIVE == 1 && -z "${FIXED[$name]:-}" && "$name" != PG_INSTALL_PREFIX && "$name" != PG_BIN_DIR && "$name" != PG_DATA_DIR && "$name" != PG_WAL_DIR ]]; then
    while true; do
      if [[ "$type" == secret || "$type" == vrrppass ]]; then
        read -r -s -p "$desc [$([[ -n "$current" ]] && echo 'Enter = keep current' || echo 'Enter = generate')]: " answer; echo
      else
        read -r -p "$desc [$current]: " answer
      fi
      [[ -z "$answer" ]] && answer="$current"
      [[ -z "$answer" ]] && answer="$(generated_value "$name" "$type")"
      valid_value "$type" "$answer" && break
      echo "  Invalid value for $name ($type). Please try again."
    done
    current="$answer"
  else
    [[ -z "$current" ]] && current="$(generated_value "$name" "$type")"
    if [[ -n "$current" || "$type" != optpath ]]; then
      valid_value "$type" "$current" || die "Invalid or missing value: $name='$([[ $type == secret || $type == vrrppass ]] && echo '***' || echo "$current")' ($desc)" 2
    fi
  fi
  printf -v "$name" '%s' "$current"
done

# ---------------------------------------------------------------- cross-field validation
pg_validate_edition_config
ip_to_int() { local IFS=.; read -r a b c d <<< "$1"; echo $(( (a << 24) | (b << 16) | (c << 8) | d )); }
same_subnet() { local m=$(( (0xFFFFFFFF << (32 - VIP_PREFIX)) & 0xFFFFFFFF )); (( ($(ip_to_int "$1") & m) == ($(ip_to_int "$2") & m) )); }

require_distinct PG_PRIMARY_IP PG_SECONDARY_IP ETCD_NODE_01_IP ETCD_NODE_02_IP ETCD_NODE_03_IP HAPROXY_NODE_01_IP HAPROXY_NODE_02_IP VIP
[[ "$PG_PRIMARY_HOSTNAME" != "$PG_SECONDARY_HOSTNAME" ]] || die "PostgreSQL hostnames must differ" 2
[[ "$PG_PORT" != "$PATRONI_REST_PORT" ]] || die "PG_PORT and PATRONI_REST_PORT must differ" 2
[[ "$ETCD_CLIENT_PORT" != "$ETCD_PEER_PORT" ]] || die "etcd client and peer ports must differ" 2
[[ "$HAPROXY_WRITE_PORT" != "$HAPROXY_READ_PORT" ]] || die "HAProxy write and read ports must differ" 2
[[ "$PG_WAL_DIR/" != "$PG_DATA_DIR/"* && "$PG_DATA_DIR/" != "$PG_WAL_DIR/"* ]] || die "PG_DATA_DIR and PG_WAL_DIR must be separate directories" 2
(( PATRONI_LOOP_WAIT + 2 * PATRONI_RETRY_TIMEOUT <= PATRONI_TTL )) || die "Patroni requires loop_wait + 2 x retry_timeout <= ttl" 2
(( KEEPALIVED_PRIORITY_MASTER > KEEPALIVED_PRIORITY_BACKUP )) || die "MASTER priority must be higher than BACKUP priority" 2
same_subnet "$VIP" "$HAPROXY_NODE_01_IP" && same_subnet "$VIP" "$HAPROXY_NODE_02_IP" || die "VIP $VIP/$VIP_PREFIX is not in the same subnet as both HAProxy servers" 2
if [[ "$PG_EDITION" == community && -z "$PG_SOURCE_PATH" && "$PG_BIN_DIR" != "/usr/pgsql-$PG_VERSION/bin" ]]; then
  log_warn "PG_BIN_DIR=$PG_BIN_DIR is not the PGDG directory /usr/pgsql-$PG_VERSION/bin and no PostgreSQL source is given: PostgreSQL $PG_VERSION must already be installed in $PG_BIN_DIR"
fi
log_ok "All values validated"

if [[ $CHECK_CONNECTIVITY == 1 ]]; then
  unreachable=0
  for var in PG_PRIMARY_IP PG_SECONDARY_IP ETCD_NODE_01_IP ETCD_NODE_02_IP ETCD_NODE_03_IP HAPROXY_NODE_01_IP HAPROXY_NODE_02_IP; do
    if tcp_check "${!var}" "$SSH_PORT"; then log_ok "Reachable: $var ${!var}:$SSH_PORT"
    else log_error "NOT reachable: $var ${!var}:$SSH_PORT"; unreachable=$((unreachable + 1)); fi
  done
  (( unreachable == 0 )) || die "$unreachable server(s) not reachable from this workstation" 1
fi

# ---------------------------------------------------------------- output
write_env() {   # FILE ROLE VAR...
  local file="$1" role="$2" var tmp merged
  shift 2
  [[ ! -L "$file" ]] || die "Refusing symlinked role configuration: $file" 2
  tmp="$(mktemp "$file.XXXXXX")"
  {
    echo "# pgha configuration for role: ${role:-all roles (administration workstation only)}"
    echo "# Generated $(date '+%Y-%m-%d %H:%M:%S') by collect-infrastructure-config.sh - contains secrets (mode 600)."
    [[ -n "$role" ]] && echo "PGHA_ROLE='$role'"
    for var in "$@"; do printf "%s='%s'\n" "$var" "${!var}"; done
  } > "$tmp"
  if [[ -f "$file" ]]; then
    # Replace only generated assignments. Preserve unknown, role-specific extra
    # settings/comments verbatim; never copy all workstation secrets to a role.
    merged="$(mktemp "$file.XXXXXX")"
    awk '
      NR == FNR {
        if ($0 ~ /^[A-Za-z_][A-Za-z0-9_]*=/) {
          key=$0; sub(/=.*/, "", key); value[key]=$0; order[++n]=key
        }
        next
      }
      {
        key=$0; sub(/^[[:space:]]*/, "", key); sub(/^export[[:space:]]+/, "", key); sub(/=.*/, "", key)
        if (key in value) { if (!seen[key]++) print value[key] }
        else print
      }
      END { for (i=1; i<=n; i++) if (!seen[order[i]]) print value[order[i]] }
    ' "$tmp" "$file" > "$merged"
    rm -f "$tmp"
    tmp="$merged"
  fi
  chmod 600 "$tmp"
  mv -f "$tmp" "$file"
  log_ok "Written: $file"
}

umask 077
mkdir -p "$OUT_DIR"
all_vars=()
for field in "${FIELDS[@]}"; do all_vars+=("${field%%|*}"); done
write_env "$OUT_DIR/cluster.env" "" "${all_vars[@]}"
write_env "$OUT_DIR/postgres-primary.env" postgres-primary "${PG_VARS[@]}"
write_env "$OUT_DIR/postgres-secondary.env" postgres-secondary "${PG_VARS[@]}"
write_env "$OUT_DIR/etcd-node-01.env" etcd-node-01 "${ETCD_VARS[@]}"
write_env "$OUT_DIR/etcd-node-02.env" etcd-node-02 "${ETCD_VARS[@]}"
write_env "$OUT_DIR/etcd-node-03.env" etcd-node-03 "${ETCD_VARS[@]}"
write_env "$OUT_DIR/haproxy-node-01.env" haproxy-node-01 "${HAPROXY_VARS[@]}"
write_env "$OUT_DIR/haproxy-node-02.env" haproxy-node-02 "${HAPROXY_VARS[@]}"
write_env "$OUT_DIR/keepalived-master.env" keepalived-master "${KEEPALIVED_VARS[@]}"
write_env "$OUT_DIR/keepalived-backup.env" keepalived-backup "${KEEPALIVED_VARS[@]}"

cat <<EOF

Distribute (scp/sftp, root-owned, mode 600) into production/configuration/ on each server:
  $PG_PRIMARY_IP   pg-node-01      : postgres-primary.env
  $PG_SECONDARY_IP   pg-node-02      : postgres-secondary.env
  $ETCD_NODE_01_IP   etcd-node-01    : etcd-node-01.env
  $ETCD_NODE_02_IP   etcd-node-02    : etcd-node-02.env
  $ETCD_NODE_03_IP   etcd-node-03    : etcd-node-03.env
  $HAPROXY_NODE_01_IP   haproxy-node-01 : haproxy-node-01.env, keepalived-master.env
  $HAPROXY_NODE_02_IP   haproxy-node-02 : haproxy-node-02.env, keepalived-backup.env
Keep cluster.env on the administration workstation only.
EOF
