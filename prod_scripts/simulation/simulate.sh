#!/usr/bin/env bash
# simulate.sh - local Docker simulation of a real deployment with prod_scripts.
# Seven empty Rocky Linux 9 containers (systemd + sshd, login user 'pgadmin' with passwordless
# sudo) act as the cluster servers; a separate 'admin' container acts as the administration
# server. The admin container runs configure.sh and deploy.sh exactly as in production:
# the cluster servers are reached over SSH only, each server runs only its own scripts.
#
# Tests (results: prod_scripts/simulation/results/<timestamp>/report.md + logs):
#   S01 configure.sh (non-interactive): pgha.conf created with mode 600, passwords generated
#   S02 software source validation (source-validation-test.sh): missing, empty, incomplete,
#       wrong-version and damaged software paths are rejected by configure.sh, valid ones are
#       accepted, and deploy.sh stops before any SSH connection when a path disappeared later
#   S03 SSH guard: wrong SSH password -> deploy.sh stops (exit 4, "set up SSH and re-run"),
#       nothing is copied or installed on any server
#   S04 SSH set-up: correct password -> deploy.sh --validate-only installs the SSH key,
#       passes all pre-flight checks and removes the password from pgha.conf
#   S05 deploy.sh --yes: full automatic deployment over SSH (etcd x3, PostgreSQL primary +
#       secondary, HAProxy x2, Keepalived master/backup) and end-to-end verification
#   S06 independent checks: Patroni roles, etcd health, VIP holder, SQL + TLS through the VIP,
#       replication, software sources (local copy vs. internet download), role separation
#   S07 deploy.sh re-run: idempotent, same database system identifier, data preserved
#   S08 automatic failover: primary stopped -> writes continue through the VIP, old primary rejoins
#   S09 no secrets in any captured log
#
# Usage (Linux shell or Git Bash on Windows):
#   bash simulate.sh all               recreate the simulation containers, then run all tests
#   bash simulate.sh up                build images and start empty servers
#   bash simulate.sh test              run all tests (needs freshly started servers)
#   bash simulate.sh status            cluster status from inside the simulation
#   bash simulate.sh destroy --confirm remove the simulation containers and volumes
set -Eeuo pipefail
export MSYS_NO_PATHCONV=1

HERE_POSIX="$(cd "$(dirname "$0")" && pwd)"
HERE="$(cd "$HERE_POSIX" && { pwd -W 2>/dev/null || pwd; })"
ROOT_POSIX="$(cd "$HERE_POSIX/../.." && pwd)"
REMOTE_ROOT="/root/patronisetup"   # repository copy on the administration server (never /root itself: it is replaced)
PS="$REMOTE_ROOT/prod_scripts"
SIM_USER="pgadmin"
ETCD_VERSION="3.6.16"
PATRONI_VERSION="4.1.5"
VIP="172.30.80.100"
NODES=(etcd-node-01 etcd-node-02 etcd-node-03 pg-node-01 pg-node-02 haproxy-node-01 haproxy-node-02)
declare -A IP_OF=(
  [etcd-node-01]=172.30.80.11 [etcd-node-02]=172.30.80.12 [etcd-node-03]=172.30.80.13
  [pg-node-01]=172.30.80.21 [pg-node-02]=172.30.80.22
  [haproxy-node-01]=172.30.80.31 [haproxy-node-02]=172.30.80.32)
declare -A ROLE_OF=(
  [etcd-node-01]="etcd member" [etcd-node-02]="etcd member" [etcd-node-03]="etcd member"
  [pg-node-01]="PostgreSQL + Patroni (primary)" [pg-node-02]="PostgreSQL + Patroni (secondary)"
  [haproxy-node-01]="HAProxy + Keepalived MASTER" [haproxy-node-02]="HAProxy + Keepalived BACKUP")

