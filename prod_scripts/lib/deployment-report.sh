#!/usr/bin/env bash
# Controller reporting, sourced by deploy.sh. Never dump a sourced configuration:
# only explicitly allowlisted non-secret values and bounded runtime observations.
report_cell() {
  local value="${1:-not supplied}"
  value="${value//|/\\|}"; value="${value//$'\n'/ }"; value="${value//$'\r'/ }"
  printf '%s' "$value"
}

write_initial_report() {
  local key node
  {
    echo '# Initial deployment configuration (non-secret snapshot)'
    printf '\nRecorded UTC: %s\n' "$(date -u +%FT%TZ)"
    echo; echo 'These are requested values, not proof of installation or connectivity.'
    echo 'Credentials, tokens, private-key paths, media URLs and raw configuration are excluded.'
    echo; echo '| Setting | Requested value |'; echo '|---|---|'
    for key in CLUSTER_NAME PG_VERSION PATRONI_VERSION ETCD_VERSION PG_INSTALLED_BOTH \
        PG_REPLICATION_CONFIGURED BINARIES_AVAILABLE YUM_ONLY PG_BIN_DIR PG_DATA_DIR PG_WAL_DIR \
        PG_PORT PG_OS_USER PATRONI_REST_PORT ETCD_CLIENT_PORT ETCD_PEER_PORT \
        VIP VIP_PREFIX VIP_INTERFACE HAPROXY_WRITE_PORT HAPROXY_READ_PORT \
        PG_SSL_ENABLED ETCD_TLS_ENABLED PATRONI_SYNCHRONOUS_MODE SSH_PORT; do
      printf '| %s | %s |\n' "$key" "$(report_cell "${!key:-not supplied}")"
    done
    echo; echo '| Logical node | Address | Requested roles |'; echo '|---|---|---|'
    for node in "${NODES[@]}"; do
      printf '| %s | %s | %s |\n' "$node" "$(report_cell "${IP_OF[$node]:-unknown}")" "$(report_cell "${ROLES_OF[$node]}")"
    done
    echo; echo 'Failover/failback and fault-injection tests: NOT AUTHORIZED by this deployment workflow.'
  } > "$RUN_DIR/initial-configuration.md"
}

