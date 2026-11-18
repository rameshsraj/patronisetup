# Server-wise installation

Install in this order: **etcd (3 servers) -> pg-node-01 -> pg-node-02 -> HAProxy (2 servers) ->
Keepalived (2 servers)**. Every role has **one setup script** that installs, configures, starts
and validates that role on its own server, as root. A HAProxy server runs two of them (HAProxy
and Keepalived). Every script logs to `/var/log/pgha/<script-name>.log`. Stop at the first
non-zero exit code, fix the cause (see [troubleshooting.md](troubleshooting.md)) and re-run the
same script - all scripts are safe to re-run; completed steps are detected and kept.

Exit codes: 0 = OK, 1 = failed, 2 = configuration/usage error, 3 = safety refusal.

## Step 0 - preparation (all servers)

1. Prerequisites done ([prerequisites.md](prerequisites.md)): OS, network/firewall, storage
   mounted, time sync, certificates in place (if TLS is enabled).
2. Generate the configuration on the workstation ([configuration-guide.md](configuration-guide.md)).
3. Copy the scripts to each server - **only** what that server needs, keeping the directory
   structure. Example with `/opt/pgha` as target:

| Server | Copy `production/...` | Configuration file(s) |
|---|---|---|
| etcd-node-0N | `common/`, `operations/`, `etcd-node-0N/` | `etcd-node-0N.env` |
| pg-node-01 | `common/`, `operations/`, `postgres-primary/` | `postgres-primary.env` |
| pg-node-02 | `common/`, `operations/`, `postgres-secondary/` | `postgres-secondary.env` |
| haproxy-node-01 | `common/`, `operations/`, `haproxy-node-01/`, `keepalived-master/` | `haproxy-node-01.env`, `keepalived-master.env` |
| haproxy-node-02 | `common/`, `operations/`, `haproxy-node-02/`, `keepalived-backup/` | `haproxy-node-02.env`, `keepalived-backup.env` |

```bash
# from the workstation, e.g. for pg-node-01 (10.10.10.21):
ssh root@10.10.10.21 'install -d -m 0700 /opt/pgha/configuration'
scp -r production/common production/operations production/postgres-primary root@10.10.10.21:/opt/pgha/
scp production/configuration/generated/postgres-primary.env root@10.10.10.21:/opt/pgha/configuration/
ssh root@10.10.10.21 'chown -R root:root /opt/pgha && chmod 600 /opt/pgha/configuration/*.env'
```

Scripts must have Unix (LF) line endings. The `setup-postgres-*` scripts let you review
the installation values interactively; switchover and clone ask for confirmation. `--yes`
answers these normal questions (useful for non-interactive runs) but never authorizes a
bootstrap or a resync. A non-interactive clone requires `--authorize-clone`.

## Step 1 - etcd-node-01, etcd-node-02, etcd-node-03

Run the setup script on the members one after the other (install, configure, start, validate):

```bash
cd /opt/pgha
sudo bash etcd-node-01/setup-etcd-node-01.sh   # on etcd-node-01: waits up to 60 s for a second
                                               # member, then exits 0 "validation skipped"
sudo bash etcd-node-02/setup-etcd-node-02.sh   # on etcd-node-02: quorum is formed, validated
sudo bash etcd-node-03/setup-etcd-node-03.sh   # on etcd-node-03: validated
sudo bash etcd-node-01/setup-etcd-node-01.sh   # on etcd-node-01 again: now validated
sudo bash operations/check-etcd-quorum.sh      # 3 healthy members, one Raft leader
```

## Step 2 - pg-node-01 (initial primary)

```bash
cd /opt/pgha
sudo bash postgres-primary/setup-postgres-primary.sh --authorize-bootstrap
```

Steps: pre-flight safety checks, install PostgreSQL, configure PostgreSQL, install Patroni,
configure Patroni, bootstrap (Patroni runs initdb) or start, validate.
The pre-flight runs **before anything is changed**. A NEW cluster is created only when the
cluster does not exist in etcd; it is refused (exit 3) when a leader exists, Patroni runs on
either PostgreSQL node, or the data/WAL directory is not empty. Without `--authorize-bootstrap`
the script asks you to type the cluster name. When the cluster already exists, the same command
only starts and validates this member (`--authorize-bootstrap` is then ignored).

## Step 3 - pg-node-02 (initial replica)

pg-node-01 must be the healthy leader.

```bash
cd /opt/pgha
sudo bash postgres-secondary/setup-postgres-secondary.sh --authorize-clone
```

The pre-flight requires the cluster in etcd (else exit 3). The node is cloned (pg_basebackup)
only into an **empty** data directory and only with `--authorize-clone` (or an interactive
confirmation). Existing data of the same cluster is started as is; data of another cluster or
unexpected files stop the script (exit 3). Validation: streaming, slot, lag, marker row.

Check from either PG server:

