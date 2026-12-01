# Focused Docker regression runner. Only disposable containers are modified.
# Existing simulation containers are queried read-only when -InspectRunning is supplied.
param([switch]$InspectRunning, [switch]$TestBundleSsh, [switch]$TestRepositories)
$ErrorActionPreference = 'Stop'
$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$run = Join-Path $PSScriptRoot ('results/media-inventory-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path $run -Force | Out-Null
Start-Transcript -Path (Join-Path $run 'execution.log') | Out-Null
try {
    foreach ($image in @('pgha-node:rocky9', 'pghasim-node:rocky9', 'pghasim-admin:rocky9')) {
        Write-Output "=== IMAGE $image ==="
        & docker image inspect $image --format '{{.Id}} {{.Os}}/{{.Architecture}}'
        if ($LASTEXITCODE -ne 0) { throw "Required local image unavailable: $image" }
        & docker run --rm --network none --read-only --tmpfs /tmp:rw,nosuid,nodev --entrypoint /bin/bash $image -c 'cat /etc/os-release; uname -m; command -v rpm dnf yum' 2>&1 | Tee-Object -FilePath (Join-Path $run ($image.Replace(':','-') + '-image.log'))
        if ($LASTEXITCODE -ne 0) { throw "Inspection failed: $image" }
        & docker run --rm --network none --read-only --tmpfs /tmp:rw,nosuid,nodev -v "${repo}:/workspace:ro" --entrypoint /bin/bash $image /workspace/prod_scripts/simulation/media-inventory-test.sh 2>&1 | Tee-Object -FilePath (Join-Path $run ($image.Replace(':','-') + '-tests.log'))
        if ($LASTEXITCODE -ne 0) { throw "Focused tests failed: $image" }
    }
    & docker run --rm --network none -v "${repo}:/workspace:ro" --entrypoint /bin/bash pghasim-node:rocky9 -c 'find /workspace/prod_scripts -name "*.sh" -print0 | xargs -0 -n1 bash -n'
    if ($LASTEXITCODE -ne 0) { throw 'Bash syntax validation failed' }
    if ($TestRepositories) {
        foreach ($image in @('pgha-node:rocky9', 'pghasim-node:rocky9')) {
            Write-Output "=== ACTUAL REPOSITORY INSTALL $image (disposable, no running services) ==="
            & docker run --rm -v "${repo}:/workspace:ro" --entrypoint /bin/bash $image /workspace/prod_scripts/simulation/repository-install-test.sh 2>&1 | Tee-Object -FilePath (Join-Path $run ($image.Replace(':','-') + '-repositories.log'))
            if ($LASTEXITCODE -ne 0) { throw "Repository integration failed: $image" }
        }
    }
    if ($TestBundleSsh) {
        $id = 'pgha-media-test-' + [guid]::NewGuid().ToString('N').Substring(0, 10)
        $source = "$id-source"; $client = "$id-client"
        try {
            & docker network create --internal $id
            if ($LASTEXITCODE -ne 0) { throw 'Cannot create isolated test network' }
            & docker run -d --init --name $source --network $id --entrypoint /usr/bin/tail pghasim-node:rocky9 -f /dev/null
            if ($LASTEXITCODE -ne 0) { throw 'Cannot start disposable source' }
            & docker run -d --init --name $client --network $id -v "${repo}:/workspace:ro" --entrypoint /usr/bin/tail pghasim-admin:rocky9 -f /dev/null
            if ($LASTEXITCODE -ne 0) { throw 'Cannot start disposable controller' }
            & docker exec $source bash -c 'set -e; ssh-keygen -A; install -d -m 700 /root/.ssh; mkdir -p /run/sshd /srv/bundle/haproxy; printf "TRANSFER-ONLY-FIXTURE\n" > /srv/bundle/haproxy/transfer.txt; passwd -d root; /usr/sbin/sshd -o PasswordAuthentication=no -o PermitRootLogin=prohibit-password -o UsePAM=no'
            if ($LASTEXITCODE -ne 0) { throw 'Cannot initialize disposable SSH source' }
            & docker exec $client ssh-keygen -q -t ed25519 -N '' -f /root/test_identity
            if ($LASTEXITCODE -ne 0) { throw 'Cannot generate isolated test identity' }
            $pub = (& docker exec $client cat /root/test_identity.pub) -join "`n"
            if ($LASTEXITCODE -ne 0) { throw 'Cannot read test public key' }
            & docker exec $source bash -c 'printf "%s\n" "$1" > /root/.ssh/authorized_keys; chmod 600 /root/.ssh/authorized_keys' -- $pub
            if ($LASTEXITCODE -ne 0) { throw 'Cannot provision test-only public key' }
            $sourceIP = (& docker inspect $source --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}').Trim()
            $hostKey = (& docker exec $source cat /etc/ssh/ssh_host_ed25519_key.pub) -join "`n"
            if ($LASTEXITCODE -ne 0) { throw 'Cannot read test SSH host key' }
            & docker exec $client bash -c 'install -d -m 700 /root/.ssh; printf "%s\n" "$1" > /root/.ssh/known_hosts' -- "$sourceIP $hostKey"
            if ($LASTEXITCODE -ne 0) { throw 'Cannot trust isolated test host key' }
            $bundleTest = @'
set -Eeuo pipefail
source /workspace/prod_scripts/server-scripts/common/validation.sh
source /workspace/prod_scripts/lib/media-bundle.sh
HERE=/tmp/controller; SSH_USER=root; SSH_PORT=22; SSH_IDENTITY=/root/test_identity
BINARY_SOURCE_HOST="$1"; BINARY_SOURCE_DIR=/srv/bundle
media_bundle_prepare
test "$(cat "$HAPROXY_SOURCE/transfer.txt")" = TRANSFER-ONLY-FIXTURE
test "$(stat -c %a "$HERE/generated/media"/intake.*)" = 700
echo 'PASS SSH bundle transfer through isolated inter-container network, strict trusted host key, private staging'
ssh -i "$SSH_IDENTITY" -o BatchMode=yes -o StrictHostKeyChecking=yes "root@$BINARY_SOURCE_HOST" 'ln -s /etc/passwd /srv/bundle/unsafe'
if media_bundle_prepare; then echo 'FAIL remote symlink accepted'; exit 1; fi
echo 'PASS SSH bundle rejects source symlinks before SCP dereferences them'
ssh -i "$SSH_IDENTITY" -o BatchMode=yes -o StrictHostKeyChecking=yes "root@$BINARY_SOURCE_HOST" 'rm /srv/bundle/unsafe'
rm /root/.ssh/known_hosts
if media_bundle_prepare; then echo 'FAIL untrusted host accepted'; exit 1; fi
echo 'PASS SSH bundle rejects untrusted host; no insecure fallback'
'@
            & docker exec $client bash -c $bundleTest -- $sourceIP
            if ($LASTEXITCODE -ne 0) { throw 'SSH bundle integration test failed' }
        } finally {
            & docker rm -f $source $client
            & docker network rm $id
        }
    }
    if ($InspectRunning) {
        $topologyDir = Join-Path $run 'topology'
        New-Item -ItemType Directory -Path $topologyDir -Force | Out-Null
        $addresses = @{'etcd-node-01'='172.30.80.11'; 'etcd-node-02'='172.30.80.12'; 'etcd-node-03'='172.30.80.13'; 'pg-node-01'='172.30.80.21'; 'pg-node-02'='172.30.80.22'; 'haproxy-node-01'='172.30.80.31'; 'haproxy-node-02'='172.30.80.32'}
        $snapshot = (Get-Content -Raw (Join-Path $repo 'prod_scripts/server-scripts/operations/connection-snapshot.sh')).Replace("`r", '')
        $inventory = (Get-Content -Raw (Join-Path $repo 'prod_scripts/server-scripts/operations/installed-versions.sh')).Replace("`r", '')
        foreach ($role in @('etcd-node-01','etcd-node-02','etcd-node-03','pg-node-01','pg-node-02','haproxy-node-01','haproxy-node-02')) {
            Write-Output "=== EXISTING TEST NODE $role ==="
            & docker exec "pghasim-$role" bash -c $inventory -- $role /opt/postgresql/17/bin /opt/patroni /usr/local/bin 2>&1 | Tee-Object -FilePath (Join-Path $run 'installed-versions.txt') -Append
            if ($LASTEXITCODE -ne 0) { throw "Inventory failed: $role" }
            & docker exec "pghasim-$role" bash -c $snapshot -- $role $addresses[$role] /opt/postgresql/17/bin postgres 5432 8008 172.30.80.100 eth0 2379 yes /etc/pgha/tls/ca.crt /etc/pgha/tls/etcd.crt /etc/pgha/tls/etcd.key 2>&1 | Tee-Object -FilePath (Join-Path $topologyDir "$role.txt")
            if ($LASTEXITCODE -ne 0) { throw "Connection snapshot failed: $role" }
        }
        $inspect = (Get-Content -Raw (Join-Path $repo 'prod_scripts/server-scripts/operations/inspect-existing-postgres.sh')).Replace("`r", '')
        foreach ($pair in @(@('01','172.30.80.22'), @('02','172.30.80.21'))) {
            Write-Output "=== EXISTING REPLICATION pg-node-$($pair[0]) ==="
            & docker exec "pghasim-pg-node-$($pair[0])" bash -c $inspect -- /opt/postgresql/17/bin /pgdata/17/data /pgdata/17/wal postgres 5432 $pair[1] 17
            if ($LASTEXITCODE -ne 0) { throw 'Existing test replication inspection failed' }
        }
        $reportTest = (Get-Content -Raw (Join-Path $PSScriptRoot 'report-integration.sh')).Replace("`r", '')
        & docker exec pghasim-pg-node-01 bash -c $reportTest -- vip 2>&1 | Tee-Object -FilePath (Join-Path $run 'vip-connectivity.txt')
        if ($LASTEXITCODE -ne 0) { throw 'Read-only VIP probe failed' }
        & docker run --rm --network none -v "${repo}:/workspace:ro" -v "${run}:/evidence" --entrypoint /bin/bash pghasim-admin:rocky9 /workspace/prod_scripts/simulation/report-integration.sh render
        if ($LASTEXITCODE -ne 0) { throw 'Report rendering failed' }
    }
    Write-Output 'Focused suite passed. EDB TC01-TC30 acceptance and production deployment are NOT completed.'
} finally {
    Stop-Transcript | Out-Null
    Write-Output "Evidence retained: $run"
}