#!/usr/bin/env bash
# configure.sh - creates or updates the ONE deployment configuration file: prod_scripts/pgha.conf
# Run on the ADMINISTRATION SERVER (the machine that runs deploy.sh). Root is not required.
#
# The file holds everything deploy.sh needs:
#   - the IP address of all seven servers and the application virtual IP (VIP)
#   - the SSH username and password used to reach the servers. The password is only used to
#     install this server's SSH key; deploy.sh removes it from the file once key login works
#     (SSH_CLEAR_PASSWORD='yes')
#   - the software sources. A path (file or directory on THIS server) is copied to the servers
#     and installed from there; an EMPTY value means "download from the internet automatically"
#     (PostgreSQL: PGDG repository, Patroni: PyPI, etcd: GitHub, HAProxy/Keepalived: dnf)
#   - PostgreSQL paths default without prompting: /usr/edb/as18/bin, /pg/data,
#     /pg/log/activelogs. Saved values and explicit overrides take precedence.
#   - database, Patroni, etcd and VRRP passwords (Enter on an empty value = generate)
#
# Usage:
#   bash configure.sh                         interactive (Enter keeps the value in brackets)
#   bash configure.sh --non-interactive [--env-file FILE] [KEY=VALUE ...]
#   bash configure.sh --show                  print the configuration, passwords masked
# Options:
#   --config FILE      configuration file to create/update (default: prod_scripts/pgha.conf)
#   --env-file FILE    load answers from FILE (overrides values already in the configuration)
#   --non-interactive  no prompts; missing passwords/tokens are generated
#   PGHA_SSH_PASSWORD  environment variable: SSH password (keeps it off the command line)
# Values: built-in defaults < existing configuration < --env-file < KEY=VALUE arguments.
# Any other variable of server-scripts/configuration/cluster.env.example (PG_PORT, PATRONI_TTL,
# KEEPALIVED_ROUTER_ID, ...) may be added to the file or given as KEY=VALUE; it is preserved.
# Software source paths are checked here: they must exist on this server and contain the right
# software for the configured version (see lib/sources.sh). Invalid paths are rejected.
# The result is validated with server-scripts/configuration/collect-infrastructure-config.sh.
set -Eeuo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PROD="$HERE/server-scripts"
# shellcheck source=/dev/null
source "$PROD/common/logging.sh"
source "$PROD/common/validation.sh"
source "$PROD/common/security.sh"
source "$HERE/lib/sources.sh"
source "$HERE/lib/media-bundle.sh"

