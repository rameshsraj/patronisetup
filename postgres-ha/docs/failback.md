# Failback and recovery

After a failover the former primary must be brought back as a **replica** to restore
redundancy. Moving the primary role back to the original server (failback) is optional - both
PostgreSQL servers are equivalent. Nothing in this procedure deletes data.

## 1. Rejoin the former primary (default, non-destructive)

When the failed server comes back, Patroni (enabled at boot) usually rejoins it
**automatically**: it detects the diverged timeline, runs `pg_rewind` against the new leader and
starts streaming (T06: 13 s after boot). Check on either PG server:

```bash
sudo bash operations/cluster-status.sh     # exit 0 = one leader + one streaming replica
```

If the node is not streaming (Patroni was stopped/disabled, or the automatic rejoin did not
complete), run on the **former primary**:

```bash
sudo bash operations/recover-old-primary.sh
```

The script:
- requires etcd quorum and a healthy leader on the other node (exits 0 if this node is the
  leader or already streams - nothing to do);
- shows the local state (`pg_controldata`: system id, cluster state, timeline);
- refuses (exit 3) if the local data belongs to another cluster;
- starts Patroni and waits up to 300 s until the node streams from the leader; reports whether
  `pg_rewind` was used; checks recovery mode, system id and timeline;
- if the rejoin fails, it stops with exit 1 and leaves the data directory **unchanged**.

## 2. Controlled resync (last resort)

Only if the rejoin is not possible (for example `pg_rewind` failed, or WAL needed for rewind is
missing):

```bash
sudo bash operations/recover-old-primary.sh --resync --confirm-resync <this-member-name>
# interactive alternative: --resync without --confirm-resync asks you to type the member name
```

The script:
- requires a healthy leader and that this node is **not** the leader;
- checks free space (about 110 % of the database size on the leader);
- stops Patroni/PostgreSQL on this node, **renames** the data and WAL directories to
  `<dir>.pre-resync-<timestamp>` (never deletes them), creates empty directories;
- starts Patroni, which clones the leader with `pg_basebackup` (waits up to 30 min);
- verifies the system id.

Remove the `*.pre-resync-*` directories manually once you are sure they are not needed.
Without the correct confirmation the script refuses (exit 3; tested in T06).

## 3. Controlled switchover / failback

To move the primary role (planned maintenance, or back to pg-node-01 after a failover):

```bash
sudo bash operations/controlled-switchover.sh --candidate pg-node-01     # either PG server
```

Preconditions checked (exit 3 otherwise): etcd quorum; a healthy leader; the candidate is a
healthy replica that is streaming from it; replication caught up (replay lag 0, waits up to
60 s). The script asks for confirmation (`--yes` answers it), then runs
`patronictl switchover`. It waits until the candidate is primary and the old primary streams as
a replica, then verifies the leader key, writability, recovery mode and the unchanged system id.
A candidate that is already the leader exits 0; an unknown member exits 2.

Measured (T07): 12-13 s per switchover, write interruption 7-8 s, no acknowledged writes lost.
HAProxy needs up to two check intervals (3 s each) to route to the new primary; applications
must reconnect.

## 4. Verify

```bash
sudo bash operations/cluster-status.sh
sudo bash operations/check-replication.sh
sudo bash operations/validate-data-integrity.sh --database <db>   # in a quiet period
sudo bash operations/check-haproxy.sh                             # on a HAProxy server
```

## Notes

- The role names `postgres-primary` / `postgres-secondary` describe the **initial** roles. The
  setup scripts validate a node in its **current** role (leader -> primary checks, otherwise
  replica checks), so re-running them after a failover is safe and validates the real state.
- Re-running `setup-postgres-*.sh` never bootstraps or clones an existing member; it is not a
  recovery tool for a diverged node - use `operations/recover-old-primary.sh`.
- A validation run immediately after a restart or rewind may see PostgreSQL still starting;
  wait until `cluster-status.sh` shows the member as streaming and run it again.
