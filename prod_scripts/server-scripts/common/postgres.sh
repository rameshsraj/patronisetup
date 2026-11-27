#!/usr/bin/env bash
# postgres.sh - PostgreSQL + Patroni functions shared by the postgres-primary and
# postgres-secondary scripts. Role-specific steps (initial bootstrap on the primary,
# joining on the secondary) are implemented in the role scripts themselves.

PG_SOCKET_DIR="/run/postgresql"   # created by the patroni.service RuntimeDirectory setting

pg_validate_config() {
  require_name CLUSTER_NAME PG_PRIMARY_HOSTNAME PG_SECONDARY_HOSTNAME PG_OS_USER PG_REPLICATION_USER PATRONI_RESTAPI_USER
  [[ "$PG_PRIMARY_HOSTNAME" != "$PG_SECONDARY_HOSTNAME" ]] || die "PG_PRIMARY_HOSTNAME and PG_SECONDARY_HOSTNAME must differ" 2
  require_ip PG_PRIMARY_IP PG_SECONDARY_IP ETCD_NODE_01_IP ETCD_NODE_02_IP ETCD_NODE_03_IP HAPROXY_NODE_01_IP HAPROXY_NODE_02_IP
  require_distinct PG_PRIMARY_IP PG_SECONDARY_IP ETCD_NODE_01_IP ETCD_NODE_02_IP ETCD_NODE_03_IP HAPROXY_NODE_01_IP HAPROXY_NODE_02_IP
  [[ "$PG_VERSION" =~ ^[0-9]+$ ]] || die "PG_VERSION must be a PostgreSQL major version, e.g. 17 (found '$PG_VERSION')" 2
  require_version PATRONI_VERSION
  require_port PG_PORT PATRONI_REST_PORT ETCD_CLIENT_PORT
  [[ "$PG_PORT" != "$PATRONI_REST_PORT" ]] || die "PG_PORT and PATRONI_REST_PORT must be different" 2
  require_path PG_INSTALL_PREFIX PG_BIN_DIR PG_DATA_DIR PG_WAL_DIR PATRONI_INSTALL_DIR PATRONI_CONF_DIR
  [[ "$PG_WAL_DIR/" != "$PG_DATA_DIR/"* && "$PG_DATA_DIR/" != "$PG_WAL_DIR/"* ]] || die "PG_DATA_DIR and PG_WAL_DIR must be separate directories (neither inside the other)" 2
  [[ -z "${PG_SOURCE_PATH:-}" ]] || require_path PG_SOURCE_PATH
  [[ -z "${PATRONI_WHEEL_DIR:-}" ]] || require_path PATRONI_WHEEL_DIR
  [[ "$PG_LOCALE" =~ ^[A-Za-z0-9._@-]+$ ]] || die "PG_LOCALE='$PG_LOCALE' is not a valid locale name" 2
  require_secret PG_SUPERUSER_PASSWORD PG_REPLICATION_PASSWORD PATRONI_RESTAPI_PASSWORD
  require_uint PATRONI_TTL PATRONI_LOOP_WAIT PATRONI_RETRY_TIMEOUT PATRONI_MAX_LAG_ON_FAILOVER
  (( PATRONI_LOOP_WAIT + 2 * PATRONI_RETRY_TIMEOUT <= PATRONI_TTL )) || die "Patroni requires loop_wait + 2 x retry_timeout <= ttl" 2
  require_yes_no PATRONI_SYNCHRONOUS_MODE PG_SSL_ENABLED PG_ARCHIVE_ENABLED ETCD_TLS_ENABLED
  if [[ "$PG_SSL_ENABLED" == yes ]]; then require_path PG_SSL_CERT_FILE PG_SSL_KEY_FILE PG_SSL_CA_FILE; fi
  if [[ "$ETCD_TLS_ENABLED" == yes ]]; then require_path ETCD_CA_FILE ETCD_CLIENT_CERT_FILE ETCD_CLIENT_KEY_FILE; fi
  if [[ "$PG_ARCHIVE_ENABLED" == yes ]]; then
    require_value PG_ARCHIVE_COMMAND
    [[ "$PG_ARCHIVE_COMMAND" != *"'"* ]] || die "PG_ARCHIVE_COMMAND must not contain single quotes" 2
  fi
}

# ---------------------------------------------------------------- helpers
pg_bin_version() { "$PG_BIN_DIR/postgres" --version 2>/dev/null | awk '{print $3}'; }
pg_data_initialized() { [[ -f "$PG_DATA_DIR/PG_VERSION" ]]; }
dir_empty() { [[ ! -d "$1" || -z "$(ls -A "$1")" ]]; }
pg_local_sysid() { "$PG_BIN_DIR/pg_controldata" "$PG_DATA_DIR" | awk -F: '/Database system identifier/ {gsub(/ /, "", $2); print $2}'; }

# pg_sql_local SQL [DB] : psql on this server through the Unix socket (peer authentication).
pg_sql_local() {
  runuser -u "$PG_OS_USER" -- "$PG_BIN_DIR/psql" -X -A -t -q -v ON_ERROR_STOP=1 \
    -h "$PG_SOCKET_DIR" -p "$PG_PORT" -d "${2:-postgres}" -c "$1"
}

# pg_sql_remote HOST SQL [DB] : psql to another node as the superuser (password authentication).
pg_sql_remote() {
  PGPASSWORD="$PG_SUPERUSER_PASSWORD" PGCONNECT_TIMEOUT=5 "$PG_BIN_DIR/psql" -X -A -t -q -v ON_ERROR_STOP=1 \
    -h "$1" -p "$PG_PORT" -U "$PG_OS_USER" -d "${3:-postgres}" -c "$2"
}

patronictl_run() { "$PATRONI_INSTALL_DIR/bin/patronictl" -c "$PATRONI_CONF_DIR/patroni.yml" "$@"; }

