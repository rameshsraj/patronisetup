#!/usr/bin/env bash
# run-all-tests.sh - runs the Docker HA test suite in order and writes a report:
#   tests/reports/<timestamp>/report.md   (summary + per-test details)
#   tests/reports/<timestamp>/logs/       (full log of every test, writer and integrity logs)
# Requires a deployed Docker environment (bash docker/pgha-docker.sh all).
# Usage: bash tests/run-all-tests.sh [TEST_ID ...]     e.g.  bash tests/run-all-tests.sh T05 T06
set -uo pipefail
export MSYS_NO_PATHCONV=1
HERE="$(cd "$(dirname "$0")" && { pwd -W 2>/dev/null || pwd; })"
export PGHA_REPORT_DIR="$HERE/reports/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$PGHA_REPORT_DIR"

TESTS=(
  deployment/t01-deployment-validation.sh
  deployment/t02-safety-guards.sh
  replication/t03-streaming-replication.sh
  replication/t04-read-write-routing.sh
  failover/t05-automatic-failover.sh
  failback/t06-old-primary-recovery.sh
  failback/t07-controlled-switchover.sh
  etcd/t08-etcd-member-failure.sh
  etcd/t09-etcd-quorum-loss.sh
  haproxy/t10-haproxy-node-failure.sh
  keepalived/t11-keepalived-failover.sh
  network-partition/t12-primary-network-partition.sh
  persistence/t13-service-restarts.sh
  persistence/t14-full-cluster-restart.sh
)

selected=()
for t in "${TESTS[@]}"; do
  id="$(basename "$t" | cut -d- -f1 | tr '[:lower:]' '[:upper:]')"
  if [[ $# -eq 0 || " ${*^^} " == *" $id "* ]]; then selected+=("$t"); fi
done
[[ ${#selected[@]} -gt 0 ]] || { echo "No matching tests: $*"; exit 2; }

started="$(date '+%Y-%m-%d %H:%M:%S')"
for t in "${selected[@]}"; do
  echo "################ $t"
  bash "$HERE/$t" || true
done

# shellcheck source=/dev/null
source "$HERE/lib.sh"
ver() { dexec "$1" bash -c "$2" 2>/dev/null | sed -n 1p; }
report="$PGHA_REPORT_DIR/report.md"
{
  echo "# PostgreSQL HA - Docker test report"
  echo
  echo "Started: $started - finished: $(date '+%Y-%m-%d %H:%M:%S')"
  echo
  echo "## Environment"
  echo
  echo "| Component | Version / setting |"
  echo "|---|---|"
  echo "| OS (containers) | $(ver "$PG_PRIMARY_HOSTNAME" 'source /etc/os-release && echo $PRETTY_NAME') |"
  echo "| PostgreSQL | $(ver "$PG_PRIMARY_HOSTNAME" "$PG_BIN_DIR/postgres --version") |"
  echo "| Patroni | $(ver "$PG_PRIMARY_HOSTNAME" "$PATRONI_INSTALL_DIR/bin/patroni --version") |"
  echo "| etcd | $(ver etcd-node-01 "$ETCD_BIN_DIR/etcd --version") |"
  echo "| HAProxy | $(ver haproxy-node-01 'haproxy -v') |"
  echo "| Keepalived | $(ver haproxy-node-01 'keepalived --version 2>&1') |"
  echo "| Replication | asynchronous (synchronous_mode: $PATRONI_SYNCHRONOUS_MODE), TTL $PATRONI_TTL s, loop_wait $PATRONI_LOOP_WAIT s, retry_timeout $PATRONI_RETRY_TIMEOUT s |"
  echo "| TLS | PostgreSQL SSL: $PG_SSL_ENABLED, etcd mTLS: $ETCD_TLS_ENABLED |"
  echo "| VIP | $VIP (preempt: $KEEPALIVED_PREEMPT) |"
  echo
  echo "## Summary"
  echo
  echo "| Test | Name | Result | Start | End |"
  echo "|---|---|---|---|---|"
  pass=0; fail=0
  for f in "$PGHA_REPORT_DIR"/results/*.summary; do
    IFS='|' read -r id name result s e < "$f"
    echo "| $id | $name | **$result** | $s | $e |"
    if [[ $result == PASS ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); fi
  done
  echo
  echo "**$pass passed, $fail failed**"
  echo
  echo "## Details"
  echo
  cat "$PGHA_REPORT_DIR"/results/*.md
} > "$report"
echo "Report: $report"
grep -E '^\*\*[0-9]+ passed' "$report"
grep -q '^\*\*[0-9]* passed, 0 failed' "$report"
