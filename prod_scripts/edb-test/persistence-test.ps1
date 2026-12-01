#requires -Version 7.0
<#
PERSIST01: deliberate all-seven OS-container recreation, not a restart.
Invocation: ./prod_scripts/edb-test/persistence-test.ps1 -AuthorizeRecreation
No execution without that switch. Never run concurrently with another suite.

Preconditions/blockers (fail BEFORE stopping anything): Windows/NTFS private ACLs,
the common suite.lock is free, no acceptance client/unrelated network endpoint or
volume consumer, healthy pg-node-01 primary + pg-node-02 streaming, existing nonempty
test-owned ledger, original signed repository configuration/cached metadata, local
OS-only image still matches all seven original image IDs, controller matches reviewed
local installer code, fixed test addresses/paths/internal CA and repository policy.
The serial normal deploy starts pg1 first: pg2-primary baselines are refused rather
than silently switching roles. No forced failback, reinit, clone or data replacement.

Only named data volumes persist automatically. SSH keys and the WHOLE controller
tree (including exact private pgha.conf/generated TLS/CA) are explicitly backed up
as metadata-preserving tar files through docker cp to an ignored ACL-private run.
No images are committed; no installed software is copied or bind-mounted.
Normal deploy.sh regenerates services via admin SSH and performs full verification.
Unlike deploy-test -Resume, it does not reseed keys/reconfigure fixed answers/export
raw logs. Existing etcd member data ignores initial-cluster-state: new; matching
token/TLS/addresses are retained and exact cluster/member IDs are checked afterward.

DNF cached metadata checks are read-only and happen BEFORE recreation. Normal signed
DNF installation can still need approved Rocky repositories for OS dependencies;
this is not a fully offline installer. No upstream/PyPI/binary-copy fallback.
On ANY failure: retain private backups + recovery-plan.json, report FAIL, STOP.
There is deliberately no automatic rollback/recovery/delete/prune/start-old-container.
Docker named volumes expose no separate Id: pin Name/CreatedAt/Mountpoint/Driver/
Scope/Options/Labels and exact bindings, plus durable filesystem inode witnesses.
WAL bytes legitimately change: compare WAL directory identity, not live WAL hashes.
#>
[CmdletBinding()]
param([switch]$AuthorizeRecreation)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $AuthorizeRecreation) { throw 'No operation run. PERSIST01 requires -AuthorizeRecreation.' }
if (-not $IsWindows) { throw 'This harness requires Windows private ACLs; no operation run.' }
. (Join-Path $PSScriptRoot 'test-common.ps1')

$script:RunId = [guid]::NewGuid().ToString('N')
$script:Compose = Join-Path $script:Here 'compose.yml'
$script:Fixture = Join-Path $script:Here 'persistence-node.sh'
$script:Evidence = $null
$script:Stage = "/root/.pgha-persist-$script:RunId"
$script:VolumeSuffix = @{ 'pg-node-01'='pg01'; 'pg-node-02'='pg02'; 'etcd-node-01'='etcd01'; 'etcd-node-02'='etcd02'; 'etcd-node-03'='etcd03' }
$script:Old = @{}; $script:OldCreated = @{}; $script:Volumes = @{}; $script:Mounts = @{}; $script:Archives = @{}
$script:Storage = @{}; $script:EtcdConfig = @{}; $script:ImageId = ''; $script:Phase = 'lock'
$script:Result = @{ id='PERSIST01'; status='FAIL'; phase='lock'; run=$script:RunId; project=$script:Project;
    startUtc=(UtcNow).ToString('o'); endUtc=$null; recreated=$false; restored=$false;
    reason='Incomplete; no automatic recovery is permitted.' }

