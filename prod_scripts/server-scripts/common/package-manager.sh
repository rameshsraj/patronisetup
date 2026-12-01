#!/usr/bin/env bash
# package-manager.sh - OS detection and package installation (RHEL family, dnf).

OS_ID=""
OS_MAJOR=""
ARCH="$(uname -m)"

detect_os() {
  [[ -r /etc/os-release ]] || die "Cannot read /etc/os-release - unsupported operating system" 2
  # shellcheck disable=SC1091
  source /etc/os-release
  OS_ID="$ID"
  OS_MAJOR="${VERSION_ID%%.*}"
  case " $ID ${ID_LIKE:-} " in
    *" rhel "*|*" centos "*|*" fedora "*) ;;
    *) die "Unsupported OS: $PRETTY_NAME. Supported: RHEL, Rocky Linux, AlmaLinux, Oracle Linux 8/9/10" 2 ;;
  esac
  [[ "$OS_MAJOR" =~ ^(8|9|10)$ ]] || die "Unsupported OS version: $PRETTY_NAME (supported major versions: 8, 9, 10)" 2
  command -v dnf >/dev/null || die "dnf not found" 2
  log_info "Operating system: $PRETTY_NAME ($ARCH)"
}

# pkg_install PACKAGE... : installs only the packages that are missing - automatically, no prompt.
# A failed installation is retried once after refreshing the repository metadata.
pkg_manager() {
  if command -v dnf >/dev/null 2>&1; then dnf "$@"
  elif command -v yum >/dev/null 2>&1; then yum "$@"
  else die 'Neither DNF nor YUM is available' 2; fi
}

# Resolve a package name OR an RPM capability (e.g. /usr/bin/etcdctl).
# Fail closed on metadata/network errors; never add repositories or disable signatures.
pkg_require_available() {
  local spec="$1"
  if ! pkg_manager -q list --available "$spec" >/dev/null 2>&1 \
      && ! pkg_manager -q provides "$spec" >/dev/null 2>&1; then
    log_warn "Cannot locate $spec; refreshing approved repository metadata once"
    pkg_manager -q makecache --refresh \
      || die "Repository metadata unavailable while resolving $spec; check network, subscriptions and repository credentials" 2
    pkg_manager -q list --available "$spec" >/dev/null 2>&1 \
      || pkg_manager -q provides "$spec" >/dev/null 2>&1 \
      || die "Approved YUM/DNF repositories do not provide $spec; supply trusted media or an approved repository" 2
  fi
  log_info "Resolved through approved YUM/DNF repositories: $spec"
}

