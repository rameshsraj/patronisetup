# Troubleshooting

## Where to look

| What | Where |
|---|---|
| Script logs | `/var/log/pgha/<script-name>.log` on the server where the script ran |
| Patroni | `journalctl -u patroni` (PG servers) |
| PostgreSQL | `<PG_DATA_DIR>/log/postgresql-<day>.log` |
| etcd | `journalctl -u etcd` |
| HAProxy | `journalctl -u haproxy`; backend state: `operations/check-haproxy.sh` |
| Keepalived | `journalctl -u keepalived` (look for `Entering MASTER/BACKUP/FAULT STATE`) |
| Cluster overview | `operations/cluster-status.sh`, `patronictl -c /etc/patroni/patroni.yml list` and `history` |
| Configuration backups | `<file>.bak.<timestamp>` next to every file changed by a script |

## Script exit codes

| Exit | Meaning | Typical cause |
|---|---|---|
| 2 | configuration/usage | missing/invalid value; configuration file of another role; file readable by others (`chmod 600`); unknown option; component not installed yet (run the previous script) |
| 3 | safety refusal | the server does not own the role IP (wrong server, or IP not configured); bootstrap with an existing cluster or non-empty data directory; data of a different cluster; resync without confirmation; candidate not ready for switchover |
| 1 | failure | a validation check failed or a service did not start - see the `FAILED` lines above the summary |

## Symptoms

| Symptom | Likely cause | Action |
|---|---|---|
| `$'\r': command not found` or `bad interpreter` | Windows (CRLF) line endings | Convert the files to LF (`sed -i 's/\r$//' file` or `dos2unix`) before copying |
| etcd setup: "Validation skipped: ... waits for quorum" | normal for the first member | run the setup script on the next member; then re-run it on the first member |
| etcd member does not join, `request cluster ID mismatch` | the data directory belongs to an older/different etcd cluster | the scripts never delete etcd data: investigate, move the old data directory away manually, then start again |
| etcd TLS: `bad certificate` / `certificate is valid for ..., not ...` | certificate SAN missing the member IP, wrong EKU (member certs need serverAuth+clientAuth), wrong CA | re-issue the certificate (see prerequisites) |
| Patroni log: `Can not fetch local timeline and lsn from replication connection`, former primary does not rejoin | `pg_hba.conf` without `host replication <repl_user> 127.0.0.1/32` (deployments before this fix) | re-run `setup-postgres-*.sh` on **both** PG servers (reloads PostgreSQL); Patroni then rewinds and rejoins within seconds |
| Former primary does not rejoin, `pg_rewind` failed in the Patroni log | required WAL no longer available, or rewind impossible | `operations/recover-old-primary.sh --resync --confirm-resync <member>` (keeps the old directory) |
| No primary, replica not promoted | replica lag > `maximum_lag_on_failover`, or etcd without quorum | `cluster-status.sh`; restore etcd quorum or the old primary; see [failover.md](failover.md) |
| All PostgreSQL nodes read-only | etcd quorum lost (by design) | start etcd members; `check-etcd-quorum.sh` |
| Replica stays in state `starting` ("Still starting up as a standby"), setup reports "Patroni did not reach the running state" | the node diverged from the leader (e.g. it was primary when a failover happened) | `operations/recover-old-primary.sh` (restarts Patroni so it runs pg_rewind); if pg_rewind fails (e.g. "could not find common ancestor" after an interrupted rewind): `--resync --confirm-resync <member>` |
| Setup script validation fails just after a restart, rejoin or rewind | PostgreSQL is still starting | wait until `cluster-status.sh` shows `streaming`/`running`, then re-run |
| `setup-postgres-secondary.sh`: "contains unexpected files" or system id mismatch | data of another cluster in `PG_DATA_DIR` | investigate; move it away manually; then re-run |
| `setup-postgres-primary.sh` refuses a bootstrap (exit 3) | cluster missing in etcd but data/Patroni present (e.g. wrong `CLUSTER_NAME`, lost etcd data) | expected protection; an existing database is never re-initialized - check `CLUSTER_NAME` and etcd |
| `setup-postgres-secondary.sh`: "Cluster ... is not initialized in etcd" (exit 3) | primary not set up yet, or wrong `CLUSTER_NAME` | run `setup-postgres-primary.sh` on pg-node-01 first |
| HAProxy: write backend has no server UP | no primary (quorum loss, failover in progress), port 8008 blocked, Patroni down | `check-haproxy.sh`, `curl -s -o /dev/null -w '%{http_code}' http://<pg-ip>:8008/primary` from the HAProxy server |
| HAProxy: two servers UP in the write backend | must not happen (would mean two Patroni primaries) | stop and investigate immediately: `patronictl list`, etcd leader key |
| Read port refuses connections | no healthy replica (read port has no fallback) | bring the replica back; use the write port meanwhile |
| Writes fail for a few seconds after a switchover/failover | HAProxy needs up to 2 checks (3 s each) to mark the new primary UP | expected; applications must retry |
| VIP on both HAProxy servers | VRRP between them blocked (IP protocol 112), wrong peer IP, router id used by another VRRP group | allow VRRP, check `KEEPALIVED_ROUTER_ID`, `journalctl -u keepalived` |
| VIP on no server | both in FAULT (HAProxy not healthy on both), interface name wrong | `check-vip.sh` on both; fix HAProxy |
| VIP not reachable from clients after a move | switches/hosts keep the old ARP entry, cloud network without VRRP support | check gratuitous ARP handling; cloud: use the provider's load balancer |
| Client: `no pg_hba.conf entry ... no encryption` | `PG_SSL_ENABLED=yes` and the client connects without SSL | use `sslmode=require` (or `verify-full`) |
| Client: `no pg_hba.conf entry for host <client ip>` | client connects to PostgreSQL directly instead of through HAProxy | use the VIP; direct access is only allowed from the PG and HAProxy servers |
| Disk on the primary fills with WAL (`pg_wal`) | replica down for a long time; its replication slot retains WAL | bring the replica back; if it will be away long, plan a resync - dropping the slot means the replica cannot catch up without a resync |
| SELinux denials (`ausearch -m avc -ts recent`) | custom paths without label (enforcing mode is untested) | check labels: `ls -Zd <dir>`; re-run the setup script |
| `patroni --validate-config` reports "Port ... already in use" | its own running Patroni/PostgreSQL | handled by the setup script when Patroni is running; other messages are real errors |
| `etcdctl` complains that `ETCDCTL_ENDPOINTS` is shadowed by a command-line flag | `ETCDCTL_ENDPOINTS` exported in the shell together with `--endpoints` | unset the variable |

## Useful commands

```bash
# PG servers
sudo -u postgres /opt/patroni/bin/patronictl -c /etc/patroni/patroni.yml list
sudo -u postgres /opt/patroni/bin/patronictl -c /etc/patroni/patroni.yml history
sudo -u postgres /opt/patroni/bin/patronictl -c /etc/patroni/patroni.yml show-config
curl -s http://<pg-ip>:8008/patroni | python3 -m json.tool

# etcd servers (with TLS add --cacert/--cert/--key from the etcd role file)
etcdctl --endpoints=https://<ip>:2379 endpoint status -w table --cluster
etcdctl --endpoints=https://<ip>:2379 member list -w table

# HAProxy servers
echo "show servers state" | socat stdio /var/lib/haproxy/stats
ip -o -4 addr show dev <VIP_INTERFACE>
```