log() { printf '%s [sim] %s\n' "$(date '+%H:%M:%S')" "$*"; }
die() { log "ERROR: $1"; exit "${2:-1}"; }
dc() { docker compose -f "$HERE/docker-compose.yml" "$@"; }
dx() { local n="$1"; shift; docker exec "pghasim-$n" "$@"; }
admin() { docker exec -i pghasim-admin bash -c "$1"; }   # stdin is forwarded
capture() { local out="$1"; shift; "$@" 2>&1 | tee "$out"; return "${PIPESTATUS[0]}"; }
wait_for() {   # TIMEOUT_SECONDS COMMAND... (wall-clock timeout)
  local end=$((SECONDS + $1))
  shift
  until "$@" >/dev/null 2>&1; do
    (( SECONDS < end )) || return 1
    sleep 2
  done
}

check_line_endings() {
  local f bad=""
  while IFS= read -r f; do
    [[ "$(tr -dc '\r' < "$ROOT_POSIX/$f" | wc -c)" -eq 0 ]] || bad+="  $f"$'\n'
  done < <(cd "$ROOT_POSIX" && find prod_scripts -type f \( -name '*.sh' -o -name '*.env' -o -name '*.example' \
             -o -name '*.yml' -o -name '*Dockerfile' \) ! -path '*/results/*')
  [[ -z "$bad" ]] || die "Files with Windows (CRLF) line endings - convert to LF first:
$bad" 2
}

cmd_up() {
  check_line_endings
  dc build
  dc up -d
  local n state
  for n in "${NODES[@]}"; do
    state="$(docker exec "pghasim-$n" timeout 120 systemctl is-system-running --wait 2>/dev/null || true)"
    [[ "$state" == running || "$state" == degraded ]] || die "systemd in pghasim-$n is not ready (state: $state)"
    wait_for 60 docker exec "pghasim-$n" systemctl is-active --quiet sshd || die "sshd is not running in pghasim-$n"
    log "pghasim-$n: systemd $state, sshd active"
  done
}

cmd_status() {
  dx pg-node-01 bash /opt/pgha/operations/cluster-status.sh || true
  dx haproxy-node-01 bash /opt/pgha/operations/check-vip.sh || true
}

# ---------------------------------------------------------------- test helpers
RESULTS=()
record() {   # ID NAME PASS|FAIL SECONDS DETAIL
  RESULTS+=("$1|$2|$3|$4|$5")
  log "$1 $2: $3 ($4s) - $5"
}

