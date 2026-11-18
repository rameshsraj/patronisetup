#!/usr/bin/env bash
# T14 - Full environment stop and start (e.g. data-centre power cycle): all eight containers
# are stopped and started again. Everything must come back by itself (services enabled at
# boot): etcd keeps its members and data, one PostgreSQL leader, streaming replica, VIP.
source "$(dirname "$0")/../lib.sh"
test_begin T14 "Full cluster stop/start" \
  "Cluster recovers automatically after a complete stop/start: same etcd members, same system id, one primary, streaming replica, VIP writable, all data present"
require_healthy_cluster

sys="$(sysid "$(leader)")"
members_before="$(dexec etcd-node-01 bash -c "source $REMOTE_DIR/common/common.sh && source $REMOTE_DIR/common/etcd.sh && source $REMOTE_DIR/configuration/etcd-node-01.env && etcdctl_run member list" | cut -d, -f1 | sort | tr '\n' ' ')"
ledger_write before 2000
assert "replica caught up" wait_replicated
rows_before="$(app_sql "SELECT (SELECT count(*) FROM pgha_test.ledger) + (SELECT count(*) FROM pgha_test.writer)")"

bash "$ROOT/docker/pgha-docker.sh" stop
bash "$ROOT/docker/pgha-docker.sh" start
t0=$(date +%s)
assert "cluster healthy again" wait_for 300 "cluster healthy" cluster_healthy
actual "cluster healthy $(( $(date +%s) - t0 )) s after start; leader: $(leader); VIP on $(vip_holder)"
members_after="$(dexec etcd-node-01 bash -c "source $REMOTE_DIR/common/common.sh && source $REMOTE_DIR/common/etcd.sh && source $REMOTE_DIR/configuration/etcd-node-01.env && etcdctl_run member list" | cut -d, -f1 | sort | tr '\n' ' ')"
assert "etcd members unchanged ($members_before)" test "$members_after" == "$members_before"
assert "system id unchanged" test "$(sysid "$(leader)")" == "$sys"
rows_after="$(app_sql "SELECT (SELECT count(*) FROM pgha_test.ledger) + (SELECT count(*) FROM pgha_test.writer)")"
actual "test rows before: $rows_before, after: $rows_after"
assert "all rows present after the restart" test "$rows_after" == "$rows_before"
ledger_write after 500
assert "replica caught up" wait_replicated
test_end
