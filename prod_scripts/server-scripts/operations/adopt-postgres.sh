#!/usr/bin/env bash
# Explicit, phased adoption of an existing standalone database; called by deploy.sh.
# No initdb/basebackup, password rotation, DCS writes or automatic rollback.
# On failure preserve state and keep applications fenced. Never restart the old
# service after Patroni has acquired leadership without a separate recovery decision.
set -Eeuo pipefail
umask 077
export LC_ALL=C
source "$(dirname "$(readlink -f "$0")")/../common/common.sh"
source "$PGHA_ROOT/common/postgres.sh"
pgha_init 'postgres-primary|postgres-secondary' "$@"
[[ ${#PGHA_ARGS[@]} == 4 && ${PGHA_ARGS[0]} == --authorize-adoption ]] || die 'Expected --authorize-adoption PHASE SYSTEM_ID STANDALONE.service' 2
phase=${PGHA_ARGS[1]}; expected=${PGHA_ARGS[2]}; old_unit=${PGHA_ARGS[3]}
[[ "$expected" =~ ^[0-9]+$ && "$old_unit" =~ ^[A-Za-z0-9][A-Za-z0-9_.@-]*\.service$ && "$old_unit" != *patroni* ]] || die 'Invalid adoption identity/service' 2
pg_validate_config
pg_this_node
pg_data_initialized || die 'Existing database required; initialization is forbidden' 3
pg_require_version "$(pg_bin_version)"
[[ "$PG_EDITION" != edb ]] || pg_verify_edb_rpms
pg_prepare_directories
[[ $(pg_local_sysid) == "$expected" ]] || die 'Existing database identity changed; refusing adoption' 3
state="/var/lib/pgha/adoption-$CLUSTER_NAME"
expected_role=f; [[ "$PGHA_ROLE" == postgres-primary ]] || expected_role=t
sql() { PGCONNECT_TIMEOUT=5 PGOPTIONS='-c statement_timeout=10000' pg_sql_local "$1"; }
identity() { stat -c '%d:%i' "$PG_DATA_DIR" "$PG_WAL_DIR" "$PG_DATA_DIR/PG_VERSION"; }
fence_old_service() {
  # A /run mask does not override a custom unit under /etc. This persistent
  # condition fences both custom and vendor units after adoption, across reboots.
  install -d -m 0755 "/etc/systemd/system/$old_unit.d"
  install_content "/etc/systemd/system/$old_unit.d/90-pgha-adopted.conf" 0644 root:root <<EOF
[Unit]
ConditionPathExists=!$state/stopped
EOF
  systemctl disable "$old_unit"
  systemctl daemon-reload
}
unit_owns_database() {
  local pid
  systemctl is-active --quiet "$old_unit" || die 'Declared standalone service is not active' 3
  pid=$(head -n1 "$PG_DATA_DIR/postmaster.pid")
  [[ "$pid" =~ ^[0-9]+$ && $(systemctl show -p MainPID --value "$old_unit") == "$pid" ]] || die 'Standalone unit does not own this postmaster PID' 3
  [[ $(readlink -f "/proc/$pid/exe") == "$(pg_server_binary)" ]] || die 'Running executable differs from configured PostgreSQL binary' 3
  [[ $(sql 'SHOW data_directory') == "$PG_DATA_DIR" && $(sql 'SELECT pg_is_in_recovery()') == "$expected_role" ]] || die 'Running data directory/role changed' 3
}
empty_scope() {
  local ep body key end
  key=$(printf '/service/%s/' "$CLUSTER_NAME" | base64 -w0)
  end=$(printf '/service/%s0' "$CLUSTER_NAME" | base64 -w0)
  for ep in $(pg_etcd_endpoints); do
    body=$(etcd_curl -f -X POST "$ep/v3/kv/range" -d "{\"key\":\"$key\",\"range_end\":\"$end\"}") || continue
    printf '%s' "$body" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "header" in d and not d.get("kvs") and int(d.get("count",0)) == 0' \
      || die 'Patroni scope is not empty or response invalid; never adopt into an existing DCS scope' 3
    return 0
  done
  die 'Cannot prove DCS scope is empty' 3
}
case "$phase" in
  check|prepare)
    unit_owns_database
    ! systemctl is-active --quiet patroni || die 'Patroni already active; refusing standalone adoption' 3
    [[ ! -e "$PATRONI_CONF_DIR/patroni.yml" && ! -e "$state" && ! -L "$state" ]] || die 'Prior adoption/configuration exists; inspect instead of rerunning' 3
    require_etcd_quorum; empty_scope
    [[ $(sql 'SELECT (SELECT count(*) FROM pg_stat_replication) <= 1 AND NOT EXISTS (SELECT FROM pg_stat_subscription WHERE pid IS NOT NULL);') == t ]] || die 'Extra replication/subscription topology requires a separate migration plan' 3
    [[ $(sql "SELECT count(*) <= 1 AND COALESCE(bool_and(slot_type='physical'),true) FROM pg_replication_slots") == t ]] || die 'Multiple or logical replication slots need a separate migration plan' 3
    [[ $(sql 'SHOW synchronous_standby_names') == '' && "$PATRONI_SYNCHRONOUS_MODE" == no ]] || die 'This adoption path supports asynchronous pairs only; synchronous adoption requires a separate plan' 3
    (( PG_VERSION >= 16 )) || die 'Adoption configuration preservation requires PostgreSQL 16+ HBA includes' 3
    [[ $(sql 'SHOW data_checksums') == on || $(sql 'SHOW wal_log_hints') == on ]] || die 'Existing database needs checksums or wal_log_hints for safe rewind readiness' 3
    original_config=$(sql 'SHOW config_file'); original_hba=$(sql 'SHOW hba_file')
    for path in "$original_config" "$original_hba"; do
      [[ "$path" =~ ^/[A-Za-z0-9_./-]+$ && -f "$path" && ! -L "$path" && "$path" != "$PATRONI_CONF_DIR/"* ]] || die 'Unsupported existing configuration path; review manually' 3
    done
    # Passwords are checked, not changed. Actual replication protocol authentication
    # is also tested before either service is stopped, with verify-full when TLS is on.
    [[ $(PGPASSWORD="$PG_SUPERUSER_PASSWORD" PGCONNECT_TIMEOUT=5 "$PG_BIN_DIR/psql" -XAtq -w -h "$ME_IP" -p "$PG_PORT" -U "$PG_OS_USER" -d postgres -c 'SELECT rolsuper FROM pg_roles WHERE rolname=current_user') == t ]] || die 'Existing superuser credential does not authenticate' 3
    if [[ "$PGHA_ROLE" == postgres-secondary ]]; then
      repl_ssl=prefer; [[ "$PG_SSL_ENABLED" != yes ]] || repl_ssl=verify-full
      PGPASSWORD="$PG_REPLICATION_PASSWORD" PGCONNECT_TIMEOUT=5 "$PG_BIN_DIR/psql" -XAtq -w \
        -d "host=$PG_PRIMARY_IP port=$PG_PORT user=$PG_REPLICATION_USER replication=true sslmode=$repl_ssl sslrootcert=$PG_SSL_CA_FILE" \
        -c IDENTIFY_SYSTEM >/dev/null || die 'Existing replication credential/TLS check failed' 3
    fi
    [[ "$phase" != check ]] || { log_ok 'Standalone adoption preflight passed (no database changes)'; exit 0; }
    install -d -m 0700 "$state"
    identity > "$state/inodes"
    printf '%s\n' "$expected" > "$state/system-id"
    systemctl cat "$old_unit" > "$state/standalone-unit.txt"
    sql "SELECT name,setting,sourcefile FROM pg_settings ORDER BY name" > "$state/settings-before.txt"
    sql 'SELECT slot_name FROM pg_replication_slots ORDER BY slot_name' > "$state/physical-slots"
    # Keep relative include/include_dir resolution intact: preserve the old main
    # configuration beside its original, not under a different directory.
    original_copy="$original_config.pgha-before-$expected"
    [[ ! -e "$original_copy" && ! -L "$original_copy" ]] || die 'Original configuration snapshot already exists' 3
    cp -p "$original_config" "$original_copy"
    hba_copy="$original_hba.pgha-before-$expected"
    [[ ! -e "$hba_copy" && ! -L "$hba_copy" ]] || die 'Original HBA snapshot already exists' 3
    cp -p "$original_hba" "$hba_copy"
    cp -p "$original_config" "$state/postgresql.conf"
    cp -p "$original_hba" "$state/pg_hba.conf"
    cp -p "$PG_DATA_DIR/postgresql.auto.conf" "$state/postgresql.auto.conf"
    printf '%s\n' "$original_copy" > "$state/original-include"
    patroni_install
    # No PostgreSQL installation function is called on this path.
    pg_configure "${PGHA_ROLE#postgres-}"
    generated_hba=$(cat "$PATRONI_CONF_DIR/pg_hba.conf")
    { printf "include '%s'\n" "$hba_copy"; printf '\n# Added for Patroni / HA routing\n%s\n' "$generated_hba"; } \
      | install_content "$PATRONI_CONF_DIR/pg_hba.conf" 0600 "$PG_OS_USER:$PG_OS_USER"
    {
      printf "# Preserve existing tuning, extensions, logging, archive and include directives.\ninclude = '%s'\n" "$original_copy"
      if [[ "$PG_SSL_ENABLED" == yes ]]; then
        printf "ssl = on\nssl_cert_file = '%s'\nssl_key_file = '%s'\nssl_ca_file = '%s'\nssl_min_protocol_version = 'TLSv1.2'\n" "$PG_SSL_CERT_FILE" "$PG_SSL_KEY_FILE" "$PG_SSL_CA_FILE"
      fi
    } | install_content "$PATRONI_CONF_DIR/postgresql.base.conf" 0600 "$PG_OS_USER:$PG_OS_USER"
    # Configure only after both databases have been stopped (port validator).
    touch "$state/prepared"
    log_ok 'Patroni installed; existing service/data/configuration preserved; handover not started'
    ;;
  stop)
    [[ -f "$state/prepared" && ! -e "$state/stopped" ]] || die 'Missing preparation or already stopped; inspect migration state' 3
    unit_owns_database
    require_etcd_quorum; empty_scope
    [[ $(identity) == "$(cat "$state/inodes")" ]] || die 'Data/WAL inode changed' 3
    if [[ "$PGHA_ROLE" == postgres-primary ]]; then
      [[ $(sql "SELECT NOT EXISTS (SELECT FROM pg_stat_activity WHERE backend_type='client backend' AND pid<>pg_backend_pid())") == t ]] \
        || die 'Fence/disconnect application clients before adoption; active client sessions remain' 3
    else
      IFS= read -r checkpoint
      [[ "$checkpoint" =~ ^[0-9A-F]+/[0-9A-F]+$ ]] || die 'Primary shutdown checkpoint required for standby stop' 3
      end=$((SECONDS+120))
      until [[ $(sql "SELECT NOT pg_is_wal_replay_paused() AND COALESCE(pg_last_wal_replay_lsn() >= '$checkpoint'::pg_lsn, false)") == t ]]; do
        (( SECONDS < end )) || die 'Standby did not replay primary shutdown checkpoint; keep both fenced' 3
      done
    fi
    systemctl stop "$old_unit"
    ! runuser -u "$PG_OS_USER" -- "$PG_BIN_DIR/pg_ctl" status -D "$PG_DATA_DIR" >/dev/null 2>&1 || die 'PostgreSQL still running after service stop' 3
    touch "$state/stopped"
    fence_old_service
    log_ok 'Standalone service stopped and disabled; no data was initialized or cloned'
    ;;
  start|confirm-start)
    [[ -f "$state/stopped" && ! -e "$state/started" ]] || die 'Expected stopped prepared node; manual inspection required' 3
    [[ $(identity) == "$(cat "$state/inodes")" ]] || die 'Data/WAL inode changed' 3
    ! systemctl is-active --quiet "$old_unit" || die 'Standalone service is still active' 3
    require_etcd_quorum
    if [[ "$phase" == start ]]; then
      if [[ "$PGHA_ROLE" == postgres-primary ]]; then empty_scope
      else
        [[ $(dcs_initialize_key) == "$expected" && $(dcs_leader_key) == "$PG_PRIMARY_HOSTNAME" && $(patroni_status_code "$PG_PRIMARY_IP" primary) == 200 ]] || die 'Expected adopted primary does not own the DCS' 3
      fi
      PGHA_ADOPTION_GUARD=yes
      PGHA_ADOPTION_SLOTS=''
      [[ "$PGHA_ROLE" != postgres-primary ]] || PGHA_ADOPTION_SLOTS=$(cat "$state/physical-slots")
      patroni_configure "$ME_NAME" "$ME_IP" "${PGHA_ROLE#postgres-}"
      systemctl enable --now patroni
    else
      systemctl is-active --quiet patroni || die 'confirm-start requires the already-started Patroni; no service is started by this phase' 3
    fi
    end=$((SECONDS+180))
    # REST can advertise promotion before SQL exits recovery. Require both views,
    # matching DCS identity and designated leadership within one bounded deadline.
    until [[ $(patroni_status_code "$ME_IP" "$([[ $expected_role == f ]] && echo primary || echo replica)") == 200 \
      && $(sql 'SELECT pg_is_in_recovery()' 2>/dev/null || true) == "$expected_role" \
      && $(dcs_initialize_key) == "$expected" && $(dcs_leader_key) == "$PG_PRIMARY_HOSTNAME" ]]; do
      (( SECONDS < end )) || die 'Patroni adoption did not finish; preserve state, do not restart standalone services' 1
      systemctl is-active --quiet patroni || die 'Patroni failed; inspect journal, no automatic rollback' 1
    done
    [[ $(dcs_initialize_key) == "$expected" && $(sql 'SELECT pg_is_in_recovery()') == "$expected_role" && $(identity) == "$(cat "$state/inodes")" ]] || die 'Post-adoption identity/role mismatch' 3
    touch "$state/started"
    log_ok 'Existing database is now managed by Patroni with original identity and storage'
    ;;
  finish)
    [[ -f "$state/started" && $(dcs_initialize_key) == "$expected" && $(identity) == "$(cat "$state/inodes")" ]] || die 'Adoption state mismatch' 3
    fence_old_service
    pg_validate_member
    # Enable automatic failover only after BOTH members have been verified by controller.
    sed -i 's/^  nofailover: true$/  nofailover: false/' "$PATRONI_CONF_DIR/patroni.yml"
    systemctl reload patroni
    touch "$state/complete"
    log_ok 'Adoption complete; failover participation enabled, automatic clone remains prohibited'
    ;;
  *) die 'Unknown adoption phase' 2 ;;
esac