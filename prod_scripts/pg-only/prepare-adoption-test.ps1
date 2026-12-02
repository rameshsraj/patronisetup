# Prepare ONLY: extend the existing two-node fixture, capture backups, configure and validate.
# Does not stop PostgreSQL or start Patroni. Run deploy.sh --adopt-existing separately.
[CmdletBinding()]
param([switch]$Prepare)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $Prepare) { throw 'Use -Prepare to authorize five supporting containers and controller preparation.' }
$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
function D { & docker --context desktop-linux @args; if ($LASTEXITCODE) { throw 'Docker preparation failed; preserve existing resources.' } }
if ((D info --format '{{.OperatingSystem}}') -ne 'Docker Desktop') { throw 'Wrong Docker engine' }
$evidence = Join-Path $repo ('prod_scripts/generated/adoption-' + (Get-Date -Format yyyyMMdd-HHmmss))
New-Item -ItemType Directory -Path $evidence | Out-Null
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
$acl = [Security.AccessControl.DirectorySecurity]::new()
$acl.SetOwner($sid); $acl.SetAccessRuleProtection($true, $false)
$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
Set-Acl $evidence $acl
& git -C $repo check-ignore -q -- ($evidence.Replace('\','/') + '/pgha.conf')
if ($LASTEXITCODE) { throw 'Private evidence must be Git-ignored' }
& "$PSScriptRoot/verify.ps1" -VerifyData | Set-Content (Join-Path $evidence 'standalone-verification.json')
if (-not $?) { throw 'Existing standalone verification failed' }
$primary = 'pgha-pgonly-pg-node-01-1'
$standby = 'pgha-pgonly-pg-node-02-1'
$before = @{}
foreach ($node in @($primary,$standby)) {
    $snapshot = @'
set -euo pipefail
systemctl is-active --quiet pgha-postgresql
test ! -e /etc/patroni/patroni.yml
stat -c '%d:%i' /pg/data /pg/log/activelogs /pg/data/PG_VERSION
rpm -qa 'edb-as18*' --qf '%{NAME}|%{VERSION}-%{RELEASE}|%{INSTALLTIME}\n' | sort
sha256sum /root/pgha-pgonly.env
runuser -u enterprisedb -- /usr/edb/as18/bin/psql -XAtq -h /run/postgresql -p 5432 -d postgres -c "SELECT system_identifier FROM pg_control_system(); SELECT count(*)::text || ':' || md5(string_agg(batch || ':' || id::text || ':' || payload, ',' ORDER BY batch,id)) FROM pgonly_verification.markers;"
tar -czf /root/pre-adoption-config.tar.gz -C / etc/pgha-pgonly etc/systemd/system/pgha-postgresql.service root/pgha-pgonly.env pg/data/postgresql.conf pg/data/postgresql.auto.conf pg/data/pg_hba.conf pg/data/pg_ident.conf
chmod 600 /root/pre-adoption-config.tar.gz
'@
    $info = (D inspect $node | ConvertFrom-Json)[0]
    $before[$node] = @{id=$info.Id; mounts=@($info.Mounts | Where-Object Destination -eq '/pg'); snapshot=@(D exec $node bash -c $snapshot)}
    D cp "${node}:/root/pre-adoption-config.tar.gz" (Join-Path $evidence "$node-config.tar.gz")
}
$before | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $evidence 'before.json')
D exec $primary bash -c 'set -e; umask 077; runuser -u enterprisedb -- /usr/edb/as18/bin/pg_dumpall -h /run/postgresql -p 5432 > /root/pre-adoption.sql'
D cp "${primary}:/root/pre-adoption.sql" (Join-Path $evidence 'pre-adoption.sql')
$existing = @(D ps -aq --filter label=com.docker.compose.project=pgha-adoption)
$volumes = @(D volume ls -q --filter label=com.docker.compose.project=pgha-adoption)
if ($existing.Count -or $volumes.Count) { throw 'Supporting project already exists; no recreation/reuse allowed by fresh preparation.' }
D compose -f "$PSScriptRoot/ha-compose.yml" up -d --no-build
$nodes = [ordered]@{
 'pgha-adoption-etcd-node-01-1'='172.30.82.11'; 'pgha-adoption-etcd-node-02-1'='172.30.82.12'; 'pgha-adoption-etcd-node-03-1'='172.30.82.13'
 'pgha-pgonly-pg-node-01-1'='172.30.82.21'; 'pgha-pgonly-pg-node-02-1'='172.30.82.22'
 'pgha-adoption-haproxy-node-01-1'='172.30.82.31'; 'pgha-adoption-haproxy-node-02-1'='172.30.82.32'
}
foreach ($node in $nodes.Keys) {
    $ready = (& docker --context desktop-linux exec $node systemctl is-system-running --wait) -join ''
    if ($ready -notin @('running','degraded')) { throw 'systemd not ready' }
    D exec $node bash -c 'set -e; rpm --import /vendor-rpms/edb-signing-key.asc /vendor-rpms/pgdg-signing-key.asc; ssh-keygen -A; install -d -m 700 /root/.ssh; passwd -d root >/dev/null; systemctl is-active --quiet sshd'
}
$archive = Join-Path $evidence 'source.tar'
& tar -C $repo -cf $archive --exclude=prod_scripts/generated --exclude=prod_scripts/logs --exclude=prod_scripts/pgha.conf --exclude=prod_scripts/docs --exclude=prod_scripts/simulation --exclude=prod_scripts/server-scripts/configuration/generated --exclude='*.env' prod_scripts
if ($LASTEXITCODE) { throw 'Source archive failed' }
D cp $archive "${primary}:/root/adoption-source.tar"
$configure = @'
set -euo pipefail
test ! -e /root/patronisetup/prod_scripts/pgha.conf
mkdir -p /root/patronisetup
tar -xf /root/adoption-source.tar -C /root/patronisetup
cd /root/patronisetup/prod_scripts
bash configure.sh --non-interactive --env-file pg-only/adoption.env.example
# Preserve existing PostgreSQL CA trust. New server certificate additionally covers VIP.
install -d -m 700 generated/tls
install -m 600 /root/pgha-pgonly-tls/ca.key generated/tls/ca.key
install -m 644 /etc/pgha-pgonly/ca.crt generated/tls/ca.crt
test -f /root/.ssh/id_ed25519 || ssh-keygen -q -t ed25519 -N '' -f /root/.ssh/id_ed25519
'@
D exec $primary bash -c $configure | Tee-Object -FilePath (Join-Path $evidence 'configure.log')
D cp "${primary}:/root/patronisetup/prod_scripts/pgha.conf" (Join-Path $evidence 'pgha.conf')
$public = (D exec $primary cat /root/.ssh/id_ed25519.pub) -join "`n"
if (-not $public.StartsWith('ssh-ed25519 ')) { throw 'Invalid controller public key' }
foreach ($node in $nodes.Keys) {
    D exec $node bash -c 'set -e; touch /root/.ssh/authorized_keys; grep -qxF "$1" /root/.ssh/authorized_keys || printf "%s\n" "$1" >> /root/.ssh/authorized_keys; chmod 600 /root/.ssh/authorized_keys' seed $public
    $hostKey = (D exec $node cat /etc/ssh/ssh_host_ed25519_key.pub) -join "`n"
    D exec $primary bash -c 'printf "%s\n" "$1" >> /root/.ssh/known_hosts; chmod 600 /root/.ssh/known_hosts' seed "$($nodes[$node]) $hostKey"
}
D exec $primary bash -c 'cd /root/patronisetup/prod_scripts && bash deploy.sh --adopt-existing --validate-only' | Tee-Object -FilePath (Join-Path $evidence 'validate-only.log')
foreach ($node in @($primary,$standby)) {
    if ((D inspect $node --format '{{.Id}}') -ne $before[$node].id) { throw 'Existing PG container identity changed' }
    D exec $node systemctl is-active --quiet pgha-postgresql
}
Write-Output "PREPARED; PostgreSQL remains standalone and running. Private evidence: $evidence"