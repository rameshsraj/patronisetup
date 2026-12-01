#!/usr/bin/env bash
# Actual DNF downloads and installation, only in disposable containers. No services
# are started/stopped, no existing cluster is contacted, no failover is triggered.
set -Eeuo pipefail
[[ -f /.dockerenv || -f /run/.containerenv ]] || { echo 'Disposable container required' >&2; exit 2; }
PS="$(cd "$(dirname "$0")/.." && pwd)"
source "$PS/server-scripts/common/logging.sh"
source "$PS/server-scripts/common/package-manager.sh"
source "$PS/server-scripts/common/haproxy.sh"
source "$PS/server-scripts/common/keepalived.sh"
pkg_manager -q repolist
haproxy_install
keepalived_install
snapshot="$(rpm -qa --qf '%{NAME}|%{VERSION}|%{RELEASE}|%{ARCH}\n' | sort)"
# On rerun every required package must be skipped, even without repository access.
(
  pkg_manager() { echo 'FAIL: repeat installation accessed repositories' >&2; exit 99; }
  haproxy_install
  keepalived_install
)
[[ "$snapshot" == "$(rpm -qa --qf '%{NAME}|%{VERSION}|%{RELEASE}|%{ARCH}\n' | sort)" ]]
echo 'PASS actual signed repository installs and repeat-run RPM preservation'
HAPROXY_WRITE_PORT=5000 HAPROXY_READ_PORT=5001 PG_PORT=5432 PATRONI_REST_PORT=8008
PG_PRIMARY_HOSTNAME=pg-node-01 PG_SECONDARY_HOSTNAME=pg-node-02
PG_PRIMARY_IP=192.0.2.21 PG_SECONDARY_IP=192.0.2.22
haproxy_render_config test-node > /tmp/test-haproxy.cfg
haproxy -c -f /tmp/test-haproxy.cfg
echo 'PASS generated HAProxy configuration validated by installed binary (no service start)'
actual="$(pkg_find_executable haproxy haproxy)"
[[ "$actual" == /usr/sbin/haproxy ]]
echo 'PASS binary location discovered from actual installed RPM file list'
for spec in edb-as18-server-18.7.0-1.el9.x86_64 etcd-3.6.16 patroni-4.1.5; do
  if pkg_manager -q list --available "$spec"; then
    echo "AVAILABLE (not installed by this test): $spec"
  else
    echo "BLOCKED: $spec absent from enabled repositories; no substitute installed"
  fi
done
echo 'PASS non-disruptive repository integration; EDB installation remains unvalidated'