# prod_scripts - local simulation report

| Item | Value |
|---|---|
| Started | 2026-11-27 11:27:33 |
| Duration | 12 min 45 s |
| Result | **9 passed, 0 failed** |
| Docker | 29.5.2 (Docker Desktop) |
| Servers OS | Rocky Linux 9.9 (Blue Onyx) (systemd + sshd containers) |
| PostgreSQL | postgres (PostgreSQL) 17.12 |
| Patroni | patroni 4.1.5 |
| etcd | etcd Version: 3.6.16 |
| HAProxy | HAProxy version 2.8.14-c23fe91 2025/01/29 - https://haproxy.org/ |
| Keepalived | Keepalived v2.2.8 (04/04,2023), git commit v2.2.7-154-g292b299e+ |
| SSH | user `pgadmin` (passwordless sudo, no root SSH), random password set at start, key installed by deploy.sh |
| TLS | PostgreSQL SSL + etcd mTLS, internal CA created by deploy.sh |

## Servers

| Server | IP | Role |
|---|---|---|
| admin | 172.30.80.5 | administration server: configure.sh + deploy.sh |
| etcd-node-01 | 172.30.80.11 | etcd member |
| etcd-node-02 | 172.30.80.12 | etcd member |
| etcd-node-03 | 172.30.80.13 | etcd member |
| pg-node-01 | 172.30.80.21 | PostgreSQL + Patroni (primary) |
| pg-node-02 | 172.30.80.22 | PostgreSQL + Patroni (secondary) |
| haproxy-node-01 | 172.30.80.31 | HAProxy + Keepalived MASTER |
| haproxy-node-02 | 172.30.80.32 | HAProxy + Keepalived BACKUP |
| VIP | 172.30.80.100 | Keepalived virtual IP (write port 5000, read port 5001) |

## Results

| Test | Description | Result | Duration | Details |
|---|---|---|---|---|
| S01 | configure.sh creates pgha.conf | **PASS** | 2s | mode 600, all passwords/tokens generated, values validated |
| S02 | Software source path validation | **PASS** | 30s | 26 passed, 0 failed (26 cases): missing/empty/incomplete/wrong-version/damaged paths rejected (exit 2, no config written), valid paths accepted, deploy.sh re-check stops before SSH |
| S03 | Wrong SSH password stops deploy.sh | **PASS** | 28s | exit 4 'set up SSH and re-run'; nothing copied to any server |
| S04 | SSH key set-up + pre-flight (--validate-only) | **PASS** | 72s | key installed on 7 servers via password, sudo access, pre-flight OK, SSH_PASSWORD removed |
| S05 | Automatic deployment of all servers over SSH | **PASS** | 350s | 18 steps run on 7 servers, verification passed |
| S06 | Independent cluster checks | **PASS** | 13s | leader+streaming replica, etcd 3/3, VIP on MASTER, SQL+TLS via VIP, local vs downloaded sources as configured, role separation |
| S07 | deploy.sh re-run is idempotent | **PASS** | 50s | exit 0 with key-only SSH, system id 7712728590468126280 unchanged, data preserved |
| S08 | Automatic failover + old primary rejoins | **PASS** | 21s | writes via VIP after 12s, pg-node-01 back as streaming replica after 3s |
| S09 | No passwords in captured logs | **PASS** | 0s | SSH, superuser, replication and REST API passwords absent from all results/logs |

## Software source validation (S02)

