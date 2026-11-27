#!/usr/bin/env bash
# source-validation-test.sh - software source path checks of configure.sh and deploy.sh.
# Runs ON THE ADMINISTRATION SERVER of the simulation (called by simulate.sh, test S02).
# Every case runs configure.sh --non-interactive with one software path changed:
#   - invalid paths (missing, empty, wrong type, incomplete, wrong version, damaged download,
#     checksum mismatch, wrong certificate/key) must be rejected with exit code 2 and a clear
#     message, and NO configuration file may be written
#   - valid local paths must be accepted
# Finally deploy.sh must refuse (exit 2, before any SSH connection) a configuration whose
# software path was removed after configure.sh accepted it.
# Usage: bash source-validation-test.sh ETCD_VERSION PATRONI_VERSION
set -Euo pipefail

ETCD_VERSION="${1:?ETCD_VERSION}"
PATRONI_VERSION="${2:?PATRONI_VERSION}"
PS="$(cd "$(dirname "$0")/.." && pwd)"
ANSWERS="$PS/simulation/sim-answers.env"
WHEELS=/root/media/patroni-wheels
case "$(uname -m)" in aarch64) ETCD_FILE="etcd-v$ETCD_VERSION-linux-arm64.tar.gz" ;; *) ETCD_FILE="etcd-v$ETCD_VERSION-linux-amd64.tar.gz" ;; esac
ETCD_ARCHIVE="/root/media/etcd/$ETCD_FILE"
[[ -f "$ETCD_ARCHIVE" && -d "$WHEELS" ]] || { echo "local media missing ($ETCD_ARCHIVE, $WHEELS)"; exit 1; }

T=/root/source-validation
rm -rf "$T"
mkdir -p "$T/cfg"
cd "$T"
PASS=0
FAIL=0
N=0

rpm_magic() { printf '\xed\xab\xee\xdb' > "$1"; head -c 200 /dev/urandom >> "$1"; }

make_tls() {   # DIR : CA + server/etcd/etcd-client certificates signed by it
  local d="$1" n
  mkdir -p "$d"
  openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=test-ca \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
    -keyout "$d/ca.key" -out "$d/ca.crt" 2>/dev/null
  for n in server etcd etcd-client; do
    openssl req -newkey rsa:2048 -nodes -subj "/CN=$n" -keyout "$d/$n.key" -out "$d/$n.csr" 2>/dev/null
    openssl x509 -req -in "$d/$n.csr" -CA "$d/ca.crt" -CAkey "$d/ca.key" -CAcreateserial -days 30 -out "$d/$n.crt" 2>/dev/null
    rm -f "$d/$n.csr"
  done
}

# ---------------------------------------------------------------- fixtures
mkdir -p empty-dir
mkdir -p pg-rpm-incomplete && rpm_magic pg-rpm-incomplete/postgresql17-server-17.6-1PGDG.rhel9.x86_64.rpm
mkdir -p pg-rpm-damaged && for p in postgresql17 postgresql17-libs postgresql17-server; do
  echo "not an rpm" > "pg-rpm-damaged/$p-17.6-1PGDG.rhel9.x86_64.rpm"; done
mkdir -p pg-rpm-ok && for p in postgresql17 postgresql17-libs postgresql17-server postgresql17-contrib; do
  rpm_magic "pg-rpm-ok/$p-17.6-1PGDG.rhel9.x86_64.rpm"; done
