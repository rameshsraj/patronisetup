#!/usr/bin/env bash
# setup-passwordless-ssh.sh
# Run FIRST, on the main (administration) server, as the user that will operate the cluster
# (normally root). Sets up and validates passwordless (key-based) SSH from this server to all
# seven cluster servers:
#   1. asks for the 7 server IPs (or reads them from --env-file / IP_VARIABLE=IP arguments)
#   2. asks whether username and password are the SAME on all servers or DIFFERENT per server
#   3. checks that every server answers on the SSH port
#   4. creates an ed25519 key pair on this server if none exists
#   5. installs the public key on each server that does not accept it yet (one password login)
#   6. validates key-only login (BatchMode) and reports hostname, OS and root/sudo access
# Passwords are read without echo, are never written to disk or put on a command line, and are
# only requested for servers that do not accept the key yet. Re-running is safe (no duplicates).
#
# Usage:
#   bash setup-passwordless-ssh.sh [--env-file FILE] [--same-credentials | --different-credentials]
#        [--user NAME] [--ssh-port N] [--identity FILE] [--check-only] [--non-interactive]
#        [IP_VARIABLE=IP ...]
#   IP variables (same names as cluster.env): ETCD_NODE_01_IP ETCD_NODE_02_IP ETCD_NODE_03_IP
#     PG_PRIMARY_IP PG_SECONDARY_IP HAPROXY_NODE_01_IP HAPROXY_NODE_02_IP
#   --env-file FILE         read the IP variables from FILE (e.g. generated/cluster.env)
#   --same-credentials      one username/password for all servers (--user NAME implies this)
#   --different-credentials ask for username and password per server
#   --ssh-port N            SSH port of all servers (default 22)
#   --identity FILE         private key to use/create (default ~/.ssh/id_ed25519)
#   --check-only            only validate existing passwordless access, change nothing
#   --non-interactive       no prompts: needs all IPs, --user NAME and, when a key must be
#                           installed, the password in the environment variable PGHA_SSH_PASSWORD
# Examples:
#   bash setup-passwordless-ssh.sh
#   bash setup-passwordless-ssh.sh --env-file generated/cluster.env --same-credentials --user root
#   bash setup-passwordless-ssh.sh --env-file generated/cluster.env --check-only --user root
# Exit codes: 0 all servers OK, 1 at least one server failed, 2 usage/configuration error.
set -Eeuo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
source "$HERE/../common/logging.sh"
source "$HERE/../common/validation.sh"
source "$HERE/../common/network-check.sh"

# ROLE|IP_VARIABLE
SERVERS=(
  "etcd-node-01|ETCD_NODE_01_IP"
  "etcd-node-02|ETCD_NODE_02_IP"
  "etcd-node-03|ETCD_NODE_03_IP"
  "pg-node-01|PG_PRIMARY_IP"
  "pg-node-02|PG_SECONDARY_IP"
  "haproxy-node-01|HAPROXY_NODE_01_IP"
  "haproxy-node-02|HAPROXY_NODE_02_IP"
)
IP_VARS=()
for entry in "${SERVERS[@]}"; do IP_VARS+=("${entry#*|}"); done

usage() { sed -n '2,/^set /{/^#/s/^# \{0,1\}//p}' "$0"; }
is_ip_var() { [[ " ${IP_VARS[*]} " == *" $1 "* ]]; }
is_username() { [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9._@-]{0,63}$ ]]; }

# ---------------------------------------------------------------- arguments
ENV_FILE=""
CRED_MODE=""
SAME_USER=""
SSH_PORT=22
IDENTITY="$HOME/.ssh/id_ed25519"
CHECK_ONLY=0
INTERACTIVE=1
declare -A CLI_IP=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file) ENV_FILE="${2:?--env-file requires a file}"; shift 2 ;;
    --same-credentials) CRED_MODE=same; shift ;;
    --different-credentials) CRED_MODE=different; shift ;;
    --user) SAME_USER="${2:?--user requires a name}"; shift 2 ;;
    --ssh-port) SSH_PORT="${2:?--ssh-port requires a port}"; shift 2 ;;
    --identity) IDENTITY="${2:?--identity requires a file}"; shift 2 ;;
    --check-only) CHECK_ONLY=1; shift ;;
    --non-interactive) INTERACTIVE=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *=*) is_ip_var "${1%%=*}" || die "Unknown variable: ${1%%=*} (see --help)" 2
         CLI_IP["${1%%=*}"]="${1#*=}"; shift ;;
    *) die "Unknown argument: $1 (see --help)" 2 ;;
  esac