```bash
sudo bash operations/cluster-status.sh        # one leader + one streaming replica (exit 0)
sudo bash operations/check-replication.sh
```

Both setup scripts validate the node in its **current** role (leader -> primary checks,
otherwise replica checks), so they can be re-run at any time, also after a failover.

## Step 4 - haproxy-node-01 and haproxy-node-02

On **each** HAProxy server (N = 01, 02):

```bash
cd /opt/pgha
sudo bash haproxy-node-0N/setup-haproxy-node-0N.sh   # install, configure (haproxy -c), validate
                                                     # backends (exactly one primary), start/reload
sudo bash operations/check-haproxy.sh
```

## Step 5 - Keepalived (haproxy-node-01 = MASTER, haproxy-node-02 = BACKUP)

```bash
sudo bash keepalived-master/setup-keepalived-master.sh   # on haproxy-node-01 (VIP is taken)
sudo bash keepalived-backup/setup-keepalived-backup.sh   # on haproxy-node-02
sudo bash operations/check-vip.sh                        # on both
```

## Step 6 - application connectivity

From an application host:

```bash
psql "host=<VIP> port=<HAPROXY_WRITE_PORT> user=postgres dbname=postgres" -c "SELECT inet_server_addr(), pg_is_in_recovery()"   # -> pg-node-01, f
psql "host=<VIP> port=<HAPROXY_READ_PORT>  user=postgres dbname=postgres" -c "SELECT inet_server_addr(), pg_is_in_recovery()"   # -> pg-node-02, t
```

With `PG_SSL_ENABLED=yes` add `sslmode=require` (or `verify-full sslrootcert=ca.crt`).
Create application roles and databases on the primary (through the write port); they are
replicated automatically. The application hosts must reach the VIP; `pg_hba.conf` already
allows connections arriving from the HAProxy servers.

---

## Deployment checklist

Tick each item; record the date, operator and log file location for each server.

### Preparation
- [ ] Seven servers provisioned, RHEL/Rocky/Alma 8 or 9, time synchronized
- [ ] Network flows allowed (see prerequisites: 5432, 8008, 2379, 2380, 5000, 5001, VRRP)
- [ ] VIP address reserved; HAProxy servers and VIP in the same L2 segment; router id unique
- [ ] Data volumes mounted; `PG_DATA_DIR`/`PG_WAL_DIR` empty or absent; `ETCD_DATA_DIR` empty or absent
- [ ] Software sources reachable (PGDG, PyPI, GitHub, OS repos) or offline sources in place
- [ ] Certificates installed (only if TLS enabled) - CA, etcd member, etcd client, PG server
- [ ] `collect-infrastructure-config.sh` completed without errors; `cluster.env` stored securely
- [ ] Each server received only its scripts and its own `.env` file(s) (mode 600, root)

### etcd-node-01 / etcd-node-02 / etcd-node-03
- [ ] `setup-etcd-node-01.sh`, `setup-etcd-node-02.sh`, `setup-etcd-node-03.sh` run in this order, exit 0
- [ ] `setup-etcd-node-01.sh` re-run on etcd-node-01: exit 0 with validation passed
- [ ] `operations/check-etcd-quorum.sh`: 3/3 healthy, one Raft leader

### pg-node-01
- [ ] `setup-postgres-primary.sh --authorize-bootstrap` exit 0 (PostgreSQL and Patroni versions
      verified, patroni --validate-config passed, new cluster bootstrapped, primary validated)

### pg-node-02
- [ ] `setup-postgres-secondary.sh --authorize-clone` exit 0 (cloned, streaming, slot active,
      marker row replicated)
- [ ] `operations/cluster-status.sh` exit 0 on either PG server

### haproxy-node-01 / haproxy-node-02
- [ ] `setup-haproxy-node-01.sh` / `setup-haproxy-node-02.sh` exit 0
- [ ] `operations/check-haproxy.sh`: write backend = pg-node-01 only, read backend = pg-node-02

### Keepalived
- [ ] haproxy-node-01: `setup-keepalived-master.sh` exit 0
- [ ] haproxy-node-02: `setup-keepalived-backup.sh` exit 0
- [ ] VIP on haproxy-node-01 (`operations/check-vip.sh` on both)

### Acceptance (before go-live)
- [ ] Write port via VIP -> primary (`pg_is_in_recovery() = f`), read port -> replica (`t`)
- [ ] Test row written via the write port is visible on the replica
- [ ] `operations/validate-data-integrity.sh --database <db>` passes
- [ ] Planned switchover and switch back (`operations/controlled-switchover.sh`) during the
      acceptance window; applications reconnect
- [ ] VIP failover: stop HAProxy on haproxy-node-01, VIP moves, writes work, start it again
- [ ] Logs collected from `/var/log/pgha/` on all seven servers and archived with this checklist
- [ ] Backup solution configured and a restore tested (not part of these scripts)
- [ ] Monitoring/alerting configured (not part of these scripts; see production-runbook.md)
