#!/usr/bin/env bash
# lib.sh - shared helpers for the Docker HA tests (sourced by every test script).
# Tests run on the Docker host (Linux shell or Git Bash). They use real failures (killed
# containers, stopped services, firewall partitions) and always verify database contents.
#
# Data verification:
#   ledger  - batches of rows written through the VIP; a batch is recorded as "acknowledged"
#             only after COMMIT succeeded. Every acknowledged batch must exist afterwards.
#   writer  - a background client inserting one row every ~0.3 s through the VIP during a
#             failure; measures the write outage and counts acknowledged rows missing later.
#   validate-data-integrity.sh (production operations script) compares primary and replica.
set -Eeuo pipefail
export MSYS_NO_PATHCONV=1

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && { pwd -W 2>/dev/null || pwd; })"
ROOT="$(cd "$TESTS_DIR/.." && { pwd -W 2>/dev/null || pwd; })"
# shellcheck source=/dev/null
source "$ROOT/docker/docker-cluster.env"
[[ -f "$ROOT/docker/.generated/config/cluster.env" ]] || { echo "Cluster not deployed: run docker/pgha-docker.sh all"; exit 2; }
# shellcheck source=/dev/null
source "$ROOT/docker/.generated/config/cluster.env"

REPORT_DIR="${PGHA_REPORT_DIR:-$TESTS_DIR/reports/manual-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$REPORT_DIR/results" "$REPORT_DIR/logs"
TEST_DB="pgha_test"
PG_NODES=("$PG_PRIMARY_HOSTNAME" "$PG_SECONDARY_HOSTNAME")
ETCD_NODES=(etcd-node-01 etcd-node-02 etcd-node-03)
REMOTE_DIR="/opt/pgha"

say() { printf '%s %s\n' "$(date '+%H:%M:%S')" "$*"; }
dexec() { local n="$1"; shift; docker exec "pgha-$n" "$@"; }

node_ip() {
  case "$1" in
    "$PG_PRIMARY_HOSTNAME") echo "$PG_PRIMARY_IP" ;;
    "$PG_SECONDARY_HOSTNAME") echo "$PG_SECONDARY_IP" ;;
    etcd-node-01) echo "$ETCD_NODE_01_IP" ;;
    etcd-node-02) echo "$ETCD_NODE_02_IP" ;;
    etcd-node-03) echo "$ETCD_NODE_03_IP" ;;
    haproxy-node-01) echo "$HAPROXY_NODE_01_IP" ;;
    haproxy-node-02) echo "$HAPROXY_NODE_02_IP" ;;
  esac
}
other_pg() { if [[ "$1" == "$PG_PRIMARY_HOSTNAME" ]]; then echo "$PG_SECONDARY_HOSTNAME"; else echo "$PG_PRIMARY_HOSTNAME"; fi; }
running() { [[ "$(docker inspect -f '{{.State.Running}}' "pgha-$1" 2>/dev/null)" == true ]]; }

