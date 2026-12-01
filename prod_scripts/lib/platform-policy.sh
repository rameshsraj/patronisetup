#!/usr/bin/env bash
# Read-only platform policy. Source this library; it performs no checks at load time.
# No ID_LIKE, environment overrides, or os-release shell evaluation are used.

platform_policy_problem() { printf 'Platform policy: %s\n' "$*" >&2; return 1; }

# platform_validate POLICY [OS_RELEASE_FILE [ARCH]]
# Explicit inputs allow fixture testing. Production callers should use
# platform_require_production (no arguments); Rocky is ONLY an opt-in simulation.
platform_validate() {
  local policy="${1:-rhel9}" file="${2:-/etc/os-release}" arch line key value
  local os_id='' version='' seen_id=0 seen_version=0
  arch="${3-$(uname -m)}"
  case "$policy" in
    rhel9|rocky9-simulation) ;;
    *) platform_policy_problem "unknown policy '$policy'"; return 1 ;;
  esac
  [[ -f "$file" && -r "$file" ]] || { platform_policy_problem "cannot read $file"; return 1; }
  # Parse just the two literal fields. Never source a potentially supplied fixture.
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
      ID=*|VERSION_ID=*)
        key="${line%%=*}"; value="${line#*=}"
        if [[ "$value" == \"*\" || "$value" == \'*\' ]]; then
          value="${value:1:${#value}-2}"
        fi
        if [[ "$key" == ID ]]; then
          (( seen_id == 0 )) || { platform_policy_problem 'duplicate ID'; return 1; }
          seen_id=1; os_id="$value"
        else
          (( seen_version == 0 )) || { platform_policy_problem 'duplicate VERSION_ID'; return 1; }
          seen_version=1; version="$value"
        fi ;;
    esac
  done < "$file"
  [[ "$version" =~ ^9\.(0|[1-9][0-9]*)$ ]] || { platform_policy_problem "VERSION_ID must be 9.x, found '$version'"; return 1; }
  case "$policy:$os_id" in
    rhel9:rhel|rocky9-simulation:rocky) ;;
    *) platform_policy_problem "policy $policy rejects ID='$os_id' (ID_LIKE is not identity)"; return 1 ;;
  esac
  [[ "$arch" == x86_64 ]] || { platform_policy_problem "requires x86_64, found '$arch'"; return 1; }
  command -v rpm >/dev/null 2>&1 || { platform_policy_problem 'rpm is required'; return 1; }
  command -v dnf >/dev/null 2>&1 || { platform_policy_problem 'dnf is required'; return 1; }
  if [[ "$policy" == rocky9-simulation ]]; then
    printf 'Rocky Linux %s x86_64: EL9 simulation only; NOT actual RHEL\n' "$version"
  else
    printf 'RHEL %s x86_64: production platform policy satisfied\n' "$version"
  fi
}

platform_require_production() {
  (( $# == 0 )) || { platform_policy_problem 'production check takes no overrides'; return 1; }
  platform_validate rhel9 /etc/os-release "$(uname -m)"
}

platform_require_rocky_simulation() {
  (( $# == 0 )) || { platform_policy_problem 'simulation check takes no overrides'; return 1; }
  platform_validate rocky9-simulation /etc/os-release "$(uname -m)"
}