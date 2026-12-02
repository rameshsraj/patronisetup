#!/usr/bin/env bash
# Isolated two-node EDB streaming replication. No Patroni, DCS or automatic failover.
# Run inside the pg-only Compose containers; never adopts or clears existing data.
# prepare: create private credentials on PG1; transfer them privately to PG2.
# primary|standby --authorize-new: install signed EDB RPMs and initialize empty volumes.
set -Eeuo pipefail
umask 077
export LC_ALL=C
source /opt/pgha-source/common/common.sh
source /opt/pgha-source/common/postgres.sh
require_root
[[ -f /.dockerenv && ${1:-} =~ ^(prepare|primary|standby)$ ]] || die 'Expected isolated pg-only container and explicit action' 2
mode=$1
if [[ $mode == standby ]]; then node=pg-node-02; address=172.30.82.22
else node=pg-node-01; address=172.30.82.21; fi
[[ $(hostname) == "$node" ]] || die 'Unexpected container hostname' 3
ip -o -4 addr show dev eth0 | awk '{print $4}' | grep -qxF "$address/24" || die 'Unexpected isolated container IP' 3
config=/root/pgha-pgonly.env

if [[ $mode == prepare ]]; then
  [[ ! -e $config && ! -L $config ]] || die 'Credentials already exist; do not overwrite them' 3
  super_password=$(openssl rand -hex 24)
  replication_password=$(openssl rand -hex 24)
  [[ $super_password =~ ^[a-f0-9]{48}$ && $replication_password =~ ^[a-f0-9]{48}$ ]] || die 'Credential generation failed' 1
  credentials_tmp=$(mktemp /root/.pgha-pgonly-credentials.XXXXXX)
  trap 'rm -f -- "$credentials_tmp"' EXIT
  printf "PG_SUPERUSER_PASSWORD='%s'\nPG_REPLICATION_PASSWORD='%s'\n" \
    "$super_password" "$replication_password" > "$credentials_tmp"
  chmod 600 "$credentials_tmp"
  ln "$credentials_tmp" "$config"
  rm -f "$credentials_tmp"; trap - EXIT
  echo 'Private credentials generated; values not printed.'
  exit 0
fi

[[ ${2:-} == --authorize-new ]] || die 'Explicit --authorize-new required for empty-volume initialization' 2
[[ -f $config && ! -L $config && $(stat -c '%U:%a' "$config") == root:600 ]] || die 'Expected root-owned mode-600 credentials' 3
source "$config"
[[ $PG_SUPERUSER_PASSWORD =~ ^[a-f0-9]{48}$ && $PG_REPLICATION_PASSWORD =~ ^[a-f0-9]{48}$ ]] || die 'Invalid generated credential format' 2
PG_EDITION=edb; PG_VERSION=18; PG_EXACT_VERSION=18.7.0
PG_BIN_DIR=/usr/edb/as18/bin; PG_OS_USER=enterprisedb
PG_DATA_DIR=/pg/data; PG_WAL_DIR=/pg/log/activelogs; PG_PORT=5432
PG_SOURCE_PATH=''; PATRONI_CONF_DIR=/etc/patroni
[[ ! -e /etc/patroni/patroni.yml ]] || die 'Refusing a Patroni-managed host' 3
for package in edb-patroni patroni etcd haproxy keepalived; do
  ! rpm -q "$package" >/dev/null 2>&1 || die "Unexpected HA package: $package" 3
done
mountpoint -q /pg || die '/pg must be the new dedicated data volume' 3
dir_empty "$PG_DATA_DIR" && dir_empty "$PG_WAL_DIR" || die 'Data/WAL are not empty; no initialization or clone permitted' 3
[[ ! -e /etc/systemd/system/pgha-postgresql.service ]] || die 'Standalone service already configured; refusing reinitialization' 3
detect_os
[[ $OS_ID == rocky && $OS_MAJOR == 9 && $ARCH == x86_64 ]] || die 'This fixture is only for Rocky9 x86_64 containers' 3
rpm --import /vendor-rpms/edb-signing-key.asc /vendor-rpms/pgdg-signing-key.asc
pg_install
# The shared installer disables the vendor default service; this fixture uses its
# own direct PostgreSQL service, not Patroni. No vendor data directory is adopted.
systemctl mask "edb-as-${PG_VERSION}.service" >/dev/null
install -d -m 0755 /etc/pgha-pgonly

