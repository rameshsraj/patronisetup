#!/usr/bin/env bash
# PERSIST01 fixture, supplied on stdin only by persistence-test.ps1.
# No software backup, initdb, clone, rewind, volume deletion or recovery fallback.
# stdout is a small allowlisted projection; native errors stay private to the caller.
set -Eeuo pipefail
umask 077
export LC_ALL=C
mode=${1:?}; node=${2:?}; run=${3:?}
[[ $run =~ ^[0-9a-f]{32}$ ]]
case "$node" in
  etcd-node-01|etcd-node-02|etcd-node-03|pg-node-01|pg-node-02|haproxy-node-01|haproxy-node-02) ;;
  *) exit 2 ;;
esac
[[ $(id -u) == 0 && $(hostname) == "$node" ]]
stage="/root/.pgha-persist-$run"
controller=/root/patronisetup/prod_scripts
cmp() {
  [[ "$1" == -s && $# == 3 ]] || return 2
  [[ "$(sha256sum < "$2")" == "$(sha256sum < "$3")" ]]
}

# Canonical content + POSIX metadata manifest. Do not follow links or archive
# sockets, device nodes, hardlinks or executable software hidden in the controller.
# GNU tar preserves integer mtime, uid/gid, modes, ACLs and xattrs inside the tar;
# Windows never extracts it (and cannot silently translate Linux permissions).
archive_tool() {
  python3 - "$1" "$2" "$stage" <<'PY'
import hashlib, json, os, pathlib, stat, sys, tarfile
action, kind, stage = sys.argv[1:]
assert kind in ('ssh', 'controller')
base = pathlib.Path('/')
archive = pathlib.Path(stage) / (kind + '.tar')
def allowed(name):
    p = pathlib.PurePosixPath(name)
    assert not p.is_absolute() and '..' not in p.parts and str(p) == name
    if kind == 'controller':
        return name == 'root/patronisetup/prod_scripts' or name.startswith('root/patronisetup/prod_scripts/')
    return (name == 'root/.ssh' or name.startswith('root/.ssh/') or
            (p.parent == pathlib.PurePosixPath('etc/ssh') and
             p.name in {'ssh_host_' + t + '_key' + s for t in ('rsa','ecdsa','ed25519') for s in ('','.pub')}))
def digest_file(f, size):
    assert size <= 128 * 1024 * 1024
    h = hashlib.sha256(); first = True
    while True:
        b = f.read(1024 * 1024)
        if not b: break
        if first:
            assert not b.startswith((b'\x7fELF', b'MZ')), 'Software in private backup'
            first = False
        h.update(b)
    return h.hexdigest()
def safe_name(name):
    assert allowed(name)
    assert not any(c in name for c in '\n\r\x00')
    assert not name.lower().endswith(('.rpm','.whl','.tar','.tgz','.tar.gz','.tar.xz','.zip','.so','.a'))
def roots():
    if kind == 'controller': return [pathlib.Path('/root/patronisetup/prod_scripts')]
    keys = sorted(pathlib.Path('/etc/ssh').glob('ssh_host_*'))
    assert len(keys) >= 2
    assert pathlib.Path('/etc/ssh/ssh_host_ed25519_key').is_file()
    assert pathlib.Path('/root/.ssh/authorized_keys').is_file()
    return [pathlib.Path('/root/.ssh')] + keys
rows = []; total = 0
if action == 'disk':
    def visit(p):
        global total
        name = str(p.relative_to(base)); safe_name(name)
        s = p.lstat(); isdir = stat.S_ISDIR(s.st_mode)
        assert isdir or (stat.S_ISREG(s.st_mode) and s.st_nlink == 1)
        content = ''
        if not isdir:
            total += s.st_size
            with p.open('rb') as f: content = digest_file(f, s.st_size)
        rows.append([name, 'd' if isdir else 'f', s.st_uid, s.st_gid,
                     stat.S_IMODE(s.st_mode), int(s.st_mtime), content])
        if isdir:
            for child in sorted(p.iterdir()): visit(child)
    for root in roots(): visit(root)
elif action == 'tar':
    assert archive.is_file() and not archive.is_symlink()
    seen = set()
    with tarfile.open(archive, 'r:') as tf:
        for m in tf:
            name = m.name.rstrip('/'); safe_name(name)
            assert name not in seen; seen.add(name)
            assert m.isdir() or m.isfile()
            assert not m.issym() and not m.islnk()
            content = ''
            if m.isfile():
                total += m.size
                with tf.extractfile(m) as f: content = digest_file(f, m.size)
            rows.append([name, 'd' if m.isdir() else 'f', m.uid, m.gid, m.mode, int(m.mtime), content])
    assert rows
else: raise AssertionError('Unknown manifest action')
assert total <= 512 * 1024 * 1024
raw = json.dumps(sorted(rows), separators=(',',':')).encode()
print(json.dumps(dict(sha256=hashlib.sha256(raw).hexdigest(), entries=len(rows), bytes=total)))
PY
}

config_check() {
  [[ $node == pg-node-01 && -f $controller/pgha.conf && ! -L $controller/pgha.conf ]]
  [[ $(stat -c %a "$controller/pgha.conf") == 600 || $(stat -c %a "$controller/pgha.conf") == 400 ]]
  # This is the existing trusted controller configuration, never a new answer profile.
  source "$controller/pgha.conf"
  [[ $CLUSTER_NAME == pgha-edb18-test && $PG_EDITION == edb && $PG_VERSION == 18 && $PG_EXACT_VERSION == 18.7.0 ]]
  [[ $PG_PRIMARY_IP == 172.30.81.21 && $PG_SECONDARY_IP == 172.30.81.22 ]]
  [[ $ETCD_NODE_01_IP == 172.30.81.11 && $ETCD_NODE_02_IP == 172.30.81.12 && $ETCD_NODE_03_IP == 172.30.81.13 ]]
  [[ $HAPROXY_NODE_01_IP == 172.30.81.31 && $HAPROXY_NODE_02_IP == 172.30.81.32 && $VIP == 172.30.81.100 && $VIP_INTERFACE == eth0 ]]
  [[ $SSH_USER == root && ${SSH_PORT:-22} == 22 && $SSH_IDENTITY == /root/.ssh/id_ed25519 && -z ${SSH_PASSWORD:-} ]]
  [[ $PG_DATA_DIR == /pg/data && $PG_WAL_DIR == /pg/log/activelogs && $PG_BIN_DIR == /usr/edb/as18/bin && $PG_OS_USER == enterprisedb ]]
  [[ ${PG_PORT:-5432} == 5432 && ${PATRONI_REST_PORT:-8008} == 8008 && ${ETCD_CLIENT_PORT:-2379} == 2379 && ${ETCD_PEER_PORT:-2380} == 2380 ]]
  [[ ${ETCD_DATA_DIR:-/var/lib/etcd} == /var/lib/etcd && ${ETCD_CONF_DIR:-/etc/etcd} == /etc/etcd ]]
  [[ $PG_INSTALLED_BOTH == no && $PG_REPLICATION_CONFIGURED == no && $YUM_ONLY == yes ]]
  [[ ${BINARIES_AVAILABLE:-no} == no && -z ${BINARY_SOURCE_HOST:-} && -z ${BINARY_SOURCE_DIR:-} ]]
  [[ -z $PG_SOURCE && -z $PATRONI_SOURCE && -z $ETCD_SOURCE && -z $HAPROXY_SOURCE && -z $KEEPALIVED_SOURCE ]]
  [[ $PG_SSL_ENABLED == yes && $ETCD_TLS_ENABLED == yes && -z ${TLS_SOURCE_DIR:-} ]]
  [[ $PATRONI_RPM_PACKAGE == edb-patroni && $PATRONI_VERSION == 4.1.5 && $ETCD_VERSION == 3.7.4 ]]
  [[ -n $ETCD_CLUSTER_TOKEN && -n $PG_SUPERUSER_PASSWORD && -n $PG_REPLICATION_PASSWORD && -n $PATRONI_RESTAPI_PASSWORD ]]
  [[ -s /root/.ssh/id_ed25519 && -s /root/.ssh/id_ed25519.pub ]]
  for f in ca.crt ca.key server.crt server.key etcd.crt etcd.key etcd-client.crt etcd-client.key; do
    [[ -s $controller/generated/tls/$f && ! -L $controller/generated/tls/$f ]]
  done
  cmp -s "$controller/generated/tls/ca.crt" /etc/pgha/tls/ca.crt
}

case "$mode" in
  controller-check) config_check; echo OK ;;
  controller-secrets)
    # Hashes only, retained inside the private host evidence directory.
    cd "$controller"
    sha256sum pgha.conf generated/tls/{ca.crt,ca.key,server.crt,server.key,etcd.crt,etcd.key,etcd-client.crt,etcd-client.key}
    ;;
  controller-code)
    cd "$controller"
    find deploy.sh lib server-scripts -type f \( -name '*.sh' -o -name '*.example' \) -print0 | sort -z | xargs -0 sha256sum
    ;;
  ssh-manifest) archive_tool disk ssh ;;
  archive-hashes)
    cd "$stage"
    sha256sum ssh.tar
    [[ $node != pg-node-01 ]] || sha256sum controller.tar
    ;;
  etcd-config)
    [[ $node == etcd-* ]]
    # Regenerated normally, not restored as software or a custom service override.
    sha256sum /etc/etcd/etcd.conf.yml /etc/systemd/system/etcd.service
    ;;
  routes)
    [[ $node == pg-node-01 ]]
    source "$controller/pgha.conf"
    [[ $VIP == 172.30.81.100 && $PG_OS_USER == enterprisedb ]]
    unset PGSERVICE PGSERVICEFILE PGHOSTADDR
    export PGPASSWORD="$PG_SUPERUSER_PASSWORD" PGCONNECT_TIMEOUT=3
    export PGSSLMODE=verify-full PGSSLROOTCERT="$controller/generated/tls/ca.crt"
    export PGOPTIONS='-c statement_timeout=3000 -c lock_timeout=2000'
    for host in 172.30.81.100 172.30.81.31 172.30.81.32; do
      for port in 5000 5001; do
        expected=f; [[ $port != 5001 ]] || expected=t
        result=$(PGHOSTADDR="$host" timeout --kill-after=1 8 /usr/edb/as18/bin/psql -XAtq -w -v ON_ERROR_STOP=1 \
          -h 172.30.81.100 -p "$port" -U enterprisedb -d postgres -c 'SELECT pg_is_in_recovery();')
        [[ $result == "$expected" ]]
      done
    done
    echo ROUTES_OK
    ;;
  storage)
    python3 - "$node" <<'PY'