# ---------------------------------------------------------------- SQL access
# app_sql [PORT] SQL : as an application, through the VIP (default: write port).
app_sql() {
  local port="$HAPROXY_WRITE_PORT"
  if [[ $# -gt 1 ]]; then port="$1"; shift; fi
  docker exec -e PGPASSWORD="$PG_SUPERUSER_PASSWORD" -e PGCONNECT_TIMEOUT=3 pgha-app-client \
    timeout 15 psql -X -A -t -q -v ON_ERROR_STOP=1 -h "$VIP" -p "$port" -U "$PG_OS_USER" -d "$TEST_DB" -c "$1"
}
# node_sql NODE SQL [DB] : directly on one PostgreSQL server (Unix socket).
node_sql() {
  docker exec "pgha-$1" timeout 15 runuser -u "$PG_OS_USER" -- "$PG_BIN_DIR/psql" -X -A -t -q -v ON_ERROR_STOP=1 \
    -h /run/postgresql -p "$PG_PORT" -d "${3:-$TEST_DB}" -c "$2"
}
# rest_code NODE PATH : HTTP status of the Patroni REST API, as seen by the application host.
rest_code() {
  docker exec pgha-app-client curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://$(node_ip "$1"):$PATRONI_REST_PORT/$2" 2>/dev/null || echo 000
}
patronictl_on() { dexec "$1" "$PATRONI_INSTALL_DIR/bin/patronictl" -c "$PATRONI_CONF_DIR/patroni.yml" "${@:2}"; }

# primaries : PostgreSQL servers whose Patroni reports itself primary (GET /primary = 200).
primaries() {
  local n out=""
  for n in "${PG_NODES[@]}"; do
    if [[ "$(rest_code "$n" primary)" == 200 ]]; then out="$out $n"; fi
  done
  echo "${out# }"
}
leader() { local p; p="$(primaries)"; if [[ "$p" != *" "* ]]; then echo "$p"; fi; }
vip_holder() {
  local n
  for n in haproxy-node-01 haproxy-node-02; do
    if running "$n" && dexec "$n" ip -o -4 addr show dev "$VIP_INTERFACE" | grep -F " $VIP/" >/dev/null; then echo "$n"; fi
  done
}
etcd_member_healthy() {   # NODE : health of one etcd member, checked on that member with the production helper
  running "$1" || return 1
  dexec "$1" bash -c "source $REMOTE_DIR/configuration/$1.env && source $REMOTE_DIR/common/etcd.sh &&
    etcd_endpoint_healthy \$(etcd_scheme)://$(node_ip "$1"):\$ETCD_CLIENT_PORT" >/dev/null 2>&1
}
etcd_healthy_members() {
  local n c=0
  for n in "${ETCD_NODES[@]}"; do
    if etcd_member_healthy "$n"; then c=$((c + 1)); fi
  done
  echo "$c"
}
write_target() { app_sql "SELECT inet_server_addr() || ' recovery=' || pg_is_in_recovery()" 2>/dev/null || echo "unavailable"; }

# wait_for TIMEOUT DESCRIPTION COMMAND... : polls every second; sets WAIT_SECONDS.
wait_for() {
  local timeout="$1" desc="$2" start
  shift 2
  start=$(date +%s)
  until "$@" >/dev/null 2>&1; do
    if (( $(date +%s) - start >= timeout )); then
      WAIT_SECONDS=$(( $(date +%s) - start )); say "timeout after ${WAIT_SECONDS}s: $desc"; return 1
    fi
    sleep 1
  done
  WAIT_SECONDS=$(( $(date +%s) - start ))
  say "ok after ${WAIT_SECONDS}s: $desc"
}

# Typical conditions used with wait_for.
is_primary() { [[ "$(rest_code "$1" primary)" == 200 ]]; }
not_primary() { [[ "$(rest_code "$1" primary)" != 200 ]]; }
no_primary() { [[ -z "$(primaries)" ]]; }
leader_is() { [[ "$(primaries)" == "$1" ]]; }
vip_on() { [[ "$(vip_holder)" == "$1" ]]; }
service_active() { running "$1" && dexec "$1" systemctl is-active --quiet "$2"; }
sysid() { node_sql "$1" "SELECT system_identifier FROM pg_control_system()" postgres; }
wait_systemd() { docker exec "pgha-$1" timeout 120 systemctl is-system-running --wait >/dev/null 2>&1 || true; }
assert_fails() {   # DESCRIPTION COMMAND... : the command must fail
  local desc="$1"
  shift
  if "$@"; then say "FAIL: $desc"; TEST_FAILS=$((TEST_FAILS + 1)); TEST_ACTUAL+=("FAILED: $desc"); else say "PASS: $desc"; fi
}
# raft_leader : etcd member name of the current Raft leader (empty without quorum).
raft_leader() {
  local n ep
  for n in "${ETCD_NODES[@]}"; do
    running "$n" || continue
    ep="$(dexec "$n" bash -c "source $REMOTE_DIR/common/common.sh && source $REMOTE_DIR/common/etcd.sh && source $REMOTE_DIR/configuration/$n.env &&
      json_get \"\$(etcdctl_run endpoint status -w json 2>/dev/null)\" \"next((e['Endpoint'] for e in d if e['Status']['leader'] == e['Status']['header']['member_id']), '')\"" 2>/dev/null || true)"
    case "$ep" in
      *"$ETCD_NODE_01_IP"*) echo etcd-node-01; return 0 ;;
      *"$ETCD_NODE_02_IP"*) echo etcd-node-02; return 0 ;;
      *"$ETCD_NODE_03_IP"*) echo etcd-node-03; return 0 ;;
    esac
  done
}
is_streaming_replica() {
  [[ "$(rest_code "$1" replica)" == 200 ]] || return 1
  [[ "$(node_sql "$(leader)" "SELECT state FROM pg_stat_replication WHERE application_name = '$1'" postgres)" == streaming ]]
}
vip_writable() { [[ "$(app_sql "SELECT pg_is_in_recovery()")" == f ]]; }
cluster_healthy() {
  local l r
  l="$(leader)"; [[ -n "$l" ]] || return 1
  r="$(other_pg "$l")"
  is_streaming_replica "$r" && vip_writable && [[ "$(etcd_healthy_members)" == 3 ]] && [[ -n "$(vip_holder)" ]]
}

