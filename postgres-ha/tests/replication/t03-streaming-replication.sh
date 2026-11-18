#!/usr/bin/env bash
# T03 - Streaming replication: INSERT, UPDATE, DELETE and DDL executed through the VIP are
# replayed on the replica; the replica rejects writes; lag returns to 0.
source "$(dirname "$0")/../lib.sh"
test_begin T03 "Streaming replication" \
  "All changes (insert/update/delete/DDL) appear on the replica; replica is read-only; check-replication.sh passes; lag 0 after catch-up"
require_healthy_cluster

l="$(leader)"; r="$(other_pg "$l")"
ledger_write rows 5000
app_sql "UPDATE pgha_test.ledger SET payload = md5(payload) WHERE batch = '$(batch rows)' AND n <= 1000" >/dev/null
app_sql "INSERT INTO pgha_test.ledger (batch, n, payload) SELECT 'T03-deleted', g, 'x' FROM generate_series(1, 100) g;
         DELETE FROM pgha_test.ledger WHERE batch = 'T03-deleted'" >/dev/null
app_sql "DROP TABLE IF EXISTS pgha_test.t03_ddl; CREATE TABLE pgha_test.t03_ddl (id int PRIMARY KEY, note text);
         INSERT INTO pgha_test.t03_ddl SELECT g, 'row ' || g FROM generate_series(1, 250) g" >/dev/null
assert "replica replayed all WAL" wait_replicated

q="SELECT count(*) || ':' || md5(string_agg(payload, ',' ORDER BY n)) FROM pgha_test.ledger WHERE batch = '$(batch rows)'"
p_sum="$(node_sql "$l" "$q")"; r_sum="$(node_sql "$r" "$q")"
actual "batch $(batch rows) primary=$p_sum replica=$r_sum"
assert "inserted + updated rows identical on replica" test "$p_sum" == "$r_sum"
assert "deleted rows also deleted on replica" test "$(node_sql "$r" "SELECT count(*) FROM pgha_test.ledger WHERE batch = 'T03-deleted'")" == 0
assert "DDL (new table + 250 rows) replicated" test "$(node_sql "$r" "SELECT count(*) FROM pgha_test.t03_ddl")" == 250
assert "rows readable through the read port" test "$(app_sql "$HAPROXY_READ_PORT" "SELECT count(*) FROM pgha_test.ledger WHERE batch = '$(batch rows)'")" == 5000
assert_fails "replica rejects writes" node_sql "$r" "INSERT INTO pgha_test.t03_ddl VALUES (999, 'must fail')"
assert "operations/check-replication.sh ($r)" dexec "$r" bash "$REMOTE_DIR/operations/check-replication.sh"
lag="$(node_sql "$l" "SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) FROM pg_stat_replication WHERE application_name = '$r'" postgres)"
actual "replay lag after catch-up: $lag bytes"
app_sql "DROP TABLE pgha_test.t03_ddl" >/dev/null
assert "replica caught up" wait_replicated
test_end
