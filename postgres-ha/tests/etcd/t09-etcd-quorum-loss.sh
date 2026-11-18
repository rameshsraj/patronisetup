#!/usr/bin/env bash
# T09 - etcd quorum loss: two of three etcd servers go down. Without a DCS Patroni cannot
# guarantee a single leader, so the primary demotes itself to read-only (failsafe_mode off).
# No promotion, no split-brain. After quorum returns a leader is elected and writes resume.
source "$(dirname "$0")/../lib.sh"
test_begin T09 "etcd quorum loss" \
  "Primary demoted to read-only shortly after quorum loss (no split-brain, no promotion); writes rejected; data readable; after etcd recovery one leader, writes resume, replica streams, no data lost"
require_healthy_cluster

pl="$(leader)"
ledger_write before 1000
assert "replica caught up" wait_replicated
down=(etcd-node-02 etcd-node-03)
for n in "${down[@]}"; do docker stop "pgha-$n" >/dev/null; on_cleanup "running $n || docker start pgha-$n >/dev/null"; done
t0=$(date +%s)
actual "stopped ${down[*]} - etcd has 1 of 3 members (no quorum)"
assert "primary demoted (no PostgreSQL server reports primary)" wait_for 90 "no primary" no_primary
actual "no primary $(( $(date +%s) - t0 )) s after quorum loss"
max=0
for i in $(seq 1 20); do
  c=$(wc -w <<< "$(primaries)"); (( c > max )) && max=$c
  sleep 1
done
assert "no server became primary during 20 s without quorum (max primaries: $max)" test "$max" == 0
assert "former primary $pl is read-only (in recovery)" test "$(node_sql "$pl" "SELECT pg_is_in_recovery()" postgres)" == t
assert_fails "writes through the VIP rejected" app_sql "INSERT INTO pgha_test.ledger (batch, n, payload) VALUES ('T09-no-quorum', 1, 'x')"
assert "data still readable on $pl" test "$(node_sql "$pl" "SELECT count(*) FROM pgha_test.ledger WHERE batch = '$(batch before)'")" == 1000

for n in "${down[@]}"; do docker start "pgha-$n" >/dev/null; done
for n in "${down[@]}"; do wait_systemd "$n"; done
assert "etcd quorum restored (3/3)" wait_for 90 "etcd 3/3" test "$(etcd_healthy_members)" == 3
t1=$(date +%s)
assert "a PostgreSQL leader is elected again" wait_for 120 "leader" test -n "$(leader)"
actual "leader $(leader) elected $(( $(date +%s) - t1 )) s after quorum returned"
assert "writes through the VIP work again" wait_for 60 "VIP writable" vip_writable
assert "replica streaming again" wait_for 120 "replica streaming" is_streaming_replica "$(other_pg "$(leader)")"
ledger_write after 1000
assert "replica caught up" wait_replicated
test_end