# pg_this_node : sets ME_NAME/ME_IP and PEER_NAME/PEER_IP from the role of this server's config.
pg_this_node() {
  if [[ "$PGHA_ROLE" == postgres-primary ]]; then
    ME_NAME="$PG_PRIMARY_HOSTNAME"; ME_IP="$PG_PRIMARY_IP"; PEER_NAME="$PG_SECONDARY_HOSTNAME"; PEER_IP="$PG_SECONDARY_IP"
  else
    ME_NAME="$PG_SECONDARY_HOSTNAME"; ME_IP="$PG_SECONDARY_IP"; PEER_NAME="$PG_PRIMARY_HOSTNAME"; PEER_IP="$PG_PRIMARY_IP"
  fi
  require_local_ip "$ME_IP" "$ME_NAME"
}

# member_ip NAME : IP of a cluster member by Patroni member name.
member_ip() {
  case "$1" in
    "$PG_PRIMARY_HOSTNAME") echo "$PG_PRIMARY_IP" ;;
    "$PG_SECONDARY_HOSTNAME") echo "$PG_SECONDARY_IP" ;;
    *) return 1 ;;
  esac
}

# patroni_get IP PATH : GET request to a Patroni REST API, prints the JSON body.
patroni_get() { curl -s --max-time 3 "http://$1:$PATRONI_REST_PORT/$2" || true; }
patroni_status_code() { http_status "http://$1:$PATRONI_REST_PORT/$2"; }
patroni_role() { json_get "$(patroni_get "$1" patroni)" "d.get('role')"; }
patroni_state() { json_get "$(patroni_get "$1" patroni)" "d.get('state')"; }

# ---------------------------------------------------------------- etcd (DCS) access from PostgreSQL nodes
etcd_curl() {
  local tls=()
  [[ "$ETCD_TLS_ENABLED" == yes ]] && tls=(--cacert "$ETCD_CA_FILE" --cert "$ETCD_CLIENT_CERT_FILE" --key "$ETCD_CLIENT_KEY_FILE")
  curl -s --max-time 3 "${tls[@]}" "$@"
}

pg_etcd_endpoints() {
  local s=http ip
  [[ "$ETCD_TLS_ENABLED" == yes ]] && s=https
  for ip in "$ETCD_NODE_01_IP" "$ETCD_NODE_02_IP" "$ETCD_NODE_03_IP"; do
    echo "$s://$ip:$ETCD_CLIENT_PORT"
  done
}

etcd_healthy_count() {
  local ep n=0
  for ep in $(pg_etcd_endpoints); do
    [[ "$(etcd_curl "$ep/health")" == *'"health":"true"'* ]] && n=$((n + 1))
  done
  echo "$n"
}

require_etcd_quorum() {
  local n
  n="$(etcd_healthy_count)"
  (( n >= 2 )) || die "etcd quorum is not available ($n of 3 members healthy). Fix etcd first." 1
  log_ok "etcd: $n of 3 members healthy (quorum available)"
}

# dcs_get KEY : prints the value stored in etcd under KEY (empty when the key does not exist).
dcs_get() {
  local ep body key64
  key64="$(printf '%s' "$1" | base64 -w0)"
  for ep in $(pg_etcd_endpoints); do
    body="$(etcd_curl -X POST "$ep/v3/kv/range" -d "{\"key\":\"$key64\"}")" || continue
    [[ "$body" == *'"header"'* ]] || continue
    json_get "$body" "__import__('base64').b64decode(d['kvs'][0]['value']).decode() if d.get('kvs') else ''"
    return 0
  done
  die "Cannot read key $1 from etcd" 1
}

dcs_initialize_key() { dcs_get "/service/$CLUSTER_NAME/initialize"; }
dcs_leader_key() { dcs_get "/service/$CLUSTER_NAME/leader"; }

