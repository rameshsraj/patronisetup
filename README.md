# patronisetup - automated PostgreSQL HA deployment (Patroni + etcd + HAProxy + Keepalived)

`prod_scripts/` installs a highly available PostgreSQL cluster on seven RHEL servers. Both
scripts run on **one server** - for example the PostgreSQL primary server - and reach all seven
servers over SSH, with two commands:

```bash
bash prod_scripts/configure.sh      # once: IPs, SSH user/password, software sources, passwords
bash prod_scripts/deploy.sh         # everything else, automatically
```

| Server | Role |
|---|---|
| etcd-node-01, etcd-node-02, etcd-node-03 | etcd 3-member cluster (Patroni's distributed configuration store) |
| pg-node-01 | PostgreSQL + Patroni, initial primary |
| pg-node-02 | PostgreSQL + Patroni, streaming replica |
| haproxy-node-01 | HAProxy + Keepalived MASTER (holds the VIP) |
| haproxy-node-02 | HAProxy + Keepalived BACKUP |
| VIP | application address: port **5000** = primary (read/write), port **5001** = replicas (read-only) |

Default versions: PostgreSQL 17, Patroni 4.1.5, etcd 3.6.16, HAProxy and Keepalived from the
RHEL repositories.

## Where to run the scripts

Run `configure.sh` and `deploy.sh` (as `root`, recommended) on **one of the seven servers, e.g. the PostgreSQL
primary (pg-node-01)** - or on any other RHEL server with SSH access to all seven. In this README
that server is called the *administration server*.

| Requirement | Details |
|---|---|
| Operating system | RHEL 8, 9 or 10 (all seven servers), with systemd |
| Location of the repository | anywhere except `/opt/pgha` (deploy.sh replaces that directory on every server), e.g. `/root/patronisetup` |
| Network | SSH (default port 22) from this server to all seven servers - **including itself**: deploy.sh also reaches the local server over SSH |
| Tools | `ssh`, `ssh-keygen`, `tar`, `openssl`, `sha256sum` - part of a standard RHEL installation (`dnf install openssh-clients openssl tar`) |
| SSH password login | RHEL 9/10: built in. RHEL 8 (OpenSSH 8.0) needs `sshpass` (EPEL) - or install the SSH key yourself before running deploy.sh |
| Software sources | local copies of the software (optional) must be on this server - see below |

On **all seven servers**: an SSH user that is `root` or has passwordless `sudo`, and access to the
RHEL BaseOS/AppStream repositories (registered with `subscription-manager` or a local mirror).
Servers without a local software source also need internet access to the download sites below
(checked by the pre-flight). Each server receives and runs only the scripts of its own role.

When the scripts run on a cluster server, that server keeps `prod_scripts/pgha.conf` (passwords),
`prod_scripts/generated/` (the internal CA key) and `prod_scripts/logs/`: keep the directory
readable by root only and back up `pgha.conf` and `generated/` - they are needed to re-run
`deploy.sh` or to replace a server, also when this server is lost.

## Repository layout

```
prod_scripts/
  configure.sh            creates/updates prod_scripts/pgha.conf (the ONE configuration file)
  deploy.sh               master script: SSH set-up, pre-flight, deployment, verification
  pgha.conf.example       all settings with explanations
  lib/sources.sh          software source path validation (used by configure.sh and deploy.sh)
  server-scripts/         scripts that run ON the cluster servers (copied there by deploy.sh)
    common/               shared functions (logging, validation, postgres, etcd, haproxy, ...)
    configuration/        per-role .env examples, configuration collector, SSH helper
    etcd-node-0[1-3]/  postgres-primary/  postgres-secondary/
    haproxy-node-0[1-2]/  keepalived-master/  keepalived-backup/
    operations/           cluster-status, check-replication, check-vip, switchover, recovery
```

## Quick start

```bash
# on the PostgreSQL primary server (pg-node-01), as root
git clone https://github.com/rameshsraj/patronisetup.git /root/patronisetup
cd /root/patronisetup/prod_scripts

bash configure.sh                    # interactive; Enter keeps the value shown in [brackets]
bash deploy.sh --validate-only       # SSH key set-up + pre-flight of all servers, installs nothing
bash deploy.sh                       # deploy (asks for confirmation; --yes skips it)
```

`configure.sh` asks for:

1. the IP address of the seven servers and the VIP (prefix, interface)
2. the SSH username and password - the password is used once to install the SSH key of the
   administration server and is then removed from `pgha.conf`
3. the software sources (see below)
4. passwords for PostgreSQL, replication, Patroni REST API, Keepalived and the etcd token -
   press Enter to generate them

Non-interactive use: `bash configure.sh --non-interactive --env-file answers.env KEY=VALUE ...`
(SSH password via the `PGHA_SSH_PASSWORD` environment variable). `bash configure.sh --show`
prints the configuration with passwords masked.

### What deploy.sh does

1. loads and validates `pgha.conf`, re-checks every software source path, generates the role
   configuration files and (when TLS is enabled without own certificates) an internal CA
2. checks SSH to every server; installs the SSH key with the configured password when key login
   does not work yet. **If SSH cannot be set up it stops with
   "set up SSH and re-run the script" (exit code 4) - nothing is installed anywhere**
3. pre-flight on every server: root/sudo, OS, systemd, VIP interface, internet access for every
   component without a local source
4. copies each server only its role scripts, configuration, software and certificates and runs
   the setup scripts over SSH in this order:
   `etcd-node-01/02/03 -> postgres-primary -> postgres-secondary -> haproxy-node-01/02 -> keepalived-master -> keepalived-backup`
5. verifies end-to-end: etcd quorum, Patroni leader/replica, replication, HAProxy, VIP, SQL through the VIP

Re-running `deploy.sh` is safe: completed steps are detected and validated, data is never
re-initialised.

## Software sources and path validation

Each software source in `pgha.conf` is either a **path on the administration server** (the
software is copied to the servers and installed from there - no internet needed for it) or
**empty** (the servers download it from the internet).

| Setting | Local path must contain | Empty = download from |
|---|---|---|
| `PG_SOURCE` | directory with the PGDG RPMs `postgresql<ver>`, `-libs`, `-server` (others optional), **or** PostgreSQL source code (`configure` + `src/backend`), **or** binaries (`bin/postgres`, `initdb`, `pg_ctl`, ...) - as directory or `.tar[.gz/.bz2/.xz]` archive | PGDG repository |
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

## Logs

| Where | What |
|---|---|
| `prod_scripts/logs/deploy-<timestamp>/deploy.log` | full output of a deploy.sh run (administration server) |
| `prod_scripts/logs/deploy-<timestamp>/steps/NN-<server>-<step>.log` | output of each step on each server |
| `prod_scripts/logs/deploy-<timestamp>/summary.txt` | step / server / result overview |
| `/var/log/pgha/setup-<role>.log` | setup log on each cluster server |

## Exit codes

| Code | Meaning |
|---|---|
| 0 | success |
| 1 | a deployment step or the verification failed (see the step log) |
| 2 | configuration error, e.g. invalid IP or software source path |
| 3 | cancelled |
| 4 | SSH access could not be set up - set up SSH and re-run |

## Notes

- **Applications** should connect to the VIP with a connect timeout (e.g.
  `connect_timeout=5` / `PGCONNECT_TIMEOUT`) and retry: during a failover the write port is
  unavailable for a few seconds (about 15 s in testing).
- After a failed SSH password, OpenSSH 9.8+ servers (e.g. RHEL 10) refuse connections from
  that address for a while (`PerSourcePenalties`); deploy.sh waits for this (up to 300 s).
- `pgha.conf` contains passwords: it is created with mode 600 and is excluded from git
  (`.gitignore`). Never commit it, the `generated/` directory or the `logs/` directory.
- Day-2 operations (status, switchover, recovery of an old primary) are in
  `server-scripts/operations/` and are installed on the servers under `/opt/pgha/operations/`.
