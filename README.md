# patronisetup - automated PostgreSQL high availability on RHEL

**PostgreSQL + Patroni + etcd + HAProxy + Keepalived, installed on seven RHEL servers with two
commands, from one of those servers, over SSH.**

```bash
bash prod_scripts/configure.sh      # once: IPs, SSH user/password, software sources, PostgreSQL bin + data paths, passwords
bash prod_scripts/deploy.sh         # everything else, automatically
```

`configure.sh` writes **one** configuration file (`prod_scripts/pgha.conf`). `deploy.sh` reads it,
sets up SSH, checks all servers, copies each server only what its role needs, installs and
configures every component in the right order and verifies the finished cluster end-to-end -
including an SQL connection through the virtual IP.

---

## Contents

1. [Overview](#1-overview)
2. [Architecture](#2-architecture)
3. [Which server runs the scripts - and what gets installed where](#3-which-server-runs-the-scripts---and-what-gets-installed-where)
4. [Requirements](#4-requirements)
5. [Network ports and firewall](#5-network-ports-and-firewall)
6. [Repository layout](#6-repository-layout)
7. [Installation step by step](#7-installation-step-by-step)
8. [What deploy.sh does](#8-what-deploysh-does)
9. [What is installed on each server](#9-what-is-installed-on-each-server)
10. [Software sources: local files or internet download](#10-software-sources-local-files-or-internet-download)
11. [PostgreSQL binary and data directories (required)](#11-postgresql-binary-and-data-directories-required)
12. [Configuration reference (pgha.conf)](#12-configuration-reference-pghaconf)
13. [Changing the configuration](#13-changing-the-configuration)
14. [Connecting applications](#14-connecting-applications)
15. [Day-2 operations](#15-day-2-operations)
16. [Failover, failback and the VIP](#16-failover-failback-and-the-vip)
17. [TLS](#17-tls)
18. [Security](#18-security)
19. [Logs](#19-logs)
20. [Exit codes](#20-exit-codes)
21. [Troubleshooting](#21-troubleshooting)
22. [FAQ](#22-faq)

---

## 1. Overview

| Server | IP setting in `pgha.conf` | Role |
|---|---|---|
| etcd-node-01 | `ETCD_NODE_01_IP` | etcd member 1 (Patroni's distributed configuration store) |
| etcd-node-02 | `ETCD_NODE_02_IP` | etcd member 2 |
| etcd-node-03 | `ETCD_NODE_03_IP` | etcd member 3 |
| pg-node-01 | `PG_PRIMARY_IP` | PostgreSQL + Patroni - initial **primary** |
| pg-node-02 | `PG_SECONDARY_IP` | PostgreSQL + Patroni - streaming **replica** |
| haproxy-node-01 | `HAPROXY_NODE_01_IP` | HAProxy + Keepalived **MASTER** (normally holds the VIP) |
| haproxy-node-02 | `HAPROXY_NODE_02_IP` | HAProxy + Keepalived **BACKUP** |
| *(virtual)* | `VIP` | application address: port **5000** = primary (read/write), port **5001** = replica (read-only) |

| Component | Default version | Source when no local file is given |
|---|---|---|
| PostgreSQL | 17 (`PG_VERSION`) | PGDG repository (download.postgresql.org) - or your own **binaries**, source code or RPMs |
| Patroni | 4.1.5 (`PATRONI_VERSION`), with `etcd3` + `psycopg3` | PyPI |
| etcd | 3.6.16 (`ETCD_VERSION`) | GitHub release archive, SHA256 verified |
| HAProxy | version of the RHEL repository | dnf (RHEL AppStream) |
| Keepalived | version of the RHEL repository | dnf (RHEL AppStream) |

Main features:

- **One configuration file**, created interactively (or non-interactively) and validated before
  anything is changed: IP format, all eight addresses distinct, VIP in the HAProxy subnet,
  passwords, software source paths and their *content*.
- **SSH handled for you**: the SSH key of the administration server is created and installed on
  all seven servers with the password you enter once; the password is then removed from the
  file. If SSH cannot be set up the run stops with *"set up SSH and re-run the script"* before
  anything is installed.
- **Local software or internet download, per component**: point a setting at a file/directory on
  the administration server to install from there, or leave it empty to download automatically.
  When you provide **PostgreSQL binaries**, they are installed from exactly those binaries -
  nothing is downloaded for PostgreSQL.
- **Required PostgreSQL paths**: the binary installation directory (`PG_BIN_DIR`) and the data
  directory (`PG_DATA_DIR`) are asked for explicitly by `configure.sh` - there is no hidden
  default - and checked on the servers before anything is installed.
- **Role isolation**: every server receives only its own role scripts, configuration, software
  and certificates, and every role script refuses to run on a server that does not own the IP
  configured for that role.
- **Idempotent**: `deploy.sh` can be re-run at any time; completed steps are detected and
  validated again; existing data is never re-initialised or deleted.
- **Verification**: etcd quorum, Patroni leader + streaming replica, replication lag, HAProxy
  routing on both nodes, VIP placement and real SQL through the VIP on both ports.
- **Operations scripts** for status, replication checks, VIP checks, planned switchover / failback,
  recovery of a former primary and data comparison.
- Optional **TLS** for PostgreSQL client connections and **mutual TLS** for etcd, with an internal
  CA generated automatically or your own certificates.

## 2. Architecture

```
                                 applications
                                      |
                       VIP  (e.g. 10.10.10.100)
               port 5000 = read/write, port 5001 = read-only
                                      |
              +-----------------------+------------------------+
              |      Keepalived VRRP (unicast, IP proto 112)    |
     +--------+---------+                              +--------+---------+
     | haproxy-node-01  |                              | haproxy-node-02  |
     | HAProxy          |                              | HAProxy          |
     | Keepalived MASTER|                              | Keepalived BACKUP|
     +--------+---------+                              +--------+---------+
              |   health check: Patroni REST API :8008  (/primary, /replica)
              |   traffic: PostgreSQL :5432                      |
              +-----------------------+--------------------------+
                                      |
              +-----------------------+--------------------------+
              |                                                  |
     +--------+---------+     streaming replication     +--------+---------+
     | pg-node-01       | ----------------------------> | pg-node-02       |
     | PostgreSQL 17    |   (replication slot, async)   | PostgreSQL 17    |
     | Patroni :8008    |                               | Patroni :8008    |
     +--------+---------+                               +--------+---------+
              |          leader key / cluster state (etcd v3 API :2379)  |
              +-----------------------+--------------------------+
                                      |
          +---------------------------+---------------------------+
          |                           |                           |
  +-------+--------+          +-------+--------+          +-------+--------+
  | etcd-node-01   |  :2380   | etcd-node-02   |  :2380   | etcd-node-03   |
  | etcd member    | <------> | etcd member    | <------> | etcd member    |
  +----------------+   Raft   +----------------+   Raft   +----------------+
```

How the pieces work together:

- **etcd** (3 members, quorum = 2) stores the Patroni cluster state and the *leader key*. The
  cluster tolerates the loss of one etcd member.
- **Patroni** runs on both PostgreSQL servers and is the only thing that starts, stops, promotes
  and demotes PostgreSQL (with RPM installs `postgresql-17.service` is disabled). The member that holds the leader
  key in etcd is the primary; the other one streams WAL from it through a replication slot.
  Patroni's REST API answers `GET /primary` with 200 only on the primary and `GET /replica` with
  200 only on a healthy replica.
- **HAProxy** (TCP mode, identical on both HAProxy servers) checks the REST API of both PostgreSQL
  servers every 3 s. Port 5000 forwards to the server answering `/primary`, port 5001 to the
  server answering `/replica`. When a server is marked down, its sessions are closed
  (`on-marked-down shutdown-sessions`) so clients reconnect to the new primary.
- **Keepalived** moves the VIP between the two HAProxy servers with VRRP (unicast between the two
  configured IPs). It holds the VIP only on a server whose HAProxy is running and accepting
  connections on the write port; otherwise it goes to FAULT state and the other server takes
  the VIP.

## 3. Which server runs the scripts - and what gets installed where

Run `configure.sh` and `deploy.sh` on **one server** with SSH access to all seven - normally one
of the seven cluster servers, e.g. the **PostgreSQL primary (pg-node-01)**. Any of the seven
works, as does a separate RHEL server. In this README that machine is called the
**administration server**.

**What is installed where depends only on the IP addresses in `pgha.conf` - never on the server
that runs the scripts.**

- `deploy.sh` has a fixed role map: `ETCD_NODE_0x_IP` -> etcd member, `PG_PRIMARY_IP` ->
  PostgreSQL primary, `PG_SECONDARY_IP` -> PostgreSQL replica, `HAPROXY_NODE_01_IP` -> HAProxy +
  Keepalived MASTER, `HAPROXY_NODE_02_IP` -> HAProxy + Keepalived BACKUP. All copying and
  every installation step go **over SSH to that IP** - also when the IP belongs to the server
  that runs `deploy.sh` (it connects to itself over SSH like to any other server).
- A server receives only the scripts, configuration file, software and certificates of its own
  role(s). A PostgreSQL server never receives etcd, HAProxy or Keepalived files, and so on.
- Every role script checks first that the server it runs on **owns the IP configured for that
  role**; otherwise it stops with exit code 3 before installing anything:
  `This script must run on etcd-node-01 (10.10.10.11), but this server does not own 10.10.10.11. Wrong server or wrong configuration file?`
- `configure.sh` rejects a configuration in which two servers (or a server and the VIP) have
  the same IP.
- The **VIP** is only ever added by Keepalived, on `VIP_INTERFACE` of one of the two HAProxy
  servers.

Example: running both scripts on pg-node-01 installs PostgreSQL + Patroni on pg-node-01 (because
it owns `PG_PRIMARY_IP`) and nothing else there. In addition, the administration server keeps:

| Item | Path | Note |
|---|---|---|
| repository / scripts | e.g. `/root/patronisetup/prod_scripts` | anywhere **except** `/opt/pgha` (deploy.sh replaces that directory on every server) |
| configuration | `prod_scripts/pgha.conf` | mode 600, contains passwords |
| generated files | `prod_scripts/generated/` | per-role `.env` files and - with TLS - the internal CA **private key** |
| run logs | `prod_scripts/logs/deploy-<timestamp>/` | see [Logs](#19-logs) |
| SSH key | `SSH_IDENTITY` (default `~/.ssh/id_ed25519` of the user running the scripts) | its public key is installed on all seven servers |

Keep `prod_scripts/` readable by root only and **back up `pgha.conf` and `generated/`** to a safe
place: they are needed to re-run `deploy.sh`, to replace a server or to reissue certificates -
also when the administration server itself is lost.

## 4. Requirements

### All seven servers

| Requirement | Details |
|---|---|
| Operating system | RHEL 8, 9 or 10 (or a binary-compatible rebuild: Rocky, Alma, Oracle Linux), x86_64 (aarch64 etcd archives are recognised, but aarch64 is not tested), systemd as PID 1 |
| SSH user | `root`, or a user with **passwordless `sudo`** (`SSH_USER`); the same user and password on all seven servers for the one-time key installation |
| Package repositories | RHEL BaseOS + AppStream (registered with `subscription-manager`, Satellite or a local mirror) - used for dependencies such as `python3`, `policycoreutils-python-utils`, `socat`, and for HAProxy / Keepalived when no local RPM is given |
| Internet access | only for components **without** a local source (see [section 10](#10-software-sources-local-files-or-internet-download)); the pre-flight checks it |
| Network | the ports in [section 5](#5-network-ports-and-firewall) open between the servers |
| HAProxy servers | both in the same layer-2 network/subnet as the VIP; the interface `VIP_INTERFACE` (e.g. `eth0`, `ens192`) must exist with the same name on both and carry their configured IP |
| PostgreSQL servers | the directories you enter for `PG_BIN_DIR` (programs) and `PG_DATA_DIR` / `PG_WAL_DIR` (database files) - same paths on both servers; enough disk space for the data and WAL directory (a dedicated file system is recommended); the replica needs space for a full copy |
| Time | synchronized clocks (chrony) are strongly recommended for etcd, TLS certificate validity and log correlation |

### Administration server (the server that runs the scripts)

| Requirement | Details |
|---|---|
| Operating system | RHEL 8, 9 or 10 (normally one of the seven servers) |
| User | `root` recommended (`configure.sh` does not require root) |
| Tools | `bash`, `ssh`, `ssh-keygen`, `tar`, `openssl`, `sha256sum` - standard on RHEL (`dnf install openssh-clients openssl tar`) |
| SSH password login | RHEL 9/10: built in (`SSH_ASKPASS`). RHEL 8 (OpenSSH 8.0): needs `sshpass` (EPEL) - **or** install the SSH key yourself before running `deploy.sh` |
| SSH reachability | TCP `SSH_PORT` (default 22) to **all seven servers, including itself** |
| Local software | optional local copies of the software must be stored on this server |
| Git | only to clone the repository (or copy the `prod_scripts` directory any other way) |

## 5. Network ports and firewall

| Port / protocol | From | To | Purpose |
|---|---|---|---|
| 22/tcp (`SSH_PORT`) | administration server | all seven servers (incl. itself) | deployment |
| 2379/tcp (`ETCD_CLIENT_PORT`) | PostgreSQL servers, etcd servers | etcd servers | etcd client API (Patroni) |
| 2380/tcp (`ETCD_PEER_PORT`) | etcd servers | etcd servers | etcd peer / Raft |
| 5432/tcp (`PG_PORT`) | HAProxy servers, PostgreSQL servers | PostgreSQL servers | client traffic via HAProxy, replication, pg_rewind |
| 8008/tcp (`PATRONI_REST_PORT`) | HAProxy servers, PostgreSQL servers | PostgreSQL servers | Patroni REST API / health checks |
| 5000/tcp (`HAPROXY_WRITE_PORT`) | applications | VIP (HAProxy servers) | read/write connections -> primary |
| 5001/tcp (`HAPROXY_READ_PORT`) | applications | VIP (HAProxy servers) | read-only connections -> replica |
| VRRP (IP protocol 112) | haproxy-node-01 <-> haproxy-node-02 | | Keepalived (unicast) |
| 443/tcp outbound | servers without a local software source | download.postgresql.org, pypi.org + files.pythonhosted.org, github.com (+ its release download host), RHEL repositories | downloads |

When **firewalld** is running, the setup scripts open the required ports themselves (etcd:
2379/2380, PostgreSQL: 5432/8008, HAProxy: 5000/5001, Keepalived: VRRP from the peer). When
firewalld is not running nothing is changed and the log says which ports must be allowed.
Network firewalls between the servers must be opened by you.

**SELinux** may stay in enforcing mode: the scripts label the PostgreSQL data/WAL directories
(`postgresql_db_t`) and enable `haproxy_connect_any`.

## 6. Repository layout

```
README.md                         this file
prod_scripts/
  configure.sh                    creates / updates prod_scripts/pgha.conf (the ONE configuration file)
  deploy.sh                       master script: SSH set-up, pre-flight, deployment, verification
  pgha.conf.example               every setting with an explanation (template)
  lib/
    sources.sh                    software source validation (used by configure.sh and deploy.sh)
  server-scripts/                 scripts that run ON the cluster servers (copied there by deploy.sh)
    common/                       shared functions
      common.sh                     option parsing, config loading, root check
      logging.sh                    log_info / log_ok / log_warn / log_error / die, log files
      validation.sh                 IP / port / name / password / yes-no validation
      network-check.sh              TCP checks, require_local_ip (wrong-server guard)
      package-manager.sh            dnf installation helpers
      security.sh                   file permissions, SELinux, firewalld helpers
      etcd.sh  postgres.sh  haproxy.sh  keepalived.sh   component logic
    configuration/
      collect-infrastructure-config.sh   validates the configuration, writes per-role .env files
      setup-passwordless-ssh.sh          SSH key installation (used by deploy.sh)
      cluster.env.example                every advanced setting with its default
      <role>.env.example                 example per-role configuration files
    etcd-node-01/  etcd-node-02/  etcd-node-03/      setup-etcd-node-0X.sh
    postgres-primary/   setup-postgres-primary.sh    (bootstraps the cluster)
    postgres-secondary/ setup-postgres-secondary.sh  (clones the replica)
    haproxy-node-01/  haproxy-node-02/               setup-haproxy-node-0X.sh
    keepalived-master/  keepalived-backup/           setup-keepalived-*.sh
    operations/                   day-2 scripts (installed on every server under /opt/pgha/operations)
      cluster-status.sh  check-replication.sh  check-etcd-quorum.sh  check-haproxy.sh
      check-vip.sh  controlled-switchover.sh  recover-old-primary.sh  validate-data-integrity.sh
```

Not in git (see `.gitignore`): `prod_scripts/pgha.conf`, `prod_scripts/generated/`,
`prod_scripts/logs/` - they contain passwords, keys and environment-specific data.

## 7. Installation step by step

The example uses pg-node-01 as the administration server and `root` as the user. Replace the IP
addresses with your own.

### Step 1 - prepare the seven servers

On every server:

1. Install RHEL 8/9/10 and register it (`subscription-manager register`) or point it to your
   local repository mirror; check with `dnf repolist`.
2. Configure the static IP address you will enter in `pgha.conf` (on the HAProxy servers on the
   interface you will enter as `VIP_INTERFACE`).
3. Make sure the SSH user can log in with a password (`root`, or a user with passwordless
   `sudo`: `echo 'pgadmin ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/90-pgadmin`).
   Password authentication is only needed once; afterwards key login is used. If your policy
   forbids password logins, install the administration server's public key yourself
   (`ssh-copy-id`) and leave the SSH password empty.
4. Open the ports listed in [section 5](#5-network-ports-and-firewall) in network firewalls.
5. Reserve the VIP address (it must not be in use by any machine).

### Step 2 - get the scripts on the administration server

```bash
# on pg-node-01, as root
dnf -y install git                     # or copy the prod_scripts directory by other means
git clone https://github.com/rameshsraj/patronisetup.git /root/patronisetup
cd /root/patronisetup/prod_scripts
chmod 700 /root/patronisetup
```

Do **not** place the repository under `/opt/pgha` - `deploy.sh` refuses to run from there.

### Step 3 - (optional) place local software on the administration server

Skip this step if all servers can download from the internet. Otherwise copy the software to the
administration server, e.g. under `/root/media/` - see
[section 10](#10-software-sources-local-files-or-internet-download) for what each directory must
contain and how to prepare it. You can mix: e.g. etcd and Patroni local, PostgreSQL / HAProxy /
Keepalived from the repositories.

If you have **PostgreSQL binaries** (a directory or `.tar.gz` with `bin/`, `lib/`, `share/`),
put them here as well - PostgreSQL is then installed from exactly these binaries into the
directory you choose in Step 4 and nothing is downloaded for PostgreSQL.

### Step 3a - decide the PostgreSQL directories (required)

Before running `configure.sh`, decide - for **both** PostgreSQL servers, same paths on both:

| Question | Example | Rule |
|---|---|---|
| Where are the PostgreSQL programs installed? (`PG_BIN_DIR`) | `/usr/pgsql-17/bin` (RPM/PGDG) or `/opt/postgresql/17/bin` (binaries/source) | must end in `/bin`; its parent is the installation directory; RPM packages can only use `/usr/pgsql-<ver>/bin` |
| Where are the database files stored? (`PG_DATA_DIR`) | `/pgdata/17/data` | empty or not yet existing; ideally on its own file system; not inside the installation directory |
| Where is the WAL stored? (`PG_WAL_DIR`) | `/pgdata/17/wal` (default: next to the data directory) | separate from the data directory; may be a different file system/disk |

These values are **mandatory**: `configure.sh` will not accept an empty answer and `deploy.sh`
refuses to run without them. Details and all rules:
[section 11](#11-postgresql-binary-and-data-directories-required).

### Step 4 - create the configuration (configure.sh)

```bash
bash configure.sh
```

`configure.sh` asks section by section; **Enter** keeps the value shown in `[brackets]`; each
answer is validated immediately and asked again when invalid:

| Section | Questions |
|---|---|
| Servers | cluster name, IP of each of the seven servers, Patroni member names of the two PostgreSQL servers, VIP, VIP prefix length, VIP network interface |
| SSH | SSH user, SSH password (hidden input), SSH port, SSH key path, remove the password after key login works (yes) |
| Software sources | PostgreSQL version + source, Patroni version + source, etcd version + source, HAProxy source, Keepalived source (empty = download; `-` clears a value) |
| **PostgreSQL directories (REQUIRED)** | PostgreSQL binary (bin) installation directory `PG_BIN_DIR`, PostgreSQL data directory `PG_DATA_DIR` - shown as `[required]`, no default; WAL directory `PG_WAL_DIR` (default `<parent of data>/wal`) |
| Storage on the etcd servers | etcd data directory |
| Credentials | PostgreSQL superuser password, replication user + password, Patroni REST API user + password, VRRP password, etcd cluster token - **Enter = generate a strong random value** |
| TLS | PostgreSQL SSL (yes/no), etcd mutual TLS (yes/no), directory with your own certificates (empty = internal CA) |

At the end the complete configuration is validated (all IPs distinct, VIP in the subnet of both
HAProxy servers, ports, names, passwords, PostgreSQL directories) and written to
`prod_scripts/pgha.conf` with mode 600.

The PostgreSQL directory questions are asked **after** the software sources, because the
allowed binary directory depends on `PG_SOURCE`. Each question first explains what is expected;
after the answer `configure.sh` shows how PostgreSQL will get there. Example with a binaries
archive:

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

An invalid answer is explained and asked again, e.g.:

```
PostgreSQL binary (bin) installation directory - REQUIRED [required]: /opt/postgresql/17
  Invalid value for PG_BIN_DIR: must be a dedicated directory ending in /bin, e.g. /opt/postgresql/17/bin - its parent directory is the PostgreSQL installation directory
PostgreSQL data directory - REQUIRED [required]: /opt/postgresql/17/data
  Invalid value for PG_DATA_DIR: /opt/postgresql/17/data must not be inside the PostgreSQL installation directory /opt/postgresql/17 (or contain it) - keep software and data apart
```

Useful variants:

```bash
bash configure.sh --show                        # print the configuration, passwords masked
bash configure.sh                               # run again to change values (existing values are the defaults)

# non-interactive (e.g. automation): values from a file and/or KEY=VALUE arguments,
# the SSH password from the environment so that it is not visible on the command line
read -rs PGHA_SSH_PASSWORD; export PGHA_SSH_PASSWORD
bash configure.sh --non-interactive --env-file /root/answers.env ETCD_SOURCE=/root/media/etcd/etcd-v3.6.16-linux-amd64.tar.gz
```

An answers file uses the same `KEY='value'` lines as [`pgha.conf.example`](prod_scripts/pgha.conf.example).
Order of precedence: built-in defaults < existing `pgha.conf` < `--env-file` < `KEY=VALUE`.
In non-interactive mode `PG_BIN_DIR` and `PG_DATA_DIR` must be given (in the file or as
`KEY=VALUE`); otherwise `configure.sh` stops with `PG_BIN_DIR: required - ...` and exit code 2.
How to change values later: [section 13](#13-changing-the-configuration).

### Step 5 - check SSH and all servers without installing anything

```bash
bash deploy.sh --validate-only
```

This loads and validates `pgha.conf`, re-checks every software source, creates the SSH key (if
missing) and installs it on all seven servers with the SSH password, checks `sudo`, and runs the
pre-flight on every server (OS, systemd, VIP interface, CPU architecture for local etcd archives,
internet / repository access for every component without local source, and on the PostgreSQL
servers: the PostgreSQL binary directory, data and WAL directory and free disk space). **Nothing
is installed** - only the SSH key. Repeat until it reports
`Validation complete ... all servers are ready for deployment`.

### Step 6 - deploy

```bash
bash deploy.sh            # shows the deployment plan and asks you to type 'yes'
bash deploy.sh --yes      # no confirmation (automation)
```

A first deployment takes several minutes, mostly depending on download speed. Every step is
shown with the server and IP it runs on; the run ends with the verification and
`deploy.sh finished successfully`. If a step fails, the run stops and shows the step log; fix the
cause and run `deploy.sh` again - completed steps are detected and skipped/validated.

### Step 7 - check the cluster yourself

```bash
# on pg-node-01 or pg-node-02
/opt/patroni/bin/patronictl -c /etc/patroni/patroni.yml list
bash /opt/pgha/operations/cluster-status.sh
bash /opt/pgha/operations/check-replication.sh

# on haproxy-node-01 / -02
bash /opt/pgha/operations/check-vip.sh
bash /opt/pgha/operations/check-haproxy.sh

# from an application server (password = PG_SUPERUSER_PASSWORD, see configure.sh --show / pgha.conf)
psql "host=10.10.10.100 port=5000 user=postgres dbname=postgres connect_timeout=5" -c 'select inet_server_addr(), pg_is_in_recovery()'
psql "host=10.10.10.100 port=5001 user=postgres dbname=postgres connect_timeout=5" -c 'select inet_server_addr(), pg_is_in_recovery()'
```

Expected `patronictl list` output (abridged):

```
+ Cluster: pgha-cluster (7712745685918540719) ---+----+-------------+-----+------------+-----+
| Member     | Host        | Role    | State     | TL | Receive LSN | Lag | Replay LSN | Lag |
+------------+-------------+---------+-----------+----+-------------+-----+------------+-----+
| pg-node-01 | 10.10.10.21 | Leader  | running   |  1 |             |     |            |     |
| pg-node-02 | 10.10.10.22 | Replica | streaming |  1 |   0/3037730 |   0 |  0/3037730 |   0 |
+------------+-------------+---------+-----------+----+-------------+-----+------------+-----+
```

Finally, **back up `prod_scripts/pgha.conf` and `prod_scripts/generated/`** to a safe location.

## 8. What deploy.sh does

```
bash deploy.sh [--config FILE] [--yes] [--validate-only]
```

| Phase | What happens | Stops with |
|---|---|---|
| 1. Configuration | loads `pgha.conf`; refuses to run from inside `/opt/pgha`; checks that `PG_BIN_DIR` and `PG_DATA_DIR` are set and valid; re-validates every software source (the path may have changed since `configure.sh`); generates the per-role `.env` files in `generated/config/`; with TLS and no own certificates creates an internal CA and certificates in `generated/tls/` | exit 2 - *nothing was changed on any server* |
| 2. SSH | checks key login to all seven IPs; when it does not work yet, installs the key with `SSH_PASSWORD` (waits while OpenSSH 9.8+ `PerSourcePenalties` temporarily refuses connections after a failed password); checks `sudo`; removes `SSH_PASSWORD` from `pgha.conf` (`SSH_CLEAR_PASSWORD=yes`) | exit 4 - *set up SSH and re-run the script* |
| 3. Pre-flight | on every server: supported OS + version, systemd, `dnf`, `tar`/`curl`, CPU/RAM info; etcd: archive architecture or GitHub reachability; PostgreSQL: PGDG reachability (only when PostgreSQL is downloaded) and PyPI reachability (no local Patroni), the PostgreSQL binary directory (existing installation and its version), the data and WAL directory (empty, or an existing database of the right version) and free disk space; HAProxy: own IP on `VIP_INTERFACE`, `haproxy`/`socat`/`keepalived` available in dnf when no local RPM | exit 1 - *nothing was installed* |
| `--validate-only` | ends here | exit 0 |
| Confirmation | shows the plan (server, IP, roles); type `yes` (or `--yes`) | exit 3 when cancelled |
| 4. Distribution | to each server over SSH: `/opt/pgha/common`, `/opt/pgha/operations`, the directory of its own role(s), `/opt/pgha/configuration/<role>.env` (mode 600), its local software under `/opt/pgha/media/<component>`, its certificates | exit 1 |
| 5. Installation | runs the role scripts over SSH, one server at a time, in this order (see below) | exit 1 + step log |
| 6. Verification | etcd quorum, Patroni cluster status, streaming replication, HAProxy routing on both HAProxy servers, Keepalived VIP on both, SQL through the VIP on the write port (must reach the primary) and the read port (must reach the replica) | exit 1 |

Installation order:

```
 1-3  etcd-node-01, etcd-node-02, etcd-node-03   setup-etcd-node-0X.sh      install, configure, start etcd
 4    etcd-node-01                               setup-etcd-node-01.sh      validate the 3-member cluster (quorum, leader, replication of a test key)
 5    pg-node-01                                 setup-postgres-primary.sh  --authorize-bootstrap: PostgreSQL + Patroni, bootstrap the cluster (initdb once)
 6    pg-node-02                                 setup-postgres-secondary.sh --authorize-clone: PostgreSQL + Patroni, clone from the primary (pg_basebackup)
 7-8  haproxy-node-01, haproxy-node-02           (local RPMs if given) setup-haproxy-node-0X.sh
 9-10 haproxy-node-01, haproxy-node-02           (local RPMs if given) setup-keepalived-master.sh / setup-keepalived-backup.sh
```

Safety rules built into the role scripts:

- every role script first checks that the server owns the role's configured IP (exit 3 otherwise)
- the configuration file must belong to the role it is used for (`PGHA_ROLE`), be owned by root
  and have mode 600 or 400
- the primary is only bootstrapped (initdb) when explicitly authorised (`--authorize-bootstrap`,
  passed by deploy.sh) and only when the cluster does not exist in etcd yet, no leader exists,
  Patroni runs on neither PostgreSQL server and the data and WAL directories are empty; an
  existing member is only started when its data belongs to this cluster (system identifier check)
- the replica is only cloned with `--authorize-clone` and only into an empty data directory
- existing configuration files are backed up before they are replaced; etcd member data is
  never modified
- data directories are never deleted - also not by Patroni (`remove_data_directory_on_rewind_failure: false`,
  `remove_data_directory_on_diverged_timelines: false`)

Re-running `deploy.sh` is safe at any time: it re-distributes the files, re-runs every step
(each step detects what is already done and validates it) and verifies the cluster again. The
database system identifier and data stay unchanged.

## 9. What is installed on each server

### All servers

| Path | Content |
|---|---|
| `/opt/pgha/common/`, `/opt/pgha/operations/` | shared functions and day-2 scripts |
| `/opt/pgha/<role>/` | setup script(s) of this server's role only |
| `/opt/pgha/configuration/<role>.env` | role configuration (mode 600, root only - contains the passwords this role needs) |
| `/opt/pgha/media/<component>/` | local software copied by deploy.sh (only when a local source is configured) |
| `/etc/pgha/tls/` | certificates/keys for this role (only with TLS) |
| `/var/log/pgha/setup-<role>.log` | log of every setup script run on this server |

### etcd servers (etcd-node-01/02/03)

| Item | Value |
|---|---|
| Binaries | `/usr/local/bin/etcd`, `etcdctl`, `etcdutl` |
| Configuration | `/etc/etcd/etcd.conf.yml` (listens on the server's own IP, ports 2379/2380) |
| Data | `/var/lib/etcd` (`ETCD_DATA_DIR`), OS user `etcd` |
| Service | `etcd.service` (enabled) - `journalctl -u etcd` |

### PostgreSQL servers (pg-node-01/02)

| Item | Value |
|---|---|
| PostgreSQL | in `PG_BIN_DIR` (installation directory = its parent): `/usr/pgsql-17/bin` for PGDG RPMs, or e.g. `/opt/postgresql/17/bin` for provided binaries / source code; OS user `postgres`. For binaries/source also `/etc/ld.so.conf.d/pgha-postgresql-17.conf` (library path `<installation directory>/lib`) |
| Patroni | Python virtual environment `/opt/patroni` (`/opt/patroni/bin/patroni`, `patronictl`); RHEL 8 uses Python 3.11, RHEL 9/10 the system Python 3 |
| Patroni configuration | `/etc/patroni/patroni.yml` (mode 600; `postgresql.bin_dir` = `PG_BIN_DIR`, `data_dir` = `PG_DATA_DIR`) |
| PostgreSQL settings | `/etc/patroni/postgresql.base.conf` (included by Patroni), `/etc/patroni/pg_hba.conf` |
| Data / WAL | `PG_DATA_DIR` and `PG_WAL_DIR` (e.g. `/pgdata/17/data`, `/pgdata/17/wal`), owner `postgres`, mode 0700, initialised with data checksums; `pg_wal` in the data directory is a link to the WAL directory |
| Listen addresses | PostgreSQL: own IP + 127.0.0.1 on 5432; Patroni REST API: own IP on 8008 |
| Service | `patroni.service` (enabled) starts/stops PostgreSQL; with RPM installs `postgresql-17.service` is disabled (binaries/source installs have no PostgreSQL unit) |
| PostgreSQL logs | `<data directory>/log/postgresql-<weekday>.log`; Patroni: `journalctl -u patroni` |

Main PostgreSQL / Patroni settings (bootstrap values, stored in etcd):

| Setting | Value |
|---|---|
| `wal_level` / `hot_standby` / `wal_log_hints` | `replica` / `on` / `on` |
| `max_wal_senders` / `max_replication_slots` | 10 / 10 |
| `use_slots` / `use_pg_rewind` | `true` / `true` |
| `ttl` / `loop_wait` / `retry_timeout` | 30 / 10 / 10 seconds (`PATRONI_TTL`, `PATRONI_LOOP_WAIT`, `PATRONI_RETRY_TIMEOUT`) |
| `maximum_lag_on_failover` | 1048576 bytes (1 MB) - a replica lagging more is not promoted |
| `synchronous_mode` | `false` (asynchronous replication; `PATRONI_SYNCHRONOUS_MODE=yes` to enable) |
| `password_encryption` | `scram-sha-256` |
| Logging | `logging_collector`, connections/disconnections, checkpoints, lock waits, replication commands |

`pg_hba.conf` (identical on both nodes) allows: local `postgres` (peer), replication between
the two PostgreSQL servers and from 127.0.0.1 (needed by Patroni for pg_rewind decisions),
`postgres` between the PostgreSQL servers, and **application connections only from the two
HAProxy servers** (`scram-sha-256`; `hostssl` when PostgreSQL SSL is enabled).

### HAProxy servers (haproxy-node-01/02)

| Item | Value |
|---|---|
| HAProxy | RPM `haproxy` (+ `socat`); `/etc/haproxy/haproxy.cfg` (validated with `haproxy -c` before use); `haproxy.service` |
| Frontends | `*:5000` -> server answering Patroni `GET /primary`; `*:5001` -> servers answering `GET /replica` (round robin) |
| Health checks | every 3 s, 3 failures = down, 2 successes = up, sessions of a down server are closed |
| Keepalived | RPM `keepalived`; `/etc/keepalived/keepalived.conf` (mode 600, validated with `keepalived -t`); `keepalived.service` |
| VRRP | instance `PGHA_VIP`, `virtual_router_id` 51, priority 150 (MASTER) / 100 (BACKUP), unicast between the two HAProxy IPs, password authentication, preemption on |
| Health script | `/usr/libexec/keepalived/pgha_check_haproxy.sh` - HAProxy active **and** port 5000 accepting connections; 2 failures -> FAULT (VIP released) |

## 10. Software sources: local files or internet download

Each software source in `pgha.conf` is either a **path on the administration server** (the
software is copied by `deploy.sh` to the servers that need it - into `/opt/pgha/media/` - and
installed from there; no internet needed for that component) or **empty** (the servers
download it from the internet).

| Setting | Local path must contain | Empty = download from |
|---|---|---|
| `PG_SOURCE` | **binaries** (`bin/postgres`, `initdb`, `pg_ctl`, ... plus `lib/` and `share/`), **or** a directory with the PGDG RPMs `postgresql<ver>`, `-libs`, `-server` (others optional), **or** PostgreSQL source code (`configure` + `src/backend`) - as directory or `.tar[.gz/.bz2/.xz]` archive. Binaries and source are installed into the parent of `PG_BIN_DIR`, see [section 11](#11-postgresql-binary-and-data-directories-required) | PGDG repository (into `/usr/pgsql-<ver>`) |
| `PATRONI_SOURCE` | directory with `patroni-<PATRONI_VERSION>-*.whl` and all dependency wheels (`pip wheel 'patroni[etcd3,psycopg3]==4.1.5'`) | PyPI |
| `ETCD_SOURCE` | release archive `etcd-v<ETCD_VERSION>-linux-amd64.tar.gz` (or arm64); a `SHA256SUMS` file next to it is verified | GitHub releases |
| `HAPROXY_SOURCE` | `haproxy-<ver>.rpm` or a directory containing it (plus dependencies) | dnf repositories |
| `KEEPALIVED_SOURCE` | `keepalived-<ver>.rpm` or a directory containing it | dnf repositories |
| `TLS_SOURCE_DIR` | `ca.crt`, `server.crt/.key` (PostgreSQL SSL), `etcd.crt/.key`, `etcd-client.crt/.key` (etcd TLS) | deploy.sh creates an internal CA |

A configured path **may not exist** or may hold the wrong software, so the content is validated -
in `configure.sh` when the value is entered and again in `deploy.sh` before any server is
contacted (the path may have changed in between):

- the path must be absolute (`configure.sh` converts relative and `~` paths), exist, be readable
  and not be an empty file
- PostgreSQL: the required RPMs are present and really are RPM files, the source code /
  binaries are complete, and the version matches `PG_VERSION`; archives are listed and checked
  without unpacking
- Patroni: the wheel of exactly `PATRONI_VERSION` plus `psycopg`, `psycopg_binary` and
  `python_etcd` wheels are present and are valid wheel (zip) files
- etcd: file name matches `ETCD_VERSION`, the archive is readable and contains `etcd`, `etcdctl`
  and `etcdutl`, and the `SHA256SUMS` checksum matches (when present)
- HAProxy / Keepalived: an RPM of the right package, valid RPM file
- TLS: required files present, certificates parse and are not expired, keys are unencrypted
  and belong to their certificate, certificates are signed by `ca.crt`

Interactive `configure.sh` explains the problem and asks again (enter a correct path, or `-` to
download from the internet instead). `configure.sh --non-interactive` and `deploy.sh` stop with
exit code 2 and the reason - no configuration is written and no server is touched.

Example messages (from `deploy.sh`; `configure.sh` shows the same text):

```
PG_SOURCE: /root/media/pg17 does not exist on this server - enter an existing path, or leave it empty to download from the internet
PG_SOURCE: the PostgreSQL RPMs are incomplete for PG_VERSION=17 - missing: postgresql17-server (found: ...)
PATRONI_SOURCE: /root/media/patroni-wheels has no wheel for Patroni 4.1.5 (patroni-4.1.5-*.whl) - found: patroni-4.1.4-py3-none-any.whl
ETCD_SOURCE: the SHA256 checksum of etcd-v3.6.16-linux-amd64.tar.gz does not match /root/media/etcd/SHA256SUMS (damaged or incomplete download)
Correct the software source(s) above with configure.sh - nothing was changed on any server
```

### Preparing local software

Prepare the media on a machine with internet access and the **same RHEL major version and CPU
architecture** as the servers, then copy it to the administration server (e.g. `/root/media/`).

**etcd** - the official release archive plus its checksum file:

```bash
v=3.6.16
mkdir -p /root/media/etcd && cd /root/media/etcd
curl -fLO https://github.com/etcd-io/etcd/releases/download/v$v/etcd-v$v-linux-amd64.tar.gz
curl -fLO https://github.com/etcd-io/etcd/releases/download/v$v/SHA256SUMS
# pgha.conf: ETCD_SOURCE='/root/media/etcd/etcd-v3.6.16-linux-amd64.tar.gz'
```

**Patroni** - wheels built with the Python version the PostgreSQL servers will use (RHEL 8:
`python3.11`, RHEL 9/10: `python3`), because `psycopg_binary` wheels are Python-version specific:

```bash
python3 -m venv /root/wheel-builder           # RHEL 8: python3.11 -m venv ...
/root/wheel-builder/bin/pip install --upgrade pip wheel setuptools
/root/wheel-builder/bin/pip wheel --wheel-dir /root/media/patroni-wheels 'patroni[etcd3,psycopg3]==4.1.5'
# pgha.conf: PATRONI_SOURCE='/root/media/patroni-wheels'
```

**PostgreSQL** - choose **one** of the three forms.

*a) Binaries* (installed exactly as provided, into the directory you choose with `PG_BIN_DIR`).
The directory or archive must contain `bin/` (at least `postgres`, `initdb`, `pg_ctl`,
`pg_controldata`, `pg_basebackup`, `pg_rewind`, `psql`), `lib/` and `share/` - either directly or
below one top-level directory:

```
postgresql-17.6/            (or the archive root)
  bin/    postgres initdb pg_ctl pg_controldata pg_basebackup pg_rewind psql ...
  lib/    libpq.so.5 ... and the extension modules (*.so)
  share/  timezone data, extension SQL files, postgresql.conf.sample ...
```

Use binaries built for the servers' RHEL version and CPU architecture, e.g. your company build
or binaries extracted from the PGDG RPMs:

```bash
# on a RHEL 9 x86_64 machine with internet access (RHEL 8: dnf -qy module disable postgresql first)
dnf -y install dnf-plugins-core cpio https://download.postgresql.org/pub/repos/yum/reporpms/EL-9-x86_64/pgdg-redhat-repo-latest.noarch.rpm
mkdir -p /root/pgbin-build && cd /root/pgbin-build
dnf download postgresql17 postgresql17-libs postgresql17-server postgresql17-contrib
for r in *.rpm; do rpm2cpio "$r" | cpio -idmu --quiet; done
v=$(./usr/pgsql-17/bin/postgres --version | awk '{print $3}')
mv usr/pgsql-17 "postgresql-$v"
mkdir -p /root/media/postgresql
tar -czf /root/media/postgresql/postgresql-17-binaries.tar.gz "postgresql-$v"/bin "postgresql-$v"/lib "postgresql-$v"/share
# pgha.conf: PG_SOURCE='/root/media/postgresql/postgresql-17-binaries.tar.gz'  PG_BIN_DIR='/opt/postgresql/17/bin'
```

*b) PGDG RPMs* (always installed into `/usr/pgsql-<ver>`, so `PG_BIN_DIR` must be
`/usr/pgsql-17/bin`; example for RHEL 9 x86_64; on RHEL 8 run `dnf -qy module disable postgresql` first):

```bash
dnf -y install dnf-plugins-core https://download.postgresql.org/pub/repos/yum/reporpms/EL-9-x86_64/pgdg-redhat-repo-latest.noarch.rpm
dnf download --resolve --destdir /root/media/pg17 postgresql17 postgresql17-libs postgresql17-server postgresql17-contrib
# pgha.conf: PG_SOURCE='/root/media/pg17'  PG_BIN_DIR='/usr/pgsql-17/bin'
```

`dnf download --resolve` only adds dependencies missing on the machine where it runs; the
remaining dependencies are installed from the RHEL repositories on the servers.

*c) Source code* (the `postgresql-17.x.tar.gz` source archive; built on both PostgreSQL servers
with `./configure --prefix=<parent of PG_BIN_DIR> --with-openssl --with-icu` - needs the
compiler packages `gcc make readline-devel zlib-devel openssl-devel libicu-devel` from the
repositories):

```bash
# pgha.conf: PG_SOURCE='/root/media/postgresql-17.6.tar.gz'  PG_BIN_DIR='/opt/postgresql/17/bin'
```

**HAProxy / Keepalived** - RPMs from the RHEL AppStream repository:

```bash
dnf download --resolve --destdir /root/media/haproxy haproxy socat
dnf download --resolve --destdir /root/media/keepalived keepalived
# pgha.conf: HAPROXY_SOURCE='/root/media/haproxy'  KEEPALIVED_SOURCE='/root/media/keepalived'
```

Directories with RPMs are installed with `dnf install <dir>/*.rpm`, so dependencies that are not
in the directory still come from the configured repositories.

## 11. PostgreSQL binary and data directories (required)

Two values are **mandatory** for the PostgreSQL servers and are never guessed:

| Setting | Question in configure.sh | Example |
|---|---|---|
| `PG_BIN_DIR` | PostgreSQL binary (bin) installation directory - REQUIRED | `/usr/pgsql-17/bin`, `/opt/postgresql/17/bin` |
| `PG_DATA_DIR` | PostgreSQL data directory - REQUIRED | `/pgdata/17/data`, `/data/postgresql/17/data` |
| `PG_WAL_DIR` | PostgreSQL WAL directory (separate from the data directory) | default `<parent of PG_DATA_DIR>/wal`, e.g. `/pgdata/17/wal` |

The same paths are used on pg-node-01 and pg-node-02 (a replica is an exact copy of the
primary, and after a failover either server can be the primary). `configure.sh` asks for them
right after the software sources, shows `[required]` while they are empty and does not accept
an empty answer; `configure.sh --non-interactive` and `deploy.sh` stop with exit code 2 when
they are missing or invalid - before any server is contacted.

### How PostgreSQL gets into PG_BIN_DIR

The combination of `PG_SOURCE` and `PG_BIN_DIR` decides the installation method.
`configure.sh` prints the result after the answer (`-> ...`) and again in its summary
(`PostgreSQL programs : ...`):

| `PG_SOURCE` | `PG_BIN_DIR` | What happens on the PostgreSQL servers |
|---|---|---|
| binaries (directory or archive) | any dedicated directory ending in `/bin`, e.g. `/opt/postgresql/17/bin` | the provided binaries are **copied** into the installation directory (`/opt/postgresql/17`: `bin/`, `lib/`, `share/`) - **nothing is downloaded** for PostgreSQL. The library directory is registered in `/etc/ld.so.conf.d/pgha-postgresql-17.conf` (`ldconfig`). Shared libraries the programs need from the operating system (e.g. ICU, LZ4, zstd, libxml2) and that are missing are installed with `dnf` by their library name; if a library is not available in the repositories, the step stops and lists it |
| source code | any dedicated directory ending in `/bin` | built and installed with `--prefix=<parent of PG_BIN_DIR>` |
| RPM directory | must be `/usr/pgsql-17/bin` | `dnf install <dir>/*.rpm` (RPMs cannot be relocated) |
| empty | `/usr/pgsql-17/bin` | the PGDG repository is added and `postgresql17-server` + `-contrib` are installed |
| empty | any other directory | PostgreSQL 17 must **already be installed** there (e.g. your own build in `/usr/local/pgsql/bin`); it is used as is - nothing is installed and nothing is downloaded. The pre-flight fails if it is not there |

In all cases: if `PG_BIN_DIR/postgres` already exists with the right major version (e.g. a
re-run), the installation is skipped and the existing programs are used; if it exists with
another major version, the run stops - an existing installation is never replaced or
overwritten. Afterwards `postgres`, `initdb`, `pg_ctl`, `pg_controldata`, `pg_basebackup`,
`pg_rewind` and `psql` are verified (present, all shared libraries resolvable, correct version).

Rules for `PG_BIN_DIR` (checked by `configure.sh` and `deploy.sh`):

- absolute path, no spaces, ending in `/bin` - the parent is the installation directory
- not `/bin`, `/usr/bin`, `/usr/local/bin` (shared system directories)
- the installation directory must not be a system directory (`/`, `/usr`, `/opt`, `/var/lib` ...),
  not under `/tmp`, `/var/tmp`, `/run`, `/proc`, `/sys`, `/dev`, and not under `/opt/pgha`
  (that directory is replaced by every `deploy.sh` run)
- with an RPM directory in `PG_SOURCE` only `/usr/pgsql-<PG_VERSION>/bin`

### Data and WAL directory

- `PG_DATA_DIR` holds the database; `PG_WAL_DIR` holds the write-ahead log (`initdb --waldir`;
  `pg_wal` in the data directory becomes a link to it). Putting them on separate file systems
  or disks is recommended for production.
- Both must be **empty or not exist yet** for a new cluster. They are created with owner
  `postgres` and mode 0700 (parent directories are created as needed). A directory that
  already contains a PostgreSQL database of the same major version is kept and used (re-run,
  or an existing member) - it is never re-initialised, overwritten or deleted.
- Absolute path, no spaces; not a system directory, not under a temporary/virtual file system
  (`/tmp`, `/var/tmp`, `/run`, ...), not under `/opt/pgha`.
- Not inside the PostgreSQL installation directory and not containing it (software and data
  stay apart, e.g. not `/opt/postgresql/17/data` when `PG_BIN_DIR=/opt/postgresql/17/bin`).
- `PG_DATA_DIR` and `PG_WAL_DIR` must be separate directories (neither inside the other).
- Mount the file systems (and add them to `/etc/fstab`) **before** `deploy.sh`; the pre-flight
  prints the free space of the file system that will hold the data directory.

### What the pre-flight checks on the PostgreSQL servers

`deploy.sh --validate-only` (and every `deploy.sh` run before installing) reports for each
PostgreSQL server, without changing anything:

```
[OK   ] [pg-node-01] PG_BIN_DIR /opt/postgresql/17/bin: PostgreSQL 17 will be installed there
[OK   ] [pg-node-01] PG_DATA_DIR /pgdata/17/data and PG_WAL_DIR /pgdata/17/wal are empty or will be created
[INFO ] [pg-node-01] free space for PG_DATA_DIR: 412G on /pgdata
```

On a re-run the same check reports `PostgreSQL 17.x is already installed in ... - it is used as
is` and `PG_DATA_DIR ... already contains a PostgreSQL 17 database - it is kept, never
re-initialised`.

It fails (exit 1, nothing installed) when:

- `PG_BIN_DIR/postgres` exists but is another major version than `PG_VERSION`
- `PG_SOURCE` is empty, `PG_BIN_DIR` is not `/usr/pgsql-<ver>/bin` and no PostgreSQL is installed
  there (an existing installation is required in that case)
- `PG_BIN_DIR` or `PG_DATA_DIR` exists but is not a directory
- `PG_DATA_DIR` contains a database of another major version
- `PG_DATA_DIR` is not empty but is not a PostgreSQL data directory
- `PG_WAL_DIR` is not empty while `PG_DATA_DIR` contains no database
- the server is already deployed (`/etc/patroni/patroni.yml` exists) with other directories than
  `PG_BIN_DIR` / `PG_DATA_DIR` / `PG_WAL_DIR` - see [section 13](#13-changing-the-configuration)

## 12. Configuration reference (pgha.conf)

`pgha.conf` is a bash file of `KEY='value'` lines, created by `configure.sh` with mode 600. The
template with explanations is [`prod_scripts/pgha.conf.example`](prod_scripts/pgha.conf.example).

### Servers

| Setting | Default | Meaning |
|---|---|---|
| `CLUSTER_NAME` | `pgha-cluster` | Patroni scope (cluster name in etcd) |
| `ETCD_NODE_01_IP` / `_02_IP` / `_03_IP` | - | IPs of the three etcd servers |
| `PG_PRIMARY_HOSTNAME` / `PG_PRIMARY_IP` | `pg-node-01` / - | Patroni member name and IP of the initial primary |
| `PG_SECONDARY_HOSTNAME` / `PG_SECONDARY_IP` | `pg-node-02` / - | Patroni member name and IP of the replica |
| `HAPROXY_NODE_01_IP` / `HAPROXY_NODE_02_IP` | - | IPs of the HAProxy servers (Keepalived MASTER / BACKUP) |
| `VIP` / `VIP_PREFIX` / `VIP_INTERFACE` | - / `24` / `eth0` | application virtual IP, its prefix length and the interface it is added to on the HAProxy servers |

The member names are Patroni names (shown by `patronictl list`); they do not have to match the
OS host names. Placement is decided by the IPs only.

### SSH

| Setting | Default | Meaning |
|---|---|---|
| `SSH_USER` | `root` | user on all seven servers (`root` or passwordless `sudo`) |
| `SSH_PASSWORD` | - | used only to install the SSH key; removed after key login works |
| `SSH_PORT` | `22` | SSH port |
| `SSH_IDENTITY` | `~/.ssh/id_ed25519` | private key on the administration server (created when missing) |
| `SSH_CLEAR_PASSWORD` | `yes` | remove `SSH_PASSWORD` from the file once key login works |

### Software

| Setting | Default | Meaning |
|---|---|---|
| `PG_VERSION` | `17` | PostgreSQL major version |
| `PG_SOURCE` | empty | local PostgreSQL binaries / RPM directory / source code (empty = PGDG repository or existing installation, see [section 11](#11-postgresql-binary-and-data-directories-required)) |
| `PATRONI_VERSION` | `4.1.5` | Patroni version |
| `PATRONI_SOURCE` | empty | local wheel directory (empty = PyPI) |
| `ETCD_VERSION` | `3.6.16` | etcd version |
| `ETCD_SOURCE` | empty | local etcd release archive (empty = GitHub) |
| `HAPROXY_SOURCE` / `KEEPALIVED_SOURCE` | empty | local RPM file or directory (empty = dnf repositories) |

### PostgreSQL directories (required)

| Setting | Default | Meaning |
|---|---|---|
| `PG_BIN_DIR` | **none - required** | directory of the PostgreSQL programs; its parent is the installation directory (`PG_INSTALL_PREFIX` is derived from it and must not be set differently) |
| `PG_DATA_DIR` | **none - required** | PostgreSQL data directory |
| `PG_WAL_DIR` | `<parent of PG_DATA_DIR>/wal` | PostgreSQL WAL directory |

### Storage and credentials

| Setting | Default | Meaning |
|---|---|---|
| `ETCD_DATA_DIR` | `/var/lib/etcd` | etcd data directory |
| `PG_SUPERUSER_PASSWORD` | generated | password of `postgres` |
| `PG_REPLICATION_USER` / `PG_REPLICATION_PASSWORD` | `replicator` / generated | replication user |
| `PATRONI_RESTAPI_USER` / `PATRONI_RESTAPI_PASSWORD` | `patroni` / generated | protects the write endpoints of the Patroni REST API |
| `KEEPALIVED_AUTH_PASS` | generated | VRRP password (1-8 letters/digits) |
| `ETCD_CLUSTER_TOKEN` | generated | etcd initial cluster token |

### TLS

| Setting | Default | Meaning |
|---|---|---|
| `PG_SSL_ENABLED` | `no` | PostgreSQL SSL; `pg_hba` then requires `hostssl` for network connections |
| `ETCD_TLS_ENABLED` | `no` | etcd client + peer TLS with mutual certificate authentication |
| `TLS_SOURCE_DIR` | empty | directory with your own certificates (empty = internal CA) |

### Advanced settings

Any variable of [`cluster.env.example`](prod_scripts/server-scripts/configuration/cluster.env.example)
can be added to `pgha.conf` (or given as `KEY=VALUE` to `configure.sh`); it is preserved and
passed to the servers. Defaults apply otherwise. The most useful ones:

| Setting | Default | Meaning |
|---|---|---|
| `PG_PORT` | `5432` | PostgreSQL port |
| `PATRONI_REST_PORT` | `8008` | Patroni REST API port |
| `ETCD_CLIENT_PORT` / `ETCD_PEER_PORT` | `2379` / `2380` | etcd ports |
| `HAPROXY_WRITE_PORT` / `HAPROXY_READ_PORT` | `5000` / `5001` | application ports on the VIP |
| `PG_LOCALE` | `C.UTF-8` | locale for initdb |
| `PATRONI_TTL` / `PATRONI_LOOP_WAIT` / `PATRONI_RETRY_TIMEOUT` | `30` / `10` / `10` | failure detection timing |
| `PATRONI_MAX_LAG_ON_FAILOVER` | `1048576` | maximum replica lag (bytes) for promotion |
| `PATRONI_SYNCHRONOUS_MODE` | `no` | `yes` = synchronous replication (no committed transaction lost on failover; writes wait for the replica) |
| `PG_ARCHIVE_ENABLED` / `PG_ARCHIVE_COMMAND` | `no` / empty | WAL archiving (e.g. to your backup system) |
| `KEEPALIVED_ROUTER_ID` | `51` | VRRP router id - must be unique in the network segment |
| `KEEPALIVED_PRIORITY_MASTER` / `_BACKUP` | `150` / `100` | VRRP priorities |
| `KEEPALIVED_PREEMPT` | `yes` | the MASTER takes the VIP back when it is healthy again |

Patroni `bootstrap.dcs` settings (`ttl`, `loop_wait`, `maximum_lag_on_failover`,
`synchronous_mode`, PostgreSQL parameters ...) are written to etcd **once**, when the cluster is
created. Change them later with `patronictl -c /etc/patroni/patroni.yml edit-config`, not by
re-running deploy.sh.

## 13. Changing the configuration

All values live in one file, `prod_scripts/pgha.conf` (mode 600). There are four ways to look at
or change them; all of them validate the result the same way, and nothing is changed on any
server until you run `deploy.sh`.

### Show the current values

```bash
bash configure.sh --show          # all values, passwords masked
```

### a) Interactively - recommended

```bash
bash configure.sh
```

Every question shows the current value in `[brackets]`: press **Enter** to keep it, or type a
new value. Password questions show `[Enter = keep current]`. For software sources type `-` to
clear the value (= download from the internet). Only the values you type change.

### b) Single values without questions

```bash
# change one or more values, keep everything else
bash configure.sh --non-interactive PG_DATA_DIR=/pgdata/17/data PG_WAL_DIR=/pgwal/17/wal

# switch PostgreSQL to provided binaries installed under /opt/postgresql/17
bash configure.sh --non-interactive PG_SOURCE=/root/media/postgresql/postgresql-17-binaries.tar.gz PG_BIN_DIR=/opt/postgresql/17/bin

# back to the PGDG repository (download)
bash configure.sh --non-interactive PG_SOURCE= PG_BIN_DIR=/usr/pgsql-17/bin

# empty value = default; here the WAL directory is derived again from the data directory
bash configure.sh --non-interactive PG_DATA_DIR=/pgdata/17/data PG_WAL_DIR=

# advanced settings (section 12) are added the same way
bash configure.sh --non-interactive PG_PORT=5433 KEEPALIVED_ROUTER_ID=61
```

The same works with an answers file: `bash configure.sh --non-interactive --env-file /root/answers.env`.

### c) Editing pgha.conf with an editor

```bash
vi pgha.conf                              # KEY='value' lines - keep the single quotes
bash configure.sh --non-interactive       # validates every value and rewrites the file (mode 600)
```

Always run `configure.sh` (or at least `deploy.sh --validate-only`) after editing by hand - a
typo, e.g. a data directory inside the installation directory, is reported with the reason
and the exit code 2 before any server is touched. Keep the file mode 600 (`deploy.sh` refuses
a file readable by others).

### d) Check the result on the servers

```bash
bash deploy.sh --validate-only            # SSH + pre-flight on all servers, nothing installed
bash deploy.sh                            # apply
```

### Which values can be changed when

| Setting(s) | Before the first deployment | After the cluster has been deployed |
|---|---|---|
| `PG_BIN_DIR`, `PG_DATA_DIR`, `PG_WAL_DIR` | freely | **fixed**. The pre-flight stops with `this server is already deployed with PG_BIN_DIR=... PG_DATA_DIR=...` and the role scripts refuse (exit 3) - a changed value would point Patroni at other programs or an empty directory. Moving data to another directory is a manual maintenance operation (stop Patroni on the replica, move/copy, adjust `/etc/patroni/patroni.yml`, start; then switch over and repeat) |
| `PG_SOURCE`, `PATRONI_SOURCE`, `ETCD_SOURCE`, `HAPROXY_SOURCE`, `KEEPALIVED_SOURCE` | freely | any time; they are only used to install a component that is not installed yet (installed components are never replaced) |
| `PG_VERSION`, `PATRONI_VERSION`, `ETCD_VERSION` | freely | an upgrade is planned maintenance; a re-run stops (exit 3) when another version is installed |
| server IPs, member names, `CLUSTER_NAME`, `VIP`, `VIP_INTERFACE` | freely | maintenance operation on the running cluster - not done by `deploy.sh` |
| passwords, `ETCD_CLUSTER_TOKEN` | freely (Enter = generate) | do not change in `pgha.conf` alone: they are stored in PostgreSQL, etcd and the services |
| Patroni `bootstrap.dcs` settings (`PATRONI_TTL`, `PATRONI_LOOP_WAIT`, `PATRONI_MAX_LAG_ON_FAILOVER`, `PATRONI_SYNCHRONOUS_MODE`, ...) | freely | `patronictl -c /etc/patroni/patroni.yml edit-config` |
| `SSH_USER`, `SSH_PASSWORD`, `SSH_PORT`, `SSH_IDENTITY` | freely | any time (used only by `deploy.sh`) |
| `PG_SSL_ENABLED`, `ETCD_TLS_ENABLED`, `TLS_SOURCE_DIR` | freely | plan TLS before the first deployment; enabling it later is a maintenance operation |

Back up `pgha.conf` and `generated/` again after every change.

## 14. Connecting applications

| Purpose | Host | Port |
|---|---|---|
| read/write (always the current primary) | `VIP` | `5000` |
| read-only (the replica; connections fail while no replica is healthy) | `VIP` | `5001` |

```bash
psql "host=10.10.10.100 port=5000 dbname=appdb user=appuser connect_timeout=5"
```

```
jdbc:postgresql://10.10.10.100:5000/appdb?connectTimeout=5&tcpKeepAlive=true
```

- Applications must connect **through the VIP**: `pg_hba.conf` accepts application connections
  only from the two HAProxy servers (HAProxy works in TCP mode, so PostgreSQL sees the HAProxy
  server as client).
- Use a connect timeout (`connect_timeout=5` / `PGCONNECT_TIMEOUT`) and **retry on connection
  errors**: during a failover the write port is unavailable for a short time and existing
  sessions to the old primary are closed.
- With `PG_SSL_ENABLED=yes` use `sslmode=require`, or `sslmode=verify-full` with the CA
  certificate (`ca.crt`) - the certificate issued by the internal CA contains the VIP and both
  PostgreSQL IPs (with your own certificates, include the VIP in the SANs).
- Create application databases and users as usual on the primary (port 5000), e.g.
  `CREATE ROLE appuser LOGIN PASSWORD '...'; CREATE DATABASE appdb OWNER appuser;` - they are
  replicated to the replica automatically.

## 15. Day-2 operations

The operations scripts are installed on **every** server under `/opt/pgha/operations/` and use
the role configuration of that server. Run them as root on the server type shown:

| Script | Run on | What it does |
|---|---|---|
| `cluster-status.sh` | PostgreSQL server | Patroni members, roles, timeline, lag, failover history, leader key in etcd, etcd health, REST role of each node. Exit 0 = one leader + one healthy replica |
| `check-replication.sh` | PostgreSQL server | streaming replication from the **current** leader: sender state, replication slot, WAL receiver, receive/replay lag, timeline |
| `check-etcd-quorum.sh` | etcd server | member list, endpoint status (Raft leader, term, DB size), endpoint health. Exit 0 = quorum |
| `check-haproxy.sh` | HAProxy server | service, configuration, listeners; which PostgreSQL server is UP in the write backend (exactly one: the primary) and in the read backend |
| `check-vip.sh` | HAProxy server | Keepalived VRRP state, whether this server holds the VIP, local HAProxy health, VIP reachable on the write port |
| `controlled-switchover.sh --candidate <member> [--yes]` | PostgreSQL server | planned switchover / failback: checks quorum, healthy leader, candidate streaming and caught up (waits up to 60 s), then lets Patroni demote the primary and promote the candidate; the old primary continues as replica |
| `recover-old-primary.sh` | the former primary | non-destructive rejoin after a failover: inspects the node, never runs initdb or deletes data, starts Patroni so it rejoins as replica (with `pg_rewind` when timelines diverged) |
| `recover-old-primary.sh --resync --confirm-resync <member>` | the former primary | last resort: renames (keeps) the data and WAL directories as `*.pre-resync-<timestamp>` and clones a fresh copy from the leader - needs free space for a full copy |
| `validate-data-integrity.sh --database DB [--tables s.t1,s.t2]` | PostgreSQL server | waits until the replica replayed the primary's WAL position, then compares row count and an order-independent checksum of every table (run while the tables are not being modified) |

Common Patroni commands (on a PostgreSQL server):

```bash
P="/opt/patroni/bin/patronictl -c /etc/patroni/patroni.yml"
$P list                                  # members, roles, lag
$P history                               # failover / switchover history
$P show-config                           # cluster-wide (dcs) configuration
$P edit-config                           # change cluster-wide settings / PostgreSQL parameters
$P restart pgha-cluster pg-node-02       # rolling restart of a member (e.g. for a parameter needing restart)
$P pause / $P resume                     # maintenance mode: no automatic failover while paused
```

Service control:

| Server | Command |
|---|---|
| PostgreSQL servers | `systemctl status patroni` - **never** start PostgreSQL directly with `pg_ctl` / `postgresql-17.service` |
| etcd servers | `systemctl status etcd` - restart members one at a time, only while the other two are healthy |
| HAProxy servers | `systemctl status haproxy keepalived` |

Planned maintenance of a server:

- **Replica (pg-node-02)**: `systemctl stop patroni`, maintain, `systemctl start patroni` - it
  catches up automatically.
- **Primary**: first `controlled-switchover.sh --candidate pg-node-02`, then maintain the old
  primary as a replica; switch back with `--candidate pg-node-01` if wanted.
- **etcd member**: one at a time; the cluster keeps quorum with two members.
- **HAProxy server**: stopping `keepalived` (or `haproxy`) on the VIP holder moves the VIP to the
  other server within seconds.

Backups: these scripts do not configure a backup tool. Use your backup solution (e.g.
pgBackRest, Barman or `pg_basebackup`) against the current primary, and optionally WAL
archiving via `PG_ARCHIVE_ENABLED` / `PG_ARCHIVE_COMMAND`.

## 16. Failover, failback and the VIP

**Automatic failover (PostgreSQL)**

1. The primary (or its server) fails; its Patroni stops renewing the leader key in etcd.
2. When the key expires (`ttl`, 30 s; immediately when Patroni is stopped cleanly) the replica -
   if it is healthy and its lag is below `maximum_lag_on_failover` - takes the key and promotes
   PostgreSQL.
3. HAProxy sees `GET /primary` = 200 on the new primary (checks every 3 s) and routes port 5000
   there; sessions to the old primary are closed.

In testing, writes through the VIP worked again about 15 s after the primary's Patroni was
stopped. After a sudden server failure expect up to about `ttl` + health-check time
(roughly 30-45 s).

With asynchronous replication (default) transactions committed on the old primary in the last
moment before a crash may not have reached the replica. Use `PATRONI_SYNCHRONOUS_MODE=yes` if
that is not acceptable.

**The old primary comes back**

When the server/Patroni of the former primary starts again, Patroni rejoins it automatically
as a **replica** of the new primary, using `pg_rewind` if its timeline diverged. In testing this
took a few seconds. If it does not rejoin, run `recover-old-primary.sh` on it (see section 15).
There is **no automatic failback**: the new primary stays primary.

**Failback (planned)**

```bash
bash /opt/pgha/operations/controlled-switchover.sh --candidate pg-node-01
```

**VIP / HAProxy failover**

Keepalived on both HAProxy servers runs a check every 2 s (HAProxy active + port 5000 open). If
the VIP holder fails the check twice or stops sending VRRP adverts, the BACKUP takes the VIP.
With preemption (default) the VIP returns to haproxy-node-01 when it is healthy again.

**etcd failures**

One of three members can fail without impact. If two members fail (no quorum), Patroni cannot
renew the leader key: the primary is **demoted to read-only** to prevent split brain, and writes
fail until quorum is restored. Restore etcd members first, then check with
`check-etcd-quorum.sh` and `cluster-status.sh`.

## 17. TLS

| Option | Effect |
|---|---|
| `PG_SSL_ENABLED=yes` | PostgreSQL `ssl = on` (TLS 1.2+), `hostssl` rules in `pg_hba.conf` - all network connections (applications via HAProxy, replication, Patroni) use TLS |
| `ETCD_TLS_ENABLED=yes` | etcd client and peer traffic over HTTPS with mutual certificate authentication; Patroni uses a client certificate |

Certificates:

- `TLS_SOURCE_DIR` empty: `deploy.sh` creates an internal CA (RSA 3072, 10 years,
  `prod_scripts/generated/tls/ca.key`) and issues certificates valid for 825 days:
  `server.crt` (SANs: both PostgreSQL names/IPs, the VIP, localhost), `etcd.crt` (SANs: the three
  etcd names/IPs, localhost; server + client auth) and `etcd-client.crt` (Patroni, client auth).
  Re-runs reuse the CA and existing certificates.
- `TLS_SOURCE_DIR` set: the directory must contain `ca.crt` and, depending on the options,
  `server.crt`/`server.key` and/or `etcd.crt`/`etcd.key`/`etcd-client.crt`/`etcd-client.key`.
  They are validated (parse, not expired, key matches, unencrypted key, signed by `ca.crt`)
  before anything is deployed.
- On the servers the files are installed under `/etc/pgha/tls/` (keys mode 600). An existing
  file with different content is **kept** and a warning is shown - replace certificates
  deliberately.

## 18. Security

- `pgha.conf` (passwords), `generated/` (CA private key) and `logs/` stay on the administration
  server, are created with restrictive permissions (600/700) and are excluded from git. Never
  commit them; back them up encrypted.
- The SSH password is used once and removed from `pgha.conf`; afterwards only key
  authentication is used. Passwords are never passed on command lines (stdin / askpass helper)
  and are not written to logs.
- Role configuration files on the servers are root-owned with mode 600; every server only gets
  the secrets of its own role.
- Generated passwords are random alphanumeric strings (24 characters; the VRRP password 8, the
  maximum Keepalived supports); PostgreSQL uses `scram-sha-256`.
- PostgreSQL accepts network logins only from the other PostgreSQL server and the two HAProxy
  servers. The Patroni REST API write endpoints require `PATRONI_RESTAPI_USER`/`_PASSWORD`;
  VRRP uses `KEEPALIVED_AUTH_PASS` and unicast between the two HAProxy IPs only.
- SELinux can stay enforcing; firewalld rules are added only for the required ports.

## 19. Logs

| Where | What |
|---|---|
| `prod_scripts/logs/deploy-<timestamp>/deploy.log` | full output of a deploy.sh run (administration server) |
| `prod_scripts/logs/deploy-<timestamp>/steps/NN-<server>-<step>.log` | output of each step on each server |
| `prod_scripts/logs/deploy-<timestamp>/summary.txt` | servers, IPs, roles, result and duration of every step |
| `prod_scripts/logs/deploy-<timestamp>/collect-config.log` | configuration validation / role file generation |
| `/var/log/pgha/setup-<role>.log` | every setup script run on each cluster server |
| `<PG data directory>/log/` | PostgreSQL server log (pg-node-01/02) |
| `journalctl -u patroni` / `-u etcd` / `-u haproxy` / `-u keepalived` | service logs |

## 20. Exit codes

`configure.sh` / `deploy.sh`:

| Code | Meaning |
|---|---|
| 0 | success |
| 1 | a deployment step, pre-flight or the verification failed (see the step log) |
| 2 | configuration error, e.g. invalid IP or software source path - nothing changed on any server |
| 3 | cancelled (confirmation not given) |
| 4 | SSH access could not be set up - set up SSH and re-run the script |

Role scripts on the servers: 0 success, 1 failure, 2 configuration error, **3 refused** (wrong
server, unauthorised bootstrap/clone, unsafe state).

## 21. Troubleshooting

| Symptom | Cause / solution |
|---|---|
| `SSH access is not set up ... set up SSH and re-run the script` (exit 4) | wrong `SSH_PASSWORD`, password login disabled, user missing, port blocked or (RHEL 8) `sshpass` missing. Fix, run `configure.sh` again to enter the password (or install the key with `ssh-copy-id`), re-run `deploy.sh` |
| `kex_exchange_identification: Connection reset by peer` after a wrong password | OpenSSH 9.8+ `PerSourcePenalties` temporarily blocks the address; deploy.sh waits up to 300 s (`PGHA_SSH_DROP_WAIT`). Or wait a few minutes and re-run |
| `'<user>' has no root access (root login or passwordless sudo) on: ...` (exit 4) | the SSH user needs **passwordless** sudo on those servers (or use `root`) |
| `<SETTING>: ... does not exist on this server` (exit 2) | the software path is wrong or was moved - correct it with `configure.sh` (or `-` to download) |
| `PG_BIN_DIR: required - ...` / `PG_DATA_DIR: required - ...` (exit 2) | the PostgreSQL directories were never entered (e.g. an older `pgha.conf`) - run `bash configure.sh` and answer the two questions, or `configure.sh --non-interactive PG_BIN_DIR=... PG_DATA_DIR=...` |
| `PG_BIN_DIR: must be a dedicated directory ending in /bin` | enter the `bin` directory itself, e.g. `/opt/postgresql/17/bin`, not the installation directory |
| `PG_BIN_DIR: ... RPM packages always install into /usr/pgsql-17/bin` | `PG_SOURCE` is an RPM directory - use `PG_BIN_DIR=/usr/pgsql-17/bin`, or provide binaries/source code for another directory |
| `PG_DATA_DIR: ... must not be inside the PostgreSQL installation directory` | choose a data directory outside the parent of `PG_BIN_DIR`, e.g. `/pgdata/17/data` |
| `PG_INSTALL_PREFIX=... does not match PG_BIN_DIR=...` | remove `PG_INSTALL_PREFIX` from `pgha.conf` - it is derived from `PG_BIN_DIR` |
| pre-flight: `PostgreSQL is not installed in <dir> (PG_BIN_DIR): PG_SOURCE is empty ...` | `PG_SOURCE` is empty and `PG_BIN_DIR` is not `/usr/pgsql-17/bin`: install PostgreSQL there first, use `/usr/pgsql-17/bin` (download), or set `PG_SOURCE` to binaries/source code |
| pre-flight: `<dir>/postgres is PostgreSQL 16 ..., but PG_VERSION=17` | another PostgreSQL version is installed in `PG_BIN_DIR`; it is never replaced - choose another directory or correct `PG_VERSION` |
| pre-flight: `PG_DATA_DIR ... is not empty and is not a PostgreSQL data directory` / `PG_WAL_DIR ... is not empty` | use an empty or new directory - existing files are never deleted (e.g. `lost+found` on a fresh file system: use a sub-directory such as `/pgdata/17/data`) |
| pre-flight: `this server is already deployed with PG_BIN_DIR=... PG_DATA_DIR=...` | the directories in `pgha.conf` differ from the deployed ones - set the deployed values again with `configure.sh` (see [section 13](#13-changing-the-configuration)) |
| PostgreSQL step: `Cannot install the shared libraries ...` | the provided binaries need OS libraries that are not in the dnf repositories - enable the repository / mirror that provides them (`dnf provides '*/<library>'`) or use binaries built for this RHEL version |
| `prod_scripts is inside /opt/pgha` | clone the repository elsewhere, e.g. `/root/patronisetup` |
| pre-flight: `<IP> is not configured on interface <if> (VIP_INTERFACE)` | set `VIP_INTERFACE` to the real interface name of the HAProxy servers (`ip -o -4 addr`) |
| pre-flight: `cannot download ...` | allow outbound HTTPS to that site, or configure a local source for the component |
| pre-flight: `dnf cannot find haproxy` | register the server / enable AppStream, or set `HAPROXY_SOURCE` / `KEEPALIVED_SOURCE` |
| `This script must run on ... but this server does not own ...` (exit 3) | a role script was started on the wrong server, or the IP in `pgha.conf` is wrong - check the IPs with `configure.sh --show` |
| etcd step waits / `waits for quorum` | the first member needs a second one; deploy.sh continues with the next member - if it fails, check ports 2379/2380 between the etcd servers |
| replica does not stream | `check-replication.sh` on a PostgreSQL server; check port 5432 between the PostgreSQL servers and `pg_hba.conf` |
| VIP on both HAProxy servers (split brain) | VRRP (IP protocol 112) is blocked between the HAProxy servers, or `KEEPALIVED_ROUTER_ID` collides with another VRRP group in the segment |
| VIP on no server | HAProxy not running / port 5000 not listening on both servers (`check-vip.sh`, `journalctl -u keepalived`) |
| writes fail, `cannot execute ... in a read-only transaction` | no etcd quorum (primary demoted) or failover in progress - `cluster-status.sh`, `check-etcd-quorum.sh` |
| a former primary stays `stopped`/`starting` | run `recover-old-primary.sh` on it; last resort `--resync --confirm-resync <member>` |

Always look at the step log named in the error first, then `/var/log/pgha/setup-<role>.log` and
`journalctl -u <service>` on the server.

## 22. FAQ

**Can I run the scripts on any of the seven servers?**
Yes. Choose one (e.g. pg-node-01) and keep using it - or move `pgha.conf` + `generated/` to the
new administration server. The installation result is identical: what is installed where is
decided only by the IPs in `pgha.conf`.

**Does the administration server get all components?**
No. It gets only the role of its own IP (if it is one of the seven), plus the repository,
`pgha.conf`, `generated/`, `logs/` and its SSH key.

**What happens if I run a role script on the wrong server by mistake?**
It stops immediately with exit code 3 (*does not own &lt;IP&gt;*) before installing anything.

**Can I run deploy.sh again?**
Yes, any time - for example after fixing a problem or to verify the cluster. Existing data,
the cluster in etcd and certificates are kept.

**Can servers without internet access be used?**
Yes: give a local source for every component that cannot be downloaded (section 10). They still
need access to the RHEL repositories (or a local mirror) for OS dependencies.

**I have PostgreSQL binaries - is anything downloaded for PostgreSQL?**
No. Set `PG_SOURCE` to the binaries (directory or archive) and `PG_BIN_DIR` to the `bin`
directory they should live in (e.g. `/opt/postgresql/17/bin`). They are copied there from the
administration server; only OS libraries they need and that are missing on the servers come
from the RHEL repositories (section 11).

**Why must I enter PG_BIN_DIR and PG_DATA_DIR - is there no default?**
They decide where software and data live on your storage and are hard to change later, so they
are never assumed. Typical values: `/usr/pgsql-17/bin` (RPM/PGDG) or `/opt/postgresql/17/bin`
(binaries) and `/pgdata/17/data` on a dedicated file system.

**Can I change the PostgreSQL directories after the deployment?**
Not with `deploy.sh` - it refuses a changed value for a deployed cluster (section 13).

**PostgreSQL is already installed on the servers - can I use it?**
Yes: leave `PG_SOURCE` empty and set `PG_BIN_DIR` to its `bin` directory. The installation is
used as is (it must have the major version `PG_VERSION` and include `pg_rewind` and
`pg_basebackup`); the data directory must still be empty.

**Can I change IPs, passwords or the cluster name after the deployment?**
Not automatically: these are maintenance operations on a running cluster (etcd membership,
Patroni configuration, pg_hba, Keepalived peers). `deploy.sh` is designed for the initial
installation and safe re-runs with the same configuration.

**Does it upgrade PostgreSQL / Patroni / etcd?**
No. If a different PostgreSQL major version, Patroni version or etcd version is already
installed, the step stops (exit 3) and nothing is replaced; upgrades are planned maintenance.

**Which user should run the scripts?**
`root` on the administration server is recommended. The remote user (`SSH_USER`) can be `root`
or a user with passwordless sudo.
