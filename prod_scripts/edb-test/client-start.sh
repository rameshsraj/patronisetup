#!/usr/bin/env bash
# Test client only; invoked explicitly by test-common.ps1, never by deploy.sh.
set -Eeuo pipefail
umask 077
[[ -r /test-config/pgha.conf && -r /test-config/ca.crt ]]
[[ -d /vendor-rpms/repodata && -d /evidence ]]
# No vendor credentials, binary extraction, unsigned packages, or repository fallback.
rpm --import /vendor-rpms/edb-signing-key.asc /vendor-rpms/pgdg-signing-key.asc
timeout --kill-after=5 600 dnf -qy --disablerepo='*' \
  --enablerepo=baseos,appstream,extras,pgha-verified-vendor-mirror \
  --setopt=gpgcheck=1 --setopt=localpkg_gpgcheck=1 \
  --setopt=timeout=15 --setopt=retries=2 install edb-as18-server-client-18.7.0 \
  >/tmp/pgha-client-install.log 2>&1 || { echo 'Signed client installation failed (details retained inside client).'; exit 1; }
[[ $(rpm -q --qf '%{VERSION}' edb-as18-server-client) == 18.7.0 ]]
/usr/edb/as18/bin/psql --version > /evidence/client-version.txt
rpm -q --qf '%{NAME}|%{VERSION}|%{RELEASE}|%{ARCH}\n' edb-as18-server-client > /evidence/client-package.txt
printf 'ready\n' > /evidence/client.ready
# PID 1 lifetime is controlled by the suite; --init reaps child processes.
exec tail -f /dev/null