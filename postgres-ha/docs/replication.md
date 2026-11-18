# Replication

## How it works

- `setup-postgres-primary.sh` (new cluster): Patroni runs `initdb` (data checksums, separate WAL
  directory), starts PostgreSQL as primary, takes the leader lock and creates the replication
  user `PG_REPLICATION_USER`.
- `setup-postgres-secondary.sh` (empty node): Patroni clones the primary with `pg_basebackup`
  (`--checkpoint=fast`, WAL directory `PG_WAL_DIR`) and starts the copy as a hot standby.
- The standby streams WAL from the current leader. The connection (`primary_conninfo`) and the
  leader address are managed by Patroni; after a failover/switchover Patroni points the
  replica at the new leader automatically.
- **Replication slots** (`use_slots: true`): the leader keeps a physical slot per replica, named
  after the member (lower case, other characters -> `_`, e.g. `pg_node_02`). WAL is kept until
  the replica has received it, so a replica that was down can catch up without a re-clone.
  Watch disk space on the primary while a replica is down for a long time.
- Mode: **asynchronous** by default (`PATRONI_SYNCHRONOUS_MODE=no`). A commit is acknowledged
  when it is durable on the primary; the replica receives it shortly after (typically
  milliseconds).
- `pg_hba.conf` allows replication only from the two PG server IPs and from 127.0.0.1 (Patroni
  uses a local replication connection to read the timeline when it decides whether a former
  primary needs `pg_rewind`). With `PG_SSL_ENABLED=yes` replication uses SSL (`hostssl`).

## Checking replication

```bash
sudo bash operations/check-replication.sh     # either PG server: sender, slot, receiver, lag, timeline
sudo bash operations/cluster-status.sh        # members, roles, timeline, lag, failover history
sudo /opt/patroni/bin/patronictl -c /etc/patroni/patroni.yml list
```

SQL on the leader:

```sql
SELECT application_name, client_addr, state, sync_state,
       pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) AS replay_lag_bytes, replay_lag
FROM pg_stat_replication;
SELECT slot_name, active, restart_lsn FROM pg_replication_slots;
```

SQL on the replica:

```sql
SELECT status, sender_host, slot_name, flushed_lsn, latest_end_time FROM pg_stat_wal_receiver;
SELECT pg_is_in_recovery(), pg_last_wal_replay_lsn(), now() - pg_last_xact_replay_timestamp() AS replay_delay;
```

Data comparison between primary and replica (read-only; run when the tables are not being
modified):

```bash
sudo bash operations/validate-data-integrity.sh --database appdb [--tables public.t1,public.t2]
```

It waits until the replica has replayed the primary's current WAL position, then compares the
row count and an order-independent checksum of every table. Large tables are read completely.

## Lag and failover

Patroni promotes the replica only if its lag is at most `PATRONI_MAX_LAG_ON_FAILOVER` bytes
(default 1 MiB). A replica that is further behind is **not** promoted automatically - the
cluster then stays without a primary until the old primary returns or an administrator
intervenes (see [failover.md](failover.md)). This limits the possible data loss.

## RPO (data loss window)

With asynchronous replication, transactions acknowledged by the primary but not yet received
by the replica are lost if the replica is promoted. Measured in the Docker tests:

| Scenario | Acknowledged writes lost |
|---|---|
| Primary server crash (T05), replica caught up | 0 |
| Controlled switchover / failback (T07) | 0 (the script waits for replay lag 0; Patroni shuts the old primary down cleanly before the candidate is promoted) |
| etcd member loss, HAProxy/Keepalived failover (T08, T10, T11) | 0 |
| **Network partition of the primary** (T12): primary loses etcd and the replica, but HAProxy still reaches it | **32 of 142** (other runs: 35, 38, 52) |

Why T12 loses writes: until the isolated primary notices that it cannot renew the leader lock
(about `PATRONI_TTL`, measured 21-31 s), it is still primary and HAProxy still sends writes to it.
These writes are acknowledged but cannot reach the replica, which is promoted after the lock
expires. When the partition heals, `pg_rewind` removes the diverged transactions from the old
primary (they are not merged).

Options to reduce the window:
- `PATRONI_SYNCHRONOUS_MODE=yes`: commits wait for the replica, so an acknowledged commit exists
  on both nodes and a promoted replica has it. Trade-offs: higher commit latency; with
  `synchronous_mode_strict: false` (as configured) Patroni switches back to asynchronous when the
  replica is unavailable, so writes continue - and the guarantee is temporarily lost. This mode
  is **not tested** in the Docker suite; test it with your workload. Change it on a running
  cluster with `patronictl edit-config` (`synchronous_mode: true`).
- A lower `PATRONI_TTL` shortens detection time but increases the risk of unnecessary
  failovers on short network hiccups.
- WAL archiving (`PG_ARCHIVE_ENABLED=yes`, `PG_ARCHIVE_COMMAND`) together with a backup tool
  provides point-in-time recovery; it does not change the failover RPO.

## Timelines and pg_rewind

Each promotion starts a new timeline (T05: 12 -> 13). A former primary that diverged is
rewound by Patroni (`use_pg_rewind: true`) when it rejoins - this needs `wal_log_hints` (set)
or data checksums (enabled at initdb). If `pg_rewind` fails, Patroni does **not** delete the
data directory; use `recover-old-primary.sh --resync` (see [failback.md](failback.md)).