```
Result | Expect | Exit | Case | Setting
-------+--------+------+------+--------
PASS | reject | exit 2 | path does not exist | PG_SOURCE=/root/no-such-dir/postgresql
       message: PG_SOURCE: /root/no-such-dir/postgresql does not exist on this server - enter an existing path, or leave it empty to download from the internet
PASS | reject | exit 2 | relative path that does not exist | PG_SOURCE=media/postgresql
       message: PG_SOURCE: /root/source-validation/media/postgresql does not exist on this server - enter an existing path, or leave it empty to download from the internet
PASS | reject | exit 2 | empty directory | PG_SOURCE=/root/source-validation/empty-dir
       message: PG_SOURCE: /root/source-validation/empty-dir contains no PostgreSQL RPMs (*.rpm), source code (configure + src/backend) or binaries (bin/postgres)
PASS | reject | exit 2 | single .rpm instead of directory | PG_SOURCE=/root/source-validation/single-postgresql17-server-17.6-1PGDG.rhel9.x86_64.rpm
       message: PG_SOURCE: a single .rpm file is not enough - give the DIRECTORY that contains the postgresql17, postgresql17-libs and postgresql17-server RPMs
PASS | reject | exit 2 | RPM directory incomplete | PG_SOURCE=/root/source-validation/pg-rpm-incomplete
       message: PG_SOURCE: the PostgreSQL RPMs are incomplete for PG_VERSION=17 - missing: postgresql17-libs postgresql17 (found: postgresql17-server-17.6-1PGDG.rhel9.x86_64.rpm )
PASS | reject | exit 2 | RPM files damaged | PG_SOURCE=/root/source-validation/pg-rpm-damaged
       message: PG_SOURCE: not valid RPM files (damaged download?): postgresql17-17.6-1PGDG.rhel9.x86_64.rpm postgresql17-libs-17.6-1PGDG.rhel9.x86_64.rpm postgresql17-server-17.6-1PGDG.rhel9.x86_64.rpm
PASS | reject | exit 2 | source code of wrong version | PG_SOURCE=/root/source-validation/postgresql-16.4
       message: PG_SOURCE: the source code in /root/source-validation/postgresql-16.4 is PostgreSQL 16.4, but PG_VERSION=17
PASS | reject | exit 2 | source archive of wrong version | PG_SOURCE=/root/source-validation/postgresql-16.4.tar.gz
       message: PG_SOURCE: the source code in postgresql-16.4.tar.gz is PostgreSQL 16.4, but PG_VERSION=17
PASS | reject | exit 2 | damaged archive | PG_SOURCE=/root/source-validation/damaged-postgresql.tar.gz
       message: PG_SOURCE: /root/source-validation/damaged-postgresql.tar.gz cannot be read as a tar archive (damaged or incomplete download?)
PASS | reject | exit 2 | binaries incomplete | PG_SOURCE=/root/source-validation/pg-binaries-incomplete
       message: PG_SOURCE: the PostgreSQL binaries in /root/source-validation/pg-binaries-incomplete are incomplete - missing: bin/initdb bin/pg_ctl bin/pg_controldata bin/pg_basebackup bin/pg_rewind bin/psql
PASS | reject | exit 2 | wheel directory without wheels | PATRONI_SOURCE=/root/source-validation/empty-dir
       message: PATRONI_SOURCE: /root/source-validation/empty-dir contains no Python wheel (.whl) files
PASS | reject | exit 2 | wheels of another Patroni version | PATRONI_SOURCE=/root/source-validation/wheels-other-version
       message: PATRONI_SOURCE: /root/source-validation/wheels-other-version has no wheel for Patroni 4.1.5 (patroni-4.1.5-*.whl) - found: patroni-4.0.0-py3-none-any.whl 
PASS | reject | exit 2 | dependency wheel missing | PATRONI_SOURCE=/root/source-validation/wheels-no-psycopg
       message: PATRONI_SOURCE: /root/source-validation/wheels-no-psycopg is missing the wheel(s) of: psycopg_binary (build them with: pip wheel 'patroni[etcd3,psycopg3]==4.1.5')
PASS | reject | exit 2 | etcd archive of another version | ETCD_SOURCE=/root/source-validation/etcd-wrong-version/etcd-v3.5.0-linux-amd64.tar.gz
       message: ETCD_SOURCE: expected the release archive etcd-v3.6.16-linux-amd64.tar.gz (or -arm64) for ETCD_VERSION=3.6.16
PASS | reject | exit 2 | etcd archive truncated | ETCD_SOURCE=/root/source-validation/etcd-truncated/etcd-v3.6.16-linux-amd64.tar.gz
       message: ETCD_SOURCE: /root/source-validation/etcd-truncated/etcd-v3.6.16-linux-amd64.tar.gz cannot be read as a .tar.gz archive (damaged or incomplete download?)
PASS | reject | exit 2 | etcd checksum mismatch | ETCD_SOURCE=/root/source-validation/etcd-bad-checksum/etcd-v3.6.16-linux-amd64.tar.gz
       message: ETCD_SOURCE: the SHA256 checksum of etcd-v3.6.16-linux-amd64.tar.gz does not match /root/source-validation/etcd-bad-checksum/SHA256SUMS (damaged or incomplete download)
PASS | reject | exit 2 | HAProxy directory without haproxy | HAPROXY_SOURCE=/root/source-validation/rpm-keepalived-only
       message: HAPROXY_SOURCE: /root/source-validation/rpm-keepalived-only contains no haproxy RPM (haproxy-<version>.rpm)
PASS | reject | exit 2 | Keepalived source is another RPM | KEEPALIVED_SOURCE=/root/source-validation/haproxy-2.8.14-1.el9.x86_64.rpm
       message: KEEPALIVED_SOURCE: expected the keepalived RPM (keepalived-<version>.rpm) or a directory that contains it
PASS | reject | exit 2 | TLS directory incomplete | TLS_SOURCE_DIR=/root/source-validation/tls-incomplete
       message: TLS_SOURCE_DIR: /root/source-validation/tls-incomplete is missing (or has empty/unreadable): etcd-client.key
PASS | reject | exit 2 | TLS key does not match certificate | TLS_SOURCE_DIR=/root/source-validation/tls-wrong-key
       message: TLS_SOURCE_DIR: server.key does not belong to server.crt; 
PASS | accept | exit 0 | valid sources (wheels, etcd + SHA256SUMS) | ETCD_SOURCE=/root/source-validation/etcd-ok/etcd-v3.6.16-linux-amd64.tar.gz
       message: 2026-11-27 06:01:12 [OK   ] PATRONI_SOURCE: content verified - deploy.sh copies it from /root/media/patroni-wheels
PASS | accept | exit 0 | valid PostgreSQL RPM directory | PG_SOURCE=/root/source-validation/pg-rpm-ok
       message: 2026-11-27 06:01:13 [OK   ] PG_SOURCE: content verified - deploy.sh copies it from /root/source-validation/pg-rpm-ok
PASS | accept | exit 0 | valid PostgreSQL source archive | PG_SOURCE=/root/source-validation/postgresql-17.6.tar.gz
       message: 2026-11-27 06:01:14 [OK   ] PG_SOURCE: content verified - deploy.sh copies it from /root/source-validation/postgresql-17.6.tar.gz
PASS | accept | exit 0 | valid HAProxy RPM directory | HAPROXY_SOURCE=/root/source-validation/rpm-haproxy-ok
       message: 2026-11-27 06:01:16 [OK   ] HAPROXY_SOURCE: content verified - deploy.sh copies it from /root/source-validation/rpm-haproxy-ok
PASS | accept | exit 0 | valid TLS directory | TLS_SOURCE_DIR=/root/source-validation/tls-ok
       message: 2026-11-27 06:01:17 [OK   ] TLS_SOURCE_DIR: content verified - deploy.sh copies it from /root/source-validation/tls-ok
PASS | reject | exit 2 | deploy.sh: source removed after configure.sh | ETCD_SOURCE=/root/source-validation/etcd-later-removed/etcd-v3.6.16-linux-amd64.tar.gz
       message: ETCD_SOURCE: /root/source-validation/etcd-later-removed/etcd-v3.6.16-linux-amd64.tar.gz does not exist on this server - enter an existing path, or leave it empty to download from the internet Correct the software source(s) above with configure.sh - nothing was changed on any server 

SOURCE-VALIDATION: 26 passed, 0 failed (26 cases)
```

