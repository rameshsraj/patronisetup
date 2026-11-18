# Configuration guide

All settings are collected **once**, on the administration workstation, by
`production/configuration/collect-infrastructure-config.sh`. It validates the values and writes
one configuration file per server role. No script contains IP addresses, ports or paths.

## 1. Collect and generate

```bash
cd postgres-ha/production/configuration

# a) interactive: asks for every value (Enter keeps the shown default)
bash collect-infrastructure-config.sh

# b) from a prepared file (copy cluster.env.example, fill it in, keep it private)
cp cluster.env.example /secure/path/cluster.env      # edit it
bash collect-infrastructure-config.sh --env-file /secure/path/cluster.env --non-interactive

# c) individual values on the command line (win over the env file)
bash collect-infrastructure-config.sh --env-file /secure/path/cluster.env --non-interactive \
     PG_PRIMARY_IP=10.10.10.21 VIP=10.10.10.100

# optional: check that every server answers on SSH from this workstation
bash collect-infrastructure-config.sh --env-file /secure/path/cluster.env --non-interactive \
     --check-connectivity [--ssh-port 22]
```

Options: `--env-file FILE`, `--output-dir DIR` (default `production/configuration/generated`),
`--non-interactive`, `--check-connectivity`, `--ssh-port N`, `KEY=VALUE ...`, `--help`.

Value precedence: built-in defaults < `--env-file` < `KEY=VALUE` arguments.
Empty passwords, the etcd cluster token and the VRRP password are **generated** (random).
Values must not contain single quotes.

## 2. Output files

All files are mode 600 and contain secrets.

| File | Copy to | Into |
|---|---|---|
| `cluster.env` | **nowhere** - keep on the workstation (all values, input for re-generation) | - |
| `postgres-primary.env` | pg-node-01 | `<scripts>/configuration/` |
| `postgres-secondary.env` | pg-node-02 | `<scripts>/configuration/` |
| `etcd-node-01.env` / `-02` / `-03` | etcd-node-01 / -02 / -03 | `<scripts>/configuration/` |
| `haproxy-node-01.env` + `keepalived-master.env` | haproxy-node-01 | `<scripts>/configuration/` |
| `haproxy-node-02.env` + `keepalived-backup.env` | haproxy-node-02 | `<scripts>/configuration/` |

`<scripts>` is the directory where you copy the scripts on the server (e.g. `/opt/pgha`).
Each file contains `PGHA_ROLE='<role>'`; a script refuses a file of another role (exit 2), a
file readable by group/others (exit 2), and a server that does not own the role's IP (exit 3).

To re-generate later (e.g. after an IP change), run the collector again with
`--env-file cluster.env` - existing secrets are kept because they are in `cluster.env`.

## 3. Validation performed by the collector

- Types: IPv4 addresses, ports (1-65535), absolute paths, yes/no, numbers, names, versions,
  VRRP password (1-8 letters/digits), router id (1-255), priority (1-254), prefix (1-32).
- All eight IP addresses (seven servers + VIP) are different.
- `PG_PORT` != `PATRONI_REST_PORT`; etcd client port != peer port; HAProxy write != read port.
- `PG_DATA_DIR` and `PG_WAL_DIR` are separate directories (neither inside the other).
- Patroni rule: `PATRONI_LOOP_WAIT + 2 x PATRONI_RETRY_TIMEOUT <= PATRONI_TTL`.
- `KEEPALIVED_PRIORITY_MASTER` > `KEEPALIVED_PRIORITY_BACKUP`.
- The VIP is in the same subnet (`VIP_PREFIX`) as both HAProxy servers.
- Warning when PGDG packages are used and `PG_BIN_DIR` is not `/usr/pgsql-<version>/bin`.

## 4. Variables

### PostgreSQL / Patroni (files: postgres-primary.env, postgres-secondary.env)