# ---------------------------------------------------------------- PostgreSQL installation
pg_report_existing_installations() {
  local f found=0
  log_info "Checking for installed PostgreSQL software"
  for f in /usr/pgsql-*/bin/postgres /usr/local/pgsql/bin/postgres /opt/postgresql/*/bin/postgres "$PG_BIN_DIR/postgres"; do
    if [[ -x "$f" ]]; then
      log_info "  found: $f ($("$f" --version 2>/dev/null || echo 'version unknown'))"
      found=1
    fi
  done
  rpm -qa 'postgresql*' --qf '  installed package: %{NAME}-%{VERSION}\n' | sort -u
  [[ $found == 1 ]] || log_info "  no PostgreSQL server binaries found"
}

# Sets PG_SOURCE_TYPE (repository|rpm|source|binaries) and PG_SOURCE_DIR from PG_SOURCE_PATH.
pg_detect_source() {
  PG_SOURCE_TYPE=repository
  PG_SOURCE_DIR=""
  local p="${PG_SOURCE_PATH:-}"
  [[ -z "$p" ]] && return 0
  [[ -e "$p" ]] || die "PG_SOURCE_PATH=$p does not exist on this server" 2
  if [[ -f "$p" && "$p" == *.rpm ]]; then
    PG_SOURCE_TYPE=rpm; PG_SOURCE_DIR="$(dirname "$p")"; return 0
  fi
  if [[ -f "$p" ]]; then
    case "$p" in
      *.tar.gz|*.tgz|*.tar.bz2|*.tar.xz|*.tar) ;;
      *) die "PG_SOURCE_PATH=$p is not a directory, .rpm or .tar archive" 2 ;;
    esac
    # not in /tmp: hardened servers (CIS) mount /tmp noexec, source code and binaries must execute
    install -d -m 0700 /var/lib/pgha-work
    PG_WORK_DIR="$(mktemp -d /var/lib/pgha-work/source.XXXXXX)"
    log_info "Extracting $p"
    tar --no-same-owner -xf "$p" -C "$PG_WORK_DIR"
    p="$PG_WORK_DIR"
    # use the single top-level directory of the archive when there is one
    if [[ "$(find "$p" -mindepth 1 -maxdepth 1 | wc -l)" == 1 ]]; then p="$(find "$p" -mindepth 1 -maxdepth 1)"; fi
  fi
  if compgen -G "$p/*.rpm" >/dev/null; then
    PG_SOURCE_TYPE=rpm
  elif [[ -f "$p/configure" && -d "$p/src/backend" ]]; then
    PG_SOURCE_TYPE=source
  elif [[ -f "$p/bin/postgres" ]]; then
    PG_SOURCE_TYPE=binaries
  else
    die "Cannot recognise $PG_SOURCE_PATH: expected RPM packages, PostgreSQL source code (configure, src/backend) or prebuilt binaries (bin/postgres)" 2
  fi
  PG_SOURCE_DIR="$p"
}

pg_disable_package_service() {
  if systemctl list-unit-files "postgresql-${PG_VERSION}.service" >/dev/null 2>&1; then
    systemctl disable --now "postgresql-${PG_VERSION}.service" >/dev/null 2>&1 || true
    log_info "Disabled postgresql-${PG_VERSION}.service - PostgreSQL is started and stopped by Patroni only"
  fi
}

pg_install_from_repository() {
  if ! dnf -q list "postgresql${PG_VERSION}-server" >/dev/null 2>&1; then
    log_info "Adding the PostgreSQL (PGDG) repository"
    dnf -y install "https://download.postgresql.org/pub/repos/yum/reporpms/EL-${OS_MAJOR}-${ARCH}/pgdg-redhat-repo-latest.noarch.rpm"
  fi
  [[ "$OS_MAJOR" == 10 ]] || dnf -qy module disable postgresql
  pkg_install "postgresql${PG_VERSION}-server" "postgresql${PG_VERSION}-contrib"
  pg_disable_package_service
}

pg_install_from_rpms() {
  log_info "Installing PostgreSQL RPM packages from $PG_SOURCE_DIR"
  [[ "$OS_MAJOR" == 10 ]] || dnf -qy module disable postgresql
  dnf -y install "$PG_SOURCE_DIR"/*.rpm
  pg_disable_package_service
}

pg_install_from_source() {
  local version build
  version="$(sed -n "s/^PACKAGE_VERSION='\([^']*\)'.*/\1/p" "$PG_SOURCE_DIR/configure")"
  [[ "${version%%.*}" == "$PG_VERSION" ]] || die "Source code is PostgreSQL '$version', but PG_VERSION=$PG_VERSION" 2
  log_info "Building PostgreSQL $version from source ($PG_SOURCE_DIR)"
  pkg_install gcc make pkgconf-pkg-config readline-devel zlib-devel openssl-devel libicu-devel
  install -d -m 0700 /var/lib/pgha-work
  build="$(mktemp -d /var/lib/pgha-work/build.XXXXXX)"   # not /tmp (may be noexec)
  (
    cd "$build"
    "$PG_SOURCE_DIR/configure" --prefix="$PG_INSTALL_PREFIX" --bindir="$PG_BIN_DIR" --with-openssl --with-icu
    make -j"$(nproc)"
    make -C contrib -j"$(nproc)"
    make install
    make -C contrib install
  )
  rm -rf "$build"
}

pg_install_from_binaries() {
  [[ "$PG_BIN_DIR" == "$PG_INSTALL_PREFIX/bin" ]] || die "For prebuilt binaries PG_BIN_DIR must be PG_INSTALL_PREFIX/bin ($PG_INSTALL_PREFIX/bin)" 2
  log_info "Installing the provided PostgreSQL binaries from $PG_SOURCE_DIR into $PG_INSTALL_PREFIX (nothing is downloaded)"
  install -d -m 0755 "$PG_INSTALL_PREFIX"
  cp -a "$PG_SOURCE_DIR/." "$PG_INSTALL_PREFIX/"
  # The libraries of the installation (libpq ...) must be found wherever it is installed
  # (the PGDG packages do the same with /etc/ld.so.conf.d/postgresql-pgdg-libs.conf).
  if [[ -d "$PG_INSTALL_PREFIX/lib" ]]; then
    echo "$PG_INSTALL_PREFIX/lib" > "/etc/ld.so.conf.d/pgha-postgresql-$PG_VERSION.conf"
    ldconfig
    log_ok "Library path registered: /etc/ld.so.conf.d/pgha-postgresql-$PG_VERSION.conf -> $PG_INSTALL_PREFIX/lib"
  fi
  pg_install_missing_libraries
}

# Shared libraries the PostgreSQL programs need from the operating system (ICU, LZ4, zstd,
# libxml2, OpenLDAP ...) are installed from the dnf repositories by their library name.
pg_install_missing_libraries() {
  local f lib missing=() caps=()
  for f in "$PG_BIN_DIR"/*; do
    [[ -f "$f" && -x "$f" ]] || continue
    while read -r lib; do
      [[ -n "$lib" && " ${missing[*]} " != *" $lib "* ]] && missing+=("$lib")
    done < <( { ldd "$f" 2>/dev/null || true; } | awk '/not found/ {print $1}')
  done
  [[ ${#missing[@]} -gt 0 ]] || { log_ok "All shared libraries of the PostgreSQL programs are present"; return 0; }
  log_info "Shared libraries missing for the PostgreSQL programs: ${missing[*]} - installing them with dnf"
  for lib in "${missing[@]}"; do caps+=("$lib()(64bit)"); done
  dnf -y install "${caps[@]}" || die "Cannot install the shared libraries ${missing[*]} from the dnf repositories - install the packages that provide them (dnf provides '*/<library>') and re-run" 1
  ldconfig
}

pg_verify_binaries() {
  local b missing
  for b in postgres initdb pg_ctl pg_controldata pg_basebackup pg_rewind psql; do
    [[ -x "$PG_BIN_DIR/$b" ]] || die "$PG_BIN_DIR/$b is missing. Check PG_BIN_DIR (packages install to /usr/pgsql-$PG_VERSION/bin)" 1
    missing="$( { ldd "$PG_BIN_DIR/$b" 2>/dev/null || true; } | awk '/not found/ {print $1}' | paste -sd' ' -)"
    [[ -z "$missing" ]] || die "$PG_BIN_DIR/$b cannot run - missing shared libraries: $missing" 1
  done
  [[ "$(pg_bin_version | cut -d. -f1)" == "$PG_VERSION" ]] || die "$PG_BIN_DIR/postgres is version $(pg_bin_version), expected major $PG_VERSION" 1
  log_ok "PostgreSQL binaries verified: $("$PG_BIN_DIR/postgres" --version) in $PG_BIN_DIR"
}