# "#Section title" or NAME|TYPE|QUESTION|DEFAULT
FIELDS=(
  "#Existing PostgreSQL environment - answers are verified on both servers"
  "PG_INSTALLED_BOTH|yesno|Is PostgreSQL already installed on BOTH primary and standby machines (yes/no)|no"
  "PG_REPLICATION_CONFIGURED|yesno|Is streaming replication already configured between these machines (yes/no)|no"
  "PG_STANDALONE_SERVICE|optunit|Existing standalone PostgreSQL systemd service (empty if Patroni-managed; adoption requires deploy.sh --adopt-existing)|"
  "#Software availability - asked before server settings"
  "BINARIES_AVAILABLE|yesno|Are software binaries available on the home/administration machine or another server (yes/no)|no"
  "BINARY_SOURCE_HOST|optip|Bundle server IP (empty = this home/administration machine; existing trusted SSH key access required)|"
  "BINARY_SOURCE_DIR|optpath|Shared software bundle directory (empty = use individual component paths)|"
  "YUM_ONLY|yesno|Use only approved YUM/DNF repositories for missing software (no = legacy upstream downloads)|yes"
  "#Servers - the seven cluster servers and the application virtual IP"
  "CLUSTER_NAME|name|Cluster name (Patroni scope)|pgha-cluster"
  "ETCD_NODE_01_IP|ip|etcd-node-01 IP|"
  "ETCD_NODE_02_IP|ip|etcd-node-02 IP|"
  "ETCD_NODE_03_IP|ip|etcd-node-03 IP|"
  "PG_PRIMARY_HOSTNAME|name|PostgreSQL primary member name|pg-node-01"
  "PG_PRIMARY_IP|ip|pg-node-01 (PostgreSQL primary) IP|"
  "PG_SECONDARY_HOSTNAME|name|PostgreSQL secondary member name|pg-node-02"
  "PG_SECONDARY_IP|ip|pg-node-02 (PostgreSQL secondary) IP|"
  "HAPROXY_NODE_01_IP|ip|haproxy-node-01 IP (HAProxy + Keepalived MASTER)|"
  "HAPROXY_NODE_02_IP|ip|haproxy-node-02 IP (HAProxy + Keepalived BACKUP)|"
  "VIP|ip|Application virtual IP (VIP), same subnet as both HAProxy servers|"
  "VIP_PREFIX|prefix|VIP subnet prefix length|24"
  "VIP_INTERFACE|name|Network interface of the VIP (same name on both HAProxy servers)|eth0"
  "#SSH access from this administration server to all seven servers"
  "SSH_USER|user|SSH username (root, or a user with passwordless sudo)|root"
  "SSH_PASSWORD|sshpass|SSH password (used only to install the SSH key)|"
  "SSH_PORT|port|SSH port|22"
  "SSH_IDENTITY|file|SSH private key on this server (created when missing)|"
  "SSH_CLEAR_PASSWORD|yesno|Remove SSH_PASSWORD from this file once key login works (yes/no)|yes"
  "#Software sources - path on THIS server = copy and install from there, empty = download from the internet"
  "PG_VERSION|major|PostgreSQL major version|18"
  "PG_SOURCE|src_pg|PostgreSQL: PGDG RPM directory, source code or binaries (empty = approved YUM/DNF repositories; upstream only with YUM_ONLY=no)|"
  "PATRONI_VERSION|version|Patroni version|4.1.5"
  "PATRONI_SOURCE|src_wheels|Patroni: wheel directory with dependencies (empty = YUM/DNF; PyPI only with YUM_ONLY=no)|"
  "ETCD_VERSION|version|etcd version|3.6.16"
  "ETCD_SOURCE|src_etcd|etcd: release archive with SHA256SUMS (empty = YUM/DNF; GitHub only with YUM_ONLY=no)|"
  "HAPROXY_SOURCE|src_rpm|HAProxy: haproxy RPM file or directory with it (add socat for offline) (empty = dnf repositories)|"
  "KEEPALIVED_SOURCE|src_rpm|Keepalived: keepalived RPM file or directory with it (empty = dnf repositories)|"
  "#PostgreSQL paths - automatic defaults, existing values and explicit overrides preserved"
  "PG_BIN_DIR|pgbin|PostgreSQL executable directory (not prompted)|/usr/edb/as18/bin"
  "PG_DATA_DIR|pgdata|PostgreSQL data directory (not prompted)|/pg/data"
  "PG_WAL_DIR|pgwal|PostgreSQL WAL directory (not prompted)|/pg/log/activelogs"
  "#Storage on the etcd servers"
  "ETCD_DATA_DIR|path|etcd data directory|/var/lib/etcd"
  "#Database and cluster credentials (empty = generated)"
  "PG_SUPERUSER_PASSWORD|secret|PostgreSQL superuser (postgres) password|"
  "PG_REPLICATION_USER|name|Replication username|replicator"
  "PG_REPLICATION_PASSWORD|secret|Replication password|"
  "PATRONI_RESTAPI_USER|name|Patroni REST API username|patroni"
  "PATRONI_RESTAPI_PASSWORD|secret|Patroni REST API password|"
  "KEEPALIVED_AUTH_PASS|vrrppass|VRRP authentication password (1-8 letters/digits)|"
  "ETCD_CLUSTER_TOKEN|token|etcd initial cluster token|"
  "#TLS"
  "PG_SSL_ENABLED|yesno|Enable PostgreSQL SSL/TLS (yes/no)|no"
  "ETCD_TLS_ENABLED|yesno|Enable etcd TLS with mutual certificate authentication (yes/no)|no"
  "TLS_SOURCE_DIR|src_tls|Directory with ca.crt server.crt server.key etcd.crt etcd.key etcd-client.crt etcd-client.key (empty = deploy.sh creates an internal CA)|"
)
MANAGED=()
for f in "${FIELDS[@]}"; do [[ "$f" == "#"* ]] || MANAGED+=("${f%%|*}"); done
is_managed() { [[ " ${MANAGED[*]} " == *" $1 "* ]]; }

