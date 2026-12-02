# Fresh isolated EDB integration only. Never removes existing containers, images or volumes.
param([switch]$Deploy, [switch]$Resume)
$ErrorActionPreference = 'Stop'
$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$compose = Join-Path $PSScriptRoot 'compose.yml'
$evidence = Join-Path $repo ('prod_scripts/simulation/results/edb18-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path $evidence -Force | Out-Null
# Configuration and full logs stay local and readable only by this Windows user.
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
$acl = [Security.AccessControl.DirectorySecurity]::new()
$acl.SetOwner($sid); $acl.SetAccessRuleProtection($true, $false)
$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
Set-Acl -LiteralPath $evidence -AclObject $acl
& git -C $repo check-ignore -q -- ($evidence.Replace('\','/') + '/pgha.conf')
if ($LASTEXITCODE -ne 0) { throw 'Evidence directory must be Git-ignored before capturing credentials.' }
function Invoke-Docker {
    & docker @args
    if ($LASTEXITCODE -ne 0) { throw "Docker operation failed (arguments withheld): exit $LASTEXITCODE" }
}
$services = @('etcd-node-01','etcd-node-02','etcd-node-03','pg-node-01','pg-node-02','haproxy-node-01','haproxy-node-02')
$addresses = @{'etcd-node-01'='172.30.81.11'; 'etcd-node-02'='172.30.81.12'; 'etcd-node-03'='172.30.81.13'; 'pg-node-01'='172.30.81.21'; 'pg-node-02'='172.30.81.22'; 'haproxy-node-01'='172.30.81.31'; 'haproxy-node-02'='172.30.81.32'}
if (-not $Deploy) { throw 'Use -Deploy to authorize installation in the isolated pgha-edb18 Docker project.' }
if (-not $Resume) {
    $existing = @(Invoke-Docker ps -a --filter 'label=com.docker.compose.project=pgha-edb18' --format '{{.ID}}')
    $retained = @(Invoke-Docker volume ls --filter 'label=com.docker.compose.project=pgha-edb18' --format '{{.Name}}')
    if ($existing.Count -or $retained.Count) { throw 'Test containers or data volumes already exist. Use -Resume to preserve verified running hosts; recreation requires the separate persistence test.' }
    Invoke-Docker compose -f $compose up -d --no-build
}
# Resume must never call Compose up: even --no-build can replace containers after
# configuration/image drift and discard their private controller credentials/CA.
$ids = @{}
foreach ($service in $services) {
    $ids[$service] = (Invoke-Docker compose -f $compose ps -q $service).Trim()
    $label = (Invoke-Docker inspect $ids[$service] --format '{{index .Config.Labels "com.docker.compose.project"}}').Trim()
    if ($label -ne 'pgha-edb18') { throw 'Container ownership mismatch' }
    $state = (& docker exec $ids[$service] systemctl is-system-running --wait) -join ''
    if ($state -notin @('running','degraded')) { throw "systemd not ready: $service" }
    if (-not $Resume) {
        Invoke-Docker exec $ids[$service] bash -c 'set -e; test ! -e /pg/data/PG_VERSION; test ! -e /var/lib/etcd/member; test ! -e /opt/pgha; test ! -e /usr/edb/as18/bin/edb-postgres; test ! -e /usr/local/bin/etcd; test ! -e /usr/bin/patroni; for p in haproxy keepalived etcd edb-patroni edb-as18-server-core; do if rpm -q "$p" >/dev/null 2>&1; then exit 1; fi; done'
        Write-Output "FRESH HOST VERIFIED: $service"
    }
    Invoke-Docker exec $ids[$service] bash -c 'set -e; rpm --import /vendor-rpms/edb-signing-key.asc /vendor-rpms/pgdg-signing-key.asc; ssh-keygen -A; install -d -m 700 /root/.ssh; passwd -d root >/dev/null; systemctl is-active --quiet sshd'
}
$controller = $ids['pg-node-01']
$archive = Join-Path $repo 'prod_scripts/generated/edb-test-code.tar'
& tar -C $repo -cf $archive --exclude=prod_scripts/generated --exclude=prod_scripts/logs --exclude=prod_scripts/pgha.conf --exclude=prod_scripts/simulation --exclude=prod_scripts/server-scripts/configuration/generated --exclude='*.env' prod_scripts
if ($LASTEXITCODE -ne 0) { throw 'Code archive failed' }
Invoke-Docker cp $archive "${controller}:/root/edb-test-code.tar"
& docker exec $controller bash -c 'set -e; mkdir -p /root/patronisetup; tar -xf /root/edb-test-code.tar -C /root/patronisetup; rm /root/edb-test-code.tar; cd /root/patronisetup/prod_scripts; bash configure.sh --non-interactive --env-file edb-test/answers.env.example' 2>&1 | Tee-Object -FilePath (Join-Path $evidence 'configure.log')
if ($LASTEXITCODE -ne 0) { throw 'Configuration failed; deployment not started.' }
Invoke-Docker cp "${controller}:/root/patronisetup/prod_scripts/pgha.conf" (Join-Path $evidence 'pgha.conf')
Invoke-Docker exec $controller bash -c 'test -f /root/.ssh/id_ed25519 || ssh-keygen -q -t ed25519 -N "" -f /root/.ssh/id_ed25519'
$publicKey = (Invoke-Docker exec $controller cat /root/.ssh/id_ed25519.pub) -join "`n"
if (-not $publicKey.StartsWith('ssh-ed25519 ')) { throw 'Invalid controller public key' }
foreach ($service in $services) {
    Invoke-Docker exec $ids[$service] bash -c 'printf "%s\n" "$1" > /root/.ssh/authorized_keys; chmod 600 /root/.ssh/authorized_keys' key-seed $publicKey
    $hostKey = (Invoke-Docker exec $ids[$service] cat /etc/ssh/ssh_host_ed25519_key.pub) -join "`n"
    Invoke-Docker exec $controller bash -c 'printf "%s\n" "$1" >> /root/.ssh/known_hosts; chmod 600 /root/.ssh/known_hosts' key-seed "$($addresses[$service]) $hostKey"
}
& docker exec $controller bash -c 'cd /root/patronisetup/prod_scripts && bash deploy.sh --validate-only' 2>&1 | Tee-Object -FilePath (Join-Path $evidence 'validate-only.log')
$validationExit = $LASTEXITCODE
& docker cp "${controller}:/root/patronisetup/prod_scripts/logs" $evidence
if ($validationExit -ne 0) { throw "Validation failed; deployment not started. Private evidence: $evidence" }
& docker exec $controller bash -c 'cd /root/patronisetup/prod_scripts && bash deploy.sh --yes' 2>&1 | Tee-Object -FilePath (Join-Path $evidence 'deployment.log')
$deploymentExit = $LASTEXITCODE
& docker cp "${controller}:/root/patronisetup/prod_scripts/logs" $evidence
@{configureExit=0; validationExit=$validationExit; deploymentExit=$deploymentExit; controller='pg-node-01'; utc=[datetime]::UtcNow.ToString('o')} |
    ConvertTo-Json | Set-Content (Join-Path $evidence 'result.json')
Write-Output "Evidence: $evidence; deployment exit: $deploymentExit"
if ($deploymentExit -ne 0) { throw 'Fresh EDB deployment failed; retain isolated environment for diagnosis. No automatic reset/resync.' }