# Creates the data and WAL directories (owner PG_OS_USER, mode 0700). Existing content is never changed.
pg_prepare_directories() {
  local d owner
  for d in "$PG_DATA_DIR" "$PG_WAL_DIR"; do
    if [[ -d "$d" ]] && ! dir_empty "$d"; then
      owner="$(stat -c %U "$d")"
      [[ "$owner" == "$PG_OS_USER" ]] || die "$d is not empty and is owned by '$owner' (expected $PG_OS_USER). Investigate before continuing." 3
      log_warn "$d already contains data - left untouched"
    else
      install -d -m 0700 -o "$PG_OS_USER" -g "$PG_OS_USER" "$d"
      log_ok "Directory ready (empty, owner $PG_OS_USER, mode 0700): $d"
    fi
  done
  if pg_data_initialized; then
    [[ "$(cat "$PG_DATA_DIR/PG_VERSION")" == "$PG_VERSION" ]] || die "$PG_DATA_DIR contains a PostgreSQL $(cat "$PG_DATA_DIR/PG_VERSION") cluster, but PG_VERSION=$PG_VERSION" 3
    log_warn "$PG_DATA_DIR contains an existing PostgreSQL $PG_VERSION database cluster (system id $(pg_local_sysid)) - it will be preserved"
  elif ! dir_empty "$PG_DATA_DIR"; then
    die "$PG_DATA_DIR is not empty but is not a PostgreSQL data directory. Investigate before continuing." 3
  fi
}

# The directories of a deployed member are fixed: a changed PG_BIN_DIR / PG_DATA_DIR / PG_WAL_DIR
# would point the running Patroni at other programs or at an empty data directory.
pg_check_deployed_paths() {
  local f="$PATRONI_CONF_DIR/patroni.yml" have_bin have_data have_wal
  [[ -f "$f" ]] || return 0
  have_bin="$(grep -m 1 "^  bin_dir: " "$f" | sed "s/^  bin_dir: '\(.*\)'\$/\1/" || true)"
  have_data="$(grep -m 1 "^  data_dir: " "$f" | sed "s/^  data_dir: '\(.*\)'\$/\1/" || true)"
  have_wal="$(grep -m 1 "^  - waldir: " "$f" | sed "s/^  - waldir: '\(.*\)'\$/\1/" || true)"
  [[ "${have_bin:-$PG_BIN_DIR}" == "$PG_BIN_DIR" && "${have_data:-$PG_DATA_DIR}" == "$PG_DATA_DIR" && "${have_wal:-$PG_WAL_DIR}" == "$PG_WAL_DIR" ]] \
    || die "This member is deployed with PG_BIN_DIR=$have_bin PG_DATA_DIR=$have_data PG_WAL_DIR=$have_wal ($f), but the configuration says PG_BIN_DIR=$PG_BIN_DIR PG_DATA_DIR=$PG_DATA_DIR PG_WAL_DIR=$PG_WAL_DIR. The PostgreSQL directories of a deployed cluster cannot be changed by re-running the setup - set the deployed values again with configure.sh" 3
}

pg_install() {
  pg_check_deployed_paths
  pg_report_existing_installations
  if [[ -x "$PG_BIN_DIR/postgres" ]]; then
    [[ "$(pg_bin_version | cut -d. -f1)" == "$PG_VERSION" ]] || die "PostgreSQL $(pg_bin_version) is installed in $PG_BIN_DIR, but PG_VERSION=$PG_VERSION. An existing installation is never replaced." 3
    log_ok "PostgreSQL $(pg_bin_version) is already installed in $PG_BIN_DIR - software installation skipped"
  else
    pg_detect_source
    log_info "Installation method: $PG_SOURCE_TYPE ${PG_SOURCE_PATH:+(from $PG_SOURCE_PATH)}"
    if [[ "$PG_SOURCE_TYPE" == repository || "$PG_SOURCE_TYPE" == rpm ]] && [[ "$PG_BIN_DIR" != "/usr/pgsql-$PG_VERSION/bin" ]]; then
      die "PostgreSQL is not installed in $PG_BIN_DIR (PG_BIN_DIR). RPM packages install only into /usr/pgsql-$PG_VERSION/bin - install PostgreSQL into $PG_BIN_DIR first, or provide binaries or source code (PG_SOURCE)" 2
    fi
    case "$PG_SOURCE_TYPE" in
      repository) pg_install_from_repository ;;
      rpm)        pg_install_from_rpms ;;
      source)     pg_install_from_source ;;
      binaries)   pg_install_from_binaries ;;
    esac
    [[ -n "${PG_WORK_DIR:-}" ]] && rm -rf "$PG_WORK_DIR"
  fi
  pg_verify_binaries
  ensure_user "$PG_OS_USER" "$(dirname "$PG_DATA_DIR")" /bin/bash
  pg_prepare_directories
  if port_in_use "$PG_PORT" && ! pg_data_initialized; then
    die "TCP port $PG_PORT is already in use by another process" 3
  fi
}