usage() { sed -n '2,/^set /{/^#/s/^# \{0,1\}//p}' "$0"; }

# ---------------------------------------------------------------- arguments
CONFIG="$HERE/pgha.conf"
ENV_FILE=""
INTERACTIVE=1
SHOW=0
declare -A CLI=()
CLI_ORDER=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --config) CONFIG="${2:?--config requires a file}"; shift 2 ;;
    --env-file) ENV_FILE="${2:?--env-file requires a file}"; shift 2 ;;
    --non-interactive) INTERACTIVE=0; shift ;;
    --show) SHOW=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *=*)
      key="${1%%=*}"
      [[ "$key" =~ ^[A-Z_][A-Z0-9_]*$ ]] || die "Invalid variable name: $key" 2
      [[ "$key" == SSH_PASSWORD ]] && die "Do not put the SSH password on the command line - use PGHA_SSH_PASSWORD or the interactive prompt" 2
      CLI[$key]="${1#*=}"; CLI_ORDER+=("$key"); shift ;;
    *) die "Unknown argument: $1 (see --help)" 2 ;;
  esac
done
[[ $INTERACTIVE == 1 && $SHOW == 0 && ! -t 0 ]] && die "No terminal available - use --non-interactive" 2
command -v openssl >/dev/null 2>&1 || die "openssl is required to generate passwords (dnf install openssl)" 2

# ---------------------------------------------------------------- load values
# Lines KEY=... of variables that configure.sh does not manage are preserved verbatim.
declare -A EXTRA=()
EXTRA_ORDER=()
collect_extras() {   # FILE
  local line key
  while IFS= read -r line; do
    [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)= ]] || continue
    key="${BASH_REMATCH[1]}"
    is_managed "$key" && continue
    [[ -n "${EXTRA[$key]+x}" ]] || EXTRA_ORDER+=("$key")
    EXTRA[$key]="$line"
  done < "$1"
}

load_file() {   # FILE
  local mode
  [[ -f "$1" ]] || die "File not found: $1" 2
  mode="$(stat -c %a "$1" 2>/dev/null || echo 600)"
  [[ "$mode" == 600 || "$mode" == 400 ]] || log_warn "$1 has mode $mode - it contains passwords, use: chmod 600 $1"
  collect_extras "$1"
  # shellcheck source=/dev/null
  source "$1"
}

[[ -f "$CONFIG" ]] && { load_file "$CONFIG"; log_info "Loaded existing configuration $CONFIG"; }
[[ -n "$ENV_FILE" ]] && { load_file "$ENV_FILE"; log_info "Loaded answers from $ENV_FILE"; }
for key in "${CLI_ORDER[@]}"; do
  printf -v "$key" '%s' "${CLI[$key]}"
  if ! is_managed "$key"; then
    [[ -n "${EXTRA[$key]+x}" ]] || EXTRA_ORDER+=("$key")
    EXTRA[$key]="$key=$(printf '%q' "${CLI[$key]}")"
  fi
done
[[ -n "${PGHA_SSH_PASSWORD:-}" ]] && SSH_PASSWORD="$PGHA_SSH_PASSWORD"
unset PGHA_SSH_PASSWORD

is_secret_type() { [[ "$1" == secret || "$1" == vrrppass || "$1" == sshpass || "$1" == token ]]; }

if [[ $SHOW == 1 ]]; then
  [[ -f "$CONFIG" ]] || die "$CONFIG does not exist - run configure.sh first" 2
  for f in "${FIELDS[@]}"; do
    if [[ "$f" == "#"* ]]; then printf '\n# %s\n' "${f#\#}"; continue; fi
    IFS='|' read -r name type _ _ <<< "$f"
    if is_secret_type "$type" && [[ -n "${!name:-}" && "$name" != ETCD_CLUSTER_TOKEN ]]; then
      printf '%s=%s\n' "$name" '********'
    else
      printf '%s=%s\n' "$name" "${!name:-}"
    fi
  done
  for key in "${EXTRA_ORDER[@]}"; do printf '%s\n' "${EXTRA[$key]}"; done
  exit 0
fi

