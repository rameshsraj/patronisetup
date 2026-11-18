#!/usr/bin/env bash
# T07 - Controlled switchover and failback with operations/controlled-switchover.sh while an
# application writes continuously. Switches to the replica, then back so that the original
# primary ($PG_PRIMARY_HOSTNAME) is the primary again (planned failback). No rebuilds.
source "$(dirname "$0")/../lib.sh"
test_begin T07 "Controlled switchover and failback" \
  "Switchover in both directions succeeds; old primary continues as streaming replica each time (same system id, no rebuild); no acknowledged write lost; invalid requests rejected"
require_healthy_cluster

sys="$(sysid "$PG_PRIMARY_HOSTNAME")"
ledger_write before 1000
assert "replica caught up" wait_replicated

l="$(leader)"
expect_exit 2 "switchover to an unknown member rejected" dexec "$l" bash "$REMOTE_DIR/operations/controlled-switchover.sh" --yes --candidate no-such-node
expect_exit 0 "switchover to the current leader is a no-op" dexec "$l" bash "$REMOTE_DIR/operations/controlled-switchover.sh" --yes --candidate "$l"

# Two switchovers: to the replica, then back - the second one ends on the original primary
# when the cluster started on it, otherwise it is the planned failback.
for phase in 1 2; do
  l="$(leader)"; c="$(other_pg "$l")"
  say "Phase $phase: switchover $l -> $c"
  writer_start "phase$phase"
  sleep 3
  t0=$(date +%s)
  expect_exit 0 "controlled switchover $l -> $c" dexec "$l" bash "$REMOTE_DIR/operations/controlled-switchover.sh" --yes --candidate "$c"
  actual "switchover $l -> $c took $(( $(date +%s) - t0 )) s"
  sleep 3
  writer_stop
  assert "no acknowledged write lost during switchover" test "$WRITER_LOST" == 0
  assert "$c is the only primary" leader_is "$c"
  assert "$l is a streaming replica" wait_for 60 "$l streaming" is_streaming_replica "$l"
  assert "$l system id unchanged (no rebuild)" test "$(sysid "$l")" == "$sys"
  ledger_write "after-phase$phase" 500
done
if ! leader_is "$PG_PRIMARY_HOSTNAME"; then
  say "Failback to the original primary $PG_PRIMARY_HOSTNAME"
  expect_exit 0 "controlled failback to $PG_PRIMARY_HOSTNAME" dexec "$PG_PRIMARY_HOSTNAME" bash "$REMOTE_DIR/operations/controlled-switchover.sh" --yes --candidate "$PG_PRIMARY_HOSTNAME"
fi
assert "original primary $PG_PRIMARY_HOSTNAME is primary again" leader_is "$PG_PRIMARY_HOSTNAME"
write_port_on_original() { [[ "$(app_sql "SELECT host(inet_server_addr())")" == "$PG_PRIMARY_IP" ]]; }
assert "write port reaches $PG_PRIMARY_HOSTNAME (HAProxy health checks: rise 2 x 3 s)" wait_for 30 "write port -> $PG_PRIMARY_HOSTNAME" write_port_on_original
patronictl_on "$PG_PRIMARY_HOSTNAME" history || true
assert "replica caught up" wait_replicated
test_end
