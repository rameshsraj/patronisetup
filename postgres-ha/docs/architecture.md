# Architecture

## Topology

```
                       Applications
                            |
                 VIP (Keepalived, VRRP unicast)
                 write port 5000 / read port 5001
              +-------------+--------------+
              |                            |
      haproxy-node-01               haproxy-node-02
      HAProxy + Keepalived MASTER   HAProxy + Keepalived BACKUP
              |  health checks: Patroni REST API (8008)
              |  GET /primary -> write backend, GET /replica -> read backend
      +-------+------------------------------+
      |                                      |
  pg-node-01                            pg-node-02
  PostgreSQL 17 + Patroni   <-- WAL -->  PostgreSQL 17 + Patroni
  (initial primary)      streaming repl. (initial replica)
      |                                      |
      +--------- leader lock / config -------+
                            |
          etcd-node-01  etcd-node-02  etcd-node-03
                    (Raft, quorum = 2 of 3)
```

Port numbers are defaults; all are configurable.

| Component | Default port | Used by |
|---|---|---|
| PostgreSQL | 5432/tcp | HAProxy, the other PG node (replication, pg_rewind), Patroni |
| Patroni REST API | 8008/tcp | HAProxy health checks, the other PG node, operations scripts |
| etcd client | 2379/tcp | Patroni on both PG nodes, etcdctl |
| etcd peer | 2380/tcp | the other etcd members |
| HAProxy write | 5000/tcp | applications (via VIP) |
| HAProxy read | 5001/tcp | applications (via VIP) |
| VRRP | IP protocol 112 | between the two HAProxy servers (unicast) |

## How the components work together

**etcd** stores the Patroni leader lock and the cluster configuration. Three members tolerate
the loss of one member. Without quorum (only 1 of 3) etcd accepts no writes.

**Patroni** runs on each PostgreSQL server and controls PostgreSQL (start, stop, promote,
demote, pg_rewind, clone). The node holding the leader lock in etcd is the primary. The lock
has a TTL (`PATRONI_TTL`, default 30 s) and is renewed every `loop_wait` (10 s).
- Primary fails -> lock expires -> the replica takes the lock and is promoted, provided its lag
  is at most `maximum_lag_on_failover` (default 1 MiB).
- The primary cannot reach etcd -> it demotes itself (it cannot renew the lock). Patroni
  `failsafe_mode` is **not** enabled, so without etcd quorum no node stays primary
  (consistency over availability).
- Replication slots (`use_slots`) keep WAL for the replica; `use_pg_rewind` lets a former
  primary rejoin without a full copy; `wal_log_hints` and data checksums support pg_rewind.
- Patroni never deletes a data directory automatically
  (`remove_data_directory_on_rewind_failure: false`,
  `remove_data_directory_on_diverged_timelines: false`).

**HAProxy** (on both HAProxy servers, identical configuration) routes:
- write port -> the node whose Patroni REST API answers `GET /primary` with 200,
- read port -> nodes answering `GET /replica` with 200 (round robin).
Checks: every 3 s, down after 3 failures, up after 2 successes; sessions to a node marked down
are closed (`on-marked-down shutdown-sessions`).

**Keepalived** moves the VIP between the HAProxy servers. A health script checks that HAProxy
is active and accepts connections on the write port (every 2 s, fall 2, rise 2). If the check
fails, Keepalived enters FAULT state and the VIP moves to the other server. VRRP runs in unicast
mode with PASS authentication.

## Design decisions

