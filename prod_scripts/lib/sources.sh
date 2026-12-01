#!/usr/bin/env bash
# sources.sh - software source checks shared by configure.sh and deploy.sh.
# A software source is a path on the ADMINISTRATION SERVER (where deploy.sh runs). deploy.sh
# copies it to the servers that need it and the server scripts install from that copy.
# An empty source means: the server downloads the software from the internet itself
# (PGDG repository, PyPI, GitHub releases, dnf repositories).

#
# A configured path may not exist, may be incomplete or may contain the wrong version. The checks
# below therefore look at the CONTENT of the path. configure.sh rejects a bad path when it is
# entered and deploy.sh checks every path again before any server is touched, so a wrong path
# never fails half-way through an installation.

# source_problem KIND PATH [ARG]
# Prints why PATH cannot be used and returns 1. Prints nothing and returns 0 when PATH is usable
# or empty (empty = download from the internet).
#   KIND    ARG                       expected content of PATH
#   pg      PostgreSQL major version  directory with the PGDG RPMs (server, libs, client), PostgreSQL
#                                     source code or prebuilt binaries (directory or .tar archive)
#   wheels  Patroni version           directory with the patroni-<version> wheel and its dependencies
#   etcd    etcd version              official release archive etcd-v<version>-linux-<arch>.tar.gz
#   rpm     package name              the package's .rpm file, or a directory that contains it
#   tls     required file names       directory with the certificates and keys (checked with openssl)
source_problem() {
  local kind="$1" p="$2" arg="${3:-}" base
  [[ -z "$p" ]] && return 0
  [[ "$p" == /* ]] || { echo "must be an absolute path"; return 1; }
  if [[ ! -e "$p" ]]; then
    echo "$p does not exist on this server - enter an existing path, or leave it empty to download from the internet"
    return 1
  fi
  [[ -f "$p" || -d "$p" ]] || { echo "$p is neither a regular file nor a directory"; return 1; }
  [[ -r "$p" ]] || { echo "$p is not readable by user $(id -un)"; return 1; }
  [[ ! -d "$p" || -x "$p" ]] || { echo "directory $p cannot be opened by user $(id -un)"; return 1; }
  [[ ! -f "$p" || -s "$p" ]] || { echo "$p is an empty file"; return 1; }
  case "$(cd "$(dirname "$p")" && pwd -P)/" in
    /opt/pgha/*) echo "$p is inside /opt/pgha, which deploy.sh replaces on the servers - keep the software somewhere else"; return 1 ;;
  esac
  base="$(basename "$p")"
  [[ "$base" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || { echo "name '$base' may only contain letters, digits and . _ + -"; return 1; }
  case "$kind" in
    pg)     pg_source_problem "$p" "$arg" ;;
    wheels) wheels_problem "$p" "$arg" ;;
    etcd)   etcd_archive_problem "$p" "$arg" ;;
    rpm)    rpm_problem "$p" "$arg" ;;
    tls)    tls_problem "$p" "$arg" ;;
    *)      echo "unknown source kind '$kind'"; return 1 ;;
  esac
}

# is_rpm_file FILE : true when FILE starts with the RPM lead magic (ed ab ee db).
is_rpm_file() { [[ "$(head -c 4 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')" == edabeedb ]]; }

# pg_rpms_problem MAJOR DIR RPM_FILE_NAMES... : the PGDG packages needed for an offline installation.
pg_rpms_problem() {
  local major="$1" dir="$2" n need found missing=() bad=()
  shift 2
  for need in server libs client; do
    found=0
    for n in "$@"; do
      if [[ $need == client ]]; then
        [[ "$n" == postgresql"$major"-[0-9]*.rpm ]] && found=1
      else
        [[ "$n" == postgresql"$major"-"$need"-[0-9]*.rpm ]] && found=1
      fi
    done
    (( found )) || missing+=("postgresql$major$([[ $need == client ]] || echo "-$need")")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    echo "the PostgreSQL RPMs are incomplete for PG_VERSION=$major - missing: ${missing[*]} (found: $(printf '%s ' "$@" | cut -c1-200))"
    return 1
  fi
  if [[ -n "$dir" ]]; then
    for n in "$@"; do is_rpm_file "$dir/$n" || bad+=("$n"); done
    [[ ${#bad[@]} -eq 0 ]] || { echo "not valid RPM files (damaged download?): ${bad[*]}"; return 1; }
  fi
  return 0
}

pg_version_problem() {   # FOUND_VERSION MAJOR WHAT
  [[ "$1" =~ ^([0-9]+) ]] || { echo "cannot read the PostgreSQL version of the $3"; return 1; }
  [[ "${BASH_REMATCH[1]}" == "$2" ]] && return 0
  echo "the $3 is PostgreSQL $1, but PG_VERSION=$2"
  return 1
}

PG_BINARIES=(postgres initdb pg_ctl pg_controldata pg_basebackup pg_rewind psql)

pg_source_problem() {   # PATH MAJOR
  local p="$1" major="$2" raw list top prefix="" rel v member b missing=() names=() f
  if [[ -d "$p" ]]; then
    if compgen -G "$p/*.rpm" >/dev/null; then
      for f in "$p"/*.rpm; do names+=("$(basename "$f")"); done
      pg_rpms_problem "$major" "$p" "${names[@]}"
      return
    fi
    if [[ -f "$p/configure" && -d "$p/src/backend" ]]; then
      v="$(sed -n "s/^PACKAGE_VERSION='\([^']*\)'.*/\1/p" "$p/configure")"
      pg_version_problem "$v" "$major" "source code in $p"
      return
    fi
    if [[ -e "$p/bin/postgres" ]]; then
      for b in "${PG_BINARIES[@]}"; do [[ -f "$p/bin/$b" ]] || missing+=("bin/$b"); done
      [[ ${#missing[@]} -eq 0 ]] || { echo "the PostgreSQL binaries in $p are incomplete - missing: ${missing[*]}"; return 1; }
      return 0
    fi
    echo "$p contains no PostgreSQL RPMs (*.rpm), source code (configure + src/backend) or binaries (bin/postgres)"
    return 1
  fi
  case "$p" in
    *.rpm)
      echo "a single .rpm file is not enough - give the DIRECTORY that contains the postgresql$major, postgresql$major-libs and postgresql$major-server RPMs"
      return 1 ;;
    *.tar|*.tar.gz|*.tgz|*.tar.bz2|*.tar.xz) ;;
    *) echo "expected a directory or a .tar, .tar.gz, .tgz, .tar.bz2 or .tar.xz archive"; return 1 ;;
  esac
  raw="$(tar -tf "$p" 2>/dev/null)" || { echo "$p cannot be read as a tar archive (damaged or incomplete download?)"; return 1; }
  list="$(sed -e 's#^\./##' -e '/^$/d' <<< "$raw")"
  [[ -n "$list" ]] || { echo "the archive $p is empty"; return 1; }
  # the server scripts use the single top-level directory of the archive when there is one
  top="$(cut -d/ -f1 <<< "$list" | sort -u)"
  if [[ "$(wc -l <<< "$top")" == 1 ]] && awk -v t="$top/" 'index($0, t) == 1 && length($0) > length(t) {f = 1} END {exit !f}' <<< "$list"; then
    prefix="$top/"
  fi
  rel="$(awk -v pre="$prefix" 'index($0, pre) == 1 {print substr($0, length(pre) + 1)}' <<< "$list")"
  if grep -Eq '^[^/]+\.rpm$' <<< "$rel"; then
    mapfile -t names < <(grep -E '^[^/]+\.rpm$' <<< "$rel")
    pg_rpms_problem "$major" "" "${names[@]}"
    return
  fi
  if grep -qx 'configure' <<< "$rel" && grep -q '^src/backend/' <<< "$rel"; then
    member="$(awk -v want="${prefix}configure" '{n = $0; sub(/^\.\//, "", n); if (n == want) {print; exit}}' <<< "$raw")"
    v="$(tar -xOf "$p" "$member" 2>/dev/null | sed -n "s/^PACKAGE_VERSION='\([^']*\)'.*/\1/p")"
    pg_version_problem "$v" "$major" "source code in $(basename "$p")"
    return
  fi
  if grep -qx 'bin/postgres' <<< "$rel"; then
    for b in "${PG_BINARIES[@]}"; do grep -qx "bin/$b" <<< "$rel" || missing+=("bin/$b"); done
    [[ ${#missing[@]} -eq 0 ]] || { echo "the PostgreSQL binaries in $(basename "$p") are incomplete - missing: ${missing[*]}"; return 1; }
    return 0
  fi
  echo "the archive $(basename "$p") contains no PostgreSQL RPMs, source code (configure + src/backend) or binaries (bin/postgres)"
  return 1
}

wheels_problem() {   # DIR PATRONI_VERSION
  local d="$1" ver="$2" w missing=() bad=() other
  [[ -d "$d" ]] || { echo "expected a directory containing Python wheel (.whl) files"; return 1; }
  compgen -G "$d/*.whl" >/dev/null || { echo "$d contains no Python wheel (.whl) files"; return 1; }
  if ! compgen -G "$d/patroni-$ver-*.whl" >/dev/null; then
    other="$(cd "$d" && ls -1 patroni-*.whl 2>/dev/null | tr '\n' ' ')"
    echo "$d has no wheel for Patroni $ver (patroni-$ver-*.whl)${other:+ - found: $other}"
    return 1
  fi
  # patroni[etcd3,psycopg3] needs these packages besides its pure-Python dependencies
  for w in psycopg psycopg_binary python_etcd; do
    compgen -G "$d/$w-[0-9]*.whl" >/dev/null || missing+=("$w")
  done
  [[ ${#missing[@]} -eq 0 ]] || { echo "$d is missing the wheel(s) of: ${missing[*]} (build them with: pip wheel 'patroni[etcd3,psycopg3]==$ver')"; return 1; }
  for w in "$d"/*.whl; do [[ "$(head -c 2 "$w" 2>/dev/null)" == PK ]] || bad+=("$(basename "$w")"); done
  [[ ${#bad[@]} -eq 0 ]] || { echo "not valid wheel (zip) files (damaged download?): ${bad[*]}"; return 1; }
  return 0
}

etcd_archive_problem() {   # FILE ETCD_VERSION
  local f="$1" ver="$2" base list b missing=() sums line
  base="$(basename "$f")"
  if [[ ! -f "$f" || ( "$base" != "etcd-v$ver-linux-amd64.tar.gz" && "$base" != "etcd-v$ver-linux-arm64.tar.gz" ) ]]; then
    echo "expected the release archive etcd-v$ver-linux-amd64.tar.gz (or -arm64) for ETCD_VERSION=$ver"
    return 1
  fi
  list="$(tar -tzf "$f" 2>/dev/null)" || { echo "$f cannot be read as a .tar.gz archive (damaged or incomplete download?)"; return 1; }
  for b in etcd etcdctl etcdutl; do grep -qxF "${base%.tar.gz}/$b" <<< "$list" || missing+=("$b"); done
  [[ ${#missing[@]} -eq 0 ]] || { echo "$base does not contain: ${missing[*]} - not an etcd release archive"; return 1; }
  sums="$(dirname "$f")/SHA256SUMS"
  if [[ -f "$sums" ]]; then
    line="$(awk -v b="$base" '$2 == b || $2 == "*" b' "$sums" | head -n 1)"
    [[ -n "$line" ]] || { echo "$sums has no checksum for $base"; return 1; }
    (cd "$(dirname "$f")" && sha256sum -c --status <<< "$line") \
      || { echo "the SHA256 checksum of $base does not match $sums (damaged or incomplete download)"; return 1; }
  fi
  return 0
}

rpm_problem() {   # PATH PACKAGE
  local p="$1" pkg="$2" f found=()
  if [[ -f "$p" ]]; then
    [[ "$(basename "$p")" == "$pkg"-[0-9]*.rpm ]] || { echo "expected the $pkg RPM ($pkg-<version>.rpm) or a directory that contains it"; return 1; }
    is_rpm_file "$p" || { echo "$p is not a valid RPM file (damaged download?)"; return 1; }
    return 0
  fi
  compgen -G "$p/*.rpm" >/dev/null || { echo "$p contains no .rpm files"; return 1; }
  for f in "$p/$pkg"-[0-9]*.rpm; do [[ -f "$f" ]] && found+=("$f"); done
  [[ ${#found[@]} -gt 0 ]] || { echo "$p contains no $pkg RPM ($pkg-<version>.rpm)"; return 1; }
  for f in "$p"/*.rpm; do is_rpm_file "$f" || { echo "$(basename "$f") is not a valid RPM file (damaged download?)"; return 1; }; done
  return 0
}

# tls_required_files PG_SSL_ENABLED ETCD_TLS_ENABLED -> space separated certificate/key file names
tls_required_files() {
  local f=()
  [[ "$1" == yes ]] && f+=(ca.crt server.crt server.key)
  [[ "$2" == yes ]] && f+=(ca.crt etcd.crt etcd.key etcd-client.crt etcd-client.key)
  [[ ${#f[@]} -gt 0 ]] && printf '%s\n' "${f[@]}" | sort -u | tr '\n' ' '
  return 0
}

tls_problem() {   # DIR "REQUIRED FILE NAMES"
  local d="$1" f missing=() bad=() pair
  [[ -d "$d" ]] || { echo "expected a directory"; return 1; }
  [[ -n "${2// /}" ]] || return 0   # TLS is disabled: nothing is taken from this directory
  command -v openssl >/dev/null 2>&1 || { echo "openssl is required to check the certificates"; return 1; }
  for f in $2; do [[ -s "$d/$f" && -r "$d/$f" ]] || missing+=("$f"); done
  [[ ${#missing[@]} -eq 0 ]] || { echo "$d is missing (or has empty/unreadable): ${missing[*]}"; return 1; }
  for f in $2; do
    case "$f" in
      *.crt)
        if ! openssl x509 -in "$d/$f" -noout 2>/dev/null; then bad+=("$f is not a PEM certificate")
        elif ! openssl x509 -in "$d/$f" -noout -checkend 0 >/dev/null 2>&1; then bad+=("$f has expired")
        fi ;;
      *.key)
        # -passin pass: makes an encrypted key fail instead of prompting for a passphrase
        openssl pkey -in "$d/$f" -noout -passin pass: 2>/dev/null || bad+=("$f is not an unencrypted PEM private key") ;;
    esac
  done
  [[ ${#bad[@]} -eq 0 ]] || { printf '%s; ' "${bad[@]}"; echo; return 1; }
  for pair in server etcd etcd-client; do
    [[ " $2 " == *" $pair.crt "* ]] || continue
    [[ "$(openssl x509 -in "$d/$pair.crt" -noout -pubkey 2>/dev/null)" == "$(openssl pkey -in "$d/$pair.key" -pubout -passin pass: 2>/dev/null)" ]] \
      || bad+=("$pair.key does not belong to $pair.crt")
    openssl verify -CAfile "$d/ca.crt" "$d/$pair.crt" >/dev/null 2>&1 || bad+=("$pair.crt is not signed by ca.crt")
  done
  [[ ${#bad[@]} -eq 0 ]] || { printf '%s; ' "${bad[@]}"; echo; return 1; }
  return 0
}

# pkg_dir_or_rpm PATH : true for an .rpm file or a directory that contains .rpm files.
pkg_dir_or_rpm() { [[ ( -f "$1" && "$1" == *.rpm ) ]] || { [[ -d "$1" ]] && compgen -G "$1/*.rpm" >/dev/null; }; }

# ---------------------------------------------------------------- PostgreSQL installation paths
# PG_BIN_DIR (where the PostgreSQL programs are installed) and PG_DATA_DIR (the database files)
# have wizard defaults; saved values and explicit overrides are validated identically.

# pg_source_kind PG_SOURCE -> repository | rpm | source | binaries | unknown
# repository = PG_SOURCE empty (PGDG download, or an existing installation in PG_BIN_DIR)
pg_source_kind() {
  local p="$1" rel top
  [[ -z "$p" ]] && { echo repository; return 0; }
  if [[ -d "$p" ]]; then
    if compgen -G "$p/*.rpm" >/dev/null; then echo rpm
    elif [[ -f "$p/configure" && -d "$p/src/backend" ]]; then echo source
    elif [[ -e "$p/bin/postgres" ]]; then echo binaries
    else echo unknown; fi
    return 0
  fi
  case "$p" in
    *.rpm) echo rpm; return 0 ;;
    *.tar|*.tar.gz|*.tgz|*.tar.bz2|*.tar.xz) ;;
    *) echo unknown; return 0 ;;
  esac
  rel="$(tar -tf "$p" 2>/dev/null | sed -e 's#^\./##' -e '/^$/d')" || { echo unknown; return 0; }
  top="$(cut -d/ -f1 <<< "$rel" | sort -u)"
  [[ "$(wc -l <<< "$top")" == 1 ]] && rel="$(sed -n "s#^$top/##p" <<< "$rel")"
  if grep -Eq '^[^/]+\.rpm$' <<< "$rel"; then echo rpm
  elif grep -qx 'configure' <<< "$rel" && grep -q '^src/backend/' <<< "$rel"; then echo source
  elif grep -qx 'bin/postgres' <<< "$rel"; then echo binaries
  else echo unknown; fi
}

# Directories that must never be used as (or contain) the PostgreSQL installation or data
# directory itself: they belong to the operating system or are replaced/cleaned automatically.
pg_reserved_dir_problem() {   # DIR
  local d="$1"
  case "$d" in
    /bin|/boot|/dev|/etc|/home|/lib|/lib64|/media|/mnt|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/usr/bin|/usr/lib|/usr/lib64|/usr/local|/usr/local/bin|/usr/sbin|/usr/share|/var|/var/lib|/var/log|/var/tmp)
      echo "$d is a system directory - use a dedicated directory, e.g. $d/postgresql/<version>/..."; return 1 ;;
    /tmp/*|/var/tmp/*|/run/*|/proc/*|/sys/*|/dev/*)
      echo "$d is on a temporary or virtual file system - its content can be lost; use persistent storage"; return 1 ;;
    /opt/pgha|/opt/pgha/*)
      echo "$d is inside /opt/pgha, which deploy.sh replaces on every server"; return 1 ;;
    /etc/*|/usr/bin/*|/usr/sbin/*|/bin/*|/sbin/*)
      echo "$d is inside a system directory - use a dedicated directory"; return 1 ;;
  esac
  return 0
}

# pg_bin_dir_problem BIN_DIR PG_SOURCE PG_VERSION
# Prints why BIN_DIR cannot be used and returns 1; prints nothing and returns 0 when it is fine.
pg_bin_dir_problem() {
  local d="$1" src="$2" major="$3" kind
  [[ -n "$d" ]] || { echo "required - enter the directory for the PostgreSQL programs (postgres, initdb, pg_ctl, psql ...), e.g. /usr/pgsql-$major/bin for RPM packages or /opt/postgresql/$major/bin for binaries"; return 1; }
  is_abs_path "$d" || { echo "an absolute path without spaces is required"; return 1; }
  [[ "$d" == */bin && "$d" != /bin && "$d" != /usr/bin && "$d" != /usr/local/bin ]] \
    || { echo "must be a dedicated directory ending in /bin, e.g. /opt/postgresql/$major/bin - its parent directory is the PostgreSQL installation directory"; return 1; }
  pg_reserved_dir_problem "${d%/bin}" || return 1
  kind="$(pg_source_kind "$src")"
  case "$kind" in
    rpm)
      [[ "$d" == "/usr/pgsql-$major/bin" ]] \
        || { echo "PG_SOURCE contains RPM packages, which always install into /usr/pgsql-$major/bin (the path is fixed inside the packages) - enter /usr/pgsql-$major/bin, or point PG_SOURCE to PostgreSQL binaries or source code to install into $d"; return 1; } ;;
  esac
  return 0
}

# pg_bin_dir_note BIN_DIR PG_SOURCE PG_VERSION -> one line describing how PostgreSQL gets into BIN_DIR
pg_bin_dir_note() {
  local d="$1" src="$2" major="$3"
  case "$(pg_source_kind "$src")" in
    repository)
      if [[ "$d" == /usr/edb/as18/bin && "$major" == 18 ]]; then
        echo "EDB Advanced Server 18 is installed from preconfigured signed RPM repositories into $d (exact version is enforced by PG_EXACT_VERSION; compatible installed software is preserved)"
      elif [[ "$d" == "/usr/pgsql-$major/bin" ]]; then
        echo "PostgreSQL $major is installed from the PGDG repository into $d (or used as is when already installed there)"
      else
        echo "PG_SOURCE is empty and $d is not the PGDG directory: PostgreSQL $major must ALREADY be installed in $d on both PostgreSQL servers (deploy.sh pre-flight checks it; nothing is downloaded)"
      fi ;;
    rpm)      echo "the RPM packages from $src are installed - programs in $d" ;;
    binaries) echo "the binaries from $src are copied into ${d%/bin} (programs in $d)" ;;
    source)   echo "PostgreSQL is built from the source code in $src and installed into ${d%/bin} (programs in $d)" ;;
    *)        echo "PostgreSQL programs in $d" ;;
  esac
}

# pg_dir_problem NAME DIR BIN_DIR [OTHER_NAME OTHER_DIR]
# Data / WAL directory checks: required, absolute, not a system directory, not inside the
# installation directory, and separate from OTHER_DIR (neither inside the other).
pg_dir_problem() {
  local name="$1" d="$2" bin="$3" other_name="${4:-}" other="${5:-}" prefix
  [[ -n "$d" ]] || { echo "required - enter the directory for the PostgreSQL database files, e.g. /data/postgresql/17/data or /pgdata/17/data (a dedicated file system is recommended)"; return 1; }
  is_abs_path "$d" || { echo "an absolute path without spaces is required"; return 1; }
  pg_reserved_dir_problem "$d" || return 1
  if [[ -n "$bin" ]]; then
    prefix="${bin%/bin}"
    if [[ "$d/" == "$prefix/"* || "$prefix/" == "$d/"* ]]; then
      echo "$d must not be inside the PostgreSQL installation directory $prefix (or contain it) - keep software and data apart"; return 1
    fi
  fi
  if [[ -n "$other" ]] && [[ "$d/" == "$other/"* || "$other/" == "$d/"* ]]; then
    echo "$name and $other_name ($other) must be separate directories (neither inside the other)"; return 1
  fi
  return 0
}