function Json-Canonical($Value) {
    # Stable nested hashes independent of JSON/dictionary key enumeration order.
    if ($Value -is [Collections.IDictionary]) {
        $o = [ordered]@{}; foreach ($k in @($Value.Keys | Sort-Object)) { $o[$k] = Convert-Canonical $Value[$k] }; return ($o | ConvertTo-Json -Depth 40 -Compress)
    }
    Convert-Canonical $Value | ConvertTo-Json -Depth 40 -Compress
}
function Convert-Canonical($Value) {
    if ($null -eq $Value) { return $null }
    if ($Value -is [Collections.IDictionary]) {
        $o = [ordered]@{}; foreach ($k in @($Value.Keys | Sort-Object)) { $o[$k] = Convert-Canonical $Value[$k] }; return $o
    }
    if ($Value -is [array]) { return ,@($Value | ForEach-Object { Convert-Canonical $_ }) }
    $Value
}
function Assert-Same($Before, $After, [string]$Message) {
    if ((Json-Canonical $Before) -cne (Json-Canonical $After)) { throw $Message }
}
function As-Utc($Value) {
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
    [datetimeoffset]::Parse([string]$Value).UtcDateTime
}
function Assert-Ignored([string]$Path) {
    & git -C $script:Repo check-ignore -q -- ($Path.Replace('\','/') + '/sentinel')
    if ($LASTEXITCODE -ne 0) { throw 'Private path must already be ignored; no ignore rules will be edited.' }
    $tracked = & git -C $script:Repo ls-files -- $Path
    if ($LASTEXITCODE -ne 0 -or $tracked) { throw 'Private path contains tracked files.' }
    $p = $Path
    while ($p) {
        if ((Test-Path -LiteralPath $p) -and ((Get-Item -LiteralPath $p -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Private path traverses a reparse point.' }
        $p = Split-Path $p -Parent
    }
}
function New-PrivateDirectory([string]$Path) {
    if (Test-Path -LiteralPath $Path) { throw 'Private run directory already exists.' }
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetOwner($sid); $acl.SetAccessRuleProtection($true, $false)
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
    # Create with its restrictive DACL, not a public directory followed by chmod.
    $info = [IO.DirectoryInfo]::new($Path)
    [IO.FileSystemAclExtensions]::Create($info, $acl)
    $actual = Get-Acl -LiteralPath $Path
    if (-not $actual.AreAccessRulesProtected) { throw 'Private ACL inheritance is not disabled.' }
    foreach ($rule in $actual.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
        if ($rule.IdentityReference.Value -ne $sid.Value -or $rule.AccessControlType -ne 'Allow') { throw 'Unexpected private-directory access rule.' }
    }
}
function Assert-PrivateFile([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.Length -le 0) { throw 'Private archive is not a nonempty regular file.' }
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    foreach ($rule in (Get-Acl -LiteralPath $Path).GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
        if ($rule.IdentityReference.Value -ne $sid.Value -or $rule.AccessControlType -ne 'Allow') { throw 'Private archive ACL is not account-only.' }
    }
}
function Save-PersistencePlan {
    $script:Result.phase = $script:Phase
    $script:Result | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $script:Evidence 'results.json') -Encoding utf8
    @{ id='PERSIST01'; phase=$script:Phase; project=$script:Project; run=$script:RunId;
         networkId=$script:Pinned['network']; oldIds=$script:Old; oldCreated=$script:OldCreated; currentPins=$script:Pinned;
       volumes=$script:Volumes; bindings=$script:Mounts; archives=$script:Archives;
       recovery='STOP on failure. Backups retained here. Inspect exact IDs/bindings and private deployment log on pg1. No automatic reinit/resync/rename/delete, no second recreation. A killed CLI does not cancel daemon/remote work.' } |
        ConvertTo-Json -Depth 30 | Set-Content -LiteralPath (Join-Path $script:Evidence 'recovery-plan.json') -Encoding utf8
}
function Node-Fixture([string]$Node, [string]$Mode, [string[]]$Values=@(), [int]$Seconds=30) {
    [void](Assert-Node $Node)
    if (($script:Deadline - (UtcNow)).TotalSeconds -lt ($Seconds + 15)) { throw 'Insufficient budget for bounded node operation; not started.' }
    if ((Get-FileHash -LiteralPath $script:Fixture -Algorithm SHA256).Hash -cne $script:FixtureHash) { throw 'Fixture changed during run.' }
    $text = [IO.File]::ReadAllText($script:Fixture)
    Invoke-Docker -Arguments (@('exec','-i',(ContainerName $Node),'timeout','--kill-after=5',"$Seconds",'bash','-s','--',$Mode,$Node,$script:RunId) + $Values) -InputText $text -Seconds ($Seconds+10)
}
function Read-Compose {
    if ((Get-FileHash -LiteralPath $script:Compose -Algorithm SHA256).Hash -cne $script:ComposeHash) { throw 'Compose definition changed.' }
    $r = Invoke-Docker -Arguments @('compose','--project-name',$script:Project,'--file',$script:Compose,'config','--format','json') -Seconds 30
    $c = $r.Text | ConvertFrom-Json -AsHashtable
    if ($c.name -cne $script:Project) { throw 'Compose project mismatch.' }
    Assert-Same @($script:Addresses.Keys | Sort-Object) @($c.services.Keys | Sort-Object) 'Compose must contain exactly the seven approved services.'
    foreach ($node in $script:Addresses.Keys) {
        $s = $c.services[$node]
        foreach ($k in $s.Keys) {
            if ($k -in @('command','entrypoint') -and $null -eq $s[$k]) { continue }
            if ($k -notin @('build','cgroup','hostname','image','networks','privileged','restart','stop_grace_period','tmpfs','volumes')) { throw 'Unexpected Compose service directive.' }
        }
        if ($s.image -cne 'pgha-edb18-node:rocky9' -or $s.hostname -cne $node -or $s.restart -cne 'no' -or
            -not $s.privileged -or $s.cgroup -cne 'host' -or $s.stop_grace_period -notin @('1m0s','60s')) { throw 'Compose OS-node definition mismatch.' }
        Assert-Same @('testnet') @($s.networks.Keys) 'Unexpected Compose network.'
        if ($s.networks.testnet.ipv4_address -ne $script:Addresses[$node]) { throw 'Compose address mismatch.' }
        Assert-Same @('/run','/run/lock','/tmp') @($s.tmpfs | Sort-Object) 'Unexpected tmpfs.'
        $expected = @('/sys/fs/cgroup','/vendor-rpms')
        if ($script:VolumeSuffix.ContainsKey($node)) { $expected += $(if ($node -in $script:PG) { '/pg' } else { '/var/lib/etcd' }) }
        Assert-Same @($expected | Sort-Object) @($s.volumes.target | Sort-Object) 'Unexpected Compose volume target.'
        foreach ($v in $s.volumes) {
            if ($v.target -eq '/sys/fs/cgroup') {
                if ($v.type -ne 'bind' -or $v.source -ne '/sys/fs/cgroup' -or $v['read_only']) { throw 'Cgroup binding mismatch.' }
            } elseif ($v.target -eq '/vendor-rpms') {
                if ($v.type -ne 'bind' -or -not $v.read_only -or (Normalize-Bind $v.source) -ine (Normalize-Bind (Join-Path $script:Repo 'prod_scripts/generated/vendor-rpms'))) { throw 'Vendor mirror binding mismatch.' }
            } elseif ($v.type -ne 'volume' -or $v.source -cne $script:VolumeSuffix[$node] -or $v['read_only']) { throw 'Data-volume definition mismatch.' }
        }
    }
    Assert-Same @('testnet') @($c.networks.Keys) 'Unexpected Compose network definitions.'
    $net = $c.networks.testnet
    if ($net.name -cne $script:Network -or $net.driver -ne 'bridge' -or $net['external']) { throw 'External/wrong Compose network.' }
    Assert-Same @($script:VolumeSuffix.Values | Sort-Object) @($c.volumes.Keys | Sort-Object) 'Unexpected Compose volume definitions.'
    foreach ($suffix in $script:VolumeSuffix.Values) {
        if ($c.volumes[$suffix].name -cne "${script:Project}_$suffix" -or $c.volumes[$suffix]['external'] -or $c.volumes[$suffix]['driver_opts']) { throw 'External/custom Compose volume.' }
    }
    if ($c['secrets'] -or $c['configs']) { throw 'No Compose secrets/config mounts are permitted.' }
    $c
}
function Normalize-Bind([string]$Path) {
    $p = $Path.Replace('\','/').TrimEnd('/')
    if ($p -match '^/(?:run/desktop/mnt/host|host_mnt)/([a-zA-Z])/(.*)$') { return "$($Matches[1]):/$($Matches[2])" }
    $p
}
function Get-OwnedNodes {
    Assert-Network
    $r = Invoke-Docker -Arguments @('ps','-a','--no-trunc','--filter',"label=com.docker.compose.project=$script:Project",'--format','{{.ID}}')
    $projectIds = @($r.Text -split '\r?\n' | Where-Object { $_ })
    if ($projectIds.Count -ne 7) { throw 'Project must have exactly seven containers (no client/orphan/other suite).' }
    $nodes = @{}
    foreach ($node in $script:Addresses.Keys) {
        $name = ContainerName $node; $c = Inspect-Container $name
        if ($c.Id -notin $projectIds -or $c.Name -cne "/$name" -or $c.Config.Image -cne 'pgha-edb18-node:rocky9' -or
            $c.Image -cne $script:ImageId -or $c.Config.Hostname -cne $node -or
            $c.Config.Labels['com.docker.compose.project'] -cne $script:Project -or
            $c.Config.Labels['com.docker.compose.service'] -cne $node -or
            $c.Config.Labels['com.docker.compose.container-number'] -ne '1' -or
            $c.HostConfig.RestartPolicy.Name -cne 'no' -or -not $c.HostConfig.Privileged -or
            $c.HostConfig['VolumesFrom'] -or
            ($c.HostConfig['PortBindings'] -and $c.HostConfig.PortBindings.Count -gt 0)) { throw 'Container ownership/image/isolation mismatch.' }
        Assert-Same @($script:Network) @($c.NetworkSettings.Networks.Keys) 'Node shares another network.'
        $n = $c.NetworkSettings.Networks[$script:Network]
        if ($n.NetworkID -ne $script:Pinned.network -or $n.IPAMConfig.IPv4Address -ne $script:Addresses[$node] -or
            ($c.State.Running -and $n.IPAddress -ne $script:Addresses[$node])) { throw 'Node network identity mismatch.' }
        $expected = @('/sys/fs/cgroup','/vendor-rpms')
        if ($script:VolumeSuffix.ContainsKey($node)) { $expected += $(if ($node -in $script:PG) { '/pg' } else { '/var/lib/etcd' }) }
        if ($c.Config['Volumes']) {
            foreach ($target in $c.Config.Volumes.Keys) { if ($target -notin $expected) { throw 'Unexpected declared container volume.' } }
        }
        $persistent = @($c.Mounts | Where-Object Type -ne 'tmpfs')
        Assert-Same @($expected | Sort-Object) @($persistent.Destination | Sort-Object) 'Unexpected container mounts.'
        foreach ($m in $c.Mounts) {
            if ($m.Type -eq 'tmpfs') { if ($m.Destination -notin @('/run','/run/lock','/tmp')) { throw 'Unexpected tmpfs mount.' }; continue }
            switch ($m.Destination) {
                '/sys/fs/cgroup' { if ($m.Type -ne 'bind' -or $m.Source -ne '/sys/fs/cgroup' -or -not $m.RW) { throw 'Invalid cgroup mount.' } }
                '/vendor-rpms' { if ($m.Type -ne 'bind' -or $m.RW -or (Normalize-Bind $m.Source) -ine (Normalize-Bind (Join-Path $script:Repo 'prod_scripts/generated/vendor-rpms'))) { throw 'Invalid vendor mount.' } }
                default { if ($m.Type -ne 'volume' -or -not $m.RW -or $m.Name -cne "${script:Project}_$($script:VolumeSuffix[$node])") { throw 'Invalid named volume.' } }
            }
        }
        $bindings = @($persistent | Sort-Object Destination | ForEach-Object { @{type=$_.Type; source=$_.Source; name=$_['Name']; destination=$_.Destination; rw=$_.RW} })
        if ($script:Mounts.ContainsKey($node)) { Assert-Same $script:Mounts[$node] $bindings 'Persistent bindings changed.' }
        else { $script:Mounts[$node] = $bindings }
        $nodes[$node] = $c
    }
    # Assert-Network allows the common client; PERSIST01 deliberately allows none.
    $net = @((Invoke-Docker -Arguments @('network','inspect',$script:Network)).Text | ConvertFrom-Json -AsHashtable)[0]
    foreach ($ep in $net.Containers.Values) {
        if ($ep.Name -notin @($script:Addresses.Keys | ForEach-Object { ContainerName $_ })) { throw 'Non-node endpoint on recreation network.' }
    }
    $nodes
}
function Assert-Volumes($Nodes) {
    foreach ($node in $script:VolumeSuffix.Keys) {
        $name = "${script:Project}_$($script:VolumeSuffix[$node])"
        $v = @((Invoke-Docker -Arguments @('volume','inspect',$name)).Text | ConvertFrom-Json -AsHashtable)[0]
        if ($v.Name -cne $name -or $v.Driver -cne 'local' -or $v.Scope -cne 'local' -or $v['Options'] -or
            $v.Labels['com.docker.compose.project'] -cne $script:Project -or
            $v.Labels['com.docker.compose.volume'] -cne $script:VolumeSuffix[$node] -or -not $v.CreatedAt -or -not $v.Mountpoint) { throw 'Named volume ownership/identity mismatch.' }
        $identity = @{name=$v.Name; createdAt=$v.CreatedAt; mountpoint=$v.Mountpoint; driver=$v.Driver; scope=$v.Scope; labels=$v.Labels; options=$v['Options']}
        if ($script:Volumes.ContainsKey($name)) { Assert-Same $script:Volumes[$name] $identity 'Named volume was replaced/changed.' }
        else { $script:Volumes[$name] = $identity }
        # Includes stopped containers and ALL projects. Only read their IDs, never mutate them.
        $r = Invoke-Docker -Arguments @('ps','-a','--no-trunc','--filter',"volume=$name",'--format','{{.ID}}')
        $consumers = @($r.Text -split '\r?\n' | Where-Object { $_ })
        Assert-Same @($Nodes[$node].Id) $consumers 'An unexpected container consumes a persistence volume.'
    }
}
function Assert-Envelope {
    Assert-Cluster
    $nodes = Get-OwnedNodes
    Assert-Volumes $nodes
    Assert-Same $script:ComposeDefinition (Read-Compose) 'Resolved Compose definition changed.'
    $image = @((Invoke-Docker -Arguments @('image','inspect','pgha-edb18-node:rocky9')).Text | ConvertFrom-Json -AsHashtable)[0]
    if ($image.Id -cne $script:ImageId) { throw 'OS image tag moved during suite.' }
}
function Wait-PersistenceBaseline {
    $until = (UtcNow).AddSeconds(240); $stable = $null
    do {
        $states = Get-PgSnapshot; $primary = Get-Primary $states
        if ($primary -and $primary -ne 'pg-node-01') { throw 'Leadership drift: serial reinstallation requires the original pg1 primary.' }
        $ok = $primary -eq 'pg-node-01' -and $states['pg-node-02'].state -eq 'READ_ONLY' -and
            $states['pg-node-01'].sysid -eq $script:SystemId -and $states['pg-node-02'].sysid -eq $script:SystemId
        if ($ok) { $ok = (Test-Streaming $primary) -and (Test-Services) -and @(Get-VipOwners).Count -eq 1 }
        if ($ok) { Assert-EtcdIdentity (Get-EtcdState -RequireHealth) }
        if ($ok) { $ok = (Node-Fixture 'pg-node-01' 'routes' @() 60).Text.Trim() -ceq 'ROUTES_OK' }
        if ($ok) {
            if ($null -eq $stable) { $stable = UtcNow }
            if (((UtcNow)-$stable).TotalSeconds -ge $script:ObserveSeconds) { return }
        } else { $stable = $null }
    } while ((UtcNow) -lt $until -and (UtcNow) -lt $script:Deadline)
    throw 'Healthy role/stream/service baseline did not stabilize.'
}
function Get-Ledger([string]$Node) {
    $owned = Node-Sql $Node "SELECT obj_description('pgha_acceptance'::regnamespace,'pg_namespace')='pgha-edb18 isolated acceptance v1' AND obj_description('pgha_acceptance.ledger'::regclass,'pg_class')='pgha-edb18 isolated acceptance ledger v1';"
    if ($owned.Text.Trim() -cne 't') { throw 'Ledger is not acceptance-owned.' }
    $r = Node-Sql $Node "SELECT run_id,id,encode(convert_to(payload,'UTF8'),'hex'),checksum,md5(payload) FROM pgha_acceptance.ledger ORDER BY run_id,id;"
    $text = $r.Text.Replace("`r`n","`n").TrimEnd("`n")
    if (-not $text) { throw 'An existing nonempty acceptance ledger is required.' }
    foreach ($line in ($text -split "`n")) {
        $f = $line.Split('|')
        if ($f.Count -ne 5 -or $f[0] -notmatch '^[0-9a-f-]{36}$' -or $f[1] -notmatch '^[0-9a-f-]{36}$' -or
            $f[2] -notmatch '^(?:[0-9a-f]{2})*$' -or $f[3] -notmatch '^[0-9a-f]{32}$' -or $f[3] -cne $f[4]) { throw 'Ledger projection/checksum invalid.' }
    }
    $text
}
function Wait-LedgerBarrier {
    $lsn = (Node-Sql 'pg-node-01' 'SELECT pg_current_wal_flush_lsn();').Text.Trim()
    if ($lsn -notmatch '^[0-9A-F]+/[0-9A-F]+$') { throw 'Invalid WAL flush barrier.' }
    $until = (UtcNow).AddSeconds(120)
    do {
        $r = Node-Sql 'pg-node-02' "SELECT pg_last_wal_replay_lsn() >= '$lsn'::pg_lsn;"
        if ($r.Text.Trim() -ceq 't') { Write-Event 'wal-replay-barrier' @{lsn=$lsn}; return }
    } while ((UtcNow) -lt $until -and (UtcNow) -lt $script:Deadline)
    throw 'Replica did not reach WAL flush barrier.'
}
function Stop-OwnedService([string]$Node, [string]$Service) {
    Assert-Envelope
    $script:Phase = "stopping-$Node-$Service"; Save-PersistencePlan
    if ((Node-Fixture $Node 'stop' @($Service) 100).Text.Trim() -cne 'STOPPED') { throw 'Graceful stop not proven.' }
    Write-Event 'graceful-stop' @{node=$Node; service=$Service}
}

try {
    # Same lock as existing failure suites; fail immediately if one is active.
    # Do NOT initialize a client, reset pins, or edit another suite's directory ACL.
    $private = Join-Path $script:Repo 'prod_scripts/generated/test-config'
    Assert-Ignored $private
    if (-not (Test-Path -LiteralPath $private -PathType Container)) { throw 'Existing suite lock directory missing.' }
    $script:Lock = [IO.File]::Open((Join-Path $private 'suite.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    $parent = Join-Path $script:Repo 'prod_scripts/generated/persistence'
    Assert-Ignored $parent
    if (-not (Test-Path -LiteralPath $parent)) { New-PrivateDirectory $parent }
    $runPath = Join-Path $parent $script:RunId
    Assert-Ignored $runPath
    New-PrivateDirectory $runPath
    $script:Evidence = $runPath
    $script:Deadline = (UtcNow).AddMinutes(90)
    $script:ComposeHash = (Get-FileHash -LiteralPath $script:Compose -Algorithm SHA256).Hash
    $script:FixtureHash = (Get-FileHash -LiteralPath $script:Fixture -Algorithm SHA256).Hash
    Save-PersistencePlan
    $script:ComposeDefinition = Read-Compose
    $image = @((Invoke-Docker -Arguments @('image','inspect','pgha-edb18-node:rocky9')).Text | ConvertFrom-Json -AsHashtable)[0]
    if ($image.Id -notmatch '^sha256:[0-9a-f]{64}$' -or $image.Config['Volumes'] -or $image.Config['Entrypoint']) { throw 'Unexpected OS image metadata.' }
    Assert-Same @('/usr/sbin/init') @($image.Config.Cmd) 'Image must boot the reviewed OS systemd entrypoint.'
    $script:ImageId = $image.Id
    Assert-Cluster
    $nodes = Get-OwnedNodes; Assert-Volumes $nodes
    foreach ($node in $script:Addresses.Keys) {
        if (-not $nodes[$node].State.Running) { throw 'Do not adopt a pre-existing outage.' }
        $script:Old[$node] = $nodes[$node].Id
        $script:OldCreated[$node] = (As-Utc $nodes[$node].Created).ToString('o')
    }
    $script:Phase = 'preflight'; Save-PersistencePlan
    [void](Node-Fixture 'pg-node-01' 'controller-check')
    # Require the controller's actual installer and guards to be the reviewed source.
    $code = (Node-Fixture 'pg-node-01' 'controller-code').Text
    foreach ($line in @($code -split '\r?\n' | Where-Object { $_ })) {
        if ($line -notmatch '^([0-9a-f]{64})  (deploy\.sh|(?:lib|server-scripts)/[A-Za-z0-9_./-]+)$') { throw 'Unexpected controller source manifest.' }
        $hash = $Matches[1]; $rel = $Matches[2]
        if ($rel.Split('/') -contains '..') { throw 'Unsafe source manifest path.' }
        $path = Join-Path (Join-Path $script:Repo 'prod_scripts') $rel
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw 'Controller source is not present for local review.' }
        # Host Git checkout can use CRLF, whereas Linux tar/checkout uses LF.
        $bytes = [Text.Encoding]::UTF8.GetBytes([IO.File]::ReadAllText($path).Replace("`r`n","`n"))
        if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -ine $hash) { throw 'Controller installer differs from reviewed source; redeploy/review first.' }
    }
    if (-not $code -or $code -notmatch '  deploy\.sh') { throw 'Controller code manifest missing.' }
    $script:SecretsBefore = (Node-Fixture 'pg-node-01' 'controller-secrets').Text
    $script:Meta = @{}
    foreach ($node in $script:PG) {
        $script:Meta[$node] = (Invoke-NodeScript -Node $node -Mode pg-meta -Values @($script:Addresses[$node])).Text | ConvertFrom-Json -AsHashtable
        if ($script:Meta[$node].scope -ne 'pgha-edb18-test' -or $script:Meta[$node].name -notmatch '^[A-Za-z0-9_-]+$') { throw 'Unexpected Patroni identity.' }
    }
    if ($script:Meta[$script:PG[0]].name -ceq $script:Meta[$script:PG[1]].name) { throw 'Duplicate PG member names.' }
    $script:ObserveSeconds = [math]::Max(35, 2 * [int]$script:Meta['pg-node-01'].loop_wait + 5)
    if ($script:ObserveSeconds -gt 120) { throw 'Baseline timing outside test envelope.' }
    $script:EtcdIdentity = Get-EtcdState -RequireHealth
    foreach ($node in $script:ET) { $script:EtcdConfig[$node] = (Node-Fixture $node 'etcd-config').Text }
    $states = Get-PgSnapshot
    if ((Get-Primary $states) -ne 'pg-node-01') { throw 'Requires pg1 primary: normal deploy starts pg1 first; no automatic switchover.' }
    $script:SystemId = $states['pg-node-01'].sysid
    Wait-PersistenceBaseline
    foreach ($node in $script:Addresses.Keys) {
        [void](Node-Fixture $node 'repository-check' @() 180)
    }
    Wait-LedgerBarrier
    $script:Ledger = Get-Ledger 'pg-node-01'
    foreach ($node in $script:PG) {
        $rows = Get-Ledger $node
        if ($rows -cne $script:Ledger) { throw 'Baseline ledger rows differ.' }
        [IO.File]::WriteAllText((Join-Path $script:Evidence "before-$node-ledger.tsv"), $rows, [Text.UTF8Encoding]::new($false))
    }
    foreach ($node in $script:VolumeSuffix.Keys) { $script:Storage[$node] = (Node-Fixture $node 'storage').Text | ConvertFrom-Json -AsHashtable }
     @{ systemId=$script:SystemId; pg=$states; etcd=$script:EtcdIdentity; etcdConfigHashes=$script:EtcdConfig;
         storage=$script:Storage; imageId=$script:ImageId; meta=$script:Meta; privateConfigTlsHashes=$script:SecretsBefore } |
        ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $script:Evidence 'before.json') -Encoding utf8

    $script:Phase = 'private-backup'; Save-PersistencePlan
    foreach ($node in $script:Addresses.Keys) {
        Assert-Envelope
        $manifest = (Node-Fixture $node 'backup' @() 180).Text
        $archiveHashes = @{}
        foreach ($line in @((Node-Fixture $node 'archive-hashes').Text -split '\r?\n' | Where-Object { $_ })) {
            if ($line -notmatch '^([0-9a-f]{64})  (ssh|controller)\.tar$') { throw 'Invalid private archive hash projection.' }
            $archiveHashes[$Matches[2]] = $Matches[1]
        }
        $kinds = @('ssh'); if ($node -eq 'pg-node-01') { $kinds += 'controller' }
        foreach ($kind in $kinds) {
            $dest = Join-Path $script:Evidence "$node-$kind.tar"
            [void](Invoke-Docker -Arguments @('cp',"$(ContainerName $node):$script:Stage/$kind.tar",$dest) -Seconds 180)
            Assert-PrivateFile $dest
            $hostHash = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash
            if (-not $archiveHashes.ContainsKey($kind) -or $hostHash -ine $archiveHashes[$kind]) { throw 'Private archive transfer checksum mismatch; do not recreate.' }
            $script:Archives["$node/$kind"] = @{file="$node-$kind.tar"; sha256=$hostHash}
        }
        $script:Archives["$node/manifest"] = $manifest
        Save-PersistencePlan
    }
    # Last healthy baseline before the first disruptive action; no background writer.
    Wait-PersistenceBaseline
    if ((Node-Fixture 'pg-node-01' 'controller-secrets').Text -cne $script:SecretsBefore) { throw 'Controller changed during backup; do not recreate.' }
    foreach ($node in $script:PG) { if ((Get-Ledger $node) -cne $script:Ledger) { throw 'Ledger changed during backup; quiesce writers before recreation.' } }
    foreach ($node in $script:HA) {
        Stop-OwnedService $node 'keepalived'
        Stop-OwnedService $node 'haproxy'
    }
    Wait-LedgerBarrier
    foreach ($node in $script:PG) { if ((Get-Ledger $node) -cne $script:Ledger) { throw 'Ledger changed during quiescence.' } }
    # Standby FIRST, then primary: do not create an avoidable promotion/divergence.
    Stop-OwnedService 'pg-node-02' 'patroni'
    if ((Get-Primary (Get-PgSnapshot)) -ne 'pg-node-01' -or (Get-Ledger 'pg-node-01') -cne $script:Ledger) { throw 'Primary/ledger drift during shutdown.' }
    Stop-OwnedService 'pg-node-01' 'patroni'
    $lastEtcd = Get-EtcdState -RequireHealth; Assert-EtcdIdentity $lastEtcd
    $leader = Etcd-Leader $lastEtcd
    foreach ($node in (@($script:ET | Where-Object { $_ -ne $leader }) + @($leader))) { Stop-OwnedService $node 'etcd' }
    foreach ($node in $script:VolumeSuffix.Keys) { Assert-Same $script:Storage[$node] ((Node-Fixture $node 'storage').Text | ConvertFrom-Json -AsHashtable) 'Storage identity changed before recreation.' }

    Assert-Envelope
    $script:Phase = 'recreation-in-flight'; Save-PersistencePlan
    Write-Event 'recreation-requested' @{utc=(UtcNow).ToString('o'); oldIds=$script:Old}
    # No down, rm, commit, build, volume renewal, orphan removal, or pull.
    [void](Invoke-Docker -Arguments (@('compose','--project-name',$script:Project,'--file',$script:Compose,
        'up','-d','--force-recreate','--no-build','--pull','never','--no-deps') + @($script:Addresses.Keys)) -Seconds 300)

    # Single explicit identity transition. OLD pins remain in force unless ALL seven
    # newly inspected objects pass ownership/image/network/volume/creation checks.
    # This never disables Assert-Node or clears/reseeds the network pin.
    $new = Get-OwnedNodes; Assert-Volumes $new
    foreach ($node in $script:Addresses.Keys) {
        if ($new[$node].Id -eq $script:Old[$node] -or $new[$node].Id -in $script:Old.Values -or -not $new[$node].State.Running -or
            (As-Utc $new[$node].Created) -le (As-Utc $script:OldCreated[$node])) { throw 'Actual fresh container recreation not proven for every node.' }
    }
    if (@($new.Values.Id | Select-Object -Unique).Count -ne 7) { throw 'New container IDs are not unique.' }
    foreach ($node in $script:Addresses.Keys) { $script:Pinned[$node] = $new[$node].Id }
    Assert-Envelope
    $script:Result.recreated = $true
    $script:Phase = 'fresh-os-verification'; Save-PersistencePlan
    foreach ($node in $script:Addresses.Keys) {
        if ((Node-Fixture $node 'fresh' @() 120).Text.Trim() -cne 'OS_ONLY') { throw 'Fresh OS-only state not proven.' }
    }
    foreach ($node in $script:VolumeSuffix.Keys) { Assert-Same $script:Storage[$node] ((Node-Fixture $node 'storage').Text | ConvertFrom-Json -AsHashtable) 'Retained storage missing before installation; NEVER initialize/clone.' }

    $script:Phase = 'restore-private-state'; Save-PersistencePlan
    foreach ($node in $script:Addresses.Keys) {
        Assert-Envelope
        [void](Node-Fixture $node 'restore-stage')
        $kinds = @('ssh'); if ($node -eq 'pg-node-01') { $kinds += 'controller' }
        foreach ($kind in $kinds) {
            $record = $script:Archives["$node/$kind"]
            $src = Join-Path $script:Evidence $record.file
            Assert-PrivateFile $src
            if ((Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash -cne $record.sha256) { throw 'Private archive changed; restoration refused.' }
            [void](Invoke-Docker -Arguments @('cp',$src,"$(ContainerName $node):$script:Stage/$kind.tar") -Seconds 180)
        }
        $manifest = (Node-Fixture $node 'restore' @() 180).Text
        if ($manifest -cne $script:Archives["$node/manifest"]) { throw 'Restored private content/POSIX metadata differs.' }
        Write-Event 'private-state-restored' @{node=$node; verified=$true}
    }
    if ((Node-Fixture 'pg-node-01' 'controller-secrets').Text -cne $script:SecretsBefore) { throw 'Controller passwords/config/CA/TLS changed.' }
    Assert-Envelope
    $script:Phase = 'normal-admin-ssh-deployment'; Save-PersistencePlan
    if ((Node-Fixture 'pg-node-01' 'deploy' @() 3600).Text.Trim() -cne 'DEPLOY_VERIFIED') { throw 'Normal deployment/full verification did not complete.' }

    $script:Phase = 'post-verification'; Save-PersistencePlan
    Assert-Envelope
    if ((Node-Fixture 'pg-node-01' 'controller-secrets').Text -cne $script:SecretsBefore) { throw 'Normal deployment changed private config/CA/TLS.' }
    foreach ($node in $script:PG) {
        $meta = (Invoke-NodeScript -Node $node -Mode pg-meta -Values @($script:Addresses[$node])).Text | ConvertFrom-Json -AsHashtable
        Assert-Same $script:Meta[$node] $meta 'Patroni metadata changed.'
    }
    Wait-PersistenceBaseline
    Assert-EtcdIdentity (Get-EtcdState -RequireHealth)
    foreach ($node in $script:ET) {
        if ((Node-Fixture $node 'etcd-config').Text -cne $script:EtcdConfig[$node]) { throw 'Regenerated etcd config/service differs from the original.' }
    }
    foreach ($node in $script:Addresses.Keys) {
        $ssh = (Node-Fixture $node 'ssh-manifest').Text.Trim()
        $beforeSsh = @($script:Archives["$node/manifest"] -split '\r?\n' | Where-Object { $_ })[0]
        if ($ssh -cne $beforeSsh) { throw 'SSH identity/authorized keys/metadata changed during deployment.' }
    }
    Wait-LedgerBarrier
    foreach ($node in $script:PG) {
        $rows = Get-Ledger $node
        [IO.File]::WriteAllText((Join-Path $script:Evidence "after-$node-ledger.tsv"), $rows, [Text.UTF8Encoding]::new($false))
        if ($rows -cne $script:Ledger) { throw 'Full ledger row/checksum equality failed after recreation.' }
    }
    $afterStorage = @{}
    foreach ($node in $script:VolumeSuffix.Keys) {
        $afterStorage[$node] = (Node-Fixture $node 'storage').Text | ConvertFrom-Json -AsHashtable
        Assert-Same $script:Storage[$node] $afterStorage[$node] 'Data/WAL/PG_VERSION/etcd directory identity changed; no reinit/clone accepted.'
    }
    Assert-Envelope
    $finalPg = Get-PgSnapshot; $finalEtcd = Get-EtcdState -RequireHealth
    Assert-EtcdIdentity $finalEtcd
    if ((Get-Primary $finalPg) -ne 'pg-node-01' -or $finalPg['pg-node-02'].state -ne 'READ_ONLY' -or
        $finalPg['pg-node-01'].sysid -ne $script:SystemId -or $finalPg['pg-node-02'].sysid -ne $script:SystemId -or
        -not (Test-Streaming 'pg-node-01')) { throw 'Final roles/system identifiers/streaming changed.' }
    @{ pg=$finalPg; etcd=$finalEtcd; storage=$afterStorage;
       oldIds=$script:Old; newIds=$script:Pinned; volumes=$script:Volumes; bindings=$script:Mounts;
       ledgerRows=($script:Ledger -split "`n").Count; ledgerEqualOnBoth=$true;
       normalDeploymentVerified=$true; privateStateVerified=$true } |
        ConvertTo-Json -Depth 30 | Set-Content -LiteralPath (Join-Path $script:Evidence 'after.json') -Encoding utf8
    $script:Result.restored = $true; $script:Result.status = 'PASS'
    $script:Result.reason = 'All seven IDs replaced; same network/volumes/inodes/system ID/etcd IDs/full ledger; normal signed installation and full deployment verification succeeded.'
    $script:Phase = 'complete'
} catch {
    # Do not echo native output, parsed config, deployment logs or exception text.
    $script:Result.status = 'FAIL'
    $script:Result.reason = if ($script:Evidence) {
        "Failed in phase $script:Phase. No destructive recovery attempted. Any completed private backups are retained; inspect recovery plan and node-local private deployment log."
    } else {
        'PERSIST01 preflight/lock failed before Docker access. No recreation attempted. Check the existing suite lock, ignore rules and Windows private-directory permissions.'
    }
    if ($script:Evidence) {
        Write-Event 'failure' @{phase=$script:Phase; exceptionType=$_.Exception.GetType().FullName;
            sourceLine=$_.InvocationInfo.ScriptLineNumber; message='Native output withheld; manual review required.'}
    }
} finally {
    $script:Result.endUtc = (UtcNow).ToString('o')
    try { if ($script:Evidence) { Save-PersistencePlan } }
    finally { if ($script:Lock) { $script:Lock.Dispose(); $script:Lock = $null } }
    $script:Deadline = [datetime]::MaxValue
}
if ($script:Evidence) { Write-Output "PERSIST01 $($script:Result.status). Private evidence/backups: $script:Evidence" }
if ($script:Result.status -ne 'PASS') { throw $script:Result.reason }