# ---------------------------------------------------------------- PostgreSQL configuration
pg_configure() {
  local role="$1" hba=host changed=0 f
  [[ -x "$PG_BIN_DIR/postgres" ]] || die "PostgreSQL is not installed in $PG_BIN_DIR (installation step incomplete)" 2
  id "$PG_OS_USER" >/dev/null 2>&1 || die "OS user $PG_OS_USER does not exist (installation step incomplete)" 2
  pg_check_deployed_paths
  pg_prepare_directories
  install -d -m 0700 -o "$PG_OS_USER" -g "$PG_OS_USER" "$PATRONI_CONF_DIR"

  local ssl_settings="ssl = off"
  if [[ "$PG_SSL_ENABLED" == yes ]]; then
    require_file PG_SSL_CERT_FILE PG_SSL_KEY_FILE PG_SSL_CA_FILE
    chown "$PG_OS_USER:$PG_OS_USER" "$PG_SSL_KEY_FILE"
    chmod 600 "$PG_SSL_KEY_FILE"
    for f in "$PG_SSL_CERT_FILE" "$PG_SSL_KEY_FILE" "$PG_SSL_CA_FILE"; do
      runuser -u "$PG_OS_USER" -- test -r "$f" || die "$f is not readable by $PG_OS_USER (check file and directory permissions)" 2
    done
    ssl_settings="ssl = on
ssl_cert_file = '$PG_SSL_CERT_FILE'
ssl_key_file = '$PG_SSL_KEY_FILE'
ssl_ca_file = '$PG_SSL_CA_FILE'
ssl_min_protocol_version = 'TLSv1.2'"
    hba=hostssl
  fi

  local archive_settings="archive_mode = off"
  [[ "$PG_ARCHIVE_ENABLED" == yes ]] && archive_settings="archive_mode = on
archive_command = '$PG_ARCHIVE_COMMAND'"

  install_content "$PATRONI_CONF_DIR/postgresql.base.conf" 0600 "$PG_OS_USER:$PG_OS_USER" <<EOF
# PostgreSQL settings - managed by setup-postgres-$role.sh (Patroni "custom_conf").
# Patroni generates postgresql.conf, includes this file and then applies its own settings.
# Defined in patroni.yml instead: listen_addresses, port,
# wal_level, hot_standby, max_wal_senders, max_replication_slots, wal_log_hints,
# hba_file, unix_socket_directories.

# Authentication
password_encryption = 'scram-sha-256'

# SSL/TLS
$ssl_settings

# WAL archiving
$archive_settings

# Logging
logging_collector = on
log_directory = 'log'
log_filename = 'postgresql-%a.log'
log_truncate_on_rotation = on
log_rotation_age = '1d'
log_rotation_size = 0
log_line_prefix = '%m [%p] %q%u@%d '
log_checkpoints = on
log_connections = on
log_disconnections = on
log_lock_waits = on
log_replication_commands = on
EOF
  changed=$((changed + PGHA_FILE_CHANGED))

  install_content "$PATRONI_CONF_DIR/pg_hba.conf" 0600 "$PG_OS_USER:$PG_OS_USER" <<EOF
# pg_hba.conf - managed by setup-postgres-$role.sh (identical on both PostgreSQL nodes).
# TYPE    DATABASE      USER                    ADDRESS                  METHOD
local     all           $PG_OS_USER                                           peer
local     all           all                                              scram-sha-256
host      all           all                     127.0.0.1/32             scram-sha-256
# Local replication connection: Patroni reads the local timeline over it to decide whether a
# former primary needs pg_rewind before it can rejoin as a replica
host      replication   $PG_REPLICATION_USER          127.0.0.1/32             scram-sha-256
# Streaming replication between the PostgreSQL nodes
$hba   replication   $PG_REPLICATION_USER          $PG_PRIMARY_IP/32         scram-sha-256
$hba   replication   $PG_REPLICATION_USER          $PG_SECONDARY_IP/32         scram-sha-256
# Patroni, pg_rewind and administration between the PostgreSQL nodes
$hba   all           $PG_OS_USER               $PG_PRIMARY_IP/32         scram-sha-256
$hba   all           $PG_OS_USER               $PG_SECONDARY_IP/32         scram-sha-256
# Application connections arrive through HAProxy
$hba   all           all                     $HAPROXY_NODE_01_IP/32         scram-sha-256
$hba   all           all                     $HAPROXY_NODE_02_IP/32         scram-sha-256
EOF
  changed=$((changed + PGHA_FILE_CHANGED))

  install_content /etc/security/limits.d/90-pgha-postgres.conf 0644 root:root <<EOF
# Limits for interactive sessions of $PG_OS_USER (the Patroni service sets LimitNOFILE itself).
$PG_OS_USER  soft  nofile  65536
$PG_OS_USER  hard  nofile  65536
$PG_OS_USER  soft  nproc   16384
$PG_OS_USER  hard  nproc   16384
EOF

  selinux_label_dir "$PG_DATA_DIR" postgresql_db_t
  selinux_label_dir "$PG_WAL_DIR" postgresql_db_t
  firewalld_allow_ports "$PG_PORT/tcp" "$PATRONI_REST_PORT/tcp"

  if (( changed > 0 )) && pg_data_initialized && runuser -u "$PG_OS_USER" -- "$PG_BIN_DIR/pg_ctl" status -D "$PG_DATA_DIR" >/dev/null 2>&1; then
    runuser -u "$PG_OS_USER" -- "$PG_BIN_DIR/pg_ctl" reload -D "$PG_DATA_DIR"
    log_ok "PostgreSQL configuration reloaded"
    local pending
    pending="$(pg_sql_local "SELECT string_agg(name, ', ') FROM pg_settings WHERE pending_restart" || true)"
    [[ -z "$pending" ]] || log_warn "Settings requiring a restart: $pending. Restart with: patronictl -c $PATRONI_CONF_DIR/patroni.yml restart $CLUSTER_NAME <member>"
  fi
}

