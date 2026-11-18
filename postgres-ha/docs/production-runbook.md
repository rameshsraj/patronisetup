# Production runbook

All commands run as root on the named server, from the directory where the scripts were
copied (e.g. `/opt/pgha`). `patronictl` means
`sudo -u postgres /opt/patroni/bin/patronictl -c /etc/patroni/patroni.yml` (adjust to
`PATRONI_INSTALL_DIR` / `PATRONI_CONF_DIR`).

## Operations scripts

| Script | Run on | Purpose | Changes anything? |
|---|---|---|---|
| `operations/cluster-status.sh` | PG server | members, roles, timeline, lag, failover history, leader key, etcd health; exit 0 = 1 leader + 1 streaming replica | no |
| `operations/check-replication.sh` | PG server | sender, slot, receiver, lag, timeline | no |
| `operations/validate-data-integrity.sh --database DB [--tables ...]` | PG server | compares row counts + checksums primary vs replica | no |
| `operations/check-etcd-quorum.sh` | etcd server | member list, Raft leader, health; exit 0 = quorum | no |
| `operations/check-haproxy.sh` | HAProxy server | service, config, listeners, backend state (exactly one write backend UP) | no |
| `operations/check-vip.sh` | HAProxy server | VRRP state, VIP owner, HAProxy health, VIP connectivity | no |
| `operations/controlled-switchover.sh --candidate <member>` | PG server | planned switchover / failback | yes (role change) |
| `operations/recover-old-primary.sh [--resync --confirm-resync <member>]` | former primary | rejoin as replica; resync as last resort (old data renamed) | yes |

## Daily checks

```bash
sudo bash operations/cluster-status.sh        # pg-node-01 or pg-node-02 - expect exit 0
sudo bash operations/check-etcd-quorum.sh     # any etcd server - 3/3 healthy
sudo bash operations/check-vip.sh             # both HAProxy servers - VIP on exactly one
```

## Monitoring (to be set up in your monitoring system)

The scripts can be run by a monitoring agent (exit code 0 = OK), but continuous monitoring is
not part of this project. Recommended alerts:
- `cluster-status.sh` exit code != 0 (no leader, replica not streaming)
- replication lag (bytes / seconds) above your RPO
- etcd member unhealthy, no Raft leader
- HAProxy write backend: not exactly one server UP; read backend: no server UP
- VIP on none or on both HAProxy servers
- disk usage of `PG_DATA_DIR`, `PG_WAL_DIR` (WAL retained by replication slots), `ETCD_DATA_DIR`
- certificate expiry (TLS)
- Patroni failover history (`patronictl history`) - any unplanned new timeline

## Backups

Backups are **not** part of these scripts. Replication is not a backup (a `DROP TABLE` is
replicated). Configure a backup tool (for example pgBackRest or Barman) with WAL archiving
(`PG_ARCHIVE_ENABLED`, `PG_ARCHIVE_COMMAND`) and test restores regularly.

## Planned maintenance

General rule: one server at a time; check the cluster before and after each step.

### OS patching / reboot of the PostgreSQL servers

1. `cluster-status.sh` -> healthy. Note which node is the leader.
2. Patch and reboot the **replica**. Patroni starts automatically at boot. Wait until
   `cluster-status.sh` shows it streaming again.
3. Switch over to the patched replica:
   `operations/controlled-switchover.sh --candidate <replica>` (7-8 s write interruption measured).
4. Patch and reboot the former primary (now replica). Wait until it streams.
5. Optional: switch back with `controlled-switchover.sh --candidate <original>`.

PostgreSQL **minor** updates (e.g. 17.x -> 17.y) follow the same pattern: `dnf update
postgresql17*` on the replica, `patronictl restart <CLUSTER_NAME> <replica>`, switchover,
then the other node. Major upgrades are a separate project (not covered).

### PostgreSQL parameter changes

- Settings in `postgresql.base.conf` / `pg_hba.conf`: change via `cluster.env` -> collector ->
  re-run `setup-postgres-*.sh` on **both** PG servers (backup + reload). Settings needing
  a restart are reported: `patronictl restart <CLUSTER_NAME> <member>` (replica first).
- Cluster-wide Patroni/PostgreSQL settings stored in etcd (ttl, loop_wait, synchronous_mode,
  `postgresql.parameters`): `patronictl edit-config`, then `patronictl list` shows pending restarts.

### Maintenance without automatic failover

`patronictl pause` stops Patroni from acting (no failover) while PostgreSQL keeps running;
`patronictl resume` re-enables it. Use only for short, supervised work, and always resume.

### etcd servers

1. `check-etcd-quorum.sh` -> 3/3 healthy.
2. Patch/reboot **one** member; etcd starts at boot. Wait until it is healthy again (3/3).
3. Next member. Never take two members down at the same time - the cluster becomes read-only.

### HAProxy servers

1. Patch/reboot **haproxy-node-02** (BACKUP) first; check `check-vip.sh` and `check-haproxy.sh`.
2. Patch/reboot **haproxy-node-01**: the VIP moves to haproxy-node-02 (1-5 s) and, with
   preemption, returns when haproxy-node-01 is healthy (a second short interruption).
3. Change HAProxy/Keepalived configuration only through the configure scripts (validated with
   `haproxy -c` / `keepalived -t`, old file backed up, reload instead of restart).

## Full cluster shutdown and start

Shutdown order: HAProxy servers -> pg-node replica -> pg-node primary -> etcd servers.
Start order: etcd servers (all three) -> PostgreSQL servers -> HAProxy servers.
All services are enabled at boot; Patroni elects the leader once etcd has quorum (T14: healthy
23 s after starting all servers, no data lost). Check with `cluster-status.sh`,
`check-haproxy.sh` and `check-vip.sh`.

## Incidents

| Incident | Procedure |
|---|---|
| Primary failed | automatic failover; then [failback.md](failback.md) step 1 for the failed node |
| Replica failed | no impact on writes; read port unavailable; restart server/Patroni, check streaming |
| One etcd member failed | no impact; restore the member (`systemctl start etcd`) |
| etcd quorum lost | cluster read-only; start etcd members until 2 of 3 are healthy; leader is elected automatically |
| HAProxy server failed | VIP moves automatically; repair and start HAProxy/Keepalived |
| Both PG servers down | start both servers; Patroni promotes the most up-to-date healthy member. If only one can start, Patroni promotes it only when it is within `maximum_lag_on_failover` of the last known leader position - otherwise see [failover.md](failover.md#when-failover-does-not-happen-automatically). Rejoin the other node later with `recover-old-primary.sh` |
| Suspected split brain (two primaries) | must not happen; stop HAProxy on both servers to protect data, collect `patronictl list`, etcd leader key, Patroni logs; contact the DBA team |

Record every incident with: time, symptom, actions, `patronictl history`, and the relevant
script logs from `/var/log/pgha/`.