| Variable | Default | Description |
|---|---|---|
| `CLUSTER_NAME` | pgha-cluster | Patroni cluster name (scope, etcd key prefix) |
| `PG_PRIMARY_HOSTNAME` / `PG_PRIMARY_IP` | pg-node-01 / - | Patroni member name and IP of the initial primary |
| `PG_SECONDARY_HOSTNAME` / `PG_SECONDARY_IP` | pg-node-02 / - | Patroni member name and IP of the initial replica |
| `PG_VERSION` | 17 | PostgreSQL major version |
| `PG_PORT` | 5432 | PostgreSQL port |
| `PATRONI_REST_PORT` | 8008 | Patroni REST API port (HAProxy health checks) |
| `PG_SOURCE_PATH` | (empty) | empty = PGDG repository; else path on the PG servers to RPMs, source code or prebuilt binaries (directory or .tar) |
| `PG_INSTALL_PREFIX` | /usr/pgsql-17 (packages) or /opt/postgresql/17 | installation prefix |
| `PG_BIN_DIR` | `<prefix>/bin` | PostgreSQL binaries |
| `PG_DATA_DIR` | /data/postgresql/17/data | data directory |
| `PG_WAL_DIR` | /data/postgresql/17/wal | WAL directory (outside the data directory) |
| `PG_OS_USER` | postgres | OS user, also the database superuser name |
| `PG_LOCALE` | C.UTF-8 | initdb locale |
| `PG_SUPERUSER_PASSWORD` | generated | database superuser password |
| `PG_REPLICATION_USER` / `PG_REPLICATION_PASSWORD` | replicator / generated | replication user |
| `PG_SSL_ENABLED` | no | PostgreSQL SSL (`hostssl` in pg_hba) |
| `PG_SSL_CERT_FILE` / `PG_SSL_KEY_FILE` / `PG_SSL_CA_FILE` | /etc/pgha/tls/server.crt, server.key, ca.crt | only when SSL is enabled |
| `PG_ARCHIVE_ENABLED` / `PG_ARCHIVE_COMMAND` | no / - | WAL archiving (`archive_mode`, `archive_command`) |
| `PATRONI_VERSION` | 4.1.5 | Patroni version (pip) |
| `PATRONI_INSTALL_DIR` | /opt/patroni | Python virtual environment |
| `PATRONI_CONF_DIR` | /etc/patroni | patroni.yml, pg_hba.conf, postgresql.base.conf, pgpass |
| `PATRONI_WHEEL_DIR` | (empty) | offline wheel directory (empty = PyPI) |
| `PATRONI_RESTAPI_USER` / `PATRONI_RESTAPI_PASSWORD` | patroni / generated | REST API authentication (changing requests) |
| `PATRONI_TTL` | 30 | leader lock TTL (s) |
| `PATRONI_LOOP_WAIT` | 10 | Patroni loop interval (s) |
| `PATRONI_RETRY_TIMEOUT` | 10 | etcd/PostgreSQL retry timeout (s) |
| `PATRONI_MAX_LAG_ON_FAILOVER` | 1048576 | a replica lagging more bytes is not promoted |
| `PATRONI_SYNCHRONOUS_MODE` | no | synchronous replication (see replication.md) |

The PG files also contain the three etcd IPs, `ETCD_CLIENT_PORT`, the etcd TLS client
settings and both HAProxy IPs (for `pg_hba.conf`).

### etcd (files: etcd-node-01/02/03.env)

| Variable | Default | Description |
|---|---|---|
| `ETCD_NODE_01_IP` / `_02_IP` / `_03_IP` | - | member IPs (member names: etcd-node-01..03) |
| `ETCD_CLIENT_PORT` / `ETCD_PEER_PORT` | 2379 / 2380 | ports |
| `ETCD_VERSION` | 3.6.16 | etcd version |
| `ETCD_SOURCE_PATH` | (empty) | local release archive on the etcd servers (empty = GitHub download) |
| `ETCD_BIN_DIR` / `ETCD_CONF_DIR` / `ETCD_DATA_DIR` | /usr/local/bin, /etc/etcd, /var/lib/etcd | paths |
| `ETCD_CLUSTER_TOKEN` | generated | initial cluster token |
| `ETCD_TLS_ENABLED` | no | client + peer TLS with client certificate authentication |
| `ETCD_CA_FILE` / `ETCD_CERT_FILE` / `ETCD_KEY_FILE` | /etc/pgha/tls/ca.crt, etcd.crt, etcd.key | member certificates (etcd servers) |
| `ETCD_CLIENT_CERT_FILE` / `ETCD_CLIENT_KEY_FILE` | /etc/pgha/tls/etcd-client.crt, .key | Patroni client certificate (PG servers) |