done
[[ $INTERACTIVE == 1 && ! -t 0 ]] && die "No terminal available - use --non-interactive" 2
is_port "$SSH_PORT" || die "Invalid --ssh-port: $SSH_PORT" 2
[[ -z "$SAME_USER" ]] || is_username "$SAME_USER" || die "Invalid --user: $SAME_USER" 2
[[ -n "$SAME_USER" && -z "$CRED_MODE" ]] && CRED_MODE=same
[[ $CRED_MODE == different && -n "$SAME_USER" ]] && die "--user cannot be combined with --different-credentials" 2
command -v ssh >/dev/null 2>&1 || die "The ssh client is not installed on this server (dnf install openssh-clients)" 2

# Reads VAR from an env file WITHOUT executing the file (it may also contain secrets/commands).
env_file_value() {   # FILE VAR
  local line
  line="$(grep -E "^[[:space:]]*(export[[:space:]]+)?$2=" "$1" | tail -n 1)" || return 0
  line="${line#*=}"
  line="${line%%#*}"
  printf '%s' "${line//[\"\'[:space:]]/}"
}

declare -A FILE_IP=()
if [[ -n "$ENV_FILE" ]]; then
  [[ -f "$ENV_FILE" ]] || die "Env file not found: $ENV_FILE" 2
  for var in "${IP_VARS[@]}"; do FILE_IP[$var]="$(env_file_value "$ENV_FILE" "$var")"; done
  log_info "Loaded server IPs from $ENV_FILE"
fi

# ---------------------------------------------------------------- server IPs
declare -A IP_OF=()
[[ $INTERACTIVE == 1 ]] && echo "Enter the IP address of each server (Enter keeps the value shown in brackets)."
for entry in "${SERVERS[@]}"; do
  IFS='|' read -r role var <<< "$entry"
  value="${CLI_IP[$var]:-${FILE_IP[$var]:-}}"
  if [[ $INTERACTIVE == 1 && -z "${CLI_IP[$var]:-}" ]]; then
    while true; do
      read -r -p "  $role ($var) [$value]: " answer
      answer="${answer:-$value}"
      is_ipv4 "$answer" && break
      echo "    Invalid IPv4 address. Please try again."
    done
    value="$answer"
  fi
  is_ipv4 "$value" || die "Invalid or missing IP for $role: $var='$value'" 2
  printf -v "$var" '%s' "$value"
  IP_OF[$role]="$value"
done
require_distinct "${IP_VARS[@]}"

# ---------------------------------------------------------------- credentials
if [[ -z "$CRED_MODE" ]]; then
  [[ $INTERACTIVE == 1 ]] || die "--non-interactive requires --user NAME (same credentials on all servers)" 2
  echo
  echo "Are the SSH username and password the same on all ${#SERVERS[@]} servers?"
  echo "  1) Yes - one username and password for all servers"
  echo "  2) No  - enter the username and password for each server"
  while true; do
    read -r -p "Choice [1]: " answer
    case "${answer:-1}" in
      1) CRED_MODE=same; break ;;
      2) CRED_MODE=different; break ;;
      *) echo "  Enter 1 or 2." ;;
    esac
  done
fi
[[ $CRED_MODE == different && $INTERACTIVE == 0 ]] && die "--different-credentials needs a terminal (per-server prompts)" 2

ask_username() {   # PROMPT DEFAULT -> prints the username
  local answer
  while true; do
    read -r -p "$1 [$2]: " answer
    answer="${answer:-$2}"
    is_username "$answer" && { printf '%s' "$answer"; return 0; }
    echo "    Invalid username." >&2
  done
}

declare -A USER_OF=() PASS_OF=()
if [[ $CRED_MODE == same ]]; then
  [[ -n "$SAME_USER" ]] || { [[ $INTERACTIVE == 1 ]] || die "--user NAME is required" 2; SAME_USER="$(ask_username "SSH username for all servers" root)"; }
  for role in "${!IP_OF[@]}"; do USER_OF[$role]="$SAME_USER"; done
else
  previous=root
  for entry in "${SERVERS[@]}"; do
    role="${entry%%|*}"
    USER_OF[$role]="$(ask_username "  SSH username for $role (${IP_OF[$role]})" "$previous")"
    previous="${USER_OF[$role]}"
  done
fi
SAME_PASS="${PGHA_SSH_PASSWORD:-}"
unset PGHA_SSH_PASSWORD

