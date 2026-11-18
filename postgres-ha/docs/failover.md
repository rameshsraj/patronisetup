# Failover

Failover is automatic. No script needs to be run for a failover itself; the operations scripts
are used afterwards to check the cluster and to bring the failed node back
([failback.md](failback.md)).

## Primary failure

1. The primary stops renewing the leader lock in etcd (server down, Patroni down, network).
2. The lock expires after at most `PATRONI_TTL` (default 30 s).
3. Patroni on the replica checks that it is healthy and its lag is at most
   `PATRONI_MAX_LAG_ON_FAILOVER`, takes the lock and promotes PostgreSQL (new timeline).
4. HAProxy health checks (`GET /primary` every 3 s, rise 2) mark the new primary UP in the write
   backend; the failed node is DOWN. Existing sessions to a node marked down are closed.
5. Applications reconnect through the VIP (same address and port) and reach the new primary.
   **Applications must retry/reconnect** - open transactions at the time of failure are lost.

The read port has no fallback: while only one PostgreSQL node is running, the read port refuses
connections.

## Measured in the Docker test suite (last full run, all tests passed)

| Test | Scenario | Result |
|---|---|---|
| T05 | pg-node-01 server crash (`docker kill`) | replica promoted after 27 s; writes through VIP after 31 s; 0 acknowledged writes lost; timeline 12 -> 13 |
| T06 | old primary restarted after T05 | rejoined as streaming replica 13 s after boot, with `pg_rewind`, no rebuild |
| T07 | controlled switchover and failback | 12-13 s per switchover; write interruption 7-8 s; 0 writes lost |
| T08 | etcd member (the Raft leader) stopped | new Raft leader elected; **no** write interruption; PostgreSQL leader unchanged |
| T09 | 2 of 3 etcd members stopped (quorum loss) | primary demoted itself after 18 s (cluster read-only, no primary); leader re-elected 3 s after quorum returned |
| T10 | haproxy-node-01 server stopped | VIP on haproxy-node-02 after 1 s; no write failures observed |
| T11 | HAProxy service stopped / Keepalived service stopped on haproxy-node-01 | VIP moved after 5 s / 1 s; longest write interruption 4.7 s; VIP returned (preemption) |
| T12 | primary isolated from etcd and replica (HAProxy can still reach it) | old primary demoted after 21 s, replica promoted after 24 s, never two primaries; 32 acknowledged writes lost (async); rejoin with `pg_rewind` after healing |
| T13 | restarts of every service, reboots of replica/etcd/HAProxy servers | each recovered in 7-17 s |
| T14 | all seven servers stopped and started | healthy 23 s after start; row counts identical before/after |

The timings depend on `PATRONI_TTL`, `loop_wait`, the HAProxy check interval and the
environment; measure them again in your environment (acceptance tests).

## etcd quorum loss

With fewer than 2 of 3 etcd members, Patroni cannot renew the leader lock: the primary
**demotes itself** and PostgreSQL runs read-only on both nodes (`failsafe_mode` is off). Writes
through the VIP are rejected; the data stays readable directly on the PostgreSQL servers
(verified in T09). When quorum returns,
Patroni elects a leader within seconds - no manual action is needed. This is intentional:
without a consistent lock, two primaries could exist.

Restore quorum by starting the stopped etcd members (`systemctl start etcd` or the
`setup-etcd-node-0N.sh` script) and check with `operations/check-etcd-quorum.sh`.

## Network partition of the primary (split-brain protection)

If the primary loses etcd but is still reachable by HAProxy (T12):
- it remains primary until it notices that the lock cannot be renewed (about `PATRONI_TTL`),
  then demotes itself: PostgreSQL is stopped and restarted read-only. The restart may take up to
  `wal_sender_timeout` (default 60 s; measured 33-37 s) because the shutdown waits for the
  WAL sender to the unreachable replica. During this time the node accepts no writes.
- the replica is promoted after the lock expired. The measurements never showed two primaries.
- writes acknowledged by the isolated primary during the detection time are lost after the
  partition heals (asynchronous replication, see [replication.md](replication.md#rpo-data-loss-window)).
- when the partition heals, Patroni rewinds the old primary and it streams from the new leader
  automatically.

## When failover does NOT happen automatically

| Situation | Behaviour | Action |
|---|---|---|
| Replica lag > `PATRONI_MAX_LAG_ON_FAILOVER` | replica is not promoted, no primary | Bring the old primary back if possible. Forcing the replica (`patronictl failover`) loses the missing data - a business decision. |
| etcd has no quorum | no primary, read-only | restore etcd quorum |
| Replica not streaming / Patroni stopped on the replica | no candidate | fix the replica first |
| Member tagged `nofailover: true` | never promoted | default is `false` |

## After a failover

```bash
sudo bash operations/cluster-status.sh      # new leader, failover history, state of the old primary
sudo bash operations/check-haproxy.sh       # on a HAProxy server: write backend = new primary
```

Then bring the old primary back as a replica: [failback.md](failback.md). The cluster runs
without redundancy until this is done.

## HAProxy / Keepalived failover

- HAProxy server or HAProxy service fails -> the Keepalived health check fails -> FAULT state ->
  the VIP moves to the other HAProxy server (1-5 s measured). Both HAProxy servers have the
  same configuration and route to the same primary.
- Keepalived stops -> the peer stops receiving VRRP adverts -> it takes the VIP.
- With `KEEPALIVED_PREEMPT=yes` the VIP returns to haproxy-node-01 when it is healthy again
  (a second, short interruption). With `no`, the VIP stays on haproxy-node-02.
- Check with `operations/check-vip.sh` on both HAProxy servers: exactly one holds the VIP.