# ---------------------------------------------------------------- Patroni installation
patroni_install() {
  local py=python3
  if [[ "$OS_MAJOR" == 8 ]]; then
    py=python3.11
    pkg_install python3.11 python3.11-pip
  else
    pkg_install python3 python3-pip
  fi
  "$py" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' || die "$py is older than 3.8" 1
  id "$PG_OS_USER" >/dev/null 2>&1 || die "OS user $PG_OS_USER does not exist (installation step incomplete)" 2

  if [[ -x "$PATRONI_INSTALL_DIR/bin/patroni" ]]; then
    local installed
    installed="$("$PATRONI_INSTALL_DIR/bin/patroni" --version | awk '{print $2}')"
    [[ "$installed" == "$PATRONI_VERSION" ]] || die "Patroni $installed is installed but PATRONI_VERSION=$PATRONI_VERSION. Upgrading Patroni is a maintenance operation and is not done by this script" 3
    log_ok "Patroni $installed is already installed in $PATRONI_INSTALL_DIR"
  else
    [[ -x "$PATRONI_INSTALL_DIR/bin/pip" ]] || "$py" -m venv "$PATRONI_INSTALL_DIR"
    local pip=("$PATRONI_INSTALL_DIR/bin/pip" install --disable-pip-version-check)
    if [[ -n "${PATRONI_WHEEL_DIR:-}" ]]; then
      [[ -d "$PATRONI_WHEEL_DIR" ]] || die "PATRONI_WHEEL_DIR=$PATRONI_WHEEL_DIR does not exist" 2
      pip+=(--no-index --find-links "$PATRONI_WHEEL_DIR")
      log_info "Installing Patroni offline from $PATRONI_WHEEL_DIR"
    fi
    "${pip[@]}" "patroni[etcd3,psycopg3]==$PATRONI_VERSION"
  fi
  "$PATRONI_INSTALL_DIR/bin/patroni" --version
  "$PATRONI_INSTALL_DIR/bin/patronictl" --help >/dev/null
  log_ok "Patroni executables verified in $PATRONI_INSTALL_DIR/bin"

  install_content /etc/systemd/system/patroni.service 0644 root:root <<EOF
[Unit]
Description=Patroni - PostgreSQL high availability (pgha)
Documentation=https://patroni.readthedocs.io/
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$PG_OS_USER
Group=$PG_OS_USER
ExecStart=$PATRONI_INSTALL_DIR/bin/patroni $PATRONI_CONF_DIR/patroni.yml
ExecReload=/bin/kill -HUP \$MAINPID
# Patroni stops PostgreSQL itself; only the Patroni process is signalled.
KillMode=process
TimeoutSec=30
# Upstream recommendation: do not restart automatically after a crash - inspect first.
Restart=no
# Unix socket directory for PostgreSQL ($PG_SOCKET_DIR)
RuntimeDirectory=postgresql
RuntimeDirectoryPreserve=yes
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
  [[ $PGHA_FILE_CHANGED == 1 ]] && systemctl daemon-reload
  log_info "patroni.service is installed; it is enabled and started in the cluster member step"
}

# ---------------------------------------------------------------- Patroni configuration
# patroni_configure MEMBER_NAME MEMBER_IP ROLE
patroni_configure() {
  local name="$1" ip="$2" role="$3" etcd_settings sync=false tmp f
  [[ -x "$PATRONI_INSTALL_DIR/bin/patroni" ]] || die "Patroni is not installed in $PATRONI_INSTALL_DIR (installation step incomplete)" 2
  [[ -f "$PATRONI_CONF_DIR/postgresql.base.conf" && -f "$PATRONI_CONF_DIR/pg_hba.conf" ]] || die "PostgreSQL is not configured (configuration step incomplete)" 2
  pg_check_deployed_paths
  [[ "$PATRONI_SYNCHRONOUS_MODE" == yes ]] && sync=true

  etcd_settings="  protocol: http"
  if [[ "$ETCD_TLS_ENABLED" == yes ]]; then
    require_file ETCD_CA_FILE ETCD_CLIENT_CERT_FILE ETCD_CLIENT_KEY_FILE
    chown "$PG_OS_USER:$PG_OS_USER" "$ETCD_CLIENT_KEY_FILE"
    chmod 600 "$ETCD_CLIENT_KEY_FILE"
    for f in "$ETCD_CA_FILE" "$ETCD_CLIENT_CERT_FILE" "$ETCD_CLIENT_KEY_FILE"; do
      runuser -u "$PG_OS_USER" -- test -r "$f" || die "$f is not readable by $PG_OS_USER" 2
    done
    etcd_settings="  protocol: https
  cacert: '$ETCD_CA_FILE'
  cert: '$ETCD_CLIENT_CERT_FILE'
  key: '$ETCD_CLIENT_KEY_FILE'"
  fi

  tmp="$(mktemp)"
  cat > "$tmp" <<EOF
# Patroni configuration for member $name - managed by setup-postgres-$role.sh
scope: '$CLUSTER_NAME'
namespace: '/service/'
name: '$name'

log:
  level: INFO

restapi:
  listen: '$ip:$PATRONI_REST_PORT'
  connect_address: '$ip:$PATRONI_REST_PORT'
  authentication:
    username: '$PATRONI_RESTAPI_USER'
    password: '$PATRONI_RESTAPI_PASSWORD'

etcd3:
  hosts:
  - '$ETCD_NODE_01_IP:$ETCD_CLIENT_PORT'
  - '$ETCD_NODE_02_IP:$ETCD_CLIENT_PORT'
  - '$ETCD_NODE_03_IP:$ETCD_CLIENT_PORT'
$etcd_settings

bootstrap:
  # Written to etcd ONCE, when the cluster is initialized. Later changes:
  #   patronictl -c $PATRONI_CONF_DIR/patroni.yml edit-config
  dcs:
    ttl: $PATRONI_TTL
    loop_wait: $PATRONI_LOOP_WAIT
    retry_timeout: $PATRONI_RETRY_TIMEOUT
    maximum_lag_on_failover: $PATRONI_MAX_LAG_ON_FAILOVER
    synchronous_mode: $sync
    synchronous_mode_strict: false
    postgresql:
      use_pg_rewind: true
      use_slots: true
      parameters:
        wal_level: replica
        hot_standby: 'on'
        wal_log_hints: 'on'
        max_wal_senders: 10
        max_replication_slots: 10
  initdb:
  - encoding: UTF8
  - locale: '$PG_LOCALE'
  - data-checksums
  - waldir: '$PG_WAL_DIR'

postgresql:
  listen: '$ip,127.0.0.1:$PG_PORT'
  connect_address: '$ip:$PG_PORT'
  data_dir: '$PG_DATA_DIR'
  bin_dir: '$PG_BIN_DIR'
  pgpass: '$PATRONI_CONF_DIR/pgpass'
  custom_conf: '$PATRONI_CONF_DIR/postgresql.base.conf'
  use_unix_socket: true
  authentication:
    superuser:
      username: '$PG_OS_USER'
      password: '$PG_SUPERUSER_PASSWORD'
    replication:
      username: '$PG_REPLICATION_USER'
      password: '$PG_REPLICATION_PASSWORD'
  parameters:
    hba_file: '$PATRONI_CONF_DIR/pg_hba.conf'
    unix_socket_directories: '$PG_SOCKET_DIR'
  basebackup:
  - waldir: '$PG_WAL_DIR'
  - checkpoint: 'fast'
  # Never delete a data directory automatically; recovery decisions stay with the DBA.
  remove_data_directory_on_rewind_failure: false
  remove_data_directory_on_diverged_timelines: false

tags:
  nofailover: false
  noloadbalance: false
  clonefrom: false
  nosync: false
EOF
  chown "$PG_OS_USER:$PG_OS_USER" "$tmp"
  chmod 600 "$tmp"
  local out rc
  out="$(runuser -u "$PG_OS_USER" -- "$PATRONI_INSTALL_DIR/bin/patroni" --validate-config "$tmp" 2>&1)" && rc=0 || rc=$?
  if (( rc != 0 )); then
    # On a re-run the ports are used by this node's own running Patroni/PostgreSQL - expected.
    if systemctl is-active --quiet patroni; then out="$(grep -v 'is already in use' <<< "$out" || true)"; fi
    if [[ -n "$out" ]]; then
      echo "$out"
      rm -f "$tmp"
      die "Patroni rejected the generated configuration (see above)" 1
    fi
    log_info "Port-in-use messages ignored: the ports belong to the running Patroni of this node"
  fi
  log_ok "Patroni configuration validated (patroni --validate-config)"
  install_content "$PATRONI_CONF_DIR/patroni.yml" 0600 "$PG_OS_USER:$PG_OS_USER" < "$tmp"
  rm -f "$tmp"
  if [[ $PGHA_FILE_CHANGED == 1 ]] && systemctl is-active --quiet patroni; then
    systemctl reload patroni
    log_ok "Running Patroni reloaded with the new configuration"
  fi
}