# ---------------------------------------------------------------- field handling
# Preserve existing/explicit local sources; do not silently discard old configurations.
if [[ -z "${BINARIES_AVAILABLE:-}" ]]; then
  for key in PG_SOURCE PATRONI_SOURCE ETCD_SOURCE HAPROXY_SOURCE KEEPALIVED_SOURCE; do
    [[ "$key" != PG_SOURCE || ( "${PG_INSTALLED_BOTH:-no}" != yes && "${PG_REPLICATION_CONFIGURED:-no}" != yes ) ]] || continue
    [[ -z "${!key:-}" ]] || BINARIES_AVAILABLE=yes
  done
fi
if [[ -f "$CONFIG" && -z "${YUM_ONLY:-}" ]]; then
  YUM_ONLY=yes
  log_warn 'Legacy configuration has no download policy: defaulting to approved YUM/DNF repositories. Explicit YUM_ONLY=no is required for legacy upstream downloads.'
fi

default_for() {   # NAME STATIC_DEFAULT
  case "$1" in
    SSH_IDENTITY) echo "$HOME/.ssh/id_ed25519" ;;
    *) echo "$2" ;;
  esac
  return 0
}

generated_value() {   # TYPE
  if [[ "$1" == secret && "${PG_REPLICATION_CONFIGURED:-no}" == yes ]]; then
    case "${name:-}" in
      PG_SUPERUSER_PASSWORD|PG_REPLICATION_PASSWORD) return 0 ;;
      PATRONI_RESTAPI_PASSWORD) [[ -n "${PG_STANDALONE_SERVICE:-}" ]] || return 0 ;;
    esac
  fi
  case "$1" in
    secret) generate_secret 24 ;;
    vrrppass) generate_secret 8 ;;
    token) echo "pgha-etcd-$(generate_secret 12)" ;;
  esac
  return 0
}

