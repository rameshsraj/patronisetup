#!/usr/bin/env bash
# Disposable container only. No credentials in this mirror or its metadata.
set -Eeuo pipefail
[[ -f /.dockerenv && -d /vendor-rpms ]] || exit 2
rpm --import /vendor-rpms/edb-signing-key.asc /vendor-rpms/pgdg-signing-key.asc
for package in /vendor-rpms/*.rpm; do
  output="$(rpm -Kv "$package")"
  printf '%s\n' "$output"
  grep -q 'Signature.*: OK' <<< "$output"
  ! grep -Eq 'NOKEY|NOT OK|BAD|UNSIGNED' <<< "$output"
done
dnf -y --setopt=gpgcheck=1 install createrepo_c gnupg2
gpg --show-keys --with-fingerprint /vendor-rpms/edb-signing-key.asc /vendor-rpms/pgdg-signing-key.asc
createrepo_c /vendor-rpms
cd /vendor-rpms
sha256sum -- *.rpm > SHA256SUMS
echo 'PASS: signed vendor RPMs authenticated; test-only file repository prepared'