import hashlib, json, os, pathlib, sys
n = sys.argv[1]
if n.startswith('pg-'):
    paths = ['/pg/data','/pg/data/PG_VERSION','/pg/log/activelogs']
    assert pathlib.Path('/pg/data/PG_VERSION').read_text().strip() == '18'
    assert os.path.realpath('/pg/data/pg_wal') == '/pg/log/activelogs'
    assert any(pathlib.Path('/pg/log/activelogs').glob('[0-9A-F]' * 24))
else:
    assert n.startswith('etcd-')
    paths = ['/var/lib/etcd','/var/lib/etcd/member','/var/lib/etcd/member/wal','/var/lib/etcd/member/snap']
    assert pathlib.Path('/var/lib/etcd/member/snap/db').stat().st_size > 0
    assert any(pathlib.Path('/var/lib/etcd/member/wal').glob('*.wal'))
result = {}
for p in paths:
    assert os.path.realpath(p) == p
    s = os.stat(p)
    result[p] = dict(inode=str(s.st_ino), uid=s.st_uid, gid=s.st_gid)
if n.startswith('pg-'):
    result['PG_VERSION_SHA256'] = hashlib.sha256(pathlib.Path('/pg/data/PG_VERSION').read_bytes()).hexdigest()
print(json.dumps(result, sort_keys=True))
PY
    ;;
  repository-check)
    # Read-only cached metadata, not dnf install/makecache/download. This verifies
    # approved sources, NOT a promise that every OS dependency is available offline.
    python3 - <<'PY'