# ---------------------------------------------------------------- guarded start of an existing member
# Starts Patroni only for a node whose data directory already belongs to this cluster.
# The initial bootstrap (primary script) and the initial clone (secondary script) are separate,
# explicitly authorized paths.
patroni_start_existing_member() {
  local ip="$1" dcs_sysid local_sysid
  [[ -f "$PATRONI_CONF_DIR/patroni.yml" ]] || die "Patroni is not configured (configuration step incomplete)" 2
  if systemctl is-active --quiet patroni; then
    systemctl enable --quiet patroni
    log_ok "Patroni is already running (service enabled)"
  else
    pg_data_initialized || die "$PG_DATA_DIR is not initialized. Rebuild this member from the leader with operations/recover-old-primary.sh --resync. Patroni was NOT started." 3
    require_etcd_quorum
    dcs_sysid="$(dcs_initialize_key)"
    local_sysid="$(pg_local_sysid)"
    [[ -n "$dcs_sysid" ]] || die "etcd has no initialize key for cluster '$CLUSTER_NAME' (etcd data lost or wrong CLUSTER_NAME). Decide which node has the newest data before starting Patroni manually - see docs/troubleshooting.md" 3
    [[ "$dcs_sysid" == "$local_sysid" ]] || die "Local data (system id $local_sysid) does not belong to cluster '$CLUSTER_NAME' (system id $dcs_sysid). Refusing to start." 3
    log_ok "Local data belongs to cluster $CLUSTER_NAME (system id $local_sysid)"
    systemctl enable --quiet patroni
    systemctl start patroni
  fi
  wait_until 120 "Patroni member is running" patroni_running "$ip" || {
    journalctl -u patroni -n 40 --no-pager || true
    die "Patroni did not reach the running state. A replica stuck in 'starting' after a failover (diverged timeline) is rejoined with operations/recover-old-primary.sh" 1
  }
  log_info "Role: $(patroni_role "$ip"), state: $(patroni_state "$ip")"
}

patroni_running() { [[ "$(patroni_state "$1")" == running || "$(patroni_state "$1")" == streaming ]]; }

# ---------------------------------------------------------------- validation of this member
# pg_validate_member : validates this node in the role it CURRENTLY has (etcd leader key):
# the leader as primary, the other node as streaming replica of the leader. After a failover
# both role scripts therefore validate the real state. Requires pg_this_node (ME_*/PEER_*).
pg_validate_member() {
  local leader
  leader_known() { [[ -n "$(dcs_leader_key)" ]]; }
  wait_until 60 "the cluster has a leader" leader_known || die "The cluster has no leader" 1
  leader="$(dcs_leader_key)"
  if [[ "$leader" == "$ME_NAME" ]]; then
    log_info "$ME_NAME is the current leader - validating it as PRIMARY"
    pg_validate_primary
  elif [[ "$leader" == "$PEER_NAME" ]]; then
    log_info "$ME_NAME is a replica of the current leader $leader - validating it as REPLICA"
    pg_validate_replica
  else
    die "Unknown leader '$leader' in etcd" 1
  fi
  log_step "Cluster overview"
  patronictl_run list || true
  finish_checks
}

pg_running() { runuser -u "$PG_OS_USER" -- "$PG_BIN_DIR/pg_ctl" status -D "$PG_DATA_DIR"; }
pg_setting_is() { test "$(pg_sql_local "SHOW $1")" == "$2"; }
pg_setting_at_least() { (( $(pg_sql_local "SHOW $1") >= $2 )); }
etcd_quorum_ok() { (( $(etcd_healthy_count) >= 2 )); }

