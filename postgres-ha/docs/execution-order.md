# Script execution order

Run every command as root from `/opt/pgha` on the server named in the comment.
Run them in this order. Wait for each one to finish with exit code 0 before you start the next.

```bash
# 0. main (administration) server, from production/configuration: set up and validate passwordless
#    SSH to all 7 servers (asks for the IPs, and for one or per-server username/password)
bash setup-passwordless-ssh.sh [--env-file generated/cluster.env]

# 1. etcd-node-01: install and start the first etcd member (it waits for quorum, so validation is skipped)
bash etcd-node-01/setup-etcd-node-01.sh

# 2. etcd-node-02: install and start the second etcd member (quorum is reached)
bash etcd-node-02/setup-etcd-node-02.sh

# 3. etcd-node-03: install and start the third etcd member
bash etcd-node-03/setup-etcd-node-03.sh

# 4. etcd-node-01: re-run to validate the first member now that quorum exists
bash etcd-node-01/setup-etcd-node-01.sh

# 5. etcd-node-01: check that all 3 etcd members are healthy
bash operations/check-etcd-quorum.sh

# 6. pg-node-01: install PostgreSQL + Patroni and create the cluster (primary)
bash postgres-primary/setup-postgres-primary.sh --authorize-bootstrap

# 7. pg-node-02: install PostgreSQL + Patroni and clone the replica from the primary
bash postgres-secondary/setup-postgres-secondary.sh --authorize-clone

# 8. pg-node-01: show the cluster members and roles
bash operations/cluster-status.sh

# 9. pg-node-02: check streaming replication and lag
bash operations/check-replication.sh

# 10. haproxy-node-01: install and configure HAProxy
bash haproxy-node-01/setup-haproxy-node-01.sh

# 11. haproxy-node-01: check the HAProxy write/read backends
bash operations/check-haproxy.sh

# 12. haproxy-node-02: install and configure HAProxy
bash haproxy-node-02/setup-haproxy-node-02.sh

# 13. haproxy-node-02: check the HAProxy write/read backends
bash operations/check-haproxy.sh

# 14. haproxy-node-01: install and configure Keepalived as MASTER (takes the VIP)
bash keepalived-master/setup-keepalived-master.sh

# 15. haproxy-node-02: install and configure Keepalived as BACKUP
bash keepalived-backup/setup-keepalived-backup.sh

# 16. haproxy-node-01: check the VIP (should be held here)
bash operations/check-vip.sh

# 17. haproxy-node-02: check Keepalived and that the VIP is reachable (the VIP normally stays on haproxy-node-01)
bash operations/check-vip.sh
```

Exit codes: `0` ok, `1` failed, `2` configuration/usage error, `3` refused for safety.
Every script is safe to re-run. On a re-run the `--authorize-*` flags are ignored and existing data is kept.