## Deployment steps (S05, from deploy.sh summary)

```
PostgreSQL HA deployment - 2026-11-27 06:08:50
Administration server : pgha-admin
Configuration         : /root/patronisetup/prod_scripts/pgha.conf
Result                : SUCCESS

Servers:
  etcd-node-01     172.30.80.11     etcd-node-01
  etcd-node-02     172.30.80.12     etcd-node-02
  etcd-node-03     172.30.80.13     etcd-node-03
  pg-node-01       172.30.80.21     postgres-primary
  pg-node-02       172.30.80.22     postgres-secondary
  haproxy-node-01  172.30.80.31     haproxy-node-01 keepalived-master
  haproxy-node-02  172.30.80.32     haproxy-node-02 keepalived-backup

Steps:
  OK     1  etcd-node-01     etcd-node-01/setup-etcd-node-01.sh                            63s
  OK     2  etcd-node-02     etcd-node-02/setup-etcd-node-02.sh                            23s
  OK     3  etcd-node-03     etcd-node-03/setup-etcd-node-03.sh                             3s
  OK     4  etcd-node-01     etcd-node-01/setup-etcd-node-01.sh                             1s
  OK     5  pg-node-01       postgres-primary/setup-postgres-primary.sh --authorize-bootstrap    75s
  OK     6  pg-node-02       postgres-secondary/setup-postgres-secondary.sh --authorize-clone   113s
  OK     7  haproxy-node-01  haproxy-node-01/setup-haproxy-node-01.sh                       5s
  OK     8  haproxy-node-02  haproxy-node-02/setup-haproxy-node-02.sh                       6s
  OK     9  haproxy-node-01  keepalived-master/setup-keepalived-master.sh                  21s
  OK    10  haproxy-node-02  keepalived-backup/setup-keepalived-backup.sh                  13s
  OK    11  etcd-node-01     verify: etcd quorum                                            1s
  OK    12  pg-node-01       verify: Patroni cluster status                                 3s
  OK    13  pg-node-01       verify: streaming replication                                  1s
  OK    14  haproxy-node-01  verify: HAProxy routing                                        0s
  OK    15  haproxy-node-02  verify: HAProxy routing                                        1s
  OK    16  haproxy-node-01  verify: Keepalived VIP                                         0s
  OK    17  haproxy-node-02  verify: Keepalived VIP                                         0s
  OK    18  pg-node-01       verify: SQL through the VIP                                    0s

Application endpoints (through the VIP):
  read/write : 172.30.80.100:5000
  read-only  : 172.30.80.100:5001
```