# Patroni's REST API listens on the server's own IP (restapi.listen), not on 127.0.0.1
rest_code() { dx "$1" curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://${IP_OF[$1]}:8008/$2" 2>/dev/null || true; }
is_primary() { [[ "$(rest_code "$1" primary)" == 200 ]]; }
is_replica() { [[ "$(rest_code "$1" replica)" == 200 ]]; }
sysid() {
  dx pg-node-01 bash -c "curl -s --max-time 3 http://${IP_OF[pg-node-01]}:8008/patroni |
    python3 -c 'import json,sys; print(json.load(sys.stdin)[\"database_system_identifier\"])'" 2>/dev/null || true
}
# the read port reaches pg-node-01 (the only replica after the failover) and it has both rows
old_primary_has_rows() { [[ "$(vip_sql pg-node-02 5001 "SELECT count(*) || '@' || host(inet_server_addr()) FROM sim_marker")" == "2@172.30.80.21" ]]; }

# vip_sql NODE PORT SQL : psql through the VIP from a PostgreSQL server; password on stdin.
# Like any HA client it uses a connect timeout and a statement deadline: a connection opened
# while HAProxy is still switching servers can otherwise hang (observed with HAProxy 2.8).
vip_sql() {
  docker exec -i "pghasim-$1" bash -c "IFS= read -r PGPASSWORD; export PGPASSWORD PGCONNECT_TIMEOUT=5
    timeout 20 /usr/pgsql-17/bin/psql -X -A -t -v ON_ERROR_STOP=1 -h $VIP -p $2 -U postgres -d postgres -c \"$3\"" <<< "$PG_PW"
}

conf_value() { admin "source $PS/pgha.conf && printf '%s' \"\$$1\""; }

stage_admin() {
  log "Copying prod_scripts/ to the administration server ($REMOTE_ROOT/prod_scripts)"
  (cd "$ROOT_POSIX" && tar -cf - --exclude='prod_scripts/simulation/results' --exclude='prod_scripts/simulation/last-run.log' \
      --exclude='prod_scripts/logs' --exclude='prod_scripts/generated' --exclude='prod_scripts/pgha.conf' \
      --exclude='prod_scripts/server-scripts/configuration/generated' --exclude='prod_scripts/server-scripts/configuration/*.env' \
      prod_scripts) \
    | admin "rm -rf $REMOTE_ROOT && mkdir -p $REMOTE_ROOT && tar -C $REMOTE_ROOT --no-same-owner -xf -"
}

# The operator's LOCAL software on the administration server: etcd release archive (+SHA256SUMS)
# and Patroni wheels. PostgreSQL, HAProxy and Keepalived are left to the internet download path.
prepare_media() {
  log "Preparing local software on the administration server (etcd archive, Patroni wheels)"
  admin "set -e
    mkdir -p /root/media/etcd /root/media/patroni-wheels
    cd /root/media/etcd
    url=https://github.com/etcd-io/etcd/releases/download/v$ETCD_VERSION
    [ -s $ETCD_FILE ] || curl -fsSL --retry 3 -o $ETCD_FILE \$url/$ETCD_FILE
    [ -s SHA256SUMS ] || curl -fsSL --retry 3 -o SHA256SUMS \$url/SHA256SUMS
    grep ' $ETCD_FILE\$' SHA256SUMS | sha256sum -c -
    if ! ls /root/media/patroni-wheels/patroni-$PATRONI_VERSION-*.whl >/dev/null 2>&1; then
      # the OS pip cannot build source-only packages (python-etcd, ydiff) without 'wheel'
      python3 -m venv /root/wheel-builder
      /root/wheel-builder/bin/pip install -q --disable-pip-version-check --upgrade pip wheel setuptools
      /root/wheel-builder/bin/pip wheel -q --disable-pip-version-check --wheel-dir /root/media/patroni-wheels 'patroni[etcd3,psycopg3]==$PATRONI_VERSION'
    fi
    ls -1 /root/media/etcd /root/media/patroni-wheels"
}

set_ssh_password() {   # PASSWORD
  local n
  for n in "${NODES[@]}"; do printf '%s:%s\n' "$SIM_USER" "$1" | docker exec -i "pghasim-$n" chpasswd; done
}

nodes_with() {   # PATH -> prints nodes on which PATH exists
  local n
  for n in "${NODES[@]}"; do dx "$n" test -e "$1" && printf '%s ' "$n"; done
  return 0
}

# ---------------------------------------------------------------- tests
cmd_test() {
  local t rc out ok detail n
  docker exec pghasim-admin true 2>/dev/null || die "Simulation is not running - use: bash simulate.sh all"
  [[ -z "$(nodes_with /opt/pgha)" ]] || die "The simulation servers were already deployed - use: bash simulate.sh all (recreates them)"
  RES_POSIX="$HERE_POSIX/results/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$RES_POSIX"
  START_TIME="$(date '+%Y-%m-%d %H:%M:%S')"
  local total_start=$SECONDS

  case "$(docker exec pghasim-admin uname -m)" in
    aarch64) ETCD_FILE="etcd-v$ETCD_VERSION-linux-arm64.tar.gz" ;;
    *) ETCD_FILE="etcd-v$ETCD_VERSION-linux-amd64.tar.gz" ;;
  esac
  stage_admin
  prepare_media 2>&1 | tee "$RES_POSIX/media.out"
  SIM_PW="$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | cut -c1-20)"
  WRONG_PW="wrong-$(openssl rand -hex 6)"
  set_ssh_password "$SIM_PW"
  log "SSH user '$SIM_USER' got a random password on all seven servers (no SSH keys installed)"

  # S01 ------------------------------------------------------------------------
  t=$SECONDS; rc=0
  capture "$RES_POSIX/S01-configure.out" admin "PGHA_SSH_PASSWORD=\$(cat) bash $PS/configure.sh --non-interactive \
      --env-file $PS/simulation/sim-answers.env ETCD_SOURCE=/root/media/etcd/$ETCD_FILE" <<< "$WRONG_PW" || rc=$?
  admin "bash $PS/configure.sh --show" > "$RES_POSIX/S01-pgha.conf-masked.txt" 2>&1 || true
  out="$(admin "stat -c %a $PS/pgha.conf; source $PS/pgha.conf; for v in PG_SUPERUSER_PASSWORD PG_REPLICATION_PASSWORD \
      PATRONI_RESTAPI_PASSWORD KEEPALIVED_AUTH_PASS ETCD_CLUSTER_TOKEN SSH_PASSWORD; do [ -n \"\${!v}\" ] || echo missing:\$v; done" 2>&1 || true)"
  if [[ $rc == 0 && "$out" == 600 ]]; then
    record S01 "configure.sh creates pgha.conf" PASS $((SECONDS - t)) "mode 600, all passwords/tokens generated, values validated"
  else
    record S01 "configure.sh creates pgha.conf" FAIL $((SECONDS - t)) "exit $rc, checks: ${out//$'\n'/ }"
  fi
  PG_PW="$(conf_value PG_SUPERUSER_PASSWORD)"
  local pw_hash_before
  pw_hash_before="$(printf '%s' "$PG_PW" | sha256sum)"

  # S02 ------------------------------------------------------------------------
  t=$SECONDS; rc=0
  capture "$RES_POSIX/S02-source-validation.out" admin "bash $PS/simulation/source-validation-test.sh $ETCD_VERSION $PATRONI_VERSION" || rc=$?
  out="$(grep -o 'SOURCE-VALIDATION: .*' "$RES_POSIX/S02-source-validation.out" || true)"
  if [[ $rc == 0 && -n "$out" && -z "$(nodes_with /opt/pgha)" ]]; then
    record S02 "Software source path validation" PASS $((SECONDS - t)) "${out#SOURCE-VALIDATION: }: missing/empty/incomplete/wrong-version/damaged paths rejected (exit 2, no config written), valid paths accepted, deploy.sh re-check stops before SSH"
  else
    record S02 "Software source path validation" FAIL $((SECONDS - t)) "exit $rc, ${out:-no summary} (see S02-source-validation.out)"
  fi

  # S03 ------------------------------------------------------------------------
  t=$SECONDS; rc=0
  capture "$RES_POSIX/S03-deploy-wrong-ssh-password.out" admin "cd $PS && bash deploy.sh --yes" || rc=$?
  out="$(nodes_with /opt/pgha)"
  if [[ $rc == 4 ]] && grep -q "SSH access is not set up" "$RES_POSIX/S03-deploy-wrong-ssh-password.out" && [[ -z "$out" ]]; then
    record S03 "Wrong SSH password stops deploy.sh" PASS $((SECONDS - t)) "exit 4 'set up SSH and re-run'; nothing copied to any server"
  else
    record S03 "Wrong SSH password stops deploy.sh" FAIL $((SECONDS - t)) "exit $rc, servers touched: ${out:-none}"
  fi

  # S04 ------------------------------------------------------------------------
  t=$SECONDS; rc=0
  capture "$RES_POSIX/S04-configure-correct-password.out" admin "PGHA_SSH_PASSWORD=\$(cat) bash $PS/configure.sh --non-interactive" <<< "$SIM_PW" || rc=$?
  [[ $rc == 0 ]] && { capture "$RES_POSIX/S04-deploy-validate-only.out" admin "cd $PS && bash deploy.sh --validate-only" || rc=$?; }
  detail=""
  admin "grep -qx \"SSH_PASSWORD=''\" $PS/pgha.conf" || detail+=" password-not-cleared"
  [[ "$(printf '%s' "$(conf_value PG_SUPERUSER_PASSWORD)" | sha256sum)" == "$pw_hash_before" ]] || detail+=" db-password-changed"
  for n in "${NODES[@]}"; do dx "$n" test -s "/home/$SIM_USER/.ssh/authorized_keys" || detail+=" no-key:$n"; done
  out="$(nodes_with /opt/pgha/configuration)"
  [[ -z "$out" ]] || detail+=" files-copied:$out"
  if [[ $rc == 0 && -z "$detail" ]]; then
    record S04 "SSH key set-up + pre-flight (--validate-only)" PASS $((SECONDS - t)) "key installed on 7 servers via password, sudo access, pre-flight OK, SSH_PASSWORD removed"
  else
    record S04 "SSH key set-up + pre-flight (--validate-only)" FAIL $((SECONDS - t)) "exit $rc;$detail"
  fi

  # S05 ------------------------------------------------------------------------
  t=$SECONDS; rc=0
  capture "$RES_POSIX/S05-deploy.out" admin "cd $PS && bash deploy.sh --yes" || rc=$?
  if [[ $rc == 0 ]] && grep -q "deploy.sh finished successfully" "$RES_POSIX/S05-deploy.out"; then
    record S05 "Automatic deployment of all servers over SSH" PASS $((SECONDS - t)) \
      "$(grep -c '\[STEP \] ---- Step ' "$RES_POSIX/S05-deploy.out") steps run on 7 servers, verification passed"
  else
    record S05 "Automatic deployment of all servers over SSH" FAIL $((SECONDS - t)) "exit $rc (see S05-deploy.out)"
  fi

  # S06 ------------------------------------------------------------------------
  t=$SECONDS; detail=""
  out="$(dx pg-node-01 /opt/patroni/bin/patronictl -c /etc/patroni/patroni.yml list 2>&1 || true)"
  printf '%s\n' "$out" > "$RES_POSIX/S06-patronictl-list.txt"
  grep -Eq 'pg-node-01 .*Leader .*running' <<< "$out" || detail+=" pg-node-01-not-leader"
  grep -Eq 'pg-node-02 .*Replica .*streaming' <<< "$out" || detail+=" pg-node-02-not-streaming"
  out="$(dx etcd-node-01 /usr/local/bin/etcdctl --endpoints=https://172.30.80.11:2379,https://172.30.80.12:2379,https://172.30.80.13:2379 \
        --cacert=/etc/pgha/tls/ca.crt --cert=/etc/pgha/tls/etcd.crt --key=/etc/pgha/tls/etcd.key endpoint health 2>&1 || true)"
  printf '%s\n' "$out" > "$RES_POSIX/S06-etcd-health.txt"
  [[ "$(grep -c 'is healthy' <<< "$out")" == 3 ]] || detail+=" etcd-not-3-healthy"
  dx haproxy-node-01 ip -o -4 addr show dev eth0 | grep -q " $VIP/" || detail+=" vip-not-on-haproxy-node-01"
  ! dx haproxy-node-02 ip -o -4 addr show dev eth0 | grep -q " $VIP/" || detail+=" vip-also-on-haproxy-node-02"
  {
    vip_sql pg-node-02 5000 "CREATE TABLE IF NOT EXISTS sim_marker(id int PRIMARY KEY, note text); INSERT INTO sim_marker VALUES (1, 'written through the VIP') ON CONFLICT DO NOTHING; SELECT 'write: ' || inet_server_addr() || ' ssl=' || ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()"
  } > "$RES_POSIX/S06-sql-via-vip.txt" 2>&1 || detail+=" vip-write-failed"
  if wait_for 30 vip_sql pg-node-01 5001 "SELECT 1 FROM sim_marker WHERE id = 1"; then
    vip_sql pg-node-01 5001 "SELECT 'read: ' || inet_server_addr() || ' in_recovery=' || pg_is_in_recovery() || ' rows=' || (SELECT count(*) FROM sim_marker)" >> "$RES_POSIX/S06-sql-via-vip.txt" 2>&1 || true
  else
    detail+=" replica-read-failed"
  fi
  grep -q 'ssl=t' "$RES_POSIX/S06-sql-via-vip.txt" || detail+=" no-tls"
  grep -q 'in_recovery=true' "$RES_POSIX/S06-sql-via-vip.txt" || detail+=" read-port-not-replica"
  {
    for n in etcd-node-01 etcd-node-02 etcd-node-03; do
      echo "$n: $(dx "$n" grep -ho 'Installing etcd from local archive [^ ]*' "/var/log/pgha/setup-$n.log" | head -n 1)"
    done
    for n in pg-node-01 pg-node-02; do
      r=postgres-primary; [[ $n == pg-node-02 ]] && r=postgres-secondary
      echo "$n: $(dx "$n" grep -ho 'Installing Patroni offline from [^ ]*' "/var/log/pgha/setup-$r.log" | head -n 1)"
      echo "$n: $(dx "$n" grep -ho 'Installation method: [a-z]*' "/var/log/pgha/setup-$r.log" | head -n 1) (PGDG download)"
    done
    for n in haproxy-node-01 haproxy-node-02; do
      echo "$n: $(dx "$n" dnf -q list --installed haproxy keepalived socat 2>/dev/null | awk 'NF == 3 {printf "%s %s (repository %s)  ", $1, $2, $3}')"
    done
  } > "$RES_POSIX/S06-software-sources.txt" 2>&1 || true
  [[ "$(grep -c 'Installing etcd from local archive' "$RES_POSIX/S06-software-sources.txt")" == 3 ]] || detail+=" etcd-not-from-local"
  [[ "$(grep -c 'Installing Patroni offline' "$RES_POSIX/S06-software-sources.txt")" == 2 ]] || detail+=" patroni-not-from-local"
  [[ "$(grep -c 'Installation method: repository' "$RES_POSIX/S06-software-sources.txt")" == 2 ]] || detail+=" pg-not-downloaded"
  # role separation: each server received only its own role scripts and configuration
  {
    for n in "${NODES[@]}"; do echo "$n: $(dx "$n" bash -c 'cd /opt/pgha && ls -d */ configuration/*.env | tr "\n" " "')"; done
  } > "$RES_POSIX/S06-role-separation.txt" 2>&1
  [[ -z "$(nodes_with /opt/pgha/postgres-primary | sed 's/pg-node-01 //')" ]] || detail+=" primary-scripts-elsewhere"
  [[ -z "$(nodes_with /opt/pgha/configuration/keepalived-master.env | sed 's/haproxy-node-01 //')" ]] || detail+=" keepalived-config-elsewhere"
  if [[ -z "$detail" ]]; then
    record S06 "Independent cluster checks" PASS $((SECONDS - t)) "leader+streaming replica, etcd 3/3, VIP on MASTER, SQL+TLS via VIP, local vs downloaded sources as configured, role separation"
  else
    record S06 "Independent cluster checks" FAIL $((SECONDS - t)) "$detail"
  fi

  # S07 ------------------------------------------------------------------------
  t=$SECONDS; rc=0
  local sysid_before sysid_after
  sysid_before="$(sysid)"
  capture "$RES_POSIX/S07-deploy-rerun.out" admin "cd $PS && bash deploy.sh --yes" || rc=$?
  sysid_after="$(sysid)"
  out="$(vip_sql pg-node-02 5000 "SELECT count(*) FROM sim_marker" 2>&1 || true)"
  if [[ $rc == 0 && -n "$sysid_before" && "$sysid_before" == "$sysid_after" && "$out" == 1 ]]; then
    record S07 "deploy.sh re-run is idempotent" PASS $((SECONDS - t)) "exit 0 with key-only SSH, system id $sysid_after unchanged, data preserved"
  else
    record S07 "deploy.sh re-run is idempotent" FAIL $((SECONDS - t)) "exit $rc, sysid $sysid_before -> $sysid_after, rows '$out'"
  fi

  # S08 ------------------------------------------------------------------------
  t=$SECONDS; detail=""
  local failover_s rejoin_s
  {
    echo "Before:"; dx pg-node-01 /opt/patroni/bin/patronictl -c /etc/patroni/patroni.yml list
    echo "Stopping Patroni (and PostgreSQL) on the primary pg-node-01"
  } > "$RES_POSIX/S08-failover.txt" 2>&1 || true
  dx pg-node-01 systemctl stop patroni
  if wait_for 120 vip_sql pg-node-02 5000 "INSERT INTO sim_marker VALUES (2, 'written after failover') ON CONFLICT DO NOTHING"; then
    failover_s=$((SECONDS - t))
    is_primary pg-node-02 || detail+=" pg-node-02-not-primary"
  else
    detail+=" no-write-through-vip-after-failover"; failover_s="-"
  fi
  dx pg-node-01 systemctl start patroni
  local r0=$SECONDS
  if wait_for 180 is_replica pg-node-01; then rejoin_s=$((SECONDS - r0)); else detail+=" old-primary-did-not-rejoin"; rejoin_s="-"; fi
  wait_for 60 old_primary_has_rows || detail+=" rows-not-replicated-to-old-primary"
  {
    echo "Write through the VIP succeeded ${failover_s}s after the primary was stopped"
    echo "Old primary rejoined as replica after ${rejoin_s}s"
    echo "After:"; dx pg-node-01 /opt/patroni/bin/patronictl -c /etc/patroni/patroni.yml list
  } >> "$RES_POSIX/S08-failover.txt" 2>&1 || true
  if [[ -z "$detail" ]]; then
    record S08 "Automatic failover + old primary rejoins" PASS $((SECONDS - t)) "writes via VIP after ${failover_s}s, pg-node-01 back as streaming replica after ${rejoin_s}s"
  else
    record S08 "Automatic failover + old primary rejoins" FAIL $((SECONDS - t)) "$detail"
  fi

  # logs -----------------------------------------------------------------------
  log "Collecting logs"
  mkdir -p "$RES_POSIX/admin-logs" "$RES_POSIX/server-logs"
  admin "cd $PS/logs && tar -cf - ." | tar -C "$RES_POSIX/admin-logs" -xf - || true
  for n in "${NODES[@]}"; do
    mkdir -p "$RES_POSIX/server-logs/$n"
    dx "$n" bash -c 'cd /var/log/pgha 2>/dev/null && tar -cf - .' | tar -C "$RES_POSIX/server-logs/$n" -xf - || true
  done

  # S09 ------------------------------------------------------------------------
  t=$SECONDS; out=""
  local secret
  for secret in "$SIM_PW" "$PG_PW" "$(conf_value PG_REPLICATION_PASSWORD)" "$(conf_value PATRONI_RESTAPI_PASSWORD)"; do
    [[ -n "$secret" ]] && grep -rlF -- "$secret" "$RES_POSIX" >/dev/null 2>&1 && out+=" $(grep -rlF -- "$secret" "$RES_POSIX" | head -n 3 | tr '\n' ' ')"
  done
  if [[ -z "$out" ]]; then
    record S09 "No passwords in captured logs" PASS $((SECONDS - t)) "SSH, superuser, replication and REST API passwords absent from all results/logs"
  else
    record S09 "No passwords in captured logs" FAIL $((SECONDS - t)) "found in:$out"
  fi

  write_report $((SECONDS - total_start))
}

