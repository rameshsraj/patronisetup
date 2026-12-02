#!/usr/bin/env bash
# Render/validate against the actual installed Patroni without changing live configs.
# Isolated fixture only. Tests the final adoption YAML, including permanent-slot retention.
set -Eeuo pipefail
umask 077
[[ -f /.dockerenv && $(hostname) == pg-node-01 && -f /var/lib/pgha/adoption-pgha-adopted/complete ]] || exit 3
source /opt/pgha/common/common.sh
source /opt/pgha/common/postgres.sh
source /opt/pgha/configuration/postgres-primary.env
fixture_root=$(mktemp -d /var/tmp/pgha-adoption-render.XXXXXX)
trap 'rm -rf -- "$fixture_root"' EXIT
chown "$PG_OS_USER:$PG_OS_USER" "$fixture_root"
install -m 600 -o "$PG_OS_USER" -g "$PG_OS_USER" "$PATRONI_CONF_DIR/postgresql.base.conf" "$fixture_root/postgresql.base.conf"
install -m 600 -o "$PG_OS_USER" -g "$PG_OS_USER" "$PATRONI_CONF_DIR/pg_hba.conf" "$fixture_root/pg_hba.conf"
PATRONI_CONF_DIR=$fixture_root
PGHA_ADOPTION_GUARD=yes
PGHA_ADOPTION_SLOTS=pg_node_02
# Validation needs to know live ports belong to Patroni. Never reload the real service.
systemctl() { if [[ "${1:-}" == reload ]]; then return 0; else command systemctl "$@"; fi; }
for test_role in primary secondary; do
  patroni_configure "$PG_PRIMARY_HOSTNAME" "$PG_PRIMARY_IP" "$test_role"
  /opt/edb/patroni/venv/bin/python3 - "$fixture_root/patroni.yml" "$test_role" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
assert d['bootstrap']['method'] == 'existing_only'
assert d['bootstrap']['existing_only']['command'] == '/bin/false'
assert d['postgresql']['create_replica_methods'] == ['existing_only']
assert d['postgresql']['existing_only']['command'] == '/bin/false'
assert d['bootstrap']['dcs']['slots']['pg_node_02']['type'] == 'physical'
assert d['tags']['nofailover'] == (sys.argv[2] != 'primary')
assert d['postgresql']['authentication']['replication']['sslmode'] == 'verify-full'
assert d['postgresql']['remove_data_directory_on_rewind_failure'] is False
assert d['postgresql']['remove_data_directory_on_diverged_timelines'] is False
print('PASS: guarded adoption YAML for ' + sys.argv[2])
PY
done