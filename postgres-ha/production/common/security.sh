#!/usr/bin/env bash
# security.sh - privileges, configuration-file protection, users, safe file updates,
# confirmations, SELinux and firewalld helpers.

require_root() {
  [[ $EUID -eq 0 ]] || { echo "ERROR: this script must be run as root (use sudo)." >&2; exit 2; }
}

# check_secret_file FILE : configuration files contain passwords -> root-owned, mode 600/400.
check_secret_file() {
  local owner mode
  read -r owner mode < <(stat -c '%U %a' "$1")
  [[ "$owner" == root ]] || die "$1 must be owned by root (found: $owner). Fix: chown root:root $1" 2
  [[ "$mode" == 600 || "$mode" == 400 ]] || die "$1 contains secrets and must have mode 600 (found: $mode). Fix: chmod 600 $1" 2
}

# ensure_user NAME HOME SHELL : creates a system group+user when missing.
# The home directory is not created here (service directories are created by the scripts).
ensure_user() {
  local name="$1" home="$2" shell="$3"
  getent group "$name" >/dev/null || groupadd --system "$name"
  if id "$name" >/dev/null 2>&1; then
    log_info "OS user '$name' already exists"
  else
    useradd --system --gid "$name" --home-dir "$home" --no-create-home --shell "$shell" "$name"
    log_ok "Created OS user '$name'"
  fi
}

# backup_file FILE : copies FILE to FILE.bak.<timestamp> when it exists.
backup_file() {
  if [[ -e "$1" ]]; then
    local backup
    backup="$1.bak.$(date +%Y%m%d%H%M%S)"
    cp -p "$1" "$backup"
    log_info "Backup created: $backup"
  fi
}

# install_content DEST MODE OWNER:GROUP < content
# Writes DEST only when the content changed (existing file is backed up first).
# Sets PGHA_FILE_CHANGED=1 when the file was written, 0 when it was already up to date.
PGHA_FILE_CHANGED=0
install_content() {
  local dest="$1" mode="$2" owner="$3" tmp
  tmp="$(mktemp)"
  cat > "$tmp"
  if [[ -f "$dest" && "$(sha256sum < "$tmp")" == "$(sha256sum < "$dest")" ]]; then
    rm -f "$tmp"
    chmod "$mode" "$dest"; chown "$owner" "$dest"
    PGHA_FILE_CHANGED=0
    log_info "Unchanged: $dest"
    return 0
  fi
  mkdir -p "$(dirname "$dest")"
  backup_file "$dest"
  install -m "$mode" -o "${owner%%:*}" -g "${owner##*:}" "$tmp" "$dest"
  rm -f "$tmp"
  PGHA_FILE_CHANGED=1
  log_ok "Written: $dest"
}

# confirm QUESTION : yes/no confirmation; --yes answers automatically.
confirm() {
  [[ "${PGHA_ASSUME_YES:-0}" == 1 ]] && { log_info "$1 -> yes (--yes)"; return 0; }
  [[ -t 0 ]] || die "Confirmation required ('$1'). Re-run interactively or with --yes" 2
  local answer
  read -r -p "$1 [yes/no]: " answer
  [[ "$answer" == yes ]]
}

# generate_secret [LENGTH] : random alphanumeric secret.
generate_secret() {
  local s=""
  while [[ ${#s} -lt ${1:-24} ]]; do
    s+="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9')"
  done
  printf '%s' "${s:0:${1:-24}}"
}

selinux_enforcing() {
  command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce)" == Enforcing ]]
}

# selinux_label_dir DIR TYPE : persistent SELinux file context (only when SELinux is enforcing).
selinux_label_dir() {
  selinux_enforcing || return 0
  pkg_install policycoreutils-python-utils
  semanage fcontext -a -t "$2" "$1(/.*)?" 2>/dev/null || semanage fcontext -m -t "$2" "$1(/.*)?"
  restorecon -R "$1"
  log_ok "SELinux context $2 applied to $1"
}

firewalld_active() {
  systemctl is-active --quiet firewalld 2>/dev/null
}

# firewalld_allow_ports PORT/PROTO... : opens ports when firewalld is running.
firewalld_allow_ports() {
  if ! firewalld_active; then
    log_info "firewalld is not running - no firewall changes made (ensure ports $* are allowed)"
    return 0
  fi
  local p
  for p in "$@"; do
    firewall-cmd --quiet --permanent --add-port="$p"
  done
  firewall-cmd --quiet --reload
  log_ok "firewalld: allowed $*"
}