rpm_magic single-postgresql17-server-17.6-1PGDG.rhel9.x86_64.rpm
mkdir -p postgresql-16.4/src/backend && echo "PACKAGE_VERSION='16.4'" > postgresql-16.4/configure
tar -czf postgresql-16.4.tar.gz postgresql-16.4
mkdir -p postgresql-17.6/src/backend && echo "PACKAGE_VERSION='17.6'" > postgresql-17.6/configure
tar -czf postgresql-17.6.tar.gz postgresql-17.6
head -c 4096 /dev/urandom > damaged-postgresql.tar.gz
mkdir -p pg-binaries-incomplete/bin && touch pg-binaries-incomplete/bin/postgres
mkdir -p wheels-other-version && cp "$WHEELS"/*.whl wheels-other-version/ && rm -f wheels-other-version/patroni-*.whl
cp "$WHEELS"/patroni-"$PATRONI_VERSION"-*.whl "wheels-other-version/patroni-4.0.0-py3-none-any.whl"
mkdir -p wheels-no-psycopg && cp "$WHEELS"/*.whl wheels-no-psycopg/ && rm -f wheels-no-psycopg/psycopg_binary-*.whl
mkdir -p etcd-wrong-version && cp "$ETCD_ARCHIVE" "etcd-wrong-version/${ETCD_FILE/v$ETCD_VERSION/v3.5.0}"
mkdir -p etcd-truncated && head -c 1048576 "$ETCD_ARCHIVE" > "etcd-truncated/$ETCD_FILE"
mkdir -p etcd-bad-checksum && cp "$ETCD_ARCHIVE" etcd-bad-checksum/ \
  && printf '%064d  %s\n' 0 "$ETCD_FILE" > etcd-bad-checksum/SHA256SUMS
mkdir -p etcd-ok && cp "$ETCD_ARCHIVE" /root/media/etcd/SHA256SUMS etcd-ok/
mkdir -p rpm-keepalived-only && rpm_magic rpm-keepalived-only/keepalived-2.2.8-6.el9.x86_64.rpm
mkdir -p rpm-haproxy-ok && rpm_magic rpm-haproxy-ok/haproxy-2.8.14-1.el9.x86_64.rpm && rpm_magic rpm-haproxy-ok/socat-1.7.4.1-6.el9.x86_64.rpm
rpm_magic haproxy-2.8.14-1.el9.x86_64.rpm
mkdir -p tls-incomplete && make_tls tls-incomplete && rm -f tls-incomplete/etcd-client.key
make_tls tls-wrong-key && openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out tls-wrong-key/server.key 2>/dev/null
make_tls tls-ok

# ---------------------------------------------------------------- cases
run_case() {   # EXPECT(reject|accept) DESCRIPTION EXPECTED_TEXT KEY=VALUE...
  local expect="$1" desc="$2" text="$3" cfg out rc=0 ok=1
  shift 3
  N=$((N + 1))
  cfg="$T/cfg/case-$N.conf"
  out="$(bash "$PS/configure.sh" --config "$cfg" --non-interactive --env-file "$ANSWERS" \
         ETCD_SOURCE="$ETCD_ARCHIVE" "$@" 2>&1)" || rc=$?
  if [[ $expect == reject ]]; then
    [[ $rc == 2 && ! -e "$cfg" ]] || ok=0
  else
    [[ $rc == 0 && -f "$cfg" ]] || ok=0
  fi
  grep -qF -- "$text" <<< "$out" || ok=0
  if (( ok )); then PASS=$((PASS + 1)); r=PASS; else FAIL=$((FAIL + 1)); r=FAIL; fi
  printf '%-4s | %-6s | exit %s | %s | %s\n' "$r" "$expect" "$rc" "$desc" "$*"
  printf '       message: %s\n' "$(grep -F -- "$text" <<< "$out" | head -n 1 | sed 's/^ *//' | cut -c1-240)"
  [[ $r == PASS ]] || printf '%s\n' "$out" | sed 's/^/       | /'
}