# ---------------------------------------------------------------- test lifecycle and results
test_begin() {   # ID NAME EXPECTED
  TEST_ID="$1"; TEST_NAME="$2"; TEST_EXPECTED="$3"
  TEST_START="$(date '+%Y-%m-%d %H:%M:%S')"; TEST_START_S=$(date +%s)
  TEST_FAILS=0; TEST_ACTUAL=(); LEDGER_BATCHES=(); TEST_CLEANUP=(); TEST_DONE=0
  TEST_RUN="$(date +%Y%m%d%H%M%S)"
  exec > >(tee -a "$REPORT_DIR/logs/$TEST_ID.log") 2>&1
  trap '_test_exit' EXIT
  say "===== $TEST_ID $TEST_NAME"
  say "Expected: $TEST_EXPECTED"
  setup_test_db
}
_test_exit() {
  [[ "$TEST_DONE" == 1 ]] && return 0
  TEST_FAILS=$((TEST_FAILS + 1)); TEST_ACTUAL+=("Test aborted unexpectedly (see log)")
  test_end
}
# on_cleanup COMMAND : restores the environment at the end of the test (also after an abort).
on_cleanup() { TEST_CLEANUP+=("$1"); }
assert() {   # DESCRIPTION COMMAND...  (command output goes to the test log)
  local desc="$1"
  shift
  if "$@"; then say "PASS: $desc"; else say "FAIL: $desc"; TEST_FAILS=$((TEST_FAILS + 1)); TEST_ACTUAL+=("FAILED: $desc"); fi
}
# expect_exit CODE DESCRIPTION COMMAND... : the command must end with exactly this exit code.
expect_exit() {
  local code="$1" desc="$2" rc=0
  shift 2
  "$@" || rc=$?
  if [[ $rc == "$code" ]]; then say "PASS: $desc (exit $rc)"; actual "$desc: exit code $rc as expected"
  else say "FAIL: $desc (exit $rc, expected $code)"; TEST_FAILS=$((TEST_FAILS + 1)); TEST_ACTUAL+=("FAILED: $desc (exit $rc, expected $code)"); fi
}
actual() { say "RESULT: $*"; TEST_ACTUAL+=("$*"); }

require_healthy_cluster() {
  if ! wait_for 180 "cluster healthy (leader, streaming replica, VIP writable, etcd 3/3)" cluster_healthy; then
    TEST_FAILS=$((TEST_FAILS + 1)); TEST_ACTUAL+=("Precondition failed: cluster not healthy at test start")
    test_end
  fi
}

replication_snapshot() {
  local n
  for n in "${PG_NODES[@]}"; do
    if running "$n" && patronictl_on "$n" list 2>/dev/null; then return 0; fi
  done
  echo "patronictl not available (no running PostgreSQL server)"
}