write_report() {   # TOTAL_SECONDS
  local r id name res secs detail pass=0 fail=0 n
  for r in "${RESULTS[@]}"; do [[ "$(cut -d'|' -f3 <<< "$r")" == PASS ]] && pass=$((pass + 1)) || fail=$((fail + 1)); done
  {
    echo "# prod_scripts - local simulation report"
    echo
    echo "| Item | Value |"
    echo "|---|---|"
    echo "| Started | $START_TIME |"
    echo "| Duration | $(( $1 / 60 )) min $(( $1 % 60 )) s |"
    echo "| Result | **$pass passed, $fail failed** |"
    echo "| Docker | $(docker version --format '{{.Server.Version}}' 2>/dev/null) ($(docker info --format '{{.OperatingSystem}}' 2>/dev/null)) |"
    echo "| Servers OS | $(dx pg-node-01 bash -c '. /etc/os-release; echo $PRETTY_NAME') (systemd + sshd containers) |"
    echo "| PostgreSQL | $(dx pg-node-01 /usr/pgsql-17/bin/postgres --version 2>/dev/null) |"
    echo "| Patroni | $(dx pg-node-01 /opt/patroni/bin/patroni --version 2>/dev/null) |"
    echo "| etcd | $(dx etcd-node-01 /usr/local/bin/etcd --version 2>/dev/null | head -n 1) |"
    echo "| HAProxy | $(dx haproxy-node-01 haproxy -v 2>/dev/null | head -n 1) |"
    echo "| Keepalived | $(dx haproxy-node-01 keepalived --version 2>&1 | head -n 1) |"
    echo "| SSH | user \`$SIM_USER\` (passwordless sudo, no root SSH), random password set at start, key installed by deploy.sh |"
    echo "| TLS | PostgreSQL SSL + etcd mTLS, internal CA created by deploy.sh |"
    echo
    echo "## Servers"
    echo
    echo "| Server | IP | Role |"
    echo "|---|---|---|"
    echo "| admin | 172.30.80.5 | administration server: configure.sh + deploy.sh |"
    for n in "${NODES[@]}"; do echo "| $n | ${IP_OF[$n]} | ${ROLE_OF[$n]} |"; done
    echo "| VIP | $VIP | Keepalived virtual IP (write port 5000, read port 5001) |"
    echo
    echo "## Results"
    echo
    echo "| Test | Description | Result | Duration | Details |"
    echo "|---|---|---|---|---|"
    for r in "${RESULTS[@]}"; do
      IFS='|' read -r id name res secs detail <<< "$r"
      echo "| $id | $name | **$res** | ${secs}s | $detail |"
    done
    echo
    echo "## Software source validation (S02)"
    echo
    echo '```'
    sed -n '/^Result | Expect/,$p' "$RES_POSIX/S02-source-validation.out" 2>/dev/null
    echo '```'
    echo
    echo "## Deployment steps (S05, from deploy.sh summary)"
    echo
    echo '```'
    n="$(find "$RES_POSIX/admin-logs" -name summary.txt 2>/dev/null | sort | xargs -r grep -l 'setup-postgres-primary' | head -n 1)"
    [[ -n "$n" ]] && cat "$n"
    echo '```'
    echo
    echo "## Software sources used"
    echo
    echo '```'
    cat "$RES_POSIX/S06-software-sources.txt" 2>/dev/null
    echo '```'
    echo
    echo "## Files"
    echo
    echo "- \`S0x-*.out\` console output of each test, \`S06-*.txt\` / \`S08-failover.txt\` evidence"
    echo "- \`admin-logs/deploy-*/\` deploy.sh logs (deploy.log, steps/, summary.txt) of every deploy.sh run"
    echo "- \`server-logs/<server>/\` /var/log/pgha of every server (production script logs)"
  } > "$RES_POSIX/report.md"
  log "Report: $RES_POSIX/report.md ($pass passed, $fail failed)"
  [[ $fail == 0 ]]
}

case "${1:-}" in
  up) cmd_up ;;
  test) cmd_test ;;
  all)
    log "Recreating the simulation containers (project pghasim only)"
    dc down -v --remove-orphans
    cmd_up
    cmd_test ;;
  status) cmd_status ;;
  destroy)
    [[ "${2:-}" == --confirm ]] || die "destroy removes the simulation containers and volumes - add --confirm" 3
    dc down -v --remove-orphans ;;
  *) sed -n '2,/^set /{/^#/s/^# \{0,1\}//p}' "$0"; exit 2 ;;
esac
