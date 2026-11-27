# patronisetup - PostgreSQL high availability on RHEL: what you configure

The scripts in `prod_scripts/` install **PostgreSQL 17 + Patroni + etcd + HAProxy + Keepalived** on
seven RHEL 8/9/10 servers, run from one of those servers over SSH. Everything you decide is
stored in **one file, `prod_scripts/pgha.conf`**, created by `configure.sh`. `deploy.sh` reads it
and does the rest automatically.

This README describes **what you have to prepare and every value you have to enter**.

```bash
cd prod_scripts
bash configure.sh                  # 1. answer the questions -> pgha.conf
bash deploy.sh --validate-only     # 2. check SSH and all servers - nothing is installed
bash deploy.sh                     # 3. install and verify the cluster
```

---

## Contents

1. [Prepare before running the scripts](#1-prepare-before-running-the-scripts)
2. [How configure.sh asks](#2-how-configuresh-asks)
3. [Servers and virtual IP](#3-servers-and-virtual-ip)
4. [SSH access](#4-ssh-access)
5. [Software sources: local files or download](#5-software-sources-local-files-or-download)
6. [PostgreSQL directories (required)](#6-postgresql-directories-required)
7. [etcd data directory](#7-etcd-data-directory)
8. [Users and passwords](#8-users-and-passwords)
9. [TLS](#9-tls)
10. [Optional settings](#10-optional-settings)
11. [Configuring without questions (answers file)](#11-configuring-without-questions-answers-file)
12. [Changing values later](#12-changing-values-later)
13. [Validate and deploy](#13-validate-and-deploy)
14. [Configuration errors](#14-configuration-errors)

---

## 1. Prepare before running the scripts

Have these ready **before** you run `configure.sh`:

| # | What | Asked as | Notes |
|---|---|---|---|
| 1 | Seven RHEL 8/9/10 servers with static IPv4 addresses | `ETCD_NODE_01_IP` ... `HAPROXY_NODE_02_IP` | 3 etcd, 2 PostgreSQL, 2 HAProxy servers. Registered with `subscription-manager` or a local mirror (`dnf repolist` works) |
| 2 | One **free** IP address for the application virtual IP | `VIP`, `VIP_PREFIX` | same subnet as both HAProxy servers; must not be used by any machine |
| 3 | The network interface name on the HAProxy servers | `VIP_INTERFACE` | e.g. `eth0`, `ens192` - must be the **same name on both** and carry their IP (`ip -o -4 addr`) |
| 4 | An SSH user that exists on all seven servers | `SSH_USER`, `SSH_PASSWORD` | `root`, or a user with **passwordless sudo** (`echo 'pgadmin ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/90-pgadmin`); same password on all seven - it is used once to install the SSH key |
| 5 | The software: internet access **or** local copies | `PG_SOURCE`, `PATRONI_SOURCE`, `ETCD_SOURCE`, `HAPROXY_SOURCE`, `KEEPALIVED_SOURCE` | local copies go on the administration server, e.g. under `/root/media/` - see [section 5](#5-software-sources-local-files-or-download) |
| 6 | The PostgreSQL **bin** directory and **data** directory | `PG_BIN_DIR`, `PG_DATA_DIR` (+ `PG_WAL_DIR`) | **mandatory**, same paths on both PostgreSQL servers; mount the file systems first - see [section 6](#6-postgresql-directories-required) |
| 7 | Open network ports between the servers | - | table below |

**Administration server** = the server where you run the scripts. Normally one of the seven
(e.g. pg-node-01); a separate RHEL server also works. What is installed where depends **only on
the IPs** you enter, never on which server runs the scripts.

```bash
# on the administration server, as root
dnf -y install git
git clone https://github.com/rameshsraj/patronisetup.git /root/patronisetup
cd /root/patronisetup/prod_scripts
```

Do not put the repository under `/opt/pgha` (deploy.sh replaces that directory on every server).
On RHEL 8 the administration server needs `sshpass` (EPEL) for the one-time password login -
or install its SSH key on the servers yourself (`ssh-copy-id`) and leave `SSH_PASSWORD` empty.

Ports that must be open between the servers (firewalld on the servers is configured
automatically; network firewalls are up to you):

| Port | From -> to | Purpose |
|---|---|---|
| 22/tcp | administration server -> all seven (including itself) | deployment over SSH |
| 2379/tcp, 2380/tcp | PostgreSQL + etcd servers -> etcd servers | etcd client / peer |
| 5432/tcp, 8008/tcp | HAProxy + PostgreSQL servers -> PostgreSQL servers | PostgreSQL, Patroni REST API |
| 5000/tcp, 5001/tcp | applications -> VIP | read/write, read-only |
| VRRP (IP protocol 112) | haproxy-node-01 <-> haproxy-node-02 | Keepalived |
| 443/tcp outbound | servers -> internet | only for components **without** a local source |

## 2. How configure.sh asks

```bash
bash configure.sh
```

- The questions come in sections, in this order: **Servers -> SSH -> Software sources ->
  PostgreSQL directories (REQUIRED) -> etcd storage -> Credentials -> TLS**.
- The value in `[brackets]` is the current/default value - press **Enter** to keep it.
- `[required]` means there is no default; an empty answer is not accepted.
- Every answer is checked immediately. An invalid answer is explained and asked again:
  ```
  pg-node-01 (PostgreSQL primary) IP [required]: 10.10.10.300
    Invalid value for PG_PRIMARY_IP: an IPv4 address is required
  ```
- Passwords are typed hidden and asked twice; **Enter on an empty password generates a strong
  random one**.
- For software sources, type `-` to clear a path (= download from the internet instead).
- At the end the whole configuration is checked (all IPs different, VIP in the HAProxy subnet,
  directories, passwords) and written to `prod_scripts/pgha.conf` with mode 600.

The rest of this README lists every question, section by section.

## 3. Servers and virtual IP

| Setting | Question | Default | What to enter |
|---|---|---|---|
| `CLUSTER_NAME` | Cluster name (Patroni scope) | `pgha-cluster` | name of the cluster in etcd; letters, digits, `.` `_` `-` |
| `ETCD_NODE_01_IP` | etcd-node-01 IP | **required** | IP of the first etcd server |
| `ETCD_NODE_02_IP` | etcd-node-02 IP | **required** | IP of the second etcd server |
| `ETCD_NODE_03_IP` | etcd-node-03 IP | **required** | IP of the third etcd server |
| `PG_PRIMARY_HOSTNAME` | PostgreSQL primary member name | `pg-node-01` | Patroni member name (shown by `patronictl list`); need not match the OS host name |
| `PG_PRIMARY_IP` | pg-node-01 (PostgreSQL primary) IP | **required** | IP of the server that becomes the first primary |
| `PG_SECONDARY_HOSTNAME` | PostgreSQL secondary member name | `pg-node-02` | Patroni member name of the replica; must differ from the primary's |
| `PG_SECONDARY_IP` | pg-node-02 (PostgreSQL secondary) IP | **required** | IP of the replica server |
| `HAPROXY_NODE_01_IP` | haproxy-node-01 IP (HAProxy + Keepalived MASTER) | **required** | normally holds the VIP |
| `HAPROXY_NODE_02_IP` | haproxy-node-02 IP (HAProxy + Keepalived BACKUP) | **required** | takes the VIP when node 01 fails |
| `VIP` | Application virtual IP (VIP) | **required** | the address applications connect to (port 5000 read/write, 5001 read-only) |
| `VIP_PREFIX` | VIP subnet prefix length | `24` | prefix of the HAProxy subnet (1-32) |
| `VIP_INTERFACE` | Network interface of the VIP | `eth0` | interface name on the HAProxy servers |

Rules: all eight addresses must be different, and the VIP must lie in the subnet of both
HAProxy servers.

## 4. SSH access

| Setting | Question | Default | What to enter |
|---|---|---|---|
| `SSH_USER` | SSH username | `root` | `root` or a user with passwordless sudo on all seven servers |
| `SSH_PASSWORD` | SSH password | empty | the user's password; used **only once** to install the SSH key. Leave empty if key login already works |
| `SSH_PORT` | SSH port | `22` | |
| `SSH_IDENTITY` | SSH private key on this server | `~/.ssh/id_ed25519` | created automatically when it does not exist |
| `SSH_CLEAR_PASSWORD` | Remove SSH_PASSWORD once key login works | `yes` | `yes` = the password is deleted from `pgha.conf` after the key is installed |

To keep the password off the command line in automation, pass it in the environment:
`read -rs PGHA_SSH_PASSWORD; export PGHA_SSH_PASSWORD`.

If SSH cannot be set up (wrong password, password login disabled, no sudo), `deploy.sh` stops
with exit code 4 and the message *set up SSH and re-run the script* - nothing is installed.

## 5. Software sources: local files or download

For each component you choose: a **path on the administration server** (it is copied to the
servers that need it and installed from there - no internet needed for it) or **empty**
(the servers download it).

| Setting | Question | Default | Empty = download from |
|---|---|---|---|
| `PG_VERSION` | PostgreSQL major version | `17` | |
| `PG_SOURCE` | PostgreSQL binaries, RPM directory or source code | empty | PGDG repository (or an existing installation - see [section 6](#6-postgresql-directories-required)) |
| `PATRONI_VERSION` | Patroni version | `4.1.5` | |
| `PATRONI_SOURCE` | directory with Patroni wheels | empty | PyPI |
| `ETCD_VERSION` | etcd version | `3.6.16` | |
| `ETCD_SOURCE` | etcd release archive | empty | GitHub releases |
| `HAPROXY_SOURCE` | haproxy RPM file or directory | empty | dnf repositories |
| `KEEPALIVED_SOURCE` | keepalived RPM file or directory | empty | dnf repositories |

You can mix, e.g. PostgreSQL and etcd local, the rest downloaded. The servers always need the
RHEL repositories (or a mirror) for OS dependencies.

### What a local path must contain

| Setting | Content |
|---|---|
| `PG_SOURCE` | **one** of: **binaries** (`bin/` with `postgres initdb pg_ctl pg_controldata pg_basebackup pg_rewind psql`, plus `lib/` and `share/`), **PGDG RPMs** (`postgresql17`, `-libs`, `-server`, optional `-contrib`), or **source code** (`configure` + `src/backend`) - as a directory or `.tar` / `.tar.gz` / `.tar.bz2` / `.tar.xz` archive (one top-level directory allowed) |
| `PATRONI_SOURCE` | `patroni-<PATRONI_VERSION>-*.whl` plus all dependency wheels (`psycopg`, `psycopg_binary`, `python_etcd`, ...) |
| `ETCD_SOURCE` | `etcd-v<ETCD_VERSION>-linux-amd64.tar.gz` (or arm64); a `SHA256SUMS` file next to it is verified |
| `HAPROXY_SOURCE` | `haproxy-*.rpm` file, or a directory with it (add `socat` for fully offline servers) |
| `KEEPALIVED_SOURCE` | `keepalived-*.rpm` file, or a directory with it |

The content is checked when you enter the path and again by `deploy.sh` (missing files, wrong
version, damaged archive or checksum, not an RPM ...). A wrong path is rejected with the reason,
e.g.:

```
PG_SOURCE: /root/media/pg17 does not exist on this server - enter an existing path, or leave it empty to download from the internet
PATRONI_SOURCE: /root/media/patroni-wheels has no wheel for Patroni 4.1.5 (patroni-4.1.5-*.whl) - found: patroni-4.1.4-py3-none-any.whl
```

### Preparing local software

Prepare on a machine with internet access and the **same RHEL major version and CPU
architecture** as the servers, then copy to the administration server.

**PostgreSQL binaries** - installed exactly as provided, nothing is downloaded for PostgreSQL.
Layout of the directory or archive:

```
postgresql-17.x/           (or the archive root)
  bin/    postgres initdb pg_ctl pg_controldata pg_basebackup pg_rewind psql ...
  lib/    libpq.so.5 ... and extension modules
  share/  timezone data, extension files ...
```

Example: building such an archive from the PGDG RPMs (RHEL 9 x86_64):

```bash
dnf -y install dnf-plugins-core cpio https://download.postgresql.org/pub/repos/yum/reporpms/EL-9-x86_64/pgdg-redhat-repo-latest.noarch.rpm
mkdir -p /root/pgbin-build && cd /root/pgbin-build
dnf download postgresql17 postgresql17-libs postgresql17-server postgresql17-contrib
for r in *.rpm; do rpm2cpio "$r" | cpio -idmu --quiet; done
v=$(./usr/pgsql-17/bin/postgres --version | awk '{print $3}')
mv usr/pgsql-17 "postgresql-$v"
mkdir -p /root/media/postgresql
tar -czf /root/media/postgresql/postgresql-17-binaries.tar.gz "postgresql-$v"/bin "postgresql-$v"/lib "postgresql-$v"/share
# configure.sh: PG_SOURCE=/root/media/postgresql/postgresql-17-binaries.tar.gz  PG_BIN_DIR=/opt/postgresql/17/bin
```

**PostgreSQL RPMs** (installed into `/usr/pgsql-17`; on RHEL 8 run `dnf -qy module disable postgresql` first):

```bash
dnf -y install dnf-plugins-core https://download.postgresql.org/pub/repos/yum/reporpms/EL-9-x86_64/pgdg-redhat-repo-latest.noarch.rpm
dnf download --resolve --destdir /root/media/pg17 postgresql17 postgresql17-libs postgresql17-server postgresql17-contrib
# configure.sh: PG_SOURCE=/root/media/pg17  PG_BIN_DIR=/usr/pgsql-17/bin
```

**Patroni wheels** - built with the Python the PostgreSQL servers use (RHEL 8: `python3.11`,
RHEL 9/10: `python3`):

```bash
python3 -m venv /root/wheel-builder
/root/wheel-builder/bin/pip install --upgrade pip wheel setuptools
/root/wheel-builder/bin/pip wheel --wheel-dir /root/media/patroni-wheels 'patroni[etcd3,psycopg3]==4.1.5'
# configure.sh: PATRONI_SOURCE=/root/media/patroni-wheels
```

**etcd**:

```bash
v=3.6.16; mkdir -p /root/media/etcd && cd /root/media/etcd
curl -fLO https://github.com/etcd-io/etcd/releases/download/v$v/etcd-v$v-linux-amd64.tar.gz
curl -fLO https://github.com/etcd-io/etcd/releases/download/v$v/SHA256SUMS
# configure.sh: ETCD_SOURCE=/root/media/etcd/etcd-v3.6.16-linux-amd64.tar.gz
```

**HAProxy / Keepalived**:

```bash
dnf download --resolve --destdir /root/media/haproxy haproxy socat
dnf download --resolve --destdir /root/media/keepalived keepalived
# configure.sh: HAPROXY_SOURCE=/root/media/haproxy  KEEPALIVED_SOURCE=/root/media/keepalived
```

## 6. PostgreSQL directories (required)

These are asked right after the software sources and apply to **both** PostgreSQL servers
(same paths on pg-node-01 and pg-node-02). There is no default for the first two - you must
enter them.

| Setting | Question | Default | Example |
|---|---|---|---|
| `PG_BIN_DIR` | PostgreSQL binary (bin) installation directory - REQUIRED | **required** | `/usr/pgsql-17/bin` (RPM / PGDG), `/opt/postgresql/17/bin` (binaries / source) |
| `PG_DATA_DIR` | PostgreSQL data directory - REQUIRED | **required** | `/pgdata/17/data` |
| `PG_WAL_DIR` | PostgreSQL WAL directory | `<parent of PG_DATA_DIR>/wal` | `/pgdata/17/wal` or a separate disk, e.g. `/pgwal/17/wal` |

Before each question `configure.sh` explains what is expected, and after `PG_BIN_DIR` it shows
how PostgreSQL will get there:

```
=== PostgreSQL installation and data directories on pg-node-01 and pg-node-02 (REQUIRED)
  PG_SOURCE contains binaries or source code: they are installed into the parent of this directory,
  e.g. /opt/postgresql/17/bin -> installation directory /opt/postgresql/17.
PostgreSQL binary (bin) installation directory - REQUIRED [required]: /opt/postgresql/17/bin
  -> the binaries from /root/media/postgresql/postgresql-17-binaries.tar.gz are copied into /opt/postgresql/17 (programs in /opt/postgresql/17/bin)
  The database files of pg-node-01 and pg-node-02 (same path on both). It must be empty or not exist yet
  (an existing database is never overwritten). A dedicated file system with enough space is recommended.
PostgreSQL data directory - REQUIRED [required]: /pgdata/17/data
PostgreSQL WAL directory (separate from the data directory) [/pgdata/17/wal]:
```

### Which PG_BIN_DIR to enter

Your `PG_SOURCE` answer decides which bin directory is possible:

| `PG_SOURCE` | Enter as `PG_BIN_DIR` | Result on the PostgreSQL servers |
|---|---|---|
| **binaries** | any dedicated directory ending in `/bin`, e.g. `/opt/postgresql/17/bin` | binaries copied into `/opt/postgresql/17` - **nothing downloaded**. The library path is registered (`/etc/ld.so.conf.d/pgha-postgresql-17.conf`); OS libraries the binaries need and that are missing (e.g. ICU) are installed with dnf |
| **source code** | any dedicated directory ending in `/bin` | built and installed into the parent directory |
| **RPM directory** | `/usr/pgsql-17/bin` (only this) | RPMs installed (they cannot be relocated) |
| empty | `/usr/pgsql-17/bin` | downloaded from the PGDG repository |
| empty | another directory, e.g. `/usr/local/pgsql/bin` | PostgreSQL 17 must **already be installed** there; it is used as is, nothing is installed |

If PostgreSQL of the right major version is already in `PG_BIN_DIR`, it is used and not
reinstalled. A different major version there stops the deployment - it is never overwritten.

### Rules

`PG_BIN_DIR`:
- absolute path ending in `/bin`; its parent is the installation directory
- not `/bin`, `/usr/bin`, `/usr/local/bin`; the installation directory may not be a system
  directory (`/usr`, `/opt`, `/var/lib` ...), under `/tmp`, `/var/tmp`, `/run`, or under `/opt/pgha`

`PG_DATA_DIR` and `PG_WAL_DIR`:
- absolute paths; empty or not existing yet (created with owner `postgres`, mode 0700)
- not a system directory, not under `/tmp`, `/var/tmp`, `/run`, or `/opt/pgha`
- not inside the installation directory (e.g. not `/opt/postgresql/17/data` with
  `PG_BIN_DIR=/opt/postgresql/17/bin`)
- data and WAL must be separate (neither inside the other)
- on a freshly mounted file system use a sub-directory (e.g. `/pgdata/17/data`, not `/pgdata`,
  which contains `lost+found`)

Examples of rejected answers:

```
Invalid value for PG_BIN_DIR: must be a dedicated directory ending in /bin, e.g. /opt/postgresql/17/bin - its parent directory is the PostgreSQL installation directory
Invalid value for PG_BIN_DIR: ... RPM packages always install into /usr/pgsql-17/bin
Invalid value for PG_DATA_DIR: /opt/postgresql/17/data must not be inside the PostgreSQL installation directory /opt/postgresql/17 (or contain it) - keep software and data apart
Invalid value for PG_WAL_DIR: PG_WAL_DIR and PG_DATA_DIR (/pgdata/17/data) must be separate directories (neither inside the other)
```

`deploy.sh --validate-only` then checks the directories **on both PostgreSQL servers** (existing
installation and its version, data/WAL directory empty or holding a database of the right
version, free space) before anything is installed:

```
[OK   ] [pg-node-01] PG_BIN_DIR /opt/postgresql/17/bin: PostgreSQL 17 will be installed there
[OK   ] [pg-node-01] PG_DATA_DIR /pgdata/17/data and PG_WAL_DIR /pgdata/17/wal are empty or will be created
[INFO ] [pg-node-01] free space for PG_DATA_DIR: 412G on /pgdata
```

## 7. etcd data directory

| Setting | Question | Default | What to enter |
|---|---|---|---|
| `ETCD_DATA_DIR` | etcd data directory | `/var/lib/etcd` | directory on the three etcd servers |

## 8. Users and passwords

Press **Enter** on an empty password to generate a random one (24 characters). The values are
stored in `pgha.conf` - look them up later with `grep PASSWORD pgha.conf` (as root).

| Setting | Question | Default | Rules |
|---|---|---|---|
| `PG_SUPERUSER_PASSWORD` | PostgreSQL superuser (postgres) password | generated | 12-128 characters: letters, digits, `. _ @ % + = , ^ ~ -` |
| `PG_REPLICATION_USER` | Replication username | `replicator` | |
| `PG_REPLICATION_PASSWORD` | Replication password | generated | as above |
| `PATRONI_RESTAPI_USER` | Patroni REST API username | `patroni` | |
| `PATRONI_RESTAPI_PASSWORD` | Patroni REST API password | generated | as above |
| `KEEPALIVED_AUTH_PASS` | VRRP authentication password | generated | 1-8 letters/digits (VRRP limit) |
| `ETCD_CLUSTER_TOKEN` | etcd initial cluster token | generated | letters, digits, `.` `_` `-` |

## 9. TLS

| Setting | Question | Default | Meaning |
|---|---|---|---|
| `PG_SSL_ENABLED` | Enable PostgreSQL SSL/TLS | `no` | `yes` = all network connections to PostgreSQL use TLS (applications use `sslmode=require` or `verify-full`) |
| `ETCD_TLS_ENABLED` | Enable etcd TLS with mutual certificate authentication | `no` | `yes` = etcd client and peer traffic over HTTPS with client certificates |
| `TLS_SOURCE_DIR` | Directory with your certificates | empty | empty = `deploy.sh` creates an internal CA and all certificates automatically |

Files required in `TLS_SOURCE_DIR` when you use your own certificates:

| Option | Files |
|---|---|
| always | `ca.crt` |
| `PG_SSL_ENABLED=yes` | `server.crt`, `server.key` (SANs: both PostgreSQL IPs/names **and the VIP**) |
| `ETCD_TLS_ENABLED=yes` | `etcd.crt`, `etcd.key` (SANs: the three etcd IPs/names), `etcd-client.crt`, `etcd-client.key` |

They are checked before deployment: certificates parse and are not expired, keys are unencrypted
and match, everything is signed by `ca.crt`.

## 10. Optional settings

Not asked by `configure.sh`. Add them as `KEY='value'` lines to `pgha.conf`, or pass them as
`KEY=VALUE` to `configure.sh` (section 11). Defaults apply otherwise.

| Setting | Default | Meaning |
|---|---|---|
| `PG_PORT` | `5432` | PostgreSQL port |
| `PATRONI_REST_PORT` | `8008` | Patroni REST API port |
| `ETCD_CLIENT_PORT` / `ETCD_PEER_PORT` | `2379` / `2380` | etcd ports |
| `HAPROXY_WRITE_PORT` / `HAPROXY_READ_PORT` | `5000` / `5001` | application ports on the VIP |
| `PG_LOCALE` | `C.UTF-8` | locale for initdb |
| `PATRONI_TTL` / `PATRONI_LOOP_WAIT` / `PATRONI_RETRY_TIMEOUT` | `30` / `10` / `10` | failure detection timing (`loop_wait + 2 x retry_timeout <= ttl`) |
| `PATRONI_MAX_LAG_ON_FAILOVER` | `1048576` | maximum replica lag in bytes for promotion |
| `PATRONI_SYNCHRONOUS_MODE` | `no` | `yes` = synchronous replication (no committed transaction lost on failover) |
| `PG_ARCHIVE_ENABLED` / `PG_ARCHIVE_COMMAND` | `no` / empty | WAL archiving to your backup system |
| `KEEPALIVED_ROUTER_ID` | `51` | VRRP router id - must be unique in the network segment |
| `KEEPALIVED_PRIORITY_MASTER` / `_BACKUP` | `150` / `100` | VRRP priorities |
| `KEEPALIVED_PREEMPT` | `yes` | the MASTER takes the VIP back when healthy again |

The full list is in [`cluster.env.example`](prod_scripts/server-scripts/configuration/cluster.env.example).

## 11. Configuring without questions (answers file)

All values can be given in a file and/or as `KEY=VALUE` arguments. The file uses the same
`KEY='value'` lines as [`pgha.conf.example`](prod_scripts/pgha.conf.example):

```bash
# /root/answers.env
CLUSTER_NAME='pgha-cluster'
ETCD_NODE_01_IP='10.10.10.11'
ETCD_NODE_02_IP='10.10.10.12'
ETCD_NODE_03_IP='10.10.10.13'
PG_PRIMARY_IP='10.10.10.21'
PG_SECONDARY_IP='10.10.10.22'
HAPROXY_NODE_01_IP='10.10.10.31'
HAPROXY_NODE_02_IP='10.10.10.32'
VIP='10.10.10.100'
VIP_PREFIX='24'
VIP_INTERFACE='ens192'
SSH_USER='root'
PG_SOURCE='/root/media/postgresql/postgresql-17-binaries.tar.gz'
PATRONI_SOURCE='/root/media/patroni-wheels'
ETCD_SOURCE='/root/media/etcd/etcd-v3.6.16-linux-amd64.tar.gz'
PG_BIN_DIR='/opt/postgresql/17/bin'
PG_DATA_DIR='/pgdata/17/data'
PG_WAL_DIR='/pgwal/17/wal'
```

```bash
read -rs PGHA_SSH_PASSWORD; export PGHA_SSH_PASSWORD     # SSH password, not on the command line
bash configure.sh --non-interactive --env-file /root/answers.env
```

- Values not given keep their current value or default; empty passwords are generated.
- `PG_BIN_DIR` and `PG_DATA_DIR` must be given - otherwise `configure.sh` stops with
  `PG_BIN_DIR: required - ...` (exit code 2).
- Precedence: defaults < existing `pgha.conf` < `--env-file` < `KEY=VALUE` arguments.

## 12. Changing values later

Nothing changes on the servers until you run `deploy.sh` again.

**Show the current values** (passwords masked):

```bash
bash configure.sh --show
```

**Change interactively** - every question shows the current value; press Enter to keep it,
type a new value to change it:

```bash
bash configure.sh
```

**Change single values without questions** - everything else is kept:

```bash
bash configure.sh --non-interactive PG_DATA_DIR=/pgdata/17/data PG_WAL_DIR=/pgwal/17/wal
bash configure.sh --non-interactive PG_SOURCE=/root/media/postgresql/postgresql-17-binaries.tar.gz PG_BIN_DIR=/opt/postgresql/17/bin
bash configure.sh --non-interactive PG_SOURCE= PG_BIN_DIR=/usr/pgsql-17/bin      # back to PGDG download
bash configure.sh --non-interactive PG_WAL_DIR=                                    # empty = default (<parent of data>/wal)
bash configure.sh --non-interactive KEEPALIVED_ROUTER_ID=61 PG_PORT=5433            # optional settings
```

**Edit the file by hand**, then let `configure.sh` validate it:

```bash
vi pgha.conf                          # KEY='value' - keep the single quotes
bash configure.sh --non-interactive   # checks every value, rewrites the file with mode 600
```

### What can be changed when

| Settings | Before the first deployment | After the cluster is deployed |
|---|---|---|
| `PG_BIN_DIR`, `PG_DATA_DIR`, `PG_WAL_DIR` | freely | **fixed** - `deploy.sh` refuses a changed value (`this server is already deployed with PG_BIN_DIR=...`) |
| software sources (`*_SOURCE`) | freely | any time; only used for components not yet installed |
| versions (`PG_VERSION`, `PATRONI_VERSION`, `ETCD_VERSION`) | freely | an installed different version is never replaced (upgrade = maintenance) |
| IPs, member names, `CLUSTER_NAME`, `VIP`, `VIP_INTERFACE` | freely | not changed by `deploy.sh` (maintenance on the running cluster) |
| passwords, `ETCD_CLUSTER_TOKEN` | freely | do not change in `pgha.conf` alone - they are already stored in PostgreSQL / etcd |
| Patroni timing / sync mode (`PATRONI_*`) | freely | `patronictl -c /etc/patroni/patroni.yml edit-config` |
| SSH settings | freely | any time |
| TLS settings | freely | plan before the first deployment |

## 13. Validate and deploy

```bash
bash deploy.sh --validate-only     # installs the SSH key and checks all servers; installs nothing
bash deploy.sh                     # shows the plan, type 'yes' to install
bash deploy.sh --yes               # same without confirmation
```

`--validate-only` checks your configuration against the real servers: SSH and sudo, OS
version, `VIP_INTERFACE` carrying the HAProxy IPs, internet access for every component without
a local source, the PostgreSQL directories and free space. Repeat (after fixing values with
`configure.sh`) until it reports `all servers are ready for deployment`.

`deploy.sh` can be run again at any time - completed steps are detected and existing data is
kept. After a successful run, applications connect to `VIP:5000` (read/write) and `VIP:5001`
(read-only), user `postgres` with `PG_SUPERUSER_PASSWORD`, until you create application users.

Back up `prod_scripts/pgha.conf` and `prod_scripts/generated/` (passwords, internal CA) - they
are needed to re-run `deploy.sh` or replace a server. They are excluded from git.

## 14. Configuration errors

| Message | What to do |
|---|---|
| `Invalid value for <SETTING>: ...` | enter a value that meets the rule shown |
| `<SETTING>: ... does not exist on this server` | correct the software path, or `-` / empty to download |
| `PG_BIN_DIR: required - ...` / `PG_DATA_DIR: required - ...` | run `bash configure.sh` and answer both questions |
| `PG_INSTALL_PREFIX=... does not match PG_BIN_DIR=...` | remove `PG_INSTALL_PREFIX` from `pgha.conf` (it is derived from `PG_BIN_DIR`) |
| `... must have mode 600` | `chmod 600 pgha.conf` |
| `SSH access is not set up ...` (exit 4) | check `SSH_USER` / `SSH_PASSWORD` / `SSH_PORT`, password login and sudo; re-enter with `configure.sh` |
| pre-flight: `<IP> is not configured on interface <if> (VIP_INTERFACE)` | set `VIP_INTERFACE` to the real interface name (`ip -o -4 addr` on the HAProxy servers) |
| pre-flight: `cannot download ...` | allow outbound HTTPS, or set a local source for that component |
| pre-flight: `PostgreSQL is not installed in <dir> (PG_BIN_DIR): PG_SOURCE is empty ...` | use `/usr/pgsql-17/bin`, install PostgreSQL there first, or set `PG_SOURCE` to binaries/source |
| pre-flight: `PG_DATA_DIR ... is not empty and is not a PostgreSQL data directory` | choose an empty or new directory |
| pre-flight: `this server is already deployed with PG_BIN_DIR=...` | set the deployed directory values again with `configure.sh` |
| `Cannot install the shared libraries ...` | the provided binaries need OS libraries missing from your repositories - enable the repository, or use binaries built for this RHEL version |

Exit codes of `configure.sh` / `deploy.sh`: **0** success, **1** a step or check failed (see the
step log shown), **2** configuration error - nothing changed on any server, **3** cancelled,
**4** SSH could not be set up.