write_final_report() { # EXIT_CODE: always generate, including partial/failed runs
  local rc="$1" node file
  {
    echo '# Deployment final summary: connectivity and data flow'
    printf '\nRecorded UTC: %s\n' "$(date -u +%FT%TZ)"
    if [[ "$rc" != 0 ]]; then
      printf '\n**FAILED / INCOMPLETE** — exit %s, phase %s. Do not treat unobserved connections as working.\n' "$rc" "$(report_cell "$PHASE")"
    elif [[ "${REPORT_OBSERVATION_ONLY:-no}" == yes ]]; then
      echo; echo '**READ-ONLY OBSERVATION RUN** — an existing test environment was inspected; no deployment was performed.'
    elif [[ "$VALIDATE_ONLY" == 1 ]]; then
      echo; echo '**VALIDATION ONLY** — no deployment completion or final connectivity claim.'
    else
      echo; echo '**COMPLETED** — deployment, verification and final observation commands returned success.'
    fi
    echo; echo '## 1. Initial configuration'
    if [[ -s "$RUN_DIR/initial-configuration.md" ]]; then
      echo '[Non-secret initial configuration](initial-configuration.md) — compare requested roles with runtime roles below.'
    else echo 'NOT COLLECTED — configuration did not reach the snapshot stage.'; fi
    echo; echo '## 2. How the servers connect (configured architecture)'
    echo 'This diagram explains the configured design. Runtime observations below determine what was actually seen.'
    echo '```mermaid'
    echo 'flowchart LR'
    echo '  Admin[Administration server] -->|SSH: distribute and execute role scripts| Nodes[Cluster servers]'
    echo '  App[Applications] -->|TCP write/read ports| VIP[Virtual IP]'
    echo '  K1[Keepalived 1] <-->|VRRP protocol 112, not TCP| K2[Keepalived 2]'
    echo '  K1 -.->|one current owner| VIP'
    echo '  K2 -.->|standby ownership| VIP'
    echo '  VIP --> HA[HAProxy on VIP owner]'
    echo '  HA -->|write route| Primary[Current PostgreSQL primary]'
    echo '  HA -->|read route| Standby[Current PostgreSQL standby]'
    echo '  HA -.->|HTTP Patroni role checks| Patroni[Patroni on both PG nodes]'
    echo '  Primary -->|physical WAL streaming| Standby'
    echo '  Patroni <-->|DCS client API| Etcd[Three etcd members / quorum]'
    echo '```'
    printf '\n- Application write endpoint: **%s:%s**; read endpoint: **%s:%s**.\n' \
      "$(report_cell "${VIP:-unknown}")" "${HAPROXY_WRITE_PORT:-5000}" "$(report_cell "${VIP:-unknown}")" "${HAPROXY_READ_PORT:-5001}"
    printf -- '- PostgreSQL backend port: %s; Patroni REST checks: %s; etcd client/peer ports: %s/%s; SSH: %s.\n' \
      "${PG_PORT:-5432}" "${PATRONI_REST_PORT:-8008}" "${ETCD_CLIENT_PORT:-2379}" "${ETCD_PEER_PORT:-2380}" "${SSH_PORT:-22}"
    echo '- Write flow: application -> VIP -> active HAProxy -> current primary -> WAL -> standby receiver -> standby replay.'
    echo '- Read flow: application -> VIP read port -> HAProxy -> healthy standby. Replication mode and lag must be interpreted from observations; async reads can lag.'
    echo '- etcd stores coordination/leader metadata, not application rows or PostgreSQL WAL. Patroni manages PostgreSQL; HAProxy routes sessions; Keepalived manages VIP ownership.'
    echo '- WAL storage is separate from the data directory through pg_wal; it is not the PostgreSQL diagnostic-log directory.'
    echo; echo '## 3. What is connected (runtime observations)'
    echo 'Observations are timestamped snapshots, not a simultaneous distributed snapshot. Unknown or failed probes are not healthy connections.'
    for node in "${NODES[@]}"; do
      printf '\n### %s (%s)\n\n' "$node" "$(report_cell "${IP_OF[$node]:-unknown}")"
      file="$RUN_DIR/topology/$node.txt"
      if [[ -s "$file" ]]; then echo '```text'; cat "$file"; echo '```'
      else echo 'NOT COLLECTED — no current connectivity evidence for this node.'; fi
    done
    echo; echo '### End-to-end SQL through the VIP'
    echo 'Probe origin: configured pg-node-01, not an external application network. Queries are read-only and do not simulate failure.'
    if [[ -s "$RUN_DIR/vip-connectivity.txt" ]]; then
      echo '```text'; cat "$RUN_DIR/vip-connectivity.txt"; echo '```'
    else echo 'NOT COLLECTED — no verified VIP SQL result for this run.'; fi
    echo; echo '## 4. Installed versions and service states'
    if [[ -s "$RUN_DIR/installed-versions.txt" ]]; then
      echo '```text'; cat "$RUN_DIR/installed-versions.txt"; echo '```'
    else echo 'NOT COLLECTED — configured version numbers are not installed-version evidence.'; fi
    echo; echo '## 5. Changes, skips and verification steps'
    echo '```text'
    if (( ${#SUMMARY[@]} )); then printf '%s\n' "${SUMMARY[@]}"; else echo 'No deployment steps completed.'; fi
    echo '```'
    echo; echo '## 6. Limitations and remaining actions'
    echo '- Failover, failback, network partition and deliberate restart tests were NOT run by this reporting workflow. They require an explicit user request.'
    echo '- TCP/API reachability and a successful query do not prove external-client firewall access, future availability, zero data loss or every application permission.'
    echo '- EDB 18.7 acceptance is not established by this report. Review the repository validation/blocker document and exact vendor-package evidence.'
    [[ "$rc" == 0 ]] || echo '- Resolve the failing phase and inspect per-step logs before considering another deployment; never reinitialize existing data as an automatic repair.'
    echo '- Review real addresses/hostnames before sharing. Reports are local and ignored by Git; no automatic commit or push is performed.'
    echo; echo 'Evidence: available per-step logs and topology snapshots in this run directory.'
    if [[ -s "$RUN_DIR/summary.txt" ]]; then echo '[Text summary](summary.txt)'; fi
  } > "$RUN_DIR/final-report.md"
}