pg_validate_primary() {
  is_primary_here() { [[ "$(patroni_status_code "$ME_IP" primary)" == 200 ]]; }
  wait_until 60 "Patroni reports $ME_NAME as primary" is_primary_here || true

  log_step "Services"
  check "patroni.service is active" systemctl is-active --quiet patroni
  check "patroni.service is enabled at boot" systemctl is-enabled --quiet patroni
  check "PostgreSQL server is running ($PG_DATA_DIR)" pg_running

  log_step "Primary role"
  check "Patroni REST API responds (http://$ME_IP:$PATRONI_REST_PORT/patroni)" test "$(patroni_status_code "$ME_IP" patroni)" == 200
  check "Patroni reports this node as primary (GET /primary = 200)" test "$(patroni_status_code "$ME_IP" primary)" == 200
  check "etcd leader key = $ME_NAME" test "$(dcs_leader_key)" == "$ME_NAME"
  check "etcd quorum available ($(etcd_healthy_count) of 3 healthy)" etcd_quorum_ok

  log_step "Database connectivity"
  check "Local connection (Unix socket)" pg_sql_local "SELECT 1"
  check "TCP connection as $PG_OS_USER with password ($ME_IP:$PG_PORT)" pg_sql_remote "$ME_IP" "SELECT 1"
  check "Database is writable (pg_is_in_recovery = false)" test "$(pg_sql_local 'SELECT pg_is_in_recovery()')" == f
  check "Write transaction succeeds" pg_sql_local "SELECT pg_current_xact_id()"

  log_step "Replication readiness"
  check "wal_level = replica" pg_setting_is wal_level replica
  check "hot_standby = on" pg_setting_is hot_standby on
  check "max_wal_senders >= 2" pg_setting_at_least max_wal_senders 2
  check "max_replication_slots >= 2" pg_setting_at_least max_replication_slots 2
  check "Replication user $PG_REPLICATION_USER has REPLICATION" test "$(pg_sql_local "SELECT rolreplication FROM pg_roles WHERE rolname = '$PG_REPLICATION_USER'")" == t
  check "pg_hba allows replication from $PEER_NAME ($PEER_IP)" test "$(pg_sql_local "SELECT count(*) FROM pg_hba_file_rules WHERE 'replication' = ANY(database) AND address = '$PEER_IP'")" -ge 1
  check "pg_hba allows applications from both HAProxy nodes" test "$(pg_sql_local "SELECT count(*) FROM pg_hba_file_rules WHERE address IN ('$HAPROXY_NODE_01_IP', '$HAPROXY_NODE_02_IP')")" -ge 2
  if [[ "$PG_SSL_ENABLED" == yes ]]; then
    check "SSL is enabled" pg_setting_is ssl on
  fi
}

pg_validate_replica() {
  local slot lag token marker_written=0
  slot="$(tr '[:upper:]' '[:lower:]' <<< "$ME_NAME" | sed 's/[^a-z0-9_]/_/g')"
  log_info "Leader: $PEER_NAME ($PEER_IP); this replica: $ME_NAME; expected replication slot: $slot"
  is_streaming_here() { [[ "$(json_get "$(patroni_get "$ME_IP" patroni)" "d.get('replication_state')")" == streaming ]]; }
  wait_until 120 "$ME_NAME streams from $PEER_NAME" is_streaming_here || true
  # Right after the clone Patroni may stream before its REST API reports the replica as healthy.
  replica_endpoint_ok() { [[ "$(patroni_status_code "$ME_IP" replica)" == 200 ]]; }
  wait_until 60 "the Patroni REST API reports $ME_NAME as replica" replica_endpoint_ok || true

  log_step "Replica role"
  check "patroni.service is active" systemctl is-active --quiet patroni
  check "patroni.service is enabled at boot" systemctl is-enabled --quiet patroni
  check "PostgreSQL server is running" pg_running
  check "Patroni reports this node as replica (GET /replica = 200)" test "$(patroni_status_code "$ME_IP" replica)" == 200
  check "PostgreSQL is in recovery (pg_is_in_recovery = true)" test "$(pg_sql_local 'SELECT pg_is_in_recovery()')" == t

  log_step "WAL receiver and replay"
  check "WAL receiver status = streaming" test "$(pg_sql_local 'SELECT status FROM pg_stat_wal_receiver')" == streaming
  check "WAL receiver connected to the leader ($PEER_IP)" test "$(pg_sql_local 'SELECT sender_host FROM pg_stat_wal_receiver')" == "$PEER_IP"
  check "WAL replay position is reported" test -n "$(pg_sql_local 'SELECT pg_last_wal_replay_lsn()')"
  pg_sql_local "SELECT status, sender_host, slot_name, written_lsn, flushed_lsn, pg_last_wal_replay_lsn() AS replay_lsn, latest_end_time FROM pg_stat_wal_receiver" || true

  log_step "Leader side: sender, slot and lag"
  check "Leader lists $ME_NAME as a streaming standby (pg_stat_replication)" test "$(pg_sql_remote "$PEER_IP" "SELECT state FROM pg_stat_replication WHERE application_name = '$ME_NAME'")" == streaming
  check "Replication slot '$slot' exists and is active on the leader" test "$(pg_sql_remote "$PEER_IP" "SELECT active FROM pg_replication_slots WHERE slot_name = '$slot'")" == t
  lag="$(pg_sql_remote "$PEER_IP" "SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) FROM pg_stat_replication WHERE application_name = '$ME_NAME'" || echo unknown)"
  log_info "Replication lag (leader current WAL - replica replay): ${lag} bytes"
  check "Replication lag <= maximum_lag_on_failover ($PATRONI_MAX_LAG_ON_FAILOVER bytes)" test "${lag%.*}" -le "$PATRONI_MAX_LAG_ON_FAILOVER"

  log_step "Data consistency (marker row written on the leader)"
  token="$(date +%s)-$RANDOM"
  if pg_sql_remote "$PEER_IP" "CREATE SCHEMA IF NOT EXISTS pgha_check;
    CREATE TABLE IF NOT EXISTS pgha_check.replication_marker (member text PRIMARY KEY, token text NOT NULL, updated_at timestamptz NOT NULL DEFAULT now());
    INSERT INTO pgha_check.replication_marker (member, token) VALUES ('$ME_NAME', '$token')
    ON CONFLICT (member) DO UPDATE SET token = EXCLUDED.token, updated_at = now();" >/dev/null; then
    marker_written=1
  fi
  check "Marker row written on the leader" test "$marker_written" == 1
  marker_visible() { [[ "$(pg_sql_local "SELECT token FROM pgha_check.replication_marker WHERE member = '$ME_NAME'" 2>/dev/null)" == "$token" ]]; }
  check "Marker row replicated to this standby" wait_until 30 "marker row visible on $ME_NAME" marker_visible
}