pkg_install() {
  local missing=() p installed
  # A failed RPM database query must not be interpreted as all software missing.
  installed="$(rpm -qa --qf '%{NAME}\n')" || die 'Cannot inspect installed RPM database' 2
  for p in "$@"; do
    if grep -qxF -- "$p" <<< "$installed" || rpm -q --whatprovides "$p" >/dev/null 2>&1; then
      log_info "Already installed: $p (preserved)"
    else
      pkg_require_available "$p"
      missing+=("$p")
    fi
  done
  if [[ ${#missing[@]} -eq 0 ]]; then
    log_info "Packages already installed: $*"
    return 0
  fi
  log_info "Installing packages: ${missing[*]}"
  if ! pkg_manager -y --setopt=gpgcheck=1 --setopt='*.gpgcheck=1' --setopt=localpkg_gpgcheck=1 install "${missing[@]}"; then
    log_warn "dnf install failed - refreshing the repository metadata and retrying"
    pkg_manager -y makecache --refresh && pkg_manager -y --setopt=gpgcheck=1 --setopt='*.gpgcheck=1' --setopt=localpkg_gpgcheck=1 install "${missing[@]}" \
      || die "Could not install: ${missing[*]}. Check the dnf repositories (output above)" 1
  fi
  for p in "${missing[@]}"; do
    rpm -q --whatprovides "$p" >/dev/null 2>&1 || die "Package transaction completed but $p is still missing" 1
  done
  log_ok "Installed: ${missing[*]}"
}

# ensure_commands COMMAND:PACKAGE... : installs the package of every missing command automatically.
# Pinned repository packages never trigger an implicit upgrade/downgrade. On RHEL 9,
# yum is the DNF frontend; use DNF directly and enforce repository signature checks.
pkg_install_exact() { # NAME VERSION
  local name="$1" version="$2" installed
  installed="$(rpm -qa --qf '%{NAME}|%{VERSION}\n')" || die 'Cannot query installed RPMs' 2
  installed="$(awk -F '|' -v n="$name" '$1 == n {print $2}' <<< "$installed")"
  if [[ -n "$installed" ]]; then
    [[ "$installed" == "$version" ]] || die "$name $installed already installed; requested $version. Maintenance approval required" 3
    log_ok "$name $installed already installed - preserved"
    return 0
  fi
  pkg_require_available "$name-$version"
  pkg_manager -y --setopt=gpgcheck=1 --setopt='*.gpgcheck=1' --setopt=localpkg_gpgcheck=1 install "$name-$version" \
    || die "YUM/DNF failed installing $name-$version (check repository access, signatures and dependencies)" 1
  [[ "$(rpm -q --qf '%{VERSION}' "$name")" == "$version" ]] || die "Installed $name version differs from $version" 1
}

pkg_link_executable() { # RPM_NAME SYSTEM_PATH EXPECTED_PATH
  local owner
  [[ -x "$2" ]] || die "Repository package $1 did not provide executable $2" 2
  owner="$(rpm -qf --qf '%{NAME}' "$2")" || die "$2 is not owned by an RPM" 2
  [[ "$owner" == "$1" ]] || die "$2 belongs to $owner, not $1" 2
  [[ "$2" != "$3" ]] || return 0
  if [[ -e "$3" || -L "$3" ]]; then
    [[ "$(readlink -f "$3")" == "$(readlink -f "$2")" ]] || die "Refusing to replace existing executable $3" 3
  else
    install -d -m 0755 "$(dirname "$3")"
    ln -s "$2" "$3"
  fi
}

# Find an executable from the installed package's actual file list, not an assumed
# /usr/bin path. A split-package capability is resolved by DNF when needed.
pkg_find_executable() { # PACKAGE COMMAND
  local listing f found=()
  listing="$(rpm -ql "$1")" || die "Cannot inspect file list for $1" 2
  while IFS= read -r f; do
    [[ "$f" == */bin/"$2" || "$f" == */sbin/"$2" ]] || continue
    [[ ! -x "$f" ]] || found+=("$f")
  done <<< "$listing"
  (( ${#found[@]} == 1 )) || die "Expected one $2 executable in $1; found ${#found[@]}. Check approved package layout" 2
  printf '%s\n' "${found[0]}"
}

ensure_commands() {
  local item pkgs=()
  for item in "$@"; do
    command -v "${item%%:*}" >/dev/null 2>&1 || pkgs+=("${item#*:}")
  done
  [[ ${#pkgs[@]} -eq 0 ]] && return 0
  log_warn "Missing tools - installing automatically: $(printf '%s\n' "${pkgs[@]}" | sort -u | tr '\n' ' ')"
  mapfile -t pkgs < <(printf '%s\n' "${pkgs[@]}" | sort -u)
  pkg_install "${pkgs[@]}"
  for item in "$@"; do
    command -v "${item%%:*}" >/dev/null 2>&1 || die "'${item%%:*}' is still missing after installing ${item#*:}" 1
  done
}

# ensure_base_tools : the tools used by the common library on every server.
ensure_base_tools() {
  local tools=(curl:curl openssl:openssl ip:iproute ss:iproute awk:gawk sed:sed tar:tar gzip:gzip
    sha256sum:coreutils base64:coreutils timeout:coreutils stat:coreutils nproc:coreutils
    runuser:util-linux hostname:hostname getent:glibc-common ldd:glibc-common)
  [[ -x /usr/libexec/platform-python ]] || tools+=(python3:python3)
  ensure_commands "${tools[@]}"
}
