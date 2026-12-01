#!/usr/bin/env bash
# Offline unit fixtures only: real shell implementation, mocked read-only RPM/repo state.
# No installation, services, network or cluster data changes.
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/../server-scripts/common/postgres.sh"
die() { printf '%s\n' "$1" >&2; exit "${2:-1}"; }
log_info() { :; }; log_ok() { :; }; log_warn() { :; }
passed=0
pass() { passed=$((passed + 1)); printf 'PASS %02d %s\n' "$passed" "$1"; }
reject() { if ( "$@" ); then echo 'FAIL: expected rejection' >&2; exit 1; fi; }
PG_VERSION=18; PG_BIN_DIR=/usr/edb/as18/bin
pg_validate_edition_config
[[ "$PG_EDITION" == edb && "$PG_EXACT_VERSION" == 18.7.0 && "$PATRONI_RPM_PACKAGE" == edb-patroni ]]
[[ "$(pg_server_binary)" == /usr/edb/as18/bin/edb-postgres ]]
pass 'EDB path infers exact edition/version/vendor package and real executable'
pg_require_version 18.7.0
reject pg_require_version 18.6.0
reject pg_require_version 17.12
pass 'exact version rejects minor and major drift'
reject bash -c 'source "$1"; die() { exit 2; }; PG_VERSION=18 PG_BIN_DIR=/usr/edb/as18/bin PG_EDITION=community pg_validate_edition_config' probe "$(dirname "$(readlink -f "$0")")/../server-scripts/common/postgres.sh"
pass 'community edition cannot claim the EDB binary path'
if (PG_SOURCE=/media/edb.rpm; pg_validate_edition_config); then exit 1; fi
pass 'local EDB media fails closed rather than extracting binaries'
if (PATRONI_SOURCE=/media/wheels; pg_validate_edition_config); then exit 1; fi
pass 'EDB rejects implicit wheel installation'
(
  unset PG_EDITION PG_EXACT_VERSION PATRONI_RPM_PACKAGE
  PG_VERSION=17; PG_BIN_DIR=/opt/postgresql/17/bin
  pg_validate_edition_config
  [[ "$PG_EDITION" == community && -z "$PG_EXACT_VERSION" && "$PATRONI_RPM_PACKAGE" == patroni ]]
  [[ "$(pg_server_binary)" == /opt/postgresql/17/bin/postgres ]]
)
pass 'legacy community17 retains major-only behavior'
OS_MAJOR=9; ARCH=x86_64; fixture_installed=''; fixture=valid
rpm() { [[ "$1" == -qa ]] || exit 99; printf '%s\n' "$fixture_installed"; }
dnf() {
  [[ "$*" == '-q repoquery --available --qf '* ]] || { echo 'unexpected mutation' >&2; exit 99; }
  local name="${!#}" release=1.el9 arch=x86_64 version=18.7.0
  name="${name%-18.7.0}"
  case "$fixture:$name" in
    absent:edb-as18-server-core) return 0 ;;
    mixed:edb-as18-server-client) release=2.el9 ;;
    wrongarch:*) arch=aarch64 ;;
    wrongversion:*) version=18.6.0 ;;
  esac
  printf '%s|%s|%s|%s|0\n' "$name" "$version" "$release" "$arch"
  [[ "$fixture" != ambiguous ]] || printf '%s|18.7.0|2.el9|x86_64|0\n' "$name"
  return 0
}
pg_edb_repository_plan
[[ ${#PG_EDB_NAMES[@]} == 9 && ${#PG_EDB_SPECS[@]} == 9 ]]
[[ "${PG_EDB_SPECS[0]}" == edb-as18-server-0:18.7.0-1.el9.x86_64 ]]
pass 'all nine components resolve to exact matching transaction specs'
for fixture in absent mixed wrongarch wrongversion ambiguous; do
  reject pg_edb_repository_plan
  pass "repository rejects $fixture set before any mutation"
done
fixture=valid
fixture_installed='postgresql18-server|18.7|1PGDG.rhel9|x86_64|0'
reject pg_edb_repository_plan
pass 'installed community server blocks EDB replacement'
fixture_installed='edb-as18-server-core|18.6.0|1.el9|x86_64|0'
reject pg_edb_repository_plan
pass 'installed differing EDB version blocks automatic upgrade'
fixture_installed=$'bash|5.1.8|1.el9|x86_64|0\nedb-as18-server-core|18.7.0|1.el9|x86_64|0'
pg_edb_repository_plan
[[ " ${PG_EDB_EXCLUDES[*]} " == *' --exclude=bash '* ]]
pass 'installed matching EDB retained; unrelated installed packages excluded from upgrades'
systemctl() { [[ "$*" == 'is-active --quiet edb-as-18.service' ]]; }
reject pg_guard_package_service
pass 'active unmanaged package service is never stopped or adopted'
printf 'RESULT: %s offline EDB adapter fixtures passed (not runtime HA evidence)\n' "$passed"