# A typed local path may be relative or start with ~: make it absolute.
absolute_path() {
  local p="${1/#\~/$HOME}"
  [[ -z "$p" || "$p" == /* ]] && { printf '%s' "$p"; return 0; }
  if [[ -e "$p" ]]; then
    printf '%s/%s' "$(cd "$(dirname "$p")" && pwd)" "$(basename "$p")"
  else
    printf '%s/%s' "$PWD" "$p"
  fi
}

field_problem() {   # NAME TYPE VALUE -> prints a description of the problem
  local v="$3"
  case "$2" in
    name)     is_name "$v" || echo "letters, digits, '.', '_', '-' (max 63, starting with a letter or digit)" ;;
    ip)       is_ipv4 "$v" || echo "an IPv4 address is required" ;;
    port)     is_port "$v" || echo "a TCP port 1-65535 is required" ;;
    prefix)   { is_uint "$v" && (( v >= 1 && v <= 32 )); } || echo "1-32 expected" ;;
    user)     [[ "$v" =~ ^[A-Za-z_][A-Za-z0-9._@-]{0,63}$ ]] || echo "invalid username" ;;
    sshpass)  [[ "$v" != *$'\n'* ]] || echo "must be a single line" ;;
    file)     [[ "$v" == /* && "$v" != *$'\n'* ]] || echo "an absolute path is required" ;;
    yesno)    is_yes_no "$v" || echo "'yes' or 'no'" ;;
    major)    [[ "$v" =~ ^[0-9]+$ ]] || echo "a major version number (e.g. 17)" ;;
    version)  is_version "$v" || echo "a version number (e.g. 4.1.5)" ;;
    path)     is_abs_path "$v" || echo "an absolute path without spaces is required" ;;
    optpath)  [[ -z "$v" ]] || is_abs_path "$v" || echo "empty or an absolute path without spaces" ;;
    optip)    [[ -z "$v" ]] || is_ipv4 "$v" || echo "empty or an IPv4 address" ;;
    optunit)  [[ -z "$v" || "$v" =~ ^[A-Za-z0-9][A-Za-z0-9_.@-]*\.service$ ]] || echo 'empty or an explicit systemd .service name' ;;
    secret)
      if [[ -z "$v" && "${PG_REPLICATION_CONFIGURED:-no}" == yes ]]; then
        echo 'existing replication requires the current credential; it is not generated or rotated'
      else
        is_secret "$v" || echo "12-128 characters: letters, digits and . _ @ % + = , ^ ~ -"
      fi ;;
    vrrppass) [[ "$v" =~ ^[A-Za-z0-9]{1,8}$ ]] || echo "1-8 letters/digits (VRRP limit)" ;;
    token)    is_name "$v" || echo "letters, digits, '.', '_', '-'" ;;
    src_pg)     source_problem pg "$v" "${PG_VERSION:-}" || true ;;
    src_wheels) source_problem wheels "$v" "${PATRONI_VERSION:-}" || true ;;
    src_etcd)   source_problem etcd "$v" "${ETCD_VERSION:-}" || true ;;
    src_rpm)    local pkg="${1%_SOURCE}"; source_problem rpm "$v" "${pkg,,}" || true ;;
    src_tls)    source_problem tls "$v" "$(tls_required_files "${PG_SSL_ENABLED:-no}" "${ETCD_TLS_ENABLED:-no}")" || true ;;
    pgbin)      pg_bin_dir_problem "$v" "${PG_SOURCE:-}" "${PG_VERSION:-}" || true ;;
    pgdata)     pg_dir_problem PG_DATA_DIR "$v" "${PG_BIN_DIR:-}" || true ;;
    pgwal)      pg_dir_problem PG_WAL_DIR "$v" "${PG_BIN_DIR:-}" PG_DATA_DIR "${PG_DATA_DIR:-}" || true ;;
  esac
}

# Explanation shown before the question of a REQUIRED PostgreSQL path.
path_hint() {   # NAME
  case "$1" in
    PG_BIN_DIR)
      if [[ "${PG_INSTALLED_BOTH:-no}" == yes || "${PG_REPLICATION_CONFIGURED:-no}" == yes ]]; then
        echo '  Enter the ACTUAL existing PostgreSQL bin directory on both servers; no PostgreSQL download will be attempted.'
        return 0
      fi
      case "$(pg_source_kind "${PG_SOURCE:-}")" in
        repository) echo "  PG_SOURCE is empty = PostgreSQL from the PGDG repository: the packages install into /usr/pgsql-${PG_VERSION}/bin."
                    echo "  (Another directory is only possible for an installation that already exists there, or with binaries/source code in PG_SOURCE.)" ;;
        rpm) echo "  PG_SOURCE = RPM packages ($PG_SOURCE): RPMs always install into /usr/pgsql-${PG_VERSION}/bin - enter that directory."
             echo "  (For another directory provide binaries or source code in PG_SOURCE instead.)" ;;
        *) echo "  PG_SOURCE contains binaries or source code: they are installed into the parent of this directory,"
           echo "  e.g. /opt/postgresql/${PG_VERSION}/bin -> installation directory /opt/postgresql/${PG_VERSION}." ;;
      esac ;;
    PG_DATA_DIR) echo "  The database files of pg-node-01 and pg-node-02 (same path on both). It must be empty or not exist yet"
                 echo "  (an existing database is never overwritten). A dedicated file system with enough space is recommended." ;;
  esac
  return 0
}

read_secret() {   # PROMPT -> sets ANSWER (asks twice for a newly typed value)
  local first second
  while true; do
    read -r -s -p "$1: " first; echo
    [[ -z "$first" ]] && { ANSWER=""; return 0; }
    read -r -s -p "  Repeat to confirm: " second; echo
    [[ "$first" == "$second" ]] && { ANSWER="$first"; return 0; }
    echo "  The values do not match. Please try again."
  done
}

problems=()
current_section=""
for f in "${FIELDS[@]}"; do
  if [[ "$f" == "#"* ]]; then
    current_section="${f#\#}"
    [[ $INTERACTIVE == 1 ]] && printf '\n=== %s\n' "$current_section"
    continue
  fi
  IFS='|' read -r name type question static_default <<< "$f"
  if [[ "$name" == PG_SOURCE && ( "${PG_INSTALLED_BOTH:-no}" == yes || "${PG_REPLICATION_CONFIGURED:-no}" == yes ) ]]; then
    PG_SOURCE=''
    log_info 'Skipping PostgreSQL download/binary source: existing installation must be verified on BOTH servers'
    continue
  fi
  if [[ "$type" == src_* && "$name" != TLS_SOURCE_DIR && "${BINARIES_AVAILABLE:-no}" == no ]]; then
    [[ -z "${!name:-}" ]] || problems+=("$name is set: select BINARIES_AVAILABLE=yes to preserve and use it")
    printf -v "$name" '%s' "${!name:-}"
    continue
  fi
  # Stage only once, after SSH settings and before validating component sources.
  if [[ "$name" == PG_VERSION && "${BINARIES_AVAILABLE:-no}" == yes && -n "${BINARY_SOURCE_DIR:-}" ]]; then
    media_bundle_prepare || die 'Cannot use the software bundle; no deployment attempted' 2
  fi
  if [[ "$name" == BINARY_SOURCE_HOST || "$name" == BINARY_SOURCE_DIR ]]; then
    if [[ "${BINARIES_AVAILABLE:-no}" == no ]]; then
      [[ -z "${!name:-}" ]] || die "$name requires BINARIES_AVAILABLE=yes" 2
      printf -v "$name" '%s' ''
      continue
    fi
  fi
  current="${!name-}"
  if [[ -z "$current" && "$type" != sshpass && "$type" != src_* && "$type" != optpath ]]; then
    current="$(default_for "$name" "$static_default")"
  fi
  if [[ $INTERACTIVE == 1 && -z "${CLI[$name]+x}" && "$type" != pgbin && "$type" != pgdata && "$type" != pgwal ]]; then
    while true; do
      case "$type" in
        sshpass)
          read_secret "$question for '$SSH_USER' [$([[ -n "$current" ]] && echo 'Enter = keep current' || echo 'Enter = none, SSH key login already works')]"
          answer="${ANSWER:-$current}" ;;
        secret|vrrppass)
          hint='Enter = generate'
          [[ "$type" != secret || "${PG_REPLICATION_CONFIGURED:-no}" != yes ]] || hint='enter the CURRENT credential; no rotation'
          [[ -z "$current" ]] || hint='Enter = keep current'
          read_secret "$question [$hint]"
          answer="${ANSWER:-$current}"
          [[ -z "$answer" ]] && answer="$(generated_value "$type")" ;;
        *)
          [[ "$type" == pg* ]] && path_hint "$name"
          shown="$current"
          [[ -z "$shown" && "$type" =~ ^(ip|pgbin|pgdata)$ ]] && shown="required"
          read -r -p "$question [$shown]: " answer
          [[ -z "$answer" ]] && answer="$current"
          [[ "$type" == src_* && "$answer" == "-" ]] && answer=""   # '-' clears a source path
          [[ "$type" == src_* ]] && answer="$(absolute_path "$answer")"
          [[ "$type" == pg* && "$answer" != / ]] && answer="${answer%/}"
          [[ -z "$answer" && "$type" == token ]] && answer="$(generated_value "$type")" ;;
      esac
      problem="$(field_problem "$name" "$type" "$answer")"
      [[ -z "$problem" ]] && break
      echo "  Invalid value for $name: $problem"
      [[ "$type" == src_* ]] && echo "  Enter a correct path, or '-' to download it from the internet instead."
    done
    current="$answer"
    if [[ "$name" == PG_REPLICATION_CONFIGURED && "$current" == yes ]]; then
      PG_INSTALLED_BOTH=yes
      log_info 'Existing replication implies PostgreSQL is installed on both machines; both claims will be verified'
    fi
    [[ "$type" == src_* && -n "$current" ]] && echo "  -> will be copied from $current"
    [[ "$type" == src_* && -z "$current" ]] && echo "  -> will be downloaded from the internet by the servers"
    [[ "$type" == pgbin ]] && echo "  -> $(pg_bin_dir_note "$current" "${PG_SOURCE:-}" "$PG_VERSION")"
  else
    [[ "$type" == src_* ]] && current="$(absolute_path "$current")"
    [[ "$type" == pg* && "$current" != / ]] && current="${current%/}"
    [[ -z "$current" ]] && current="$(generated_value "$type")"
    problem="$(field_problem "$name" "$type" "$current")"
    [[ -z "$problem" ]] || problems+=("$name: $problem")
  fi
  printf -v "$name" '%s' "$current"
done
[[ "$PG_REPLICATION_CONFIGURED" != yes ]] || PG_INSTALLED_BOTH=yes
if [[ "$BINARIES_AVAILABLE" == no ]]; then
  for key in PG_SOURCE PATRONI_SOURCE ETCD_SOURCE HAPROXY_SOURCE KEEPALIVED_SOURCE; do
    [[ -z "${!key}" ]] || problems+=("$key is set: select BINARIES_AVAILABLE=yes to preserve and use it")
  done
fi
[[ -z "$BINARY_SOURCE_HOST" || -n "$BINARY_SOURCE_DIR" ]] || problems+=('BINARY_SOURCE_HOST requires BINARY_SOURCE_DIR')
if [[ ${#problems[@]} -gt 0 ]]; then
  printf '  %s\n' "${problems[@]}" >&2
  die "${#problems[@]} invalid value(s) - fix them and run configure.sh again" 2
fi
for key in PG_SOURCE PATRONI_SOURCE ETCD_SOURCE HAPROXY_SOURCE KEEPALIVED_SOURCE TLS_SOURCE_DIR; do
  if [[ "$key" == PG_SOURCE && "$PG_INSTALLED_BOTH" == yes ]]; then
    log_info 'PG_SOURCE: skipped - verify and reuse PostgreSQL on both servers; no download'
  elif [[ -n "${!key}" ]]; then
    log_ok "$key: content verified - deploy.sh copies it from ${!key}"
  elif [[ "$key" == TLS_SOURCE_DIR ]]; then
    log_info "$key: empty - deploy.sh creates an internal CA when TLS is enabled"
  else
    log_info "$key: empty - the servers download it from the internet"
  fi
done
if [[ "$PG_INSTALLED_BOTH" == yes ]]; then
  log_info "PostgreSQL programs : required existing installation at $PG_BIN_DIR (both servers)"
else
  log_info "PostgreSQL programs : $(pg_bin_dir_note "$PG_BIN_DIR" "$PG_SOURCE" "$PG_VERSION")"
fi
log_info "PostgreSQL data     : $PG_DATA_DIR   WAL: $PG_WAL_DIR   (on $PG_PRIMARY_IP and $PG_SECONDARY_IP)"

# ---------------------------------------------------------------- write the file
quote() { if [[ "$1" != *"'"* ]]; then printf "'%s'" "$1"; else printf '%q' "$1"; fi; }

write_config() {
  local tmp f name type question
  umask 077
  mkdir -p "$(dirname "$CONFIG")"
  tmp="$(mktemp "$CONFIG.XXXXXX")"
  {
    echo "# pgha.conf - deployment configuration of prod_scripts/deploy.sh (PostgreSQL HA cluster)."
    echo "# Written by configure.sh on $(date '+%Y-%m-%d %H:%M:%S'). Contains passwords: keep mode 600, never commit."
    echo "# Change values with: bash configure.sh  (or edit this file, then run configure.sh to validate)."
    for f in "${FIELDS[@]}"; do
      if [[ "$f" == "#"* ]]; then printf '\n# ---- %s\n' "${f#\#}"; continue; fi
      IFS='|' read -r name type question _ <<< "$f"
      printf '# %s\n%s=%s\n' "$question" "$name" "$(quote "${!name}")"
    done
    printf '\n# ---- Advanced settings\n'
    echo "# Any other variable of server-scripts/configuration/cluster.env.example may be added below"
    echo "# (e.g. PG_PORT, HAPROXY_WRITE_PORT, PATRONI_TTL, KEEPALIVED_ROUTER_ID); defaults apply otherwise."
    for name in "${EXTRA_ORDER[@]}"; do printf '%s\n' "${EXTRA[$name]}"; done
  } > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$CONFIG"
  log_ok "Configuration written: $CONFIG (mode 600)"
}
write_config

# ---------------------------------------------------------------- validate the cluster values
check_dir="$(mktemp -d)"
trap 'rm -rf "$check_dir"' EXIT
if bash "$PROD/configuration/collect-infrastructure-config.sh" --non-interactive --env-file "$CONFIG" \
     --output-dir "$check_dir/out" "PG_SOURCE_PATH=$PG_SOURCE" > "$check_dir/log" 2>&1; then
  grep -E '\[WARN' "$check_dir/log" || true
  log_ok "All cluster values validated (server-scripts/configuration/collect-infrastructure-config.sh)"
else
  grep -E '\[(ERROR|WARN)' "$check_dir/log" || cat "$check_dir/log"
  die "The configuration was saved but is NOT valid - correct the value(s) above with configure.sh" 2
fi

cat <<EOF

Next step - deploy the whole cluster from this server:
  bash $HERE/deploy.sh                  (add --validate-only to only check SSH and the servers)
EOF