| Decision | Reason / consequence |
|---|---|
| Asynchronous replication (default `PATRONI_SYNCHRONOUS_MODE=no`) | Writes do not wait for the replica. Consequence: a failover can lose recently committed transactions (see [replication.md](replication.md#rpo-data-loss-window)). With two PG nodes, synchronous mode would block writes or degrade when the replica is down. |
| `failsafe_mode` off | Loss of etcd quorum makes the cluster read-only (primary demotes) instead of risking split brain. |
| Read port without fallback to the primary | When no healthy replica exists the read port refuses connections; applications must handle this or use the write port. |
| Keepalived preemption on (`KEEPALIVED_PREEMPT=yes`) | The VIP returns to haproxy-node-01 when it is healthy again (one short interruption). With `no`, the VIP stays where it is. |
| Patroni REST API over HTTP with basic authentication | The unauthenticated GET endpoints (`/primary`, `/replica`) are used by HAProxy; changing endpoints require the REST user. Restrict port 8008 with the firewall. |
| Patroni in a Python virtual environment | Independent of OS Python packages; offline installation via a wheel directory. |
| Separate WAL directory (`PG_WAL_DIR`) | WAL can be placed on its own volume. |
| One configuration file per role | A server only receives its own settings and secrets; scripts check the role. |

## Data safety rules (enforced by the scripts)

- All safety refusals of `setup-postgres-primary.sh` / `setup-postgres-secondary.sh` run in a
  pre-flight step **before anything is changed**.
- `setup-postgres-primary.sh` bootstraps only when the cluster does not exist in etcd, and
  refuses (exit 3) if a leader exists, Patroni runs on either node, or the data/WAL directory is
  not empty. A bootstrap needs `--authorize-bootstrap` or typing the cluster name.
- `setup-postgres-secondary.sh` clones only into an empty data directory and only with
  `--authorize-clone`; data of the same cluster is started as is; foreign data stops the script.
- An existing member is started only when the local data belongs to this cluster
  (system identifier compared with etcd).
- `recover-old-primary.sh --resync` renames the old data/WAL directories
  (`*.pre-resync-<timestamp>`) instead of deleting them.
- etcd scripts never touch existing member data; `initial-cluster-state` is only used for a new
  member data directory.

## Docker test environment vs production

The Docker environment does **not** contain a second implementation (no separate PostgreSQL,
etcd or HAProxy images or configuration files). One generic Rocky Linux 9 image with systemd
acts as a "server"; seven containers receive exactly the files a real server receives and run
the production scripts in the documented order. This keeps the tested code identical to the
production code.

| Aspect | Docker | Production |
|---|---|---|
| Servers | 7 privileged systemd containers on network `pgha_net` | 7 VMs / physical servers |
| Configuration | `docker/docker-cluster.env` -> collector -> `docker/.generated/` | collector on the admin workstation |
| Certificates | test CA created by `pgha-docker.sh config` | your PKI |
| Data | Docker named volumes mounted at `/data` | your disks / volumes |
| Script location | `/opt/pgha` in each container | any directory, same tree |
| Failure injection | `docker stop/kill`, `nft` drop rules, `systemctl` | - |
| app-client | container with `psql`, connects only to the VIP | your applications |

## Tested and untested

Tested in Docker (all passing): deployment, re-run idempotency, safety refusals, streaming
replication with data comparison, read/write routing, automatic failover, old primary rejoin
with pg_rewind, confirmed resync, controlled switchover and failback, etcd member loss, etcd
quorum loss, HAProxy server loss, HAProxy/Keepalived service failure, network partition of the
primary, service restarts, server reboots, full cluster stop/start. Environment: Rocky Linux 9.9,
PostgreSQL 17.12 (PGDG), Patroni 4.1.5, etcd 3.6.16, HAProxy 2.8.14, Keepalived 2.2.8, TLS on.

Not tested (implemented, but must be verified in your environment before production use):
- RHEL/Rocky/Alma **8** (Patroni then uses python3.11) and EL10
- SELinux **enforcing** (containers run without SELinux) and **firewalld** active (the scripts
  add rules only when firewalld is running)
- PostgreSQL installation from local RPMs, source code or prebuilt binaries (`PG_SOURCE_PATH`)
- Offline installation (`PATRONI_WHEEL_DIR`, `ETCD_SOURCE_PATH`, local dnf mirrors)
- TLS switched off (the Docker tests run with TLS on)
- `PATRONI_SYNCHRONOUS_MODE=yes`, `KEEPALIVED_PREEMPT=no`, WAL archiving
- Real network equipment: VRRP across switches, gratuitous ARP handling, cloud networks
  (many clouds do not allow VRRP/floating IPs - use the provider's load balancer instead)