# Password for ROLE: same mode asks once (lazily), different mode asks per server.
password_for() {   # ROLE [FORCE_PROMPT]
  local role="$1" pw
  if [[ -z "${2:-}" ]]; then
    [[ -n "${PASS_OF[$role]:-}" ]] && { PW="${PASS_OF[$role]}"; return 0; }
    [[ $CRED_MODE == same && -n "$SAME_PASS" ]] && { PW="$SAME_PASS"; return 0; }
  fi
  [[ $INTERACTIVE == 1 ]] || { log_error "No password available for $role (set PGHA_SSH_PASSWORD)"; return 1; }
  if [[ $CRED_MODE == same && -z "${2:-}" ]]; then
    read -r -s -p "SSH password for user '$SAME_USER' (all servers): " pw; echo
    SAME_PASS="$pw"
  else
    read -r -s -p "SSH password for ${USER_OF[$role]}@${IP_OF[$role]} ($role): " pw; echo
  fi
  [[ -n "$pw" ]] || { log_error "Empty password for $role"; return 1; }
  PASS_OF[$role]="$pw"
  PW="$pw"
}

# ---------------------------------------------------------------- SSH helpers
SSH_COMMON=(-p "$SSH_PORT" -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new
  -o ServerAliveInterval=5 -o ServerAliveCountMax=3 -o LogLevel=ERROR)
SSH_KEY_OPTS=("${SSH_COMMON[@]}" -i "$IDENTITY" -o IdentitiesOnly=yes -o BatchMode=yes
  -o PreferredAuthentications=publickey -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no)
# shellcheck disable=SC2054  # the comma is part of the option value
SSH_PASSWORD_OPTS=("${SSH_COMMON[@]}" -o PubkeyAuthentication=no
  -o PreferredAuthentications=keyboard-interactive,password -o NumberOfPasswordPrompts=1)

ASKPASS_DIR=""
PASSWORD_METHOD=""
cleanup() { [[ -n "$ASKPASS_DIR" ]] && rm -rf "$ASKPASS_DIR"; return 0; }
trap cleanup EXIT

# OpenSSH 8.4+ can take the password from an askpass helper (SSH_ASKPASS_REQUIRE=force);
# older clients need sshpass. Both read the password from the environment, never from argv.
choose_password_method() {
  [[ -n "$PASSWORD_METHOD" ]] && return 0
  local v
  v="$(ssh -V 2>&1)"
  if [[ "$v" =~ OpenSSH_(for_Windows_)?([0-9]+)\.([0-9]+) ]] &&
     (( BASH_REMATCH[2] > 8 || (BASH_REMATCH[2] == 8 && BASH_REMATCH[3] >= 4) )); then
    PASSWORD_METHOD=askpass
    # not in /tmp: hardened servers (CIS) mount /tmp noexec and the helper must be executable
    ASKPASS_DIR="$(mktemp -d "${HOME:-/root}/.pgha-askpass.XXXXXX")"
    chmod 700 "$ASKPASS_DIR"
    cat > "$ASKPASS_DIR/askpass" <<'EOF'
#!/bin/sh
printf '%s\n' "$PGHA_SSH_SECRET"
EOF
    chmod 700 "$ASKPASS_DIR/askpass"
  elif command -v sshpass >/dev/null 2>&1; then
    PASSWORD_METHOD=sshpass
  else
    die "Password login needs OpenSSH 8.4+ or sshpass on this server ($v). Install sshpass (dnf install sshpass) and re-run." 2
  fi
  log_info "Password login method: $PASSWORD_METHOD"
}

ssh_with_password() {   # PASSWORD USER IP REMOTE_COMMAND  (stdin is forwarded)
  case "$PASSWORD_METHOD" in
    askpass) PGHA_SSH_SECRET="$1" SSH_ASKPASS="$ASKPASS_DIR/askpass" SSH_ASKPASS_REQUIRE=force \
               ssh "${SSH_PASSWORD_OPTS[@]}" "$2@$3" "$4" ;;
    sshpass) SSHPASS="$1" sshpass -e ssh "${SSH_PASSWORD_OPTS[@]}" "$2@$3" "$4" ;;
  esac
}

ssh_with_key() {   # USER IP REMOTE_COMMAND
  ssh "${SSH_KEY_OPTS[@]}" "$1@$2" "$3" < /dev/null
}