if [[ $mode == primary ]]; then
  install -d -m 0700 /root/pgha-pgonly-tls
  openssl req -x509 -newkey rsa:3072 -nodes -days 365 -sha256 \
    -subj '/CN=pgha-pgonly-test-ca' -keyout /root/pgha-pgonly-tls/ca.key \
    -out /etc/pgha-pgonly/ca.crt >/dev/null 2>&1
  openssl req -new -newkey rsa:3072 -nodes -subj '/CN=pg-node-01' \
    -keyout /etc/pgha-pgonly/server.key -out /root/pgha-pgonly-tls/server.csr >/dev/null 2>&1
  printf 'subjectAltName=DNS:pg-node-01,DNS:pg-node-02,IP:172.30.82.21,IP:172.30.82.22\nextendedKeyUsage=serverAuth\n' \
    > /root/pgha-pgonly-tls/server.ext
  openssl x509 -req -in /root/pgha-pgonly-tls/server.csr -days 365 -sha256 \
    -CA /etc/pgha-pgonly/ca.crt -CAkey /root/pgha-pgonly-tls/ca.key -CAcreateserial \
    -extfile /root/pgha-pgonly-tls/server.ext -out /etc/pgha-pgonly/server.crt >/dev/null 2>&1
  pwfile=$(mktemp /run/pgha-init-password.XXXXXX)
  trap 'rm -f -- "${pwfile:-}"' EXIT
  printf '%s\n' "$PG_SUPERUSER_PASSWORD" > "$pwfile"
  chown "$PG_OS_USER:$PG_OS_USER" "$pwfile"; chmod 600 "$pwfile"
  runuser -u "$PG_OS_USER" -- "$PG_BIN_DIR/initdb" -D "$PG_DATA_DIR" \
    --waldir="$PG_WAL_DIR" --username="$PG_OS_USER" --pwfile="$pwfile" \
    --auth-local=peer --auth-host=scram-sha-256 --encoding=UTF8 --locale=C.UTF-8 --data-checksums
  rm -f "$pwfile"; trap - EXIT
else
  # CA/server certificate and key must have been transferred from this test's
  # primary, not generated independently. The CA private key stays on PG1 only.
  [[ ! -e /root/pgha-pgonly-tls/ca.key ]] || die 'CA private key must not be copied to standby' 3
  for f in ca.crt server.crt server.key; do
    [[ -s /etc/pgha-pgonly/$f && ! -L /etc/pgha-pgonly/$f ]] || die "Missing TLS file: $f" 3
  done
fi
openssl verify -CAfile /etc/pgha-pgonly/ca.crt /etc/pgha-pgonly/server.crt
chmod 644 /etc/pgha-pgonly/ca.crt /etc/pgha-pgonly/server.crt
chown "$PG_OS_USER:$PG_OS_USER" /etc/pgha-pgonly/server.key
chmod 600 /etc/pgha-pgonly/server.key

if [[ $mode == standby ]]; then
  printf '172.30.82.21:5432:replication:replicator:%s\n' "$PG_REPLICATION_PASSWORD" > /etc/pgha-pgonly/replication.pgpass
  chown "$PG_OS_USER:$PG_OS_USER" /etc/pgha-pgonly/replication.pgpass
  chmod 600 /etc/pgha-pgonly/replication.pgpass
  runuser -u "$PG_OS_USER" -- "$PG_BIN_DIR/pg_basebackup" \
    --dbname='host=172.30.82.21 port=5432 user=replicator application_name=pg-node-02 sslmode=verify-full sslrootcert=/etc/pgha-pgonly/ca.crt passfile=/etc/pgha-pgonly/replication.pgpass connect_timeout=5' \
    -D "$PG_DATA_DIR" --waldir="$PG_WAL_DIR" --wal-method=stream --checkpoint=fast \
    --write-recovery-conf --create-slot --slot=pg_node_02 --no-password
  [[ -f $PG_DATA_DIR/standby.signal ]] || die 'Base backup did not write standby.signal' 1