### HAProxy (files: haproxy-node-01/02.env)

| Variable | Default | Description |
|---|---|---|
| `HAPROXY_NODE_01_IP` / `HAPROXY_NODE_02_IP` | - | HAProxy server IPs |
| `HAPROXY_WRITE_PORT` | 5000 | read/write port -> primary |
| `HAPROXY_READ_PORT` | 5001 | read-only port -> replicas |
| `HAPROXY_CONFIG_PATH` | /etc/haproxy/haproxy.cfg | configuration file |

The HAProxy files also contain both PG member names/IPs, `PG_PORT` and `PATRONI_REST_PORT`.

### Keepalived (files: keepalived-master.env, keepalived-backup.env)

| Variable | Default | Description |
|---|---|---|
| `VIP` / `VIP_PREFIX` | - / 24 | virtual IP for applications |
| `VIP_INTERFACE` | eth0 | interface on both HAProxy servers (same name) |
| `KEEPALIVED_ROUTER_ID` | 51 | VRRP virtual router id, unique in the segment |
| `KEEPALIVED_PRIORITY_MASTER` / `_BACKUP` | 150 / 100 | VRRP priorities |
| `KEEPALIVED_AUTH_PASS` | generated (8 chars) | VRRP PASS authentication |
| `KEEPALIVED_PREEMPT` | yes | VIP returns to haproxy-node-01 when healthy again |
| `KEEPALIVED_CHECK_SCRIPT` | /usr/libexec/keepalived/pgha_check_haproxy.sh | HAProxy health check written by the scripts |
| `KEEPALIVED_CONFIG_PATH` | /etc/keepalived/keepalived.conf | configuration file |

## 5. Fixed locations (not configurable)

These standard operating-system locations are tied to the service units and packages:

| Path | Purpose |
|---|---|
| `/run/postgresql` | PostgreSQL Unix socket directory (created by `RuntimeDirectory` of patroni.service) |
| `/var/lib/haproxy/stats` | HAProxy stats socket (directory provided by the haproxy package) |
| `/etc/systemd/system/{etcd,patroni}.service` | systemd units written by the scripts |
| `/etc/security/limits.d/90-pgha-postgres.conf` | OS limits for `PG_OS_USER` |
| `/var/log/pgha/` | script logs (override with the environment variable `PGHA_LOG_DIR`) |

## 6. Changing configuration after deployment

1. Change the value in `cluster.env`, re-run the collector, copy the new role file(s).
2. Re-run the configure script(s) of the affected role(s). Unchanged files are left alone;
   changed files are backed up (`<file>.bak.<timestamp>`) and services are reloaded where the
   script does so (PostgreSQL `pg_ctl reload`, HAProxy reload after `haproxy -c`, Keepalived
   reload after `keepalived -t`).
3. Run the validate script(s) of the role.

Special cases:
- `PATRONI_TTL`, `PATRONI_LOOP_WAIT`, `PATRONI_RETRY_TIMEOUT`, `PATRONI_MAX_LAG_ON_FAILOVER`,
  `PATRONI_SYNCHRONOUS_MODE` are written to etcd **only at bootstrap** (`bootstrap.dcs`). Change
  them in the running cluster with
  `patronictl -c /etc/patroni/patroni.yml edit-config` (and update `cluster.env` to match).
- PostgreSQL settings that need a restart are reported by the setup script; restart with
  `patronictl -c /etc/patroni/patroni.yml restart <CLUSTER_NAME> <member>` (replica first).
- Changing IPs, ports or the cluster name of a running cluster is a migration, not a
  configuration change - plan it separately.
- The `setup-postgres-*` script can ask for installation values interactively; answers that
  differ from the file are saved back into the role file - copy the change into `cluster.env`.
