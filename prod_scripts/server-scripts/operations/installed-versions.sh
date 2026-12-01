#!/usr/bin/env bash
# Read-only installed binary inventory. Does not initialize the common library,
# install packages, source credentials, restart services, or change configuration.
# Usage: bash installed-versions.sh ROLE [PG_BIN_DIR [PATRONI_INSTALL_DIR [ETCD_BIN_DIR]]]
# ROLE: etcd-node-01/02/03, pg-node-01/02, haproxy-node-01/02, or all (discovery).
set -Eeuo pipefail
role="${1:-all}"
pg_bin="${2:-/usr/edb/as18/bin}"
pg_server="$pg_bin/postgres"
[[ "$pg_bin" != /usr/edb/as*/bin ]] || pg_server="$pg_bin/edb-postgres"
patroni_dir="${3:-/opt/patroni}"
etcd_bin="${4:-/usr/local/bin}"
failed=0
host="$(hostname)"
printf '# Observed UTC: %s; host: %s; architecture: %s\n' "$(date -u +%FT%TZ)" "$host" "$(uname -m)"
grep -E '^(ID|VERSION_ID|PRETTY_NAME)=' /etc/os-release || true
printf 'HOST\tCOMPONENT\tINSTALLED_VERSION\tBINARY\tSERVICE_STATE\tRPM\n'

probe() {
  local component="$1" binary="$2" service="$3" argument="$4" text version state package target
  if [[ ! -x "$binary" ]]; then
    printf '%s\t%s\tNOT_INSTALLED\t%s\tunknown\tunknown\n' "$host" "$component" "$binary"
    [[ "$role" == all ]] || failed=1
    return 0
  fi
  if text="$(timeout 15 "$binary" "$argument" 2>&1)"; then
    case "$component" in
      etcd) version="$(awk '/^etcd Version:/ {print $3; exit}' <<< "$text")" ;;
      *) version="$(sed -n '1p' <<< "$text" | tr '\t\r' '  ')" ;;
    esac
  else
    version=QUERY_FAILED; failed=1
  fi
  [[ -n "$version" ]] || { version=UNKNOWN; failed=1; }
  state="$(systemctl is-active "$service" 2>/dev/null)" || true
  state="${state:-unavailable}"
  target="$(readlink -f "$binary")"
  package="$(rpm -qf --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' "$target" 2>/dev/null)" || package=non-RPM
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$host" "$component" "$version" "$binary" "$state" "$package"
}

case "$role" in
  etcd-node-0[123]) probe etcd "$etcd_bin/etcd" etcd --version ;;
  pg-node-0[12]) probe PostgreSQL "$pg_server" patroni --version
    probe Patroni "$patroni_dir/bin/patroni" patroni --version ;;
  haproxy-node-0[12]) probe HAProxy /usr/sbin/haproxy haproxy -v
    probe Keepalived /usr/sbin/keepalived keepalived --version ;;
  all) probe PostgreSQL "$pg_server" patroni --version
    probe Patroni "$patroni_dir/bin/patroni" patroni --version
    probe etcd "$etcd_bin/etcd" etcd --version
    probe HAProxy /usr/sbin/haproxy haproxy -v
    probe Keepalived /usr/sbin/keepalived keepalived --version ;;
  *) echo "Unknown role: $role" >&2; exit 2 ;;
esac
exit "$failed"