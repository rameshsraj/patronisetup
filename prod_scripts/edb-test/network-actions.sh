#!/usr/bin/env bash
# Supplied on stdin ONLY by network-safety-test.ps1; never installed on a node.
# No credentials/config contents in stdout, stderr, argv or host recovery JSON.
set -Eeuo pipefail
umask 077
mode=${1:?}; scope=${2:?}; ip=${3:?}; peer=${4:--}; original=${5:--}; modified=${6:--}
[[ $scope =~ ^PNS_[0-9a-f]{32}$ ]] || exit 2
case "$mode:$ip" in
  pg-*:172.30.81.21|pg-*:172.30.81.22) python=/opt/edb/patroni/venv/bin/python ;;
  net-*:172.30.81.21|net-*:172.30.81.22|net-*:172.30.81.11|net-*:172.30.81.12|net-*:172.30.81.13) python=/usr/bin/python3 ;;
  *) exit 2 ;;
esac
[[ -x $python ]] || exit 77
exec "$python" - "$mode" "$scope" "$ip" "$peer" "$original" "$modified" 2>/dev/null <<'PY'
import base64, copy, fcntl, hashlib, json, os, re, shutil, stat, subprocess, sys

mode, scope, ip, peer, original, modified = sys.argv[1:]
pgs = ('172.30.81.21', '172.30.81.22')
ets = ('172.30.81.11', '172.30.81.12', '172.30.81.13')
owner = 'pgha-edb18-test:' + scope

def require(ok):
    if not ok:
        raise ValueError('guard failed')

def digest(data):
    return hashlib.sha256(data).hexdigest()

def emit(value):
    print(json.dumps(value), flush=True)

def network():
    require(mode in ('net-check', 'net-apply', 'net-undo'))
    require(shutil.which('nft') is not None)
    if ip in pgs:
        require(peer in pgs and peer != ip)
        peers, port = [peer], 5432
    else:
        require(ip in ets and peer == '-')
        peers, port = [x for x in ets if x != ip], 2380

    def nft(args, data=None):
        return subprocess.run(['nft'] + args, input=data, text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=5)

    # This entire create is one netlink transaction: no half-installed chains.
    addresses = '{ ' + ', '.join(peers) + ' }'
    rules = 'create table inet ' + scope + ' { comment "' + owner + '";\n'
    for direction, address in (('input', 'saddr'), ('output', 'daddr')):
        rules += ('chain ' + scope + '_' + direction + ' { type filter hook ' + direction +
                  ' priority -10; policy accept;\n')
        # Match both directions of established TCP connections, not just SYNs.
        for field in ('sport', 'dport'):
            rules += f'ip {address} {addresses} tcp {field} {port} counter drop;\n'
        rules += '}\n'
    rules += '}\n'
    require(nft(['list', 'tables']).returncode == 0)
    present = nft(['-j', 'list', 'table', 'inet', scope])
    if mode == 'net-undo':
        if present.returncode == 0:
            tables = [x['table'] for x in json.loads(present.stdout)['nftables'] if 'table' in x]
            require(len(tables) == 1 and tables[0]['name'] == scope and
                    tables[0]['family'] == 'inet' and tables[0].get('comment') == owner)
            require(nft(['delete', 'table', 'inet', scope]).returncode == 0)
        # A failed list is not proof of absence unless the successful inventory agrees.
        inventory = nft(['-j', 'list', 'tables'])
        require(inventory.returncode == 0)
        require(not any(x.get('table', {}).get('name') == scope and
                        x['table'].get('family') == 'inet'
                        for x in json.loads(inventory.stdout)['nftables']))
        return
    require(present.returncode != 0)
    require(nft(['--check', '-f', '-'], rules).returncode == 0)
    if mode == 'net-apply':
        require(nft(['-f', '-'], rules).returncode == 0)

