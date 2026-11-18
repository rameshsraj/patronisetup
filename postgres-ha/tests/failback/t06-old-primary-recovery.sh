#!/usr/bin/env bash
# T06 - Old primary recovery after failover (no rebuild), then controlled resynchronization.
# Part 1: the crashed former primary is started again (server reboot). Patroni (enabled at
#         boot) rejoins it as replica - with pg_rewind when the timelines diverged - and
#         operations/recover-old-primary.sh verifies it. No initdb, same system id.
# Part 2: operations/recover-old-primary.sh --resync is refused without confirmation, then run
#         with confirmation: the data directory is renamed (kept) and re-cloned from the leader.
# If no server is down when the test starts, the current primary is crashed first.
source "$(dirname "$0")/../lib.sh"
test_begin T06 "Old primary recovery (rejoin + controlled resync)" \
  "Former primary rejoins as streaming replica without initdb or full rebuild (system id unchanged, pg_rewind if needed); resync refused without confirmation (3); confirmed resync keeps the old data directory and rebuilds a streaming replica; all data present"

old=""
for n in "${PG_NODES[@]}"; do running "$n" || old="$n"; done
if [[ -z "$old" ]]; then
  require_healthy_cluster
  old="$(leader)"
  say "No PostgreSQL server is down - crashing the primary $old first"
  docker kill "pgha-$old" >/dev/null
  assert "$(other_pg "$old") promoted" wait_for 120 "failover" is_primary "$(other_pg "$old")"
fi
new="$(other_pg "$old")"
assert "$new is the primary" wait_for 60 "$new primary" is_primary "$new"
cluster_sysid="$(sysid "$new")"
ledger_write while-down 1000

say "Part 1: starting the former primary $old (server reboot)"
since="$(date -u '+%Y-%m-%d %H:%M:%S')"
docker start "pgha-$old" >/dev/null
wait_systemd "$old"
assert "$old rejoined as streaming replica" wait_for 240 "$old streaming" is_streaming_replica "$old"
actual "$old streaming again ${WAIT_SECONDS}s after systemd was up"
assert "operations/recover-old-primary.sh confirms the recovery (exit 0)" dexec "$old" bash "$REMOTE_DIR/operations/recover-old-primary.sh" --yes
assert "$old keeps the cluster system id (no initdb)" test "$(sysid "$old")" == "$cluster_sysid"
initdb_lines="$(dexec "$old" bash -c "journalctl -u patroni --since '$since' --no-pager -o cat | grep -ciE 'running initdb|bootstrap' || true")"
assert "no initdb/bootstrap on $old after the restart" test "$initdb_lines" == 0
rewind="$(dexec "$old" bash -c "journalctl -u patroni --since '$since' --no-pager -o cat | grep -iE 'pg_rewind|rewind' | tail -3" || true)"
actual "pg_rewind: ${rewind:-not required (no divergence)}"
assert "rows written while $old was down are on $old" wait_replicated
assert "batch written while down present on $old" test "$(node_sql "$old" "SELECT count(*) FROM pgha_test.ledger WHERE batch = '$(batch while-down)'")" == 1000

say "Part 2: controlled resynchronization of $old"
dexec "$old" systemctl stop patroni
expect_exit 3 "resync without confirmation refused" dexec "$old" bash "$REMOTE_DIR/operations/recover-old-primary.sh" --yes --resync
expect_exit 3 "resync with the wrong member name refused" dexec "$old" bash "$REMOTE_DIR/operations/recover-old-primary.sh" --yes --resync --confirm-resync "$new"
expect_exit 0 "confirmed resync of $old" dexec "$old" bash "$REMOTE_DIR/operations/recover-old-primary.sh" --yes --resync --confirm-resync "$old"
kept="$(dexec "$old" bash -c "ls -d ${PG_DATA_DIR}.pre-resync-* 2>/dev/null | tail -1" || true)"
actual "previous data directory kept as: ${kept:-NOT FOUND}"
assert "previous data directory preserved (renamed, not deleted)" test -n "$kept"
assert "$old streaming after resync" is_streaming_replica "$old"
assert "$old system id unchanged after resync" test "$(sysid "$old")" == "$cluster_sysid"
on_cleanup "dexec $old bash -c 'rm -rf ${PG_DATA_DIR}.pre-resync-* ${PG_WAL_DIR}.pre-resync-*'"
ledger_write after-recovery 500
assert "replica caught up" wait_replicated
test_end