# integrity_check : verifies every acknowledged ledger batch through the VIP and compares
# primary/replica with the production script validate-data-integrity.sh.
integrity_check() {
  local b label n found missing=0 l
  for b in "${LEDGER_BATCHES[@]}"; do
    label="${b%%:*}"; n="${b##*:}"
    found="$(app_sql "SELECT count(*) FROM pgha_test.ledger WHERE batch = '$label'" 2>/dev/null || echo "?")"
    [[ "$found" == "$n" ]] || { missing=$((missing + 1)); say "ledger batch $label: expected $n rows, found $found"; }
  done
  INTEGRITY="ledger: ${#LEDGER_BATCHES[@]} acknowledged batches checked, $missing incomplete"
  l="$(leader)"
  if [[ -z "$l" ]] || ! is_streaming_replica "$(other_pg "$l")"; then
    INTEGRITY="$INTEGRITY; primary/replica comparison skipped (no primary with a streaming replica at this point)"
  elif dexec "$l" bash "$REMOTE_DIR/operations/validate-data-integrity.sh" --database "$TEST_DB" > "$REPORT_DIR/logs/$TEST_ID.integrity.log" 2>&1; then
    INTEGRITY="$INTEGRITY; primary/replica table comparison: identical"
  else
    INTEGRITY="$INTEGRITY; primary/replica table comparison: FAILED (see logs/$TEST_ID.integrity.log)"
    missing=$((missing + 1))
  fi
  say "Data integrity: $INTEGRITY"
  (( missing == 0 ))
}

test_end() {
  local result=PASS end c
  TEST_DONE=1
  for c in "${TEST_CLEANUP[@]}"; do say "cleanup: $c"; eval "$c" || say "cleanup failed: $c"; done
  if integrity_check; then say "PASS: data integrity"; else TEST_FAILS=$((TEST_FAILS + 1)); TEST_ACTUAL+=("FAILED: data integrity"); fi
  (( TEST_FAILS == 0 )) || result=FAIL
  end="$(date '+%Y-%m-%d %H:%M:%S')"
  {
    echo "### $TEST_ID - $TEST_NAME"
    echo
    echo "| Field | Value |"
    echo "|---|---|"
    echo "| Result | **$result** |"
    echo "| Start | $TEST_START |"
    echo "| End | $end ($(( $(date +%s) - TEST_START_S )) s) |"
    echo "| Expected | $TEST_EXPECTED |"
    echo "| Actual | $(printf '%s<br>' "${TEST_ACTUAL[@]:-none}") |"
    echo "| Data integrity | ${INTEGRITY:-not checked} |"
    echo "| Log | logs/$TEST_ID.log |"
    echo
    echo "Replication status at the end of the test:"
    echo
    echo '```'
    replication_snapshot
    echo '```'
    echo
  } > "$REPORT_DIR/results/$TEST_ID.md"
  echo "$TEST_ID|$TEST_NAME|$result|$TEST_START|$end" > "$REPORT_DIR/results/$TEST_ID.summary"
  say "===== $TEST_ID $result"
  [[ $result == PASS ]] && exit 0
  exit 1
}

# ---------------------------------------------------------------- test data
setup_test_db() {
  local exists
  exists="$(docker exec -e PGPASSWORD="$PG_SUPERUSER_PASSWORD" -e PGCONNECT_TIMEOUT=3 pgha-app-client timeout 15 psql -X -A -t -q \
    -h "$VIP" -p "$HAPROXY_WRITE_PORT" -U "$PG_OS_USER" -d postgres -c "SELECT 1 FROM pg_database WHERE datname = '$TEST_DB'" 2>/dev/null || true)"
  if [[ "$exists" != 1 ]]; then
    docker exec -e PGPASSWORD="$PG_SUPERUSER_PASSWORD" pgha-app-client psql -X -q -h "$VIP" -p "$HAPROXY_WRITE_PORT" -U "$PG_OS_USER" -d postgres \
      -c "CREATE DATABASE $TEST_DB" >/dev/null 2>&1 || true
  fi
  app_sql "CREATE SCHEMA IF NOT EXISTS pgha_test;
    CREATE TABLE IF NOT EXISTS pgha_test.ledger (id bigserial PRIMARY KEY, batch text NOT NULL, n int NOT NULL,
      payload text NOT NULL, written_at timestamptz NOT NULL DEFAULT clock_timestamp(), written_on inet DEFAULT inet_server_addr());
    CREATE TABLE IF NOT EXISTS pgha_test.writer (id bigserial PRIMARY KEY, test_id text NOT NULL, seq int NOT NULL,
      written_at timestamptz NOT NULL DEFAULT clock_timestamp(), written_on inet DEFAULT inet_server_addr());" >/dev/null 2>&1 || true
}

# batch NAME : unique ledger batch label of this test run.
batch() { echo "$TEST_ID-$TEST_RUN-$1"; }