# OpenSSH 9.8+ sshd (PerSourcePenalties, e.g. RHEL 10) drops EVERY connection from an address
# for a while after failed logins, for example after a mistyped password. ssh then fails before
# authentication. ssh_retry_dropped ROLE COMMAND... runs COMMAND (output in SSH_OUT) and retries
# while the server drops the connection, for at most PGHA_SSH_DROP_WAIT seconds (wall clock).
SSH_DROP_WAIT="${PGHA_SSH_DROP_WAIT:-300}"
PREAUTH_DROP='kex_exchange_identification|Connection reset by|Connection closed by [^ ]+ port [0-9]+'
ssh_retry_dropped() {
  local role="$1" end=$((SECONDS + SSH_DROP_WAIT)) rc warned=0
  shift
  while true; do
    rc=0
    SSH_OUT="$("$@" 2>&1)" || rc=$?
    if (( rc != 255 )) || ! grep -Eq "$PREAUTH_DROP" <<< "$SSH_OUT"; then return "$rc"; fi
    if (( SECONDS >= end )); then
      log_error "[$role] ${IP_OF[$role]} still closes SSH connections from this server after ${SSH_DROP_WAIT}s (sshd penalty after failed logins, MaxStartups or a firewall)"
      return "$rc"
    fi
    if (( warned == 0 )); then
      log_warn "[$role] ${IP_OF[$role]} closes SSH connections from this server before login - sshd blocks an address for a while after failed logins (PerSourcePenalties). Waiting up to ${SSH_DROP_WAIT}s"
      warned=1
    fi
    sleep 10
  done
}

# Remote (POSIX sh): append the public key read from stdin to ~/.ssh/authorized_keys once.
INSTALL_KEY_CMD="$(cat <<'EOF'
umask 077; d="$HOME/.ssh"; f="$d/authorized_keys"
IFS= read -r key || [ -n "$key" ] || exit 9
mkdir -p "$d" && touch "$f" || exit 1
if ! grep -qxF "$key" "$f"; then
  if [ -s "$f" ] && [ -n "$(tail -c 1 "$f")" ]; then echo >> "$f"; fi
  printf '%s\n' "$key" >> "$f" || exit 1
fi
chmod 700 "$d" && chmod 600 "$f" || exit 1
if command -v restorecon >/dev/null 2>&1; then restorecon -R "$d" >/dev/null 2>&1 || true; fi
EOF
)"

# Remote (POSIX sh): hostname | OS | root access (root, sudo = passwordless sudo, none)
VALIDATE_CMD='. /etc/os-release 2>/dev/null
if [ "$(id -u)" = 0 ]; then a=root; elif sudo -n true 2>/dev/null; then a=sudo; else a=none; fi
printf "%s|%s|%s\n" "$(hostname)" "${PRETTY_NAME:-unknown}" "$a"'

# ---------------------------------------------------------------- local key pair
if [[ ! -f "$IDENTITY" ]]; then
  [[ $CHECK_ONLY == 0 ]] || die "Key $IDENTITY does not exist - run without --check-only first" 2
  mkdir -p "$(dirname "$IDENTITY")"
  chmod 700 "$(dirname "$IDENTITY")"
  ssh-keygen -q -t ed25519 -N '' -C "pgha-admin@$(hostname)" -f "$IDENTITY"
  log_ok "Created SSH key pair: $IDENTITY"
elif [[ ! -f "$IDENTITY.pub" ]]; then
  ssh-keygen -y -f "$IDENTITY" > "$IDENTITY.pub"
  log_ok "Recreated public key: $IDENTITY.pub"
else
  log_info "Using existing SSH key: $IDENTITY"
fi
PUBKEY="$(head -n 1 "$IDENTITY.pub")"
[[ "$PUBKEY" =~ ^(ssh-|ecdsa-|sk-) ]] || die "$IDENTITY.pub does not contain an OpenSSH public key" 2

# ---------------------------------------------------------------- per-server processing
declare -A STATUS_OF=() HOST_OF=() OS_OF=() ADMIN_OF=()
failures=0

install_key_once() { ssh_with_password "$PW" "$user" "$ip" "$INSTALL_KEY_CMD" <<< "$PUBKEY"; }

