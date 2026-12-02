#!/usr/bin/env bash
# Non-disruptive configuration/authorization refusal tests. No SSH/DB access occurs.
set -Eeuo pipefail
umask 077
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
assert_refusal() {
  local title=$1 expected=$2 rc=0
  shift 2
  "$@" > "$work/output" 2>&1 || rc=$?
  [[ "$rc" == "$expected" ]] || { cat "$work/output"; echo "FAIL: $title (exit $rc)"; exit 1; }
  echo "PASS: $title"
}
fixture() {
  cat > "$work/input.conf" <<EOF
PG_VERSION='18'
PG_EDITION='edb'
PG_BIN_DIR='/usr/edb/as18/bin'
PG_REPLICATION_CONFIGURED='$1'
PG_STANDALONE_SERVICE='$2'
EOF
  chmod 600 "$work/input.conf"
}
fixture no pgha-postgresql.service
assert_refusal 'adoption without existing replication' 2 bash "$root/deploy.sh" --config "$work/input.conf" --adopt-existing --validate-only
fixture yes ''
assert_refusal 'adoption without explicit standalone service' 2 bash "$root/deploy.sh" --config "$work/input.conf" --adopt-existing --validate-only
fixture yes patroni.service
assert_refusal 'Patroni cannot be the standalone service' 2 bash "$root/deploy.sh" --config "$work/input.conf" --adopt-existing --validate-only
fixture yes '../unexpected.service'
assert_refusal 'service path traversal rejected' 2 bash "$root/deploy.sh" --config "$work/input.conf" --adopt-existing --validate-only
fixture yes 'postgresql;reboot.service'
assert_refusal 'service shell metacharacters rejected' 2 bash "$root/deploy.sh" --config "$work/input.conf" --adopt-existing --validate-only
echo 'PASS: 5 adoption authorization/configuration refusals (no SSH or database operations)'