# ledger_write NAME ROWS : one transaction through the VIP; recorded only when committed.
ledger_write() {
  local label n="$2"
  label="$(batch "$1")"
  if app_sql "INSERT INTO pgha_test.ledger (batch, n, payload) SELECT '$label', g, md5('$label' || g) FROM generate_series(1, $n) g" >/dev/null 2>&1; then
    LEDGER_BATCHES+=("$label:$n"); say "ledger batch $label ($n rows) committed via VIP"; return 0
  fi
  say "ledger batch $label NOT committed (write failed)"; return 1
}

# wait_replicated : waits until the replica replayed the primary's current WAL position.
replica_caught_up() {
  local l r lsn
  l="$(leader)"; [[ -n "$l" ]] || return 1
  r="$(other_pg "$l")"
  lsn="$(node_sql "$l" "SELECT pg_current_wal_lsn()" postgres)" || return 1
  [[ "$(node_sql "$r" "SELECT pg_wal_lsn_diff(pg_last_wal_replay_lsn(), '$lsn') >= 0" postgres)" == t ]]
}
wait_replicated() { wait_for 60 "replica replayed all WAL of the primary" replica_caught_up; }

# ---------------------------------------------------------------- background writer
# writer_start [PHASE] / writer_stop : one writer at a time; PHASE separates several runs in one test.
writer_start() {
  WRITER_ID="$TEST_ID${1:+-$1}"
  docker exec -d -e PGPASSWORD="$PG_SUPERUSER_PASSWORD" -e PGCONNECT_TIMEOUT=2 pgha-app-client bash -c "
    rm -f /tmp/writer-$WRITER_ID.*; i=0
    while [ ! -f /tmp/writer-$WRITER_ID.stop ]; do
      i=\$((i + 1))
      if timeout 5 psql -X -q -A -t -h $VIP -p $HAPROXY_WRITE_PORT -U $PG_OS_USER -d $TEST_DB \
           -c \"INSERT INTO pgha_test.writer (test_id, seq) VALUES ('$WRITER_ID', \$i)\" >/dev/null 2>&1; then r=ok; else r=fail; fi
      echo \"\$(date +%s.%N) \$r \$i\" >> /tmp/writer-$WRITER_ID.log
      sleep 0.3
    done
    touch /tmp/writer-$WRITER_ID.done"
  say "background writer $WRITER_ID started (one INSERT every ~0.3 s through the VIP)"
}

# writer_stop : stops the writer and sets WRITER_OK, WRITER_FAIL, WRITER_OUTAGE (s), WRITER_LOST.
writer_stop() {
  local log present
  docker exec pgha-app-client touch "/tmp/writer-$WRITER_ID.stop"
  wait_for 30 "background writer stopped" docker exec pgha-app-client test -f "/tmp/writer-$WRITER_ID.done" || true
  log="$REPORT_DIR/logs/$WRITER_ID.writer.log"
  docker exec pgha-app-client cat "/tmp/writer-$WRITER_ID.log" > "$log"
  WRITER_OK=$(awk '$2 == "ok"' "$log" | wc -l | tr -d ' ')
  WRITER_FAIL=$(awk '$2 == "fail"' "$log" | wc -l | tr -d ' ')
  # Longest write outage: from the last success before a failure streak to the first success after it.
  WRITER_OUTAGE=$(awk '$2 == "ok" { if (fails > 0 && last != "") { d = $1 - last; if (d > max) max = d }; last = $1; fails = 0 }
                       $2 == "fail" { fails++ } END { printf "%.1f", max + 0 }' "$log")
  present="$(app_sql "SELECT seq FROM pgha_test.writer WHERE test_id = '$WRITER_ID' ORDER BY seq" 2>/dev/null || true)"
  WRITER_LOST=$(awk 'NR == FNR { have[$1] = 1; next } $2 == "ok" && !($3 in have) { lost++ } END { print lost + 0 }' \
    <(echo "$present") "$log")
  actual "writer $WRITER_ID: $WRITER_OK acknowledged inserts, $WRITER_FAIL failed attempts, longest write outage ${WRITER_OUTAGE}s, acknowledged rows missing afterwards: $WRITER_LOST"
}