import configparser, glob, urllib.parse
allowed = {'baseos','appstream','extras','crb','pgha-verified-vendor-mirror'}
seen = set()
for file in glob.glob('/etc/yum.repos.d/*.repo'):
    c = configparser.ConfigParser(interpolation=None); c.read(file)
    for s in c.sections():
        if c.getboolean(s,'enabled',fallback=True):
            assert s in allowed and s not in seen
            seen.add(s)
            assert c.getboolean(s,'gpgcheck',fallback=False)
            if s == 'pgha-verified-vendor-mirror':
                assert c.get(s,'baseurl') == 'file:///vendor-rpms'
                assert set(c.get(s,'gpgkey').split()) == {
                    'file:///vendor-rpms/edb-signing-key.asc', 'file:///vendor-rpms/pgdg-signing-key.asc'}
            else:
                urls = []
                for key in ('baseurl','mirrorlist','metalink'):
                    urls += c.get(s,key,fallback='').split()
                assert urls
                for url in urls:
                    parsed = urllib.parse.urlparse(url)
                    assert parsed.scheme in ('http','https')
                    assert parsed.hostname in ('mirrors.rockylinux.org','dl.rockylinux.org','download.rockylinux.org')
assert 'pgha-verified-vendor-mirror' in seen
PY
    [[ -s /vendor-rpms/repodata/repomd.xml && -s /vendor-rpms/edb-signing-key.asc && -s /vendor-rpms/pgdg-signing-key.asc ]]
    case "$node" in
      pg-*)
        packages=(edb-as18-server-18.7.0 edb-as18-server-core-18.7.0 edb-as18-server-client-18.7.0
          edb-as18-server-libs-18.7.0 edb-as18-server-contrib-18.7.0 edb-as18-server-docs-18.7.0
          edb-as18-server-plperl-18.7.0 edb-as18-server-plpython3-18.7.0 edb-as18-server-pltcl-18.7.0 edb-patroni-4.1.5) ;;
      etcd-*) packages=(etcd-3.7.4) ;;
      haproxy-*) packages=(haproxy keepalived socat) ;;
    esac
    for p in "${packages[@]}"; do
      locations=$(dnf -q --cacheonly repoquery --available --location "$p")
      [[ -n $locations ]]
      case "$node" in
        pg-*|etcd-*)
          while IFS= read -r loc; do
            [[ $loc == file:///vendor-rpms/*.rpm && $loc != *'/../'* ]]
            [[ -s ${loc#file://} ]]
            rpmkeys --checksig "${loc#file://}" >/dev/null
          done <<< "$locations" ;;
      esac
    done
    echo OK
    ;;
  backup)
    [[ ! -e $stage && ! -L $stage ]]
    mkdir -m 700 "$stage"
    archive_tool disk ssh > "$stage/ssh.before"
    keys=(/etc/ssh/ssh_host_*)
    relative=(); for k in "${keys[@]}"; do relative+=("${k#/}"); done
    tar --acls --xattrs --selinux --numeric-owner -cpf "$stage/ssh.tar" -C / root/.ssh "${relative[@]}"
    archive_tool tar ssh > "$stage/ssh.archive"
    cmp -s "$stage/ssh.before" "$stage/ssh.archive"
    if [[ $node == pg-node-01 ]]; then
      config_check
      archive_tool disk controller > "$stage/controller.before"
      tar --acls --xattrs --selinux --numeric-owner -cpf "$stage/controller.tar" -C / root/patronisetup/prod_scripts
      archive_tool tar controller > "$stage/controller.archive"
      cmp -s "$stage/controller.before" "$stage/controller.archive"
    fi
    cat "$stage/ssh.before"
    [[ $node != pg-node-01 ]] || cat "$stage/controller.before"
    ;;
  fresh)
    [[ ! -e /opt/pgha && ! -e /opt/patroni && ! -e /opt/edb && ! -e $controller && ! -e /etc/patroni/patroni.yml ]]
    [[ ! -e /usr/edb/as18/bin/edb-postgres && ! -e /usr/local/bin/etcd && ! -e /usr/bin/patroni ]]
    installed=$(rpm -qa --qf '%{NAME}\n')
    if grep -Eq '^(edb-|postgresql|patroni($|-)|etcd($|-)|haproxy$|keepalived$)' <<< "$installed"; then exit 3; fi
    for svc in patroni etcd haproxy keepalived; do
      if systemctl is-active --quiet "$svc"; then exit 3; fi
    done
    state=$(systemctl is-system-running --wait) || true
    [[ $state == running || $state == degraded ]]
    echo OS_ONLY
    ;;
  restore-stage)
    [[ ! -e $stage && ! -L $stage ]]
    mkdir -m 700 "$stage"
    ;;
  restore)
    [[ -d $stage && ! -L $stage ]]
    # Validate tar paths/types before any privileged extraction. No -L in docker cp.
    archive_tool tar ssh > "$stage/ssh.archive"
    [[ ! -L /root/.ssh && ! -L /etc/ssh ]]
    systemctl stop sshd
    tar --acls --xattrs --selinux --numeric-owner --same-owner --same-permissions -xpf "$stage/ssh.tar" -C /
    archive_tool disk ssh > "$stage/ssh.restored"
    cmp -s "$stage/ssh.archive" "$stage/ssh.restored"
    if [[ $node == pg-node-01 ]]; then
      [[ ! -e /root/patronisetup && ! -L /root/patronisetup ]]
      archive_tool tar controller > "$stage/controller.archive"
      mkdir -m 700 /root/patronisetup
      tar --acls --xattrs --selinux --numeric-owner --same-owner --same-permissions -xpf "$stage/controller.tar" -C /
      archive_tool disk controller > "$stage/controller.restored"
      cmp -s "$stage/controller.archive" "$stage/controller.restored"
    fi
    # TEST ONLY: permit restored root public-key login in this fixed isolated image.
    # No password/network authentication is enabled; no new key is generated/seeded.
    passwd -d root >/dev/null
    rpm --import /vendor-rpms/edb-signing-key.asc /vendor-rpms/pgdg-signing-key.asc
    /usr/sbin/sshd -t
    systemctl start sshd
    systemctl is-active --quiet sshd
    cat "$stage/ssh.restored"
    [[ $node != pg-node-01 ]] || cat "$stage/controller.restored"
    ;;
  stop)
    service=${4:?}
    case "$node:$service" in pg-node-0[12]:patroni|etcd-node-0[123]:etcd|haproxy-node-0[12]:haproxy|haproxy-node-0[12]:keepalived) ;; *) exit 2 ;; esac
    systemctl is-active --quiet "$service"
    systemctl stop "$service"
    [[ $(systemctl show -p ActiveState --value "$service") == inactive ]]
    [[ $(systemctl show -p Result --value "$service") == success ]]
    [[ $(systemctl show -p ExecMainStatus --value "$service") == 0 ]]
    if [[ $service == patroni ]]; then
      processes=$(ps -eo comm=,stat=)
      if awk '$1 ~ /^(postgres|edb-postgres|postmaster|patroni)$/ && $2 !~ /^Z/ {found=1} END {exit !found}' <<< "$processes"; then exit 3; fi
      state=$(/usr/edb/as18/bin/pg_controldata /pg/data | sed -n 's/^Database cluster state: *//p')
      [[ $state == 'shut down' || $state == 'shut down in recovery' ]]
    else
      processes=$(ps -eo comm=,stat=)
      if awk -v name="$service" '$1 == name && $2 !~ /^Z/ {found=1} END {exit !found}' <<< "$processes"; then exit 3; fi
    fi
    echo STOPPED
    ;;
  deploy)
    [[ $node == pg-node-01 && -d $stage ]]
    # Intentionally use the normal controller directly, NOT deploy-test -Resume:
    # Resume reseeds authorized_keys, rewrites pgha.conf using fixed answers and
    # exports raw deployment logs to a non-private directory. None is needed here.
    # The entire original controller tree has already been restored and verified.
    # No stdout/stderr escapes: deploy's ERR trap can contain shell variable values.
    cd "$controller"
    bash deploy.sh --yes > "$stage/deploy.private.log" 2>&1
    echo DEPLOY_VERIFIED
    ;;
  *) exit 2 ;;
esac