fi

cat > /etc/pgha-pgonly/postgresql.conf <<EOF
data_directory = '$PG_DATA_DIR'
hba_file = '/etc/pgha-pgonly/pg_hba.conf'
listen_addresses = '$address'
port = 5432
unix_socket_directories = '/run/postgresql'
cluster_name = 'pgha-pgonly'
wal_level = replica
max_wal_senders = 10
max_replication_slots = 10
wal_keep_size = '256MB'
max_slot_wal_keep_size = '1GB'
hot_standby = on
password_encryption = 'scram-sha-256'
ssl = on
ssl_cert_file = '/etc/pgha-pgonly/server.crt'
ssl_key_file = '/etc/pgha-pgonly/server.key'
ssl_ca_file = '/etc/pgha-pgonly/ca.crt'
ssl_min_protocol_version = 'TLSv1.2'
logging_collector = off
EOF
cat > /etc/pgha-pgonly/pg_hba.conf <<'EOF'
local all all peer
hostssl replication replicator 172.30.82.22/32 scram-sha-256
hostssl all enterprisedb 172.30.82.21/32 scram-sha-256
hostssl all enterprisedb 172.30.82.22/32 scram-sha-256
EOF
chmod 644 /etc/pgha-pgonly/postgresql.conf /etc/pgha-pgonly/pg_hba.conf
cat > /etc/systemd/system/pgha-postgresql.service <<'EOF'
[Unit]
Description=Standalone EDB PostgreSQL streaming-replication test
After=network.target
[Service]
Type=simple
User=enterprisedb
Group=enterprisedb
RuntimeDirectory=postgresql
RuntimeDirectoryMode=0755
ExecStart=/usr/edb/as18/bin/edb-postgres -D /pg/data -c config_file=/etc/pgha-pgonly/postgresql.conf
KillSignal=SIGINT
KillMode=mixed
TimeoutStopSec=120
Restart=on-failure
RestartSec=5
LimitNOFILE=65536
UMask=0077
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now pgha-postgresql
until_at=$((SECONDS + 120))
until runuser -u "$PG_OS_USER" -- "$PG_BIN_DIR/pg_isready" -h /run/postgresql -p 5432 >/dev/null 2>&1; do
  (( SECONDS < until_at )) || die 'PostgreSQL readiness deadline exceeded; preserve files for inspection' 1
  systemctl is-active --quiet pgha-postgresql || die 'PostgreSQL service failed; inspect journal' 1
done
if [[ $mode == primary ]]; then
  # Values are generated hex only, validated above; no credentials on argv or logs.
  runuser -u "$PG_OS_USER" -- "$PG_BIN_DIR/psql" -X -q -v ON_ERROR_STOP=1 -h /run/postgresql -p 5432 -d template1 <<SQL
SET log_statement = 'none';
SET log_min_duration_statement = -1;
CREATE ROLE replicator WITH LOGIN REPLICATION PASSWORD '$PG_REPLICATION_PASSWORD';
SELECT 'CREATE DATABASE postgres' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname='postgres')\gexec
SQL
fi
pg_verify_binaries
pg_prepare_directories
expected_recovery=f
[[ $mode != standby ]] || expected_recovery=t
[[ $(pg_sql_local 'SELECT pg_is_in_recovery();') == "$expected_recovery" ]] || die 'Unexpected primary/standby role' 1
pg_sql_local 'SELECT pg_is_in_recovery(), system_identifier FROM pg_control_system();'
echo "PASS: $node standalone PostgreSQL initialized; no Patroni/DCS installed."
echo 'Run verify.ps1 -VerifyData after both nodes are initialized to verify streaming and committed-data replay.'