echo "Result | Expect | Exit | Case | Setting"
echo "-------+--------+------+------+--------"
run_case reject "path does not exist"                "does not exist on this server" PG_SOURCE=/root/no-such-dir/postgresql
run_case reject "relative path that does not exist"  "does not exist on this server" PG_SOURCE=media/postgresql
run_case reject "empty directory"                    "contains no PostgreSQL RPMs"   PG_SOURCE="$T/empty-dir"
run_case reject "single .rpm instead of directory"   "a single .rpm file is not enough" PG_SOURCE="$T/single-postgresql17-server-17.6-1PGDG.rhel9.x86_64.rpm"
run_case reject "RPM directory incomplete"           "missing: postgresql17-libs postgresql17" PG_SOURCE="$T/pg-rpm-incomplete"
run_case reject "RPM files damaged"                  "not valid RPM files"           PG_SOURCE="$T/pg-rpm-damaged"
run_case reject "source code of wrong version"       "is PostgreSQL 16.4, but PG_VERSION=17" PG_SOURCE="$T/postgresql-16.4"
run_case reject "source archive of wrong version"    "is PostgreSQL 16.4, but PG_VERSION=17" PG_SOURCE="$T/postgresql-16.4.tar.gz"
run_case reject "damaged archive"                    "cannot be read as a tar archive" PG_SOURCE="$T/damaged-postgresql.tar.gz"
run_case reject "binaries incomplete"                "missing: bin/initdb"           PG_SOURCE="$T/pg-binaries-incomplete"
run_case reject "wheel directory without wheels"     "contains no Python wheel"      PATRONI_SOURCE="$T/empty-dir"
run_case reject "wheels of another Patroni version"  "has no wheel for Patroni $PATRONI_VERSION" PATRONI_SOURCE="$T/wheels-other-version"
run_case reject "dependency wheel missing"           "missing the wheel(s) of: psycopg_binary" PATRONI_SOURCE="$T/wheels-no-psycopg"
run_case reject "etcd archive of another version"    "expected the release archive etcd-v$ETCD_VERSION" ETCD_SOURCE="$T/etcd-wrong-version/${ETCD_FILE/v$ETCD_VERSION/v3.5.0}"
run_case reject "etcd archive truncated"             "cannot be read as a .tar.gz archive" ETCD_SOURCE="$T/etcd-truncated/$ETCD_FILE"
run_case reject "etcd checksum mismatch"             "does not match"                ETCD_SOURCE="$T/etcd-bad-checksum/$ETCD_FILE"
run_case reject "HAProxy directory without haproxy"  "contains no haproxy RPM"       HAPROXY_SOURCE="$T/rpm-keepalived-only"
run_case reject "Keepalived source is another RPM"   "expected the keepalived RPM"   KEEPALIVED_SOURCE="$T/haproxy-2.8.14-1.el9.x86_64.rpm"
run_case reject "TLS directory incomplete"           "is missing (or has empty/unreadable): etcd-client.key" TLS_SOURCE_DIR="$T/tls-incomplete"
run_case reject "TLS key does not match certificate" "server.key does not belong to server.crt" TLS_SOURCE_DIR="$T/tls-wrong-key"
run_case accept "valid sources (wheels, etcd + SHA256SUMS)" "PATRONI_SOURCE: content verified" ETCD_SOURCE="$T/etcd-ok/$ETCD_FILE"
run_case accept "valid PostgreSQL RPM directory"     "PG_SOURCE: content verified"   PG_SOURCE="$T/pg-rpm-ok"
run_case accept "valid PostgreSQL source archive"    "PG_SOURCE: content verified"   PG_SOURCE="$T/postgresql-17.6.tar.gz"
run_case accept "valid HAProxy RPM directory"        "HAPROXY_SOURCE: content verified" HAPROXY_SOURCE="$T/rpm-haproxy-ok"
run_case accept "valid TLS directory"                "TLS_SOURCE_DIR: content verified" TLS_SOURCE_DIR="$T/tls-ok"

# ---------------------------------------------------------------- deploy.sh re-check
# The path was valid when configure.sh ran and is removed afterwards.
N=$((N + 1))
mkdir -p "$T/etcd-later-removed" && cp "$ETCD_ARCHIVE" "$T/etcd-later-removed/"
cfg="$T/cfg/deploy-recheck.conf"
rc=0
bash "$PS/configure.sh" --config "$cfg" --non-interactive --env-file "$ANSWERS" \
  ETCD_SOURCE="$T/etcd-later-removed/$ETCD_FILE" >/dev/null 2>&1 || rc=$?
rm -rf "$T/etcd-later-removed"
out=""
if [[ $rc == 0 ]]; then
  out="$(bash "$PS/deploy.sh" --config "$cfg" --validate-only 2>&1)" || rc=$?
else
  rc="configure-$rc"
fi
if [[ $rc == 2 ]] && grep -qF "does not exist on this server" <<< "$out" && ! grep -q 'SSH connectivity' <<< "$out"; then
  PASS=$((PASS + 1)); r=PASS
else
  FAIL=$((FAIL + 1)); r=FAIL
fi
printf '%-4s | reject | exit %s | deploy.sh: source removed after configure.sh | ETCD_SOURCE=%s\n' "$r" "$rc" "$T/etcd-later-removed/$ETCD_FILE"
printf '       message: %s\n' "$(grep -E 'ETCD_SOURCE:|nothing was changed' <<< "$out" | sed 's/^.*\] //' | tr '\n' ' ' | cut -c1-300)"
[[ $r == PASS ]] || printf '%s\n' "$out" | sed 's/^/       | /'

echo
echo "SOURCE-VALIDATION: $PASS passed, $FAIL failed ($N cases)"
cd /
rm -rf "$T"
[[ $FAIL == 0 ]]
