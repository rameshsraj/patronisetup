# Prerequisites

## Servers

Seven servers (VMs or physical), each with a fixed IP address in the same routed network.
The two HAProxy servers and the VIP must be in the **same Layer-2 segment** (VRRP + gratuitous ARP).

| Server | Minimum (test/small) | Notes |
|---|---|---|
| pg-node-01, pg-node-02 | 2 vCPU, 4 GB RAM | Size CPU/RAM/disk for the database workload. Both nodes identical. |
| etcd-node-01..03 | 2 vCPU, 2 GB RAM, SSD | etcd is latency sensitive (fsync); use low-latency storage. |
| haproxy-node-01, -02 | 1-2 vCPU, 1 GB RAM | Same network interface name on both (`VIP_INTERFACE`). |

Recommendation: place the three etcd members and the two PostgreSQL nodes in different failure
domains (hosts, racks, availability zones) where possible. etcd needs 2 of 3 members.

## Operating system

- RHEL, Rocky Linux or AlmaLinux **8 or 9**, x86_64 or aarch64, with `dnf` and systemd.
  (Tested: Rocky Linux 9.9. EL8 is supported by the scripts but not tested.)
- Bash 4+, coreutils, `curl`, `openssl`, `iproute`, `tar`, `gzip`, `hostname` (standard on these
  distributions). Missing tools and packages are installed **automatically** with `dnf -y` -
  no prompt; a failed install is retried once after `dnf makecache --refresh`. The dnf
  repositories (or a local mirror) must therefore be reachable from every server.
- Root access (`sudo`) on each server.
- Time synchronization (chrony/NTP) on all servers - required for meaningful logs and
  certificate validity.
- Hostnames are not used for connections (all connections use IP addresses), but setting
  hostnames that match the role names makes operation easier.

## Software sources

| Server | Installed by the scripts | Online source | Offline alternative |
|---|---|---|---|
| PG nodes | PostgreSQL `postgresqlNN-server`, `-contrib` | PGDG repository (`download.postgresql.org`), repo RPM installed automatically | local dnf mirror with PGDG configured beforehand, or `PG_SOURCE_PATH` (directory/tar with RPMs, PostgreSQL source code, or prebuilt binaries) |
| PG nodes | Python 3 (EL9: python3, EL8: python3.11) + pip | OS AppStream | local dnf mirror |
| PG nodes | Patroni `patroni[etcd3,psycopg3]==PATRONI_VERSION` in a venv | PyPI | `PATRONI_WHEEL_DIR` with all wheels (see below) |
| etcd nodes | etcd, etcdctl, etcdutl | GitHub release + `SHA256SUMS` (verified) | `ETCD_SOURCE_PATH` = `etcd-vX.Y.Z-linux-<arch>.tar.gz` (put `SHA256SUMS` next to it for verification) |
| HAProxy nodes | haproxy, socat, keepalived | OS AppStream | local dnf mirror |

Prepare the offline Patroni wheels on a machine with the **same OS major version, CPU
architecture and Python version** as the PG servers (EL9: python3.9, EL8: python3.11):

```bash
python3 -m pip download -d patroni-wheels "patroni[etcd3,psycopg3]==4.1.5"
# copy patroni-wheels/ to both PG servers and set PATRONI_WHEEL_DIR to that directory
```

## Network and firewall

Allow these flows (defaults shown; use your configured ports):

| From | To | Port | Purpose |
|---|---|---|---|
| applications | VIP | 5000/tcp, 5001/tcp | write / read connections |
| haproxy-node-01/02 | pg-node-01/02 | 5432/tcp, 8008/tcp | PostgreSQL, Patroni health checks |
| haproxy-node-01 | haproxy-node-02 (and back) | IP protocol 112 (VRRP) | Keepalived unicast |
| pg-node-01 | pg-node-02 (and back) | 5432/tcp, 8008/tcp | replication, pg_rewind, Patroni |
| pg-node-01/02 | etcd-node-01..03 | 2379/tcp | Patroni DCS |
| etcd-node-0N | other etcd nodes | 2379/tcp, 2380/tcp | etcd peers / health |
| admin hosts | all servers | 22/tcp | SSH for deployment and operation |

firewalld: when firewalld is **running**, the scripts open their own ports (PostgreSQL, Patroni,
etcd, HAProxy) and allow VRRP from the peer HAProxy server. When it is not running, the scripts
only log a hint - configure any other firewall yourself. Network firewalls between servers
must be configured by you.

The VIP must be a free address in the HAProxy servers' subnet. `KEEPALIVED_ROUTER_ID` must be
unique on that network segment. Many public clouds do not support VRRP / floating IPs - use the
provider's load balancer in that case (not covered by these scripts).

## Storage

- `PG_DATA_DIR` and `PG_WAL_DIR` on persistent storage; must be **empty or not exist** before
  the first deployment (the scripts never touch existing data). The WAL directory may be on a
  separate volume. Mount volumes before running the scripts.
- `ETCD_DATA_DIR` on low-latency persistent storage.
- Free space on a replica for a full copy of the database if a resync is ever needed
  (`recover-old-primary.sh --resync` keeps the old directory).

## SELinux

When SELinux is enforcing, the scripts label custom data/WAL directories (`postgresql_db_t`)
with `semanage fcontext` + `restorecon` (`policycoreutils-python-utils` is installed when needed). Patroni runs
PostgreSQL from a systemd unit, not from the packaged postgresql unit. This combination is
**not tested**; check `ausearch -m avc -ts recent` after the deployment.

## TLS certificates (optional)

TLS can be enabled separately for etcd (`ETCD_TLS_ENABLED`) and PostgreSQL (`PG_SSL_ENABLED`).
Certificates come from your PKI and must exist on the servers **before** the configure
scripts run (default directory `/etc/pgha/tls/`, readable by the service user; the scripts set
owner and mode 600 on the key files).

| File (default name) | Servers | Key usage | Subject Alternative Names |
|---|---|---|---|
| `ca.crt` | all etcd and PG servers | CA | - |
| `etcd.crt` / `etcd.key` | each etcd server | serverAuth **and** clientAuth (peer + etcdctl) | IPs of the etcd servers (one cert per server with its own IP, or one with all three) |
| `etcd-client.crt` / `etcd-client.key` | both PG servers | clientAuth | - (IPs of the PG servers recommended) |
| `server.crt` / `server.key` | both PG servers | serverAuth | IPs of both PG servers, and the VIP if clients verify the host name |

With `PG_SSL_ENABLED=yes`, `pg_hba.conf` uses `hostssl`: every TCP connection (applications
via HAProxy, replication, pg_rewind) must use SSL. Clients need at least `sslmode=require`
(`verify-full` with `ca.crt` and the VIP in the certificate for full verification).
HAProxy runs in TCP mode and passes TLS through.

The Patroni REST API runs over HTTP with basic authentication for changing requests; restrict
port 8008 to the PG and HAProxy servers.

## Administration workstation

Bash 4+ (Linux, macOS with a newer Bash, or Git Bash on Windows) and `openssl` (for
generating secrets) to run `collect-infrastructure-config.sh`. `ssh`/`scp` to copy the files to
the servers.