install_key() {   # ROLE -> 0 when the key was installed
  local role="$1" ip="${IP_OF[$1]}" user="${USER_OF[$1]}" attempt out force=""
  choose_password_method
  for attempt in 1 2 3; do
    password_for "$role" $force || return 1
    if ssh_retry_dropped "$role" install_key_once; then
      log_ok "[$role] public key installed for $user@$ip"
      return 0
    fi
    out="$SSH_OUT"
    if [[ "$out" == *"IDENTIFICATION HAS CHANGED"* || "$out" == *"Host key verification failed"* ]]; then
      STATUS_OF[$role]="HOST KEY MISMATCH"
      log_error "[$role] host key of $ip differs from ~/.ssh/known_hosts. Verify the server, then remove the old key: ssh-keygen -R $ip"
      return 1
    fi
    if [[ "$out" == *"ssh_askpass"* ]]; then
      log_error "[$role] the password helper could not run ($ASKPASS_DIR, noexec file system?): $out"
      return 1
    fi
    if [[ "$out" != *"Permission denied"* ]]; then
      log_error "[$role] key installation failed: ${out:-ssh exit code without message}"
      return 1
    fi
    log_warn "[$role] password login refused for $user@$ip (attempt $attempt of 3)"
    [[ $INTERACTIVE == 1 ]] || break
    unset "PASS_OF[$role]"
    force=force
  done
  STATUS_OF[$role]="AUTH FAILED"
  log_error "[$role] wrong password, or password login disabled for $user (PasswordAuthentication / PermitRootLogin prohibit-password)"
  return 1
}

log_step "Checking ${#SERVERS[@]} servers from $(hostname) (SSH port $SSH_PORT)"
for entry in "${SERVERS[@]}"; do
  role="${entry%%|*}"
  ip="${IP_OF[$role]}"
  user="${USER_OF[$role]}"
  if ! tcp_check "$ip" "$SSH_PORT" 5; then
    STATUS_OF[$role]="UNREACHABLE"
    log_error "[$role] $ip:$SSH_PORT is not reachable (server down, sshd stopped, firewall or routing)"
    failures=$((failures + 1)); continue
  fi
  if ssh_retry_dropped "$role" ssh_with_key "$user" "$ip" true; then
    STATUS_OF[$role]="OK (already)"
  elif [[ $CHECK_ONLY == 1 ]]; then
    STATUS_OF[$role]="NO KEY ACCESS"
    log_error "[$role] passwordless login as $user@$ip does not work"
    failures=$((failures + 1)); continue
  elif install_key "$role"; then
    if ssh_with_key "$user" "$ip" true >/dev/null 2>&1; then
      STATUS_OF[$role]="OK (key installed)"
    else
      STATUS_OF[$role]="KEY REJECTED"
      log_error "[$role] key installed but not accepted: check sshd PubkeyAuthentication/AuthorizedKeysFile and that $user's home directory is not group/world-writable"
      failures=$((failures + 1)); continue
    fi
  else
    STATUS_OF[$role]="${STATUS_OF[$role]:-KEY INSTALL FAILED}"
    failures=$((failures + 1)); continue
  fi
  if info="$(ssh_with_key "$user" "$ip" "$VALIDATE_CMD" 2>/dev/null)"; then
    IFS='|' read -r "HOST_OF[$role]" "OS_OF[$role]" "ADMIN_OF[$role]" <<< "$info"
    log_ok "[$role] $user@$ip passwordless: hostname=${HOST_OF[$role]} root-access=${ADMIN_OF[$role]}"
  else
    STATUS_OF[$role]="VALIDATION FAILED"
    log_error "[$role] key login works but the validation command failed"
    failures=$((failures + 1))
  fi
done
PASS_OF=()
SAME_PASS=""

# ---------------------------------------------------------------- summary
echo
printf '%-16s %-15s %-12s %-19s %-20s %-6s %s\n' ROLE IP USER STATUS HOSTNAME ROOT OS
for entry in "${SERVERS[@]}"; do
  role="${entry%%|*}"
  printf '%-16s %-15s %-12s %-19s %-20s %-6s %s\n' "$role" "${IP_OF[$role]}" "${USER_OF[$role]}" \
    "${STATUS_OF[$role]}" "${HOST_OF[$role]:--}" "${ADMIN_OF[$role]:--}" "${OS_OF[$role]:--}"
done
echo

no_root=0
for role in "${!ADMIN_OF[@]}"; do [[ "${ADMIN_OF[$role]}" == none ]] && no_root=$((no_root + 1)); done
(( no_root == 0 )) || log_warn "$no_root server(s) have neither root login nor passwordless sudo: the setup scripts must run as root there"
log_info "Host keys seen for the first time were stored in ~/.ssh/known_hosts - verify them with: ssh-keygen -lF <ip>"
(( failures == 0 )) || die "$failures of ${#SERVERS[@]} server(s) failed - fix the errors above and re-run (safe to repeat)" 1
log_ok "Passwordless SSH works from $(hostname) to all ${#SERVERS[@]} servers"