def patroni():
    import urllib.request
    import yaml
    from patroni.api import RestApiHandler
    from patroni.utils import parse_bool
    require(mode in ('pg-check', 'pg-apply', 'pg-undo', 'pg-state'))
    require(ip in pgs and peer == '-')
    path = '/etc/patroni/patroni.yml'
    prefix = '/etc/patroni/.' + scope
    backup, manifest = prefix + '.backup', prefix + '.json'
    require(os.path.realpath('/etc/patroni') == '/etc/patroni')

    def read_regular(name, private=False):
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW)
        with os.fdopen(fd, 'rb') as f:
            st = os.fstat(f.fileno())
            require(stat.S_ISREG(st.st_mode) and st.st_nlink == 1)
            if private:
                require(stat.S_IMODE(st.st_mode) == 0o600 and st.st_uid == os.geteuid())
            return f.read(), st

    def create_private(name, data):
        fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, 'wb') as f:
            f.write(data); f.flush(); os.fsync(f.fileno())

    def load(data):
        # Reject aliases and duplicate keys instead of silently rewriting odd YAML.
        require(not any(isinstance(e, yaml.events.AliasEvent) for e in yaml.parse(data)))
        def keys(node):
            if isinstance(node, yaml.MappingNode):
                seen = set()
                for k, v in node.value:
                    require(isinstance(k, yaml.ScalarNode) and k.value not in seen)
                    seen.add(k.value); keys(v)
            elif isinstance(node, yaml.SequenceNode):
                for item in node.value:
                    keys(item)
        keys(yaml.compose(data))
        config = yaml.safe_load(data)
        require(isinstance(config, dict) and config['scope'] == 'pgha-edb18-test')
        require(config['postgresql']['connect_address'] == ip + ':5432')
        rest = config['restapi']
        require(rest['connect_address'] == ip + ':8008' and rest['listen'] == ip + ':8008')
        require(not rest.get('certfile') and not rest.get('keyfile'))
        require(callable(getattr(RestApiHandler, 'do_POST_reload', None)))
        return config

    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, *args, **kwargs):
            return None

    def request(config, endpoint, post=False):
        # Never use proxies, redirects, external hosts, curl argv or printed auth.
        rest = config['restapi']
        auth = rest.get('authentication')
        if auth is not None:
            require(isinstance(auth, dict) and isinstance(auth.get('username'), str) and
                    isinstance(auth.get('password'), str))
            credential = auth['username'] + ':' + auth['password']
        else:
            credential = rest.get('auth')
        require(isinstance(credential, str) and ':' in credential)
        headers = {'Authorization': 'Basic ' + base64.b64encode(credential.encode()).decode()}
        req = urllib.request.Request('http://' + ip + ':8008/' + endpoint,
                                     data=b'{}' if post else None, headers=headers,
                                     method='POST' if post else 'GET')
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
        with opener.open(req, timeout=3) as response:
            require(response.status in (200, 202))
            return None if post else json.load(response)

    def candidate(data):
        config = load(data)
        tags = config.get('tags', {})
        require(isinstance(tags, dict))
        for key in ('nofailover', 'nosync'):
            require(key not in tags or tags[key] is False)
        require('failover_priority' not in tags and 'sync_priority' not in tags)
        altered = copy.deepcopy(config)
        altered.setdefault('tags', {})['nofailover'] = True
        return config, yaml.safe_dump(altered, sort_keys=False).encode('utf-8')

    def replace_exact(expected, data, st):
        # Same-directory atomic replace preserves original uid/gid/mode. Unique
        # staging files are retained on ambiguous failure, never overwritten.
        temporary = prefix + '.' + os.urandom(8).hex() + '.tmp'
        create_private(temporary, data)
        os.chown(temporary, st.st_uid, st.st_gid)
        os.chmod(temporary, stat.S_IMODE(st.st_mode))
        current, current_st = read_regular(path)
        require(digest(current) == expected and current_st.st_uid == st.st_uid and
                current_st.st_gid == st.st_gid and current_st.st_mode == st.st_mode)
        os.replace(temporary, path)
        fd = os.open('/etc/patroni', os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)

    if mode in ('pg-check', 'pg-state'):
        data, _ = read_regular(path)
        config = load(data)
        actual = request(config, 'patroni')
        if mode == 'pg-state':
            emit({'nofailover': actual.get('tags', {}).get('nofailover', False) is True})
            return
        config, changed = candidate(data)
        dynamic = request(config, 'config')
        require(parse_bool(dynamic.get('pause', False)) is False and
            parse_bool(dynamic.get('synchronous_mode', False)) is False)
        require(not actual.get('tags', {}).get('nofailover', False) and
                not actual.get('tags', {}).get('nosync', False))
        require(actual.get('role') == 'replica' and not dynamic.get('standby_cluster'))
        ttl, loop = dynamic.get('ttl', 30), dynamic.get('loop_wait', 10)
        require(type(ttl) is int and type(loop) is int and 10 <= ttl <= 120 and 1 <= loop <= 60)
        require(not any(os.path.lexists(p) for p in (backup, manifest, prefix + '.lock')))
        emit({'original': digest(data), 'modified': digest(changed), 'ttl': ttl, 'loop_wait': loop,
              'backup': backup, 'manifest': manifest})
        return

    require(re.fullmatch('[0-9a-f]{64}', original) and re.fullmatch('[0-9a-f]{64}', modified))
    # Serializes late/ambiguous stdin executions with cleanup of this same scope.
    lockfd = os.open(prefix + '.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    lockstat = os.fstat(lockfd)
    require(stat.S_ISREG(lockstat.st_mode) and lockstat.st_nlink == 1 and
            stat.S_IMODE(lockstat.st_mode) == 0o600 and lockstat.st_uid == os.geteuid())
    fcntl.flock(lockfd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    data, st = read_regular(path)
    if mode == 'pg-apply':
        require(digest(data) == original)
        config, changed = candidate(data)
        require(digest(changed) == modified)
        create_private(backup, data)
        record = {'scope': owner, 'original': original, 'modified': modified,
                  'uid': st.st_uid, 'gid': st.st_gid, 'mode': stat.S_IMODE(st.st_mode)}
        create_private(manifest, json.dumps(record).encode())
        # Make recovery directory entries durable before replacing configuration.
        directory = os.open('/etc/patroni', os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
        replace_exact(original, changed, st)
        request(config, 'reload', True)
    else:
        # No write happened if the original bytes remain; still reload to cover a
        # previous restore whose HTTP response was lost. Keep evidence private.
        require(digest(data) in (original, modified))
        if os.path.lexists(backup):
            saved, _ = read_regular(backup, True)
            require(digest(saved) == original)
        else:
            require(digest(data) == original)
            saved = data
        if digest(data) == modified:
            record = json.loads(read_regular(manifest, True)[0])
            require(record == {'scope': owner, 'original': original, 'modified': modified,
                               'uid': st.st_uid, 'gid': st.st_gid, 'mode': stat.S_IMODE(st.st_mode)})
            replace_exact(modified, saved, st)
        require(digest(read_regular(path)[0]) == original)
        request(load(saved), 'reload', True)

try:
    require(os.geteuid() == 0)
    if mode.startswith('net-'):
        network()
    else:
        patroni()
except Exception:
    # Only read-only preflight failures are unsupported. Mutation/undo failures
    # must fail the scenario and retain the pre-registered recovery action.
    sys.exit(77 if mode in ('net-check', 'pg-check') else 1)
PY