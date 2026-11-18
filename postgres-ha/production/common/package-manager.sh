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
pkg_install() {
  local missing=() p
  for p in "$@"; do
    rpm -q "$p" >/dev/null 2>&1 || missing+=("$p")
  done
  if [[ ${#missing[@]} -eq 0 ]]; then
    log_info "Packages already installed: $*"
    return 0
  fi
  log_info "Installing packages: ${missing[*]}"
  if ! dnf -y install "${missing[@]}"; then
    log_warn "dnf install failed - refreshing the repository metadata and retrying"
    dnf -y makecache --refresh && dnf -y install "${missing[@]}" \
      || die "Could not install: ${missing[*]}. Check the dnf repositories (output above)" 1
  fi
  log_ok "Installed: ${missing[*]}"
}

# ensure_commands COMMAND:PACKAGE... : installs the package of every missing command automatically.
ensure_commands() {
  local item pkgs=()
  for item in "$@"; do
    command -v "${item%%:*}" >/dev/null 2>&1 || pkgs+=("${item#*:}")
  done
  [[ ${#pkgs[@]} -eq 0 ]] && return 0
  log_warn "Missing tools - installing automatically: $(printf '%s\n' "${pkgs[@]}" | sort -u | tr '\n' ' ')"
  pkg_install $(printf '%s\n' "${pkgs[@]}" | sort -u)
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