## Software sources used

```
etcd-node-01: Installing etcd from local archive /opt/pgha/media/etcd/etcd-v3.6.16-linux-amd64.tar.gz
etcd-node-02: Installing etcd from local archive /opt/pgha/media/etcd/etcd-v3.6.16-linux-amd64.tar.gz
etcd-node-03: Installing etcd from local archive /opt/pgha/media/etcd/etcd-v3.6.16-linux-amd64.tar.gz
pg-node-01: Installing Patroni offline from /opt/pgha/media/patroni/patroni-wheels
pg-node-01: Installation method: repository (PGDG download)
pg-node-02: Installing Patroni offline from /opt/pgha/media/patroni/patroni-wheels
pg-node-02: Installation method: repository (PGDG download)
haproxy-node-01: haproxy.x86_64 2.8.14-3.el9_8.2 (repository @appstream)  keepalived.x86_64 2.2.8-6.el9 (repository @appstream)  socat.x86_64 1.7.4.1-10.el9_9 (repository @appstream)  
haproxy-node-02: haproxy.x86_64 2.8.14-3.el9_8.2 (repository @appstream)  keepalived.x86_64 2.2.8-6.el9 (repository @appstream)  socat.x86_64 1.7.4.1-10.el9_9 (repository @appstream)  
```

## Files

- `S0x-*.out` console output of each test, `S06-*.txt` / `S08-failover.txt` evidence
- `admin-logs/deploy-*/` deploy.sh logs (deploy.log, steps/, summary.txt) of every deploy.sh run
- `server-logs/<server>/` /var/log/pgha of every server (production script logs)
