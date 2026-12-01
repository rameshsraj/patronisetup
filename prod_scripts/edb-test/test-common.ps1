#requires -Version 7.0
# Isolated acceptance harness. Dot-sourcing defines functions only; it performs no I/O.
# No SSH, Compose up/down, prune, volume removal, reinit, resync, or copied binaries.
# Windows host; Docker/daemon access is required ONLY when an entrypoint is authorized.
# A suite starts healthy, owns its mutations, restores them, and refuses pre-existing faults.
# Killing PowerShell/engine/host bypasses finally: recovery-plan.json is the manual handover.
# Docker subprocesses use ArgumentList + ExitCode (not shell parsing or stale LASTEXITCODE).
# External timeout bounds the work INSIDE containers even if the host Docker CLI is killed.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:Project = 'pgha-edb18'
$script:Network = 'pgha-edb18_testnet'
$script:Client = 'pgha-edb18-client'
$script:Here = $PSScriptRoot
$script:Repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$script:Addresses = [ordered]@{
    'etcd-node-01' = '172.30.81.11'; 'etcd-node-02' = '172.30.81.12'; 'etcd-node-03' = '172.30.81.13'
    'pg-node-01' = '172.30.81.21'; 'pg-node-02' = '172.30.81.22'
    'haproxy-node-01' = '172.30.81.31'; 'haproxy-node-02' = '172.30.81.32'
}
$script:PG = @('pg-node-01', 'pg-node-02')
$script:ET = @('etcd-node-01', 'etcd-node-02', 'etcd-node-03')
$script:HA = @('haproxy-node-01', 'haproxy-node-02')
$script:Pinned = @{}
$script:Deadline = [datetime]::MaxValue
$script:Scenario = $null
$script:ClientId = $null
$script:ClientOwned = $false
$script:Lock = $null
$script:Writer = $null
$script:Evidence = $null

function UtcNow { [datetime]::UtcNow }
function ContainerName([string]$Node) {
    if (-not $script:Addresses.Contains($Node)) { throw 'Target outside the fixed test allowlist.' }
    "$script:Project-$Node-1"
}
function Start-DockerProcess {
    param([string[]]$Arguments, [string]$InputText = '', [int]$Seconds = 20)
    $remaining = ($script:Deadline - (UtcNow)).TotalSeconds
    if ($remaining -le 0) { throw 'Wall-clock deadline exceeded.' }
    $Seconds = [int][math]::Min([double]$Seconds, [math]::Max(1.0, [math]::Floor($remaining)))
    $psi = [Diagnostics.ProcessStartInfo]::new('docker')
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
    foreach ($arg in $Arguments) { [void]$psi.ArgumentList.Add($arg) }
    $p = [Diagnostics.Process]::new(); $p.StartInfo = $psi
    if (-not $p.Start()) { throw 'Could not start Docker CLI.' }
    $outTask = $p.StandardOutput.ReadToEndAsync(); $errTask = $p.StandardError.ReadToEndAsync()
    if ($InputText) { $p.StandardInput.Write($InputText.Replace("`r`n", "`n")) }
    $p.StandardInput.Close()
    @{ Process = $p; Output = $outTask; Error = $errTask; Until = (UtcNow).AddSeconds($Seconds) }
}
function Complete-DockerProcess($Handle, [switch]$AllowFailure) {
    $p = $Handle.Process
    $milliseconds = [int][math]::Max(0, [math]::Min(2147483647, ($Handle.Until - (UtcNow)).TotalMilliseconds))
    if (-not $p.WaitForExit($milliseconds)) {
        $p.Kill($true); [void]$p.WaitForExit(2000)
        $p.Dispose()
        throw 'Docker CLI deadline exceeded; remote outcome may be ambiguous. Inspect recovery-plan.json.'
    }
    $result = @{ Code = $p.ExitCode; Text = $Handle.Output.GetAwaiter().GetResult() }
    # Never echo native stderr/arguments: operations/config errors can contain credentials.
    [void]$Handle.Error.GetAwaiter().GetResult(); $p.Dispose()
    if ($result.Code -ne 0 -and -not $AllowFailure) { throw "Docker operation failed, exit $($result.Code); native output withheld." }
    $result
}
function Invoke-Docker {
    param([string[]]$Arguments, [string]$InputText = '', [int]$Seconds = 20, [switch]$AllowFailure)
    Complete-DockerProcess (Start-DockerProcess -Arguments $Arguments -InputText $InputText -Seconds $Seconds) -AllowFailure:$AllowFailure
}
function Inspect-Container([string]$Name) {
    $r = Invoke-Docker -Arguments @('inspect', '--type', 'container', $Name)
    @($r.Text | ConvertFrom-Json -AsHashtable)[0]
}
function Assert-Network {
    $r = Invoke-Docker -Arguments @('network', 'inspect', $script:Network)
    $n = @($r.Text | ConvertFrom-Json -AsHashtable)[0]
    if ($n.Name -ne $script:Network -or $n.Labels['com.docker.compose.project'] -ne $script:Project -or
        $n.Labels['com.docker.compose.network'] -ne 'testnet' -or $n.Driver -ne 'bridge' -or
        @($n.IPAM.Config).Count -ne 1 -or $n.IPAM.Config[0].Subnet -ne '172.30.81.0/24' -or
        $n.IPAM.Config[0].IPRange -ne '172.30.81.240/28') { throw 'Network ownership/IPAM mismatch.' }
    if ($script:Pinned.ContainsKey('network') -and $script:Pinned.network -ne $n.Id) { throw 'Network was replaced during this suite.' }
    $script:Pinned.network = $n.Id
    $allowed = @($script:Addresses.Keys | ForEach-Object { ContainerName $_ }) + $script:Client
    foreach ($endpoint in $n.Containers.Values) {
        if ($endpoint.Name -notin $allowed) { throw 'An unrelated endpoint shares the test network; refusing disruption.' }
    }
}
function Assert-Node([string]$Node) {
    $name = ContainerName $Node; $c = Inspect-Container $name
    if ($c.Name -ne "/$name" -or $c.Config.Image -ne 'pgha-edb18-node:rocky9' -or
        $c.Config.Labels['com.docker.compose.project'] -ne $script:Project -or
        $c.Config.Labels['com.docker.compose.service'] -ne $Node -or
        $c.Config.Labels['com.docker.compose.container-number'] -ne '1' -or
        $c.HostConfig.RestartPolicy.Name -ne 'no' -or
        @($c.NetworkSettings.Networks.Keys).Count -ne 1 -or
        -not $c.NetworkSettings.Networks.ContainsKey($script:Network)) { throw "Ownership/restart/network mismatch: $Node" }
    $network = $c.NetworkSettings.Networks[$script:Network]
    # A stopped container can have an empty actual IP; the requested static IP must persist.
    if ($network.IPAMConfig.IPv4Address -ne $script:Addresses[$Node] -or
        ($c.State.Running -and $network.IPAddress -ne $script:Addresses[$Node])) { throw "Address mismatch: $Node" }
    if ($script:Pinned.ContainsKey($Node) -and $script:Pinned[$Node] -ne $c.Id) { throw "Container replaced during suite: $Node" }
    $script:Pinned[$Node] = $c.Id
    $mount = if ($Node -in $script:PG) { '/pg' } elseif ($Node -in $script:ET) { '/var/lib/etcd' } else { '' }
    if ($mount) {
        $m = @($c.Mounts | Where-Object Destination -eq $mount)
        $suffix = @{ 'pg-node-01'='pg01'; 'pg-node-02'='pg02'; 'etcd-node-01'='etcd01'; 'etcd-node-02'='etcd02'; 'etcd-node-03'='etcd03' }[$Node]
        if ($m.Count -ne 1 -or $m[0].Type -ne 'volume' -or $m[0].Name -ne "${script:Project}_$suffix" -or -not $m[0].RW) {
            throw "Required persistence mount mismatch: $Node"
        }
    }
    $c
}
function Assert-Cluster {
    Assert-Network
    foreach ($node in $script:Addresses.Keys) { [void](Assert-Node $node) }
}
function Assert-Client {
    Assert-Network
    $c = Inspect-Container $script:Client
    if ($c.Id -ne $script:ClientId -or $c.Config.Labels['com.docker.compose.project'] -ne $script:Project -or
        $c.Config.Labels['com.docker.compose.service'] -ne 'acceptance-client' -or
        $c.Config.Labels['pgha.acceptance.run'] -ne $script:RunId -or $c.HostConfig.Privileged -or
        @($c.NetworkSettings.Networks.Keys).Count -ne 1 -or -not $c.NetworkSettings.Networks.ContainsKey($script:Network) -or
        ($c.HostConfig.PortBindings -and $c.HostConfig.PortBindings.Count -gt 0)) { throw 'Client ownership/isolation mismatch.' }
    if ($c.State.Running -and $c.NetworkSettings.Networks[$script:Network].IPAddress -notmatch '^172\.30\.81\.(24[0-9]|25[0-4])$') {
        throw 'Client is outside the dynamic IP range.'
    }
}
function Invoke-NodeScript {
    param([string]$Node, [string]$Mode, [string[]]$Values = @(), [switch]$AllowFailure, [switch]$Mutation)
    if ($Mutation) { Assert-Cluster } else { [void](Assert-Node $Node) }
    $source = [IO.File]::ReadAllText((Join-Path $script:Here 'client-sql.sh'))
    Invoke-Docker -Arguments (@('exec', '-i', (ContainerName $Node), 'timeout', '--kill-after=2', '15', 'bash', '-s', $Mode) + $Values) -InputText $source -Seconds 20 -AllowFailure:$AllowFailure
}
function Node-Sql([string]$Node, [string]$Sql, [switch]$AllowFailure) {
    Invoke-NodeScript -Node $Node -Mode node-sql -Values @($Sql) -AllowFailure:$AllowFailure
}
function Vip-Sql([int]$Port, [string]$Sql, [switch]$AllowFailure) {
    Assert-Client
    $r = Invoke-Docker -Arguments @('exec', $script:Client, 'bash', '/tests/client-sql.sh', 'vip', "$Port", $Sql) -Seconds 15 -AllowFailure:$AllowFailure
    # Expected endpoint outage: libpq connection error or external query deadline.
    # A Docker/exec/config/SQL syntax error is NOT evidence that a route failed safely.
    if ($r.Code -notin @(0,2,124,137)) { throw "Client probe infrastructure/SQL failure, exit $($r.Code), not an expected endpoint outage." }
    $r
}
function Write-Event([string]$Type, $Data) {
    @{ utc=(UtcNow).ToString('o'); type=$Type; data=$Data } | ConvertTo-Json -Depth 15 -Compress |
        Add-Content -LiteralPath (Join-Path $script:Evidence 'observations.jsonl') -Encoding utf8
}
function Save-Results {
    $script:Results | ConvertTo-Json -Depth 15 | Set-Content (Join-Path $script:Evidence 'results.json') -Encoding utf8
    $script:Results | Select-Object id,description,status,reason,startUtc,endUtc,durationSeconds,restored,rtoSeconds,maxAckGapSeconds,acknowledged,ambiguous,lostPrimary,lostStandby |
        Export-Csv (Join-Path $script:Evidence 'results.csv')
}
function Get-PgSnapshot {
    $states = @{}
    foreach ($node in $script:PG) {
        $c = Assert-Node $node
        $state = @{ node=$node; state='UNKNOWN'; sysid=''; timeline=''; sampledUtc=(UtcNow).ToString('o') }
        if (-not $c.State.Running) { $state.state = 'CONTAINER_STOPPED' }
        else {
            $r = Invoke-NodeScript -Node $node -Mode pg-state -AllowFailure
            $line = $r.Text.Trim()
            if ($r.Code -eq 0 -and $line -match '^(t|f)\|(on|off)\|([0-9]+)\|([0-9]+)$') {
                $recovery = $Matches[1]; $readOnly = $Matches[2]; $state.sysid = $Matches[3]; $state.timeline = $Matches[4]
                # default_transaction_read_only is not fencing: a primary can override
                # it with SET TRANSACTION READ WRITE. Only recovery proves this branch.
                if ($recovery -eq 't') { $state.state = 'READ_ONLY' }
                else {
                    # Check real transaction-ID allocation, not only an HTTP role label.
                    $w = Node-Sql $node 'BEGIN; SET TRANSACTION READ WRITE; SELECT pg_current_xact_id(); ROLLBACK;' -AllowFailure
                    if ($w.Code -eq 0 -and $w.Text.Trim() -match '^\d+$') { $state.state = 'WRITABLE' }
                }
            } elseif ($r.Code -eq 0 -and $line -eq 'PROCESS_ABSENT') { $state.state = 'PROCESS_ABSENT' }
        }
        $states[$node] = $state
    }
    Write-Event 'pg-sample-not-durable-fencing-proof' $states
    if (@($states.Values | Where-Object state -eq WRITABLE).Count -gt 1) { throw 'Safety failure: two reachable writable PostgreSQL nodes observed in one sample window.' }
    if ($script:Scenario -and $script:OriginalPrimary -and -not $script:PgChanged) {
        $observedPrimary = Get-Primary $states
        if ($observedPrimary -and $observedPrimary -ne $script:OriginalPrimary) { throw 'Unexpected PG promotion during a scenario that must preserve leadership.' }
    }
    $states
}
function Get-Primary($States) {
    $nodes = @($script:PG | Where-Object { $States[$_].state -eq 'WRITABLE' })
    if ($nodes.Count -eq 1) { return $nodes[0] }
    ''
}
function Other-Pg([string]$Node) { @($script:PG | Where-Object { $_ -ne $Node })[0] }
function Get-VipOwners {
    $owners = @()
    foreach ($node in $script:HA) {
        $c = Assert-Node $node
        if ($c.State.Running) {
            $r = Invoke-Docker -Arguments @('exec', (ContainerName $node), 'timeout', '5', 'ip', '-j', '-4', 'addr', 'show', 'dev', 'eth0')
            foreach ($iface in @($r.Text | ConvertFrom-Json -AsHashtable)) {
                if (@($iface.addr_info | Where-Object local -eq '172.30.81.100').Count -gt 0) { $owners += $node }
            }
        }
    }
    Write-Event 'vip-owners' @($owners)
    if ($owners.Count -gt 1) { throw 'Safety failure: duplicate VIP ownership.' }
    $owners
}
function Get-EtcdState([string[]]$Nodes = $script:ET, [switch]$RequireHealth) {
    $result = @{}
    foreach ($node in $Nodes) {
        $r = Invoke-NodeScript -Node $node -Mode etcd -Values @($node, $script:Addresses[$node], 'status')
        # Preserve uint64 IDs as decimal STRINGS across all PowerShell 7 versions.
        $json = [regex]::Replace($r.Text, '"(cluster_id|member_id|leader)"\s*:\s*(\d+)', '"$1":"$2"')
        $s = @($json | ConvertFrom-Json -AsHashtable)[0].Status
        # etcd omits the optional errors key on healthy endpoints; index notation
        # deliberately tolerates its absence under PowerShell StrictMode.
        if ($s.leader -eq '0' -or @($s['errors'] | Where-Object { $_ }).Count -gt 0) { throw 'etcd status has no leader or reports errors.' }
        if ($RequireHealth) { [void](Invoke-NodeScript -Node $node -Mode etcd -Values @($node, $script:Addresses[$node], 'health')) }
        $result[$node] = @{ cluster=[string]$s.header.cluster_id; member=[string]$s.header.member_id; leader=[string]$s.leader }
    }
    if (@($result.Values.cluster | Select-Object -Unique).Count -ne 1 -or @($result.Values.leader | Select-Object -Unique).Count -ne 1) { throw 'etcd members disagree on cluster/leader.' }
    Write-Event 'etcd-identities' $result
    $result
}
function Etcd-Leader($State) {
    $leader = @($State.Keys | Where-Object { $State[$_].member -eq $State[$_].leader })
    if ($leader.Count -ne 1) { throw 'Could not resolve current etcd leader to a member.' }
    $leader[0]
}
function Assert-EtcdIdentity($State) {
    foreach ($node in $State.Keys) {
        if ($State[$node].cluster -ne $script:EtcdIdentity[$node].cluster -or $State[$node].member -ne $script:EtcdIdentity[$node].member) {
            throw "etcd identity changed: $node (leadership itself is allowed to change)."
        }
    }
}
function Test-Routes([switch]$NoRead, [switch]$NoWrite) {
    $write = Vip-Sql 5000 'SELECT pg_is_in_recovery();' -AllowFailure
    $read = Vip-Sql 5001 'SELECT pg_is_in_recovery();' -AllowFailure
    if ($NoWrite) { $w = $write.Code -ne 0 } else { $w = $write.Code -eq 0 -and $write.Text.Trim() -eq 'f' }
    if ($NoRead) { $r = $read.Code -ne 0 } else { $r = $read.Code -eq 0 -and $read.Text.Trim() -eq 't' }
    Write-Event 'route-probe' @{ writeExit=$write.Code; readExit=$read.Code; expectedWriteFailure=[bool]$NoWrite; expectedReadFailure=[bool]$NoRead }
    $w -and $r
}
function Test-Streaming([string]$Primary) {
    if (-not $Primary) { return $false }
    $replica = Other-Pg $Primary
    $receiver = Node-Sql $replica "SELECT status,slot_name,sender_host FROM pg_stat_wal_receiver;" -AllowFailure
    $sender = Node-Sql $Primary "SELECT r.application_name,s.slot_name FROM pg_stat_replication r JOIN pg_replication_slots s ON s.active_pid=r.pid WHERE r.state='streaming' AND s.active;" -AllowFailure
    if ($receiver.Code -ne 0 -or $sender.Code -ne 0) { return $false }
    $r = $receiver.Text.Trim().Split('|'); $s = $sender.Text.Trim().Split('|')
    if ($r.Count -ne 3 -or $s.Count -ne 2) { return $false }
    $hostMatches = $r[2] -ieq $script:Addresses[$Primary] -or $r[2] -ieq $script:Meta[$Primary].name -or $r[2] -ieq $Primary
    $r[0] -eq 'streaming' -and $r[1] -ceq $s[1] -and $s[0] -ceq $script:Meta[$replica].name -and $hostMatches
}
function Test-RouterBackends {
    Assert-Client
    foreach ($node in $script:HA) {
        foreach ($port in @(5000,5001)) {
            $r = Invoke-Docker -Arguments @('exec', $script:Client, 'bash', '/tests/client-sql.sh', 'router',
                $script:Addresses[$node], "$port", 'SELECT pg_is_in_recovery();') -Seconds 15 -AllowFailure
            $expected = if ($port -eq 5000) { 'f' } else { 't' }
            if ($r.Code -ne 0 -or $r.Text.Trim() -ne $expected) { return $false }
        }
    }
    return $true
}
function Test-Services {
    foreach ($node in $script:Addresses.Keys) {
        $r = Invoke-NodeScript -Node $node -Mode service-state -Values @($node) -AllowFailure
        if ($r.Code -ne 0) { return $false }
    }
    return $true
}
function Wait-Condition {
    param([string]$Description, [scriptblock]$Test, [int]$Seconds = 180, [int]$StableSeconds = 0)
    $until = (UtcNow).AddSeconds($Seconds); $stable = $null
    while ((UtcNow) -lt $until -and (UtcNow) -lt $script:Deadline) {
        # Every transition poll observes both PGs and both HA nodes; inaccessible != fenced.
        $states = Get-PgSnapshot
        [void](Get-VipOwners)
        if (& $Test $states) {
            if ($null -eq $stable) { $stable = UtcNow }
            if (((UtcNow) - $stable).TotalSeconds -ge $StableSeconds -and (UtcNow) -le $until -and (UtcNow) -le $script:Deadline) { return }
        } else { $stable = $null }
    }
    throw "Wall-clock condition deadline: $Description"
}
function Wait-Baseline([string]$ExpectedPrimary = '', [int]$Seconds = 240) {
    Wait-Condition 'healthy baseline across multiple health cycles' {
        param($states)
        $primary = Get-Primary $states
        if (-not $primary -or ($ExpectedPrimary -and $primary -ne $ExpectedPrimary)) { return $false }
        $replica = Other-Pg $primary
        if ($states[$replica].state -ne 'READ_ONLY' -or $states[$primary].sysid -ne $script:SystemId -or
            $states[$replica].sysid -ne $script:SystemId) { return $false }
        if (@(Get-VipOwners).Count -ne 1 -or -not (Test-Routes) -or -not (Test-Streaming $primary)) { return $false }
        # Compare actual live Patroni timelines, not a standby's last checkpoint timeline.
        foreach ($node in $script:PG) {
            $api = Invoke-Docker -Arguments @('exec', (ContainerName $node), 'curl', '--silent', '--fail', '--max-time', '3', "http://$($script:Addresses[$node]):8008/patroni") -AllowFailure
            if ($api.Code -ne 0) { return $false }
            $body = $api.Text | ConvertFrom-Json -AsHashtable
            if ($node -eq $primary) { $timeline = $body.timeline }
            else { $replicaTimeline = $body.timeline }
        }
        if ($timeline -ne $replicaTimeline) { return $false }
        if (-not (Test-RouterBackends)) { return $false }
        if (-not (Test-Services)) { return $false }
        try { $etcd = Get-EtcdState -RequireHealth } catch { return $false }
        Assert-EtcdIdentity $etcd
        return $true
    } -Seconds $Seconds -StableSeconds $script:ObserveSeconds
}
function Save-RecoveryPlan {
    if ($script:Scenario) {
        $plan = @{ project=$script:Project; run=$script:RunId; scenario=$script:Scenario.id; undo=$script:Undo.ToArray(); pgRoleChanged=$script:PgChanged;
           originalPrimary=$script:OriginalPrimary; originalVip=$script:OriginalVip;
           warning='Only these changes belong to this scenario. Never resync/reinit. Stopped CLI does not prove remote operation stopped.' } |
            ConvertTo-Json -Depth 12
        $plan | Set-Content (Join-Path $script:Evidence 'recovery-plan.json') -Encoding utf8
        $plan | Set-Content (Join-Path $script:Evidence ($script:Scenario.id + '-recovery.json')) -Encoding utf8
    }
}
function Add-Undo($Item) { $script:Undo.Add($Item); Save-RecoveryPlan }
function Stop-TestService([string]$Node, [string]$Service) {
    if (($Node -in $script:PG -and $Service -ne 'patroni') -or ($Node -in $script:ET -and $Service -ne 'etcd') -or
        ($Node -in $script:HA -and $Service -notin @('haproxy','keepalived'))) { throw 'Invalid service mutation.' }
    Assert-Cluster
    [void](Invoke-Docker -Arguments @('exec', (ContainerName $Node), 'systemctl', 'is-active', '--quiet', $Service))
    Add-Undo @{ kind='service'; node=$Node; service=$Service; done=$false }
    Invoke-Monitored -Arguments @('exec', (ContainerName $Node), 'timeout', '--kill-after=2', '80', 'systemctl', 'stop', $Service) -Seconds 85
}
function Crash-TestNode([string]$Node) {
    Assert-Cluster
    if (-not (Assert-Node $Node).State.Running) { throw 'Refusing to crash an already stopped node.' }
    Add-Undo @{ kind='container'; node=$Node; done=$false }
    [void](Invoke-Docker -Arguments @('kill', '--signal', 'KILL', (ContainerName $Node)))
    if ((Assert-Node $Node).State.Running) { throw 'Container crash did not persist (restart policy masking).' }
}
function Invoke-Monitored {
    param([string[]]$Arguments, [int]$Seconds = 390, [switch]$AllowFailure)
    # Do not shorten a mutating operation's outer budget below its remote timeout:
    # otherwise a killed CLI could leave a live switchover competing with cleanup.
    if (($script:Deadline - (UtcNow)).TotalSeconds -lt ($Seconds + 5)) { throw 'Insufficient remaining wall-clock budget; monitored mutation not started.' }
    $h = Start-DockerProcess -Arguments $Arguments -Seconds $Seconds
    $monitorFailure = $null
    try {
        while (-not $h.Process.HasExited -and (UtcNow) -lt $h.Until) {
            [void](Get-PgSnapshot); [void](Get-VipOwners)
        }
    } catch { $monitorFailure = $_ }
    # Complete/bound the in-flight action BEFORE attempting restoration.
    $result = Complete-DockerProcess $h -AllowFailure
    if ($monitorFailure) { throw $monitorFailure }
    if ($result.Code -ne 0 -and -not $AllowFailure) { throw "Monitored operation failed, exit $($result.Code); output withheld." }
    if ($AllowFailure) { return $result }
}
function Switch-Primary([string]$Target, [switch]$WrongCandidate) {
    Assert-Cluster
    foreach ($node in $script:PG) { [void](Invoke-NodeScript -Node $node -Mode pg-meta -Values @($script:Addresses[$node])) }
    $primary = Get-Primary (Get-PgSnapshot)
    if (-not $primary) { throw 'No primary for controlled switchover.' }
    $candidate = if ($WrongCandidate) { 'pgha_acceptance_invalid_candidate' } else { $script:Meta[$Target].name }
    $r = Invoke-Monitored -Arguments @('exec', (ContainerName $primary), 'timeout', '--kill-after=3', '370', 'bash',
        '/opt/pgha/operations/controlled-switchover.sh', '--yes', '--candidate', $candidate) -Seconds 380 -AllowFailure
    if ($WrongCandidate) {
        if ($r.Code -ne 2 -or $r.Text -notmatch "Unknown member 'pgha_acceptance_invalid_candidate'") { throw 'Wrong candidate was not rejected by the intended validation.' }
    } elseif ($r.Code -ne 0) { throw "Controlled switchover failed, exit $($r.Code). No fallback promotion/resync." }
}
function Recover-Pg([string]$Node) {
    Assert-Cluster
    [void](Invoke-NodeScript -Node $Node -Mode pg-meta -Values @($script:Addresses[$Node]))
    Invoke-Monitored -Arguments @('exec', (ContainerName $Node), 'timeout', '--kill-after=3', '340', 'bash',
        '/opt/pgha/operations/recover-old-primary.sh', '--yes') -Seconds 350
}
function Restore-Scenario {
    # Quorum first, routers second, PG last. Never start a resource not stopped by us.
    $items = @($script:Undo | Sort-Object { if ($_.node -in $script:ET) { 0 } elseif ($_.kind -eq 'dcs') { 1 } elseif ($_.node -in $script:HA) { 2 } else { 3 } })
    $errors = [Collections.Generic.List[string]]::new()
    foreach ($item in $items) {
        if ($item.done) { continue }
        try {
            Assert-Cluster
            switch ($item.kind) {
                service { Invoke-Monitored -Arguments @('exec', (ContainerName $item.node), 'timeout', '--kill-after=2', '80', 'systemctl', 'start', $item.service) -Seconds 85 }
                container { [void](Invoke-Docker -Arguments @('start', (ContainerName $item.node)) -Seconds 30) }
                dcs { [void](Invoke-NodeScript -Node $item.node -Mode dcs-unblock -Values @($item.chain) -Mutation) }
                default { throw 'Unknown undo action.' }
            }
            $item.done = $true; Save-RecoveryPlan
        } catch { $errors.Add("Restoration action failed: $($item.kind)/$($item.node)") }
    }
    if ($errors.Count) { throw ($errors -join '; ') }
    if ($script:PgChanged) {
        Wait-Condition 'restored quorum and elected PostgreSQL primary before rejoin' {
            param($states)
            try { $state = Get-EtcdState -RequireHealth } catch { return $false }
            Assert-EtcdIdentity $state
            return [bool](Get-Primary $states)
        } -Seconds 180
        # Rejoin by supported operation only; no data replacement if pg_rewind cannot succeed.
        Recover-Pg $script:OriginalPrimary
    }
    Wait-Baseline
    if ((Get-Primary (Get-PgSnapshot)) -ne $script:OriginalPrimary) {
        if (-not $script:PgChanged) { throw 'Unexpected PG leadership drift outside this scenario; not forcing it back.' }
        $script:Scenario.failbackStartedUtc = (UtcNow).ToString('o')
        Switch-Primary $script:OriginalPrimary
        $script:Scenario.failbackOperationCompletedUtc = (UtcNow).ToString('o')
    }
    Wait-Baseline $script:OriginalPrimary
    $owners = @(Get-VipOwners)
    if ($owners.Count -ne 1) { throw 'VIP restoration is not singular.' }
    if ($script:HaPolicy -eq 'preempt' -and $owners[0] -ne $script:PreferredHa) { throw 'Configured HA preemption did not restore the higher-priority owner.' }
    if ($script:HaPolicy -eq 'nopreempt' -and $script:Scenario.ContainsKey('vipSurvivor') -and $owners[0] -ne $script:Scenario.vipSurvivor) {
        throw 'Configured nopreempt did not retain the surviving VIP owner.'
    }
    # nopreempt deliberately does NOT force the original owner back.
    Write-Event 'ha-restoration-policy' @{ policy=$script:HaPolicy; owner=$owners[0]; preferred=$script:PreferredHa; previous=$script:OriginalVip }
}
function Read-SharedLines([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
    $reader = [IO.StreamReader]::new($stream)
    try { while (-not $reader.EndOfStream) { $reader.ReadLine() } } finally { $reader.Dispose() }
}
function Start-Ledger {
    Assert-Cluster; Assert-Client
    $script:LedgerId = [guid]::NewGuid().ToString()
    $script:LedgerDir = Join-Path $script:Evidence $script:LedgerId
    New-Item -ItemType Directory -Path $script:LedgerDir | Out-Null
    $script:Writer = Start-DockerProcess -Arguments @('exec', $script:Client, 'bash', '/tests/ledger-writer.sh', $script:LedgerId, '1500') -Seconds 1515
    Wait-Condition 'first acknowledged VIP transaction' {
        param($states)
        if ($script:Writer.Process.HasExited) { throw 'Ledger writer exited prematurely.' }
        @(Read-SharedLines (Join-Path $script:LedgerDir 'ack.tsv')).Count -gt 0
    } -Seconds 45
}
function Stop-Ledger {
    if ($null -eq $script:Writer) { return }
    $premature = $script:Writer.Process.HasExited
    # Stop marker is not a kill: the writer finishes its bounded in-flight COMMIT first.
    [IO.File]::WriteAllText((Join-Path $script:LedgerDir 'stop'), 'stop')
    $script:Writer.Until = (UtcNow).AddSeconds(20)
    $r = Complete-DockerProcess $script:Writer -AllowFailure
    $script:Writer = $null
    if ($premature) { throw 'Writer exited before the graceful stop request; continuous coverage is not established.' }
    if ($r.Code -ne 0 -or -not (Test-Path (Join-Path $script:LedgerDir 'writer.done')) -or
        ((Get-Content (Join-Path $script:LedgerDir 'writer.done') -Raw).Trim() -ne '0')) {
        throw 'Writer did not stop gracefully; reconciliation cannot be certified.'
    }
}
function Reconcile-Ledger {
    $attempts = @(Read-SharedLines (Join-Path $script:LedgerDir 'attempts.tsv'))
    $acks = @(Read-SharedLines (Join-Path $script:LedgerDir 'ack.tsv'))
    $ambiguous = @(Read-SharedLines (Join-Path $script:LedgerDir 'ambiguous.tsv'))
    $expected = @{}; $ackRows = @(); $ambRows = @()
    foreach ($line in $attempts) {
        $f = $line.Split("`t")
        if ($f.Count -ne 4 -or $f[1] -notmatch '^[0-9a-f-]{36}$' -or $f[2] -notmatch '^[0-9a-f-]{36}$' -or $f[3] -notmatch '^[0-9a-f]{32}$' -or $expected.ContainsKey($f[1])) { throw 'Invalid/duplicate attempt evidence.' }
        $expected[$f[1]] = @{ payload=$f[2]; checksum=$f[3]; started=$f[0]; outcome='unclassified' }
    }
    foreach ($pair in @(@{ lines=$acks; kind='ack' }, @{ lines=$ambiguous; kind='ambiguous' })) {
        foreach ($line in $pair.lines) {
            $f = $line.Split("`t")
            if ($f.Count -ne 6 -or -not $expected.ContainsKey($f[1])) { throw 'Invalid outcome evidence.' }
            $e = $expected[$f[1]]
            if ($e.outcome -ne 'unclassified' -or $e.payload -cne $f[2] -or $e.checksum -cne $f[3] -or $e.started -cne $f[4]) { throw 'Conflicting outcome evidence.' }
            $e.outcome = $pair.kind
            $row = @{ id=$f[1]; payload=$f[2]; checksum=$f[3]; utc=[datetimeoffset]::Parse($f[0]).UtcDateTime; started=[datetimeoffset]::Parse($f[4]).UtcDateTime; server=$f[5] }
            if ($pair.kind -eq 'ack') { $ackRows += $row } else { $ambRows += $row }
        }
    }
    $unknown = @($expected.Keys | Where-Object { $expected[$_].outcome -eq 'unclassified' })
    $primary = Get-Primary (Get-PgSnapshot); $standby = Other-Pg $primary
    $lsn = (Node-Sql $primary 'SELECT pg_current_wal_lsn();').Text.Trim()
    if ($lsn -notmatch '^[0-9A-F]+/[0-9A-F]+$') { throw 'Invalid reconciliation WAL barrier.' }
    Wait-Condition 'standby replay reaches post-writer WAL barrier' {
        param($states)
        $r = Node-Sql $standby "SELECT pg_last_wal_replay_lsn() >= '$lsn'::pg_lsn;" -AllowFailure
        $r.Code -eq 0 -and $r.Text.Trim() -eq 't'
    } -Seconds 120
    $comparison = @{}; $rowSets = @{}; $failure = $false
    foreach ($node in @($primary, $standby)) {
        $query = "SELECT id,payload,checksum,md5(payload) FROM pgha_acceptance.ledger WHERE run_id='$script:LedgerId' ORDER BY id;"
        $r = Node-Sql $node $query
        $seen = @{}; $duplicates = @(); $mismatch = @(); $unexpected = @()
        foreach ($line in @($r.Text -split '\r?\n' | Where-Object { $_ })) {
            $f = $line.Split('|')
            if ($f.Count -ne 4) { throw 'Invalid ledger row projection.' }
            if ($seen.ContainsKey($f[0])) { $duplicates += $f[0] }
            $seen[$f[0]] = $true
            if (-not $expected.ContainsKey($f[0])) { $unexpected += $f[0]; continue }
            if ($f[1] -cne $expected[$f[0]].payload -or $f[2] -cne $expected[$f[0]].checksum -or $f[2] -cne $f[3]) { $mismatch += $f[0] }
        }
        $missing = @($ackRows | Where-Object { -not $seen.ContainsKey($_.id) } | ForEach-Object id)
        $ambOutcomes = @($ambRows | ForEach-Object { @{ id=$_.id; exists=$seen.ContainsKey($_.id) } })
        $comparison[$node] = @{ acknowledgedMissing=$missing; duplicates=$duplicates; mismatches=$mismatch; unexpected=$unexpected; ambiguous=$ambOutcomes; rows=$seen.Count }
        $rowSets[$node] = $seen
        if ($missing.Count -or $duplicates.Count -or $mismatch.Count -or $unexpected.Count) { $failure = $true }
    }
    $divergent = @($expected.Keys | Where-Object { $rowSets[$primary].ContainsKey($_) -ne $rowSets[$standby].ContainsKey($_) })
    if ($divergent.Count) { $failure = $true }
    $ordered = @($ackRows | Sort-Object utc)
    $maxGap = 0.0
    for ($i=1; $i -lt $ordered.Count; $i++) { $maxGap = [math]::Max($maxGap, ($ordered[$i].utc - $ordered[$i-1].utc).TotalSeconds) }
    $script:Scenario.maxAckGapSeconds = $maxGap
    $script:Scenario.acknowledged = $acks.Count; $script:Scenario.ambiguous = $ambiguous.Count
    $script:Scenario.lostPrimary = $comparison[$primary].acknowledgedMissing.Count
    $script:Scenario.lostStandby = $comparison[$standby].acknowledgedMissing.Count
    $script:Scenario.ledgerId = $script:LedgerId
    if ($script:Scenario.ContainsKey('failbackStartedUtc')) {
        $start = [datetimeoffset]::Parse($script:Scenario.failbackStartedUtc).UtcDateTime
        $back = @($ordered | Where-Object { $_.started -ge $start -and $_.server -eq $script:Addresses[$script:OriginalPrimary] })
        if ($back.Count) { $script:Scenario.failbackRtoSeconds = ($back[0].utc - $start).TotalSeconds }
        else { $failure = $true }
    }
    if ($script:InjectionUtc -and $script:InjectionCompletedUtc -and $script:RecoveryUtc) {
        # New-primary commits prove PG recovery even before the stop/switchover command
        # returns. Same-primary router tests exclude pre-injection-completion traffic.
        $threshold = if ($script:RecoveryPrimary -ne $script:OriginalPrimary) { $script:InjectionUtc } else { $script:InjectionCompletedUtc }
        if ($script:OutageConfirmedUtc) { $threshold = $script:OutageConfirmedUtc }
        $post = @($ordered | Where-Object { $_.started -ge $threshold -and ($script:OutageConfirmedUtc -or $_.server -eq $script:Addresses[$script:RecoveryPrimary]) })
        if ($post.Count) {
            $script:Scenario.rtoSeconds = ($post[0].utc - $script:InjectionUtc).TotalSeconds
            if ($script:Scenario.rtoSeconds -lt 0) { $failure = $true }
        }
        $afterObserved = @($post | Where-Object { $_.started -ge $script:RecoveryUtc })
        if ($afterObserved.Count) { $script:Scenario.recoveryObservedAckSeconds = ($afterObserved[0].utc - $script:InjectionUtc).TotalSeconds }
        if (-not $post.Count) { $failure = $true }
    }
    @{ comparison=$comparison; primaryStandbyPresenceMismatch=$divergent; unclassifiedAttempts=$unknown; maxAckGapSeconds=$maxGap;
       acknowledgementCount=$acks.Count; ambiguousCount=$ambiguous.Count;
       limitation='Async replication may lose acknowledged writes. Missing IDs are failures, never discarded. Sampled safety is not hardware fencing.' } |
        ConvertTo-Json -Depth 15 | Set-Content (Join-Path $script:LedgerDir 'reconciliation.json') -Encoding utf8
    if ($failure -or $unknown.Count -or -not $acks.Count) { throw 'Ledger reconciliation failed; actual loss/mismatch/ambiguous evidence retained without resync.' }
}
function Capture-Journals {
    # Deliberately project event categories, not raw journal lines: database statements,
    # libpq DSNs and environment errors can contain secrets. Full journals stay on nodes.
    foreach ($node in $script:Addresses.Keys) {
        try {
            $c = Assert-Node $node
            if (-not $c.State.Running) { Write-Event 'journal-unavailable-stopped' $node; continue }
            $since = [datetimeoffset]::Parse($script:Scenario.startUtc).UtcDateTime.ToString('yyyy-MM-dd HH:mm:ss') + ' UTC'
            $r = Invoke-Docker -Arguments @('exec', (ContainerName $node), 'timeout', '8', 'journalctl', '--no-pager', '-o', 'json',
                '--since', $since, '-n', '3000', '-u', 'patroni', '-u', 'etcd', '-u', 'haproxy', '-u', 'keepalived') -AllowFailure
            foreach ($line in @($r.Text -split '\r?\n' | Where-Object { $_ })) {
                try { $j = $line | ConvertFrom-Json -AsHashtable } catch { continue }
                foreach ($category in @('pg_rewind','timeline','promot','demot','leader','quorum','streaming','BACKUP','MASTER','FAULT','error','failed','starting')) {
                    if ($j.MESSAGE -match [regex]::Escape($category)) {
                        Write-Event 'journal-category' @{ node=$node; realtimeMicroseconds=$j.__REALTIME_TIMESTAMP; category=$category }
                    }
                }
            }
            Write-Event 'journal-capture' @{node=$node; exit=$r.Code; projection='categories only; last 3000 records per node'}
        } catch { Write-Event 'journal-capture-failed' $node }
    }
}
function Invoke-Scenario($Row, [scriptblock]$Body) {
    $script:Scenario = $Row; $script:Undo = [Collections.Generic.List[hashtable]]::new()
    $script:Writer = $null; $script:LedgerDir = $null; $script:PgChanged = $false
    $script:InjectionUtc = $null; $script:InjectionCompletedUtc = $null; $script:RecoveryUtc = $null; $script:OutageConfirmedUtc = $null
    $script:OriginalPrimary = ''; $script:OriginalVip = ''; $script:RecoveryPrimary = ''
    $began = UtcNow; $Row.startUtc = $began.ToString('o'); $Row.status = 'FAIL'; $Row.reason = 'Scenario incomplete'
    # 900s injection/observations + 900s reserved restoration/reconciliation, finite total.
    $script:Deadline = $began.AddSeconds(900)
    $failure = $null; $restorationFailure = $null
    try {
        Assert-Cluster
        $script:OriginalPrimary = Get-Primary (Get-PgSnapshot)
        $script:OriginalVip = @(Get-VipOwners)[0]
        $script:RecoveryPrimary = $script:OriginalPrimary
        Wait-Baseline $script:OriginalPrimary
        # Capture the settled policy owner, not one seen before baseline convergence.
        $script:OriginalVip = @(Get-VipOwners)[0]
        Save-RecoveryPlan; Start-Ledger
        & $Body
        $Row.reason = ''
    } catch { $failure = $_; $Row.reason = $_.Exception.Message }
    finally {
        $script:Deadline = $began.AddSeconds(1800)
        try {
            if ($script:OriginalPrimary) { Restore-Scenario; $Row.restored = $true }
            else { $Row.restored = $script:Undo.Count -eq 0 }
        } catch { $restorationFailure = $_; $Row.reason += '; restoration failed: ' + $_.Exception.Message }
        try { Stop-Ledger } catch { $restorationFailure = $_; $Row.reason += '; ' + $_.Exception.Message }
        if ($script:LedgerDir -and $Row.restored -and -not $restorationFailure) {
            try { Reconcile-Ledger } catch { $failure = $_; $Row.reason += '; ' + $_.Exception.Message }
        }
        Capture-Journals
        $Row.endUtc = (UtcNow).ToString('o'); $Row.durationSeconds = ((UtcNow)-$began).TotalSeconds
        if (-not $failure -and -not $restorationFailure) { $Row.status = 'PASS' }
        Save-Results
        $script:Deadline = [datetime]::MaxValue
    }
    if ($restorationFailure) { throw 'Restoration failed; suite stopped. Use the retained recovery plan, never automatic resync.' }
    if ($failure) { throw "Scenario $($Row.id) failed; remaining injections are NOT RUN." }
}
function Mark-Injection {
    $script:InjectionUtc = UtcNow
    $script:Scenario.injectionUtc = $script:InjectionUtc.ToString('o')
    Write-Event 'injection-begins' $script:Scenario.id
}
function Mark-Injected {
    $script:InjectionCompletedUtc = UtcNow
    $script:Scenario.injectionCompletedUtc = $script:InjectionCompletedUtc.ToString('o')
}
function Mark-Recovered([string]$Primary) {
    $script:RecoveryUtc = UtcNow; $script:RecoveryPrimary = $Primary
    $script:Scenario.recoveryObservedUtc = $script:RecoveryUtc.ToString('o')
    # Require at least one post-convergence acknowledgement while the fault still exists.
    Wait-Condition 'VIP ledger acknowledgement after observed recovery' {
        param($states)
        foreach ($line in @(Read-SharedLines (Join-Path $script:LedgerDir 'ack.tsv'))) {
            $f = $line.Split("`t")
            if ($f.Count -eq 6 -and [datetimeoffset]::Parse($f[4]).UtcDateTime -ge $script:RecoveryUtc -and $f[5] -eq $script:Addresses[$Primary]) { return $true }
        }
        return $false
    } -Seconds 45
}
function Wait-Promotion([string]$Old) {
    $target = Other-Pg $Old
    Wait-Condition 'eligible peer promotion and writable VIP' {
        param($states)
        (Get-Primary $states) -eq $target -and $states[$Old].state -in @('READ_ONLY','PROCESS_ABSENT','CONTAINER_STOPPED') -and
            (Vip-Sql 5000 'SELECT inet_server_addr(),pg_is_in_recovery();' -AllowFailure).Text.Trim() -eq "$($script:Addresses[$target])|f"
    } -Seconds ([math]::Max(180, 3 * $script:Ttl))
    Mark-Recovered $target
}
function Wait-HaMigration([string]$Old, [switch]$PgTransition) {
    Wait-Condition 'VIP migrated with recovered application routes' {
        param($states)
        $owners = @(Get-VipOwners)
        if ($owners.Count -ne 1 -or $owners[0] -eq $Old) { return $false }
        if ($PgTransition) {
            (Get-Primary $states) -eq (Other-Pg $script:OriginalPrimary) -and
                (Vip-Sql 5000 'SELECT pg_is_in_recovery();' -AllowFailure).Text.Trim() -eq 'f'
        } else { (Get-Primary $states) -eq $script:OriginalPrimary -and (Test-Routes) }
    } -Seconds 180
    $script:Scenario.vipSurvivor = @(Get-VipOwners)[0]
    Mark-Recovered (Get-Primary (Get-PgSnapshot))
}
function Initialize-Suite([string]$Suite) {
    $script:RunId = [guid]::NewGuid().ToString()
    $script:Evidence = Join-Path $script:Repo ("prod_scripts/simulation/results/edb18-$Suite-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $script:RunId.Substring(0,8))
    $script:Private = Join-Path $script:Repo 'prod_scripts/generated/test-config'
    foreach ($path in @($script:Private, $script:Evidence)) {
        & git -C $script:Repo check-ignore -q -- ($path.Replace('\','/') + '/sentinel')
        if ($LASTEXITCODE -ne 0) { throw 'Private config/results must be ignored by Git before execution.' }
        $tracked = & git -C $script:Repo ls-files -- $path
        if ($LASTEXITCODE -ne 0 -or $tracked) { throw 'Private config/results path contains tracked files.' }
        New-Item -ItemType Directory -Path $path -Force | Out-Null
        # Restrict host credentials/evidence to this Windows account. Do this before copy.
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl = [Security.AccessControl.DirectorySecurity]::new()
        $acl.SetOwner($sid); $acl.SetAccessRuleProtection($true, $false)
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
        Set-Acl -LiteralPath $path -AclObject $acl
    }
    $script:Lock = [IO.File]::Open((Join-Path $script:Private 'suite.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    $script:PrivateRun = Join-Path $script:Private $script:RunId
    New-Item -ItemType Directory -Path $script:PrivateRun | Out-Null
    Assert-Cluster
    foreach ($node in $script:Addresses.Keys) {
        if (-not (Assert-Node $node).State.Running) { throw 'Suites require a healthy running starting cluster; do not adopt an earlier outage.' }
        $services = if ($node -in $script:PG) { @('patroni') } elseif ($node -in $script:ET) { @('etcd') } else { @('haproxy','keepalived') }
        foreach ($service in $services) {
            [void](Invoke-Docker -Arguments @('exec', (ContainerName $node), 'systemctl', 'is-active', '--quiet', $service))
            [void](Invoke-Docker -Arguments @('exec', (ContainerName $node), 'systemctl', 'is-enabled', '--quiet', $service))
        }
    }
    $script:Meta = @{}
    foreach ($node in $script:PG) {
        $r = Invoke-NodeScript -Node $node -Mode pg-meta -Values @($script:Addresses[$node])
        $script:Meta[$node] = $r.Text | ConvertFrom-Json -AsHashtable
        if ($script:Meta[$node].scope -ne 'pgha-edb18-test' -or $script:Meta[$node].name -notmatch '^[A-Za-z0-9_-]+$') { throw 'Unexpected Patroni scope/member name.' }
        $version = Invoke-Docker -Arguments @('exec', (ContainerName $node), '/usr/edb/as18/bin/edb-postgres', '--version')
            if ($version.Text -notmatch '\b18\.7\.0\b') { throw 'Wrong EDB server version.' }
        Write-Event 'edb-server-version' @{node=$node; version='18.7.0'}
    }
    if ($script:Meta[$script:PG[0]].name -ceq $script:Meta[$script:PG[1]].name) { throw 'Duplicate Patroni member names.' }
    $script:Ttl = [int]$script:Meta[$script:PG[0]].ttl
    $script:ObserveSeconds = [math]::Max(35, 2 * [int]$script:Meta[$script:PG[0]].loop_wait + 5)
    if ($script:Ttl -lt 10 -or $script:Ttl -gt 120 -or $script:ObserveSeconds -gt 120) { throw 'Timing configuration outside bounded test envelope.' }
    $script:EtcdIdentity = Get-EtcdState -RequireHealth
    $policies = @{}
    foreach ($node in $script:HA) { $policies[$node] = (Invoke-NodeScript -Node $node -Mode policy).Text.Trim().Split('|') }
    if ($policies[$script:HA[0]][0] -ne $policies[$script:HA[1]][0]) { throw 'Mixed HA preemption policies are not supported by this suite.' }
    $script:HaPolicy = $policies[$script:HA[0]][0]
    $script:PreferredHa = @($script:HA | Sort-Object { [int]$policies[$_][1] } -Descending)[0]
    if ($policies[$script:HA[0]][1] -eq $policies[$script:HA[1]][1]) { throw 'Equal HA priorities need an explicit policy review.' }
    $snapshot = Get-PgSnapshot; $primary = Get-Primary $snapshot
    if (-not $primary) { throw 'Initial primary is not uniquely writable.' }
    $script:SystemId = $snapshot[$primary].sysid
    $probe = Invoke-Docker -Arguments @('inspect', '--type', 'container', $script:Client) -AllowFailure
    if ($probe.Code -eq 0) { throw 'Client name already exists; preserve it and review the prior run before manual cleanup.' }
    # Copy the controller's config into an ignored, access-restricted per-run directory.
    # No private TLS key is copied. The client uses password auth + public CA verification.
    Assert-Cluster
    [void](Invoke-Docker -Arguments @('cp', "$(ContainerName 'pg-node-01'):/root/patronisetup/prod_scripts/pgha.conf", (Join-Path $script:PrivateRun 'pgha.conf')))
    Assert-Cluster
    [void](Invoke-Docker -Arguments @('cp', "$(ContainerName 'pg-node-01'):/etc/pgha/tls/ca.crt", (Join-Path $script:PrivateRun 'ca.crt')))
    $mirror = Join-Path $script:Repo 'prod_scripts/generated/vendor-rpms'
    if (-not (Test-Path (Join-Path $mirror 'repodata'))) { throw 'Signed vendor mirror is absent.' }
    Assert-Cluster
    $create = Invoke-Docker -Arguments @('create', '--name', $script:Client, '--init', '--restart', 'no', '--network', $script:Network,
        '--label', "com.docker.compose.project=$script:Project", '--label', 'com.docker.compose.service=acceptance-client',
        '--label', "pgha.acceptance.run=$script:RunId", '--security-opt', 'no-new-privileges:true',
        '--mount', "type=bind,source=$script:Here,target=/tests,readonly",
        '--mount', "type=bind,source=$mirror,target=/vendor-rpms,readonly",
        '--mount', "type=bind,source=$script:PrivateRun,target=/test-config,readonly",
        '--mount', "type=bind,source=$script:Evidence,target=/evidence",
        '--entrypoint', '/bin/bash', 'pgha-edb18-node:rocky9', '/tests/client-start.sh')
    $script:ClientId = $create.Text.Trim(); $script:ClientOwned = $true
    Assert-Client
    [void](Invoke-Docker -Arguments @('start', $script:Client))
    $until = (UtcNow).AddSeconds(640)
    while (-not (Test-Path (Join-Path $script:Evidence 'client.ready'))) {
        if ((UtcNow) -gt $until -or -not (Inspect-Container $script:Client).State.Running) { throw 'Signed test client startup failed or timed out.' }
        [void](Get-PgSnapshot)
    }
    $clockBefore = UtcNow
    $clock = Invoke-Docker -Arguments @('exec', $script:Client, 'date', '-u', '+%Y-%m-%dT%H:%M:%S.%3NZ')
    $clockAfter = UtcNow
    $clientUtc = [datetimeoffset]::Parse($clock.Text.Trim()).UtcDateTime
    if ($clientUtc -lt $clockBefore.AddSeconds(-1) -or $clientUtc -gt $clockAfter.AddSeconds(1)) { throw 'Host/client clock skew prevents trustworthy RTO measurement.' }
    Write-Event 'clock-bracket' @{hostBefore=$clockBefore.ToString('o'); client=$clientUtc.ToString('o'); hostAfter=$clockAfter.ToString('o'); toleranceSeconds=1}
    Wait-Baseline $primary
    Assert-Cluster; Assert-Client
    # Refuse unrelated objects with this name; never retrofit an application-owned table.
    $ddl = @'
DO $test$
BEGIN
 IF NOT EXISTS (SELECT FROM pg_namespace WHERE nspname='pgha_acceptance') THEN
   CREATE SCHEMA pgha_acceptance;
   COMMENT ON SCHEMA pgha_acceptance IS 'pgha-edb18 isolated acceptance v1';
 ELSIF obj_description('pgha_acceptance'::regnamespace,'pg_namespace') IS DISTINCT FROM 'pgha-edb18 isolated acceptance v1' THEN
   RAISE EXCEPTION 'Acceptance schema is not test-owned';
 END IF;
 IF to_regclass('pgha_acceptance.ledger') IS NULL THEN
   CREATE TABLE pgha_acceptance.ledger(run_id uuid NOT NULL,id uuid PRIMARY KEY,payload text NOT NULL,checksum text NOT NULL CHECK(checksum=md5(payload)));
   COMMENT ON TABLE pgha_acceptance.ledger IS 'pgha-edb18 isolated acceptance ledger v1';
 ELSIF obj_description('pgha_acceptance.ledger'::regclass,'pg_class') IS DISTINCT FROM 'pgha-edb18 isolated acceptance ledger v1' THEN
   RAISE EXCEPTION 'Acceptance ledger is not test-owned';
 END IF;
END $test$;
'@
    [void](Vip-Sql 5000 $ddl)
    Write-Event 'suite-preflight' @{suite=$Suite; systemId=$script:SystemId; ttl=$script:Ttl; observeSeconds=$script:ObserveSeconds; project=$script:Project; policy=$script:HaPolicy}
}
function Close-Suite {
    # Do not destroy the client when a writer is unaccounted for; preserve evidence.
    if ($script:ClientOwned -and $null -eq $script:Writer) {
        Assert-Client
        [void](Invoke-Docker -Arguments @('stop', '--time', '10', $script:Client))
        Assert-Client
        [void](Invoke-Docker -Arguments @('rm', $script:Client)) # No -v, no force, no volumes.
        $script:ClientOwned = $false
    }
    if ($script:Lock) { $script:Lock.Dispose(); $script:Lock = $null }
    # Private config deliberately retained in ignored ACL-restricted location for review.
}

function New-TestPlan([string]$Suite) {
    $definitions = if ($Suite -eq 'failover') {
        @(
            @('PG01','Stop current primary Patroni; promote peer and recover without resync','pg-stop'),
            @('PG02','Crash current primary container; reconcile acknowledged/ambiguous writes','pg-crash'),
            @('PG03','Stop standby; RW remains available and RO fails boundedly','standby'),
            @('PG06','Isolate primary DCS client traffic using a test-owned firewall table/chain','dcs'),
            @('PG07','Ineligible standby / lagged / paused candidate','skip'),
            @('ET01-01','Stop etcd-node-01 only if it is currently a follower; identity-preserving rejoin','etcd-follower'),
            @('ET01-02','Stop etcd-node-02 only if it is currently a follower; identity-preserving rejoin','etcd-follower'),
            @('ET01-03','Stop etcd-node-03 only if it is currently a follower; identity-preserving rejoin','etcd-follower'),
            @('ET02','Stop the current etcd leader; remaining quorum elects without PG promotion','etcd-leader'),
            @('ET03','Lose two etcd members; verify PG nonwritability within observed TTL; restore identities','etcd-majority'),
            @('HA01','Stop HAProxy on VIP owner; tracking must migrate VIP','ha-proxy'),
            @('HA02','Stop Keepalived on VIP owner; migrate VIP','ha-keepalived'),
            @('HA03','Crash VIP-owner container; restart it and check preemption policy','ha-crash'),
            @('HA04','Crash inactive HA node; owner and RW/RO remain usable','ha-inactive'),
            @('HA06','Both routers unavailable; bounded RW/RO errors, then restore','ha-both'),
            @('MIX01','One etcd follower lost during current-primary crash','mix-etcd'),
            @('MIX02','VIP-owner crash during PostgreSQL primary crash','mix-ha'),
            @('NEG01','Wrong candidate must be rejected before switchover, with roles unchanged','negative'),
            @('NET01','Replication partition and divergent WAL RPO','skip'),
            @('NET02','etcd peer majority/minority network split','skip'),
            @('NET03','VRRP communication isolation / duplicate-VIP risk','skip'),
            @('PERSIST01','Container recreation with retained data and process configuration','skip'),
            @('ID01','Normal deployment rerun preserves identity and data','skip')
        )
    } else {
        @(
            @('PG04','Create a primary failure, invoke recover-old-primary without resync, then controlled failback','pg-stop'),
            @('PG05','Controlled switchover to peer and explicit failback to original primary','planned'),
            @('ET04','Restore quorum and original etcd member identities, not the former Raft leader','etcd-majority'),
            @('HA05-A','VIP migration/recovery governed by configured preemption policy','ha-keepalived'),
            @('HA05-B','Repeat supported VIP transition from the resulting policy owner','ha-keepalived'),
            @('NEG01','Reject wrong controlled-switchover candidate without changing roles','negative'),
            @('PERSIST01','Recreation is not restart; configuration persistence needs separate design','skip'),
            @('ID01','Deployment rerun is performed separately by the reviewing agent','skip')
        )
    }
    foreach ($d in $definitions) {
        $reason = switch ($d[0]) {
            PG07 { 'NOT RUN: no validated atomic per-node tag backup/reload/rollback contract; never approximate with unsafe forced promotion.' }
            NET01 { 'NOT RUN: replication-only traffic selection and divergent-history recovery are not safely modeled by this harness.' }
            NET02 { 'NOT RUN: etcd peer split is distinct from the implemented PG-to-DCS isolation and service majority loss.' }
            NET03 { 'NOT RUN: VRRP isolation may duplicate VIP; two routers do not provide independent fencing.' }
            PERSIST01 { 'NOT RUN: SSH, role config, certificates and process config are not volume-persistent; restart is not recreation.' }
            ID01 { 'NOT RUN: normal deployment rerun is explicitly reserved for the reviewing agent.' }
            default { 'NOT RUN: not yet executed (including suite abort or selection filter).' }
        }
        @{ id=$d[0]; description=$d[1]; kind=$d[2]; status='NOT RUN'; reason=$reason;
           startUtc=$null; endUtc=$null; durationSeconds=0; restored=$false;
           rtoSeconds=$null; maxAckGapSeconds=$null; acknowledged=0; ambiguous=0; lostPrimary=$null; lostStandby=$null }
    }
}
function Invoke-TestBody([string]$Kind, [string]$Id) {
    $primary = $script:OriginalPrimary
    $owner = $script:OriginalVip
    switch ($Kind) {
        'pg-stop' {
            $script:PgChanged = $true; Mark-Injection
            Stop-TestService $primary patroni
            Mark-Injected; Wait-Promotion $primary
        }
        'pg-crash' {
            $script:PgChanged = $true; Mark-Injection
            Crash-TestNode $primary
            Mark-Injected; Wait-Promotion $primary
        }
        standby {
            Mark-Injection; Stop-TestService (Other-Pg $primary) patroni; Mark-Injected
            Wait-Condition 'standby unavailable, primary RW usable, RO fails within SQL deadline' {
                param($states)
                (Get-Primary $states) -eq $script:OriginalPrimary -and (Test-Routes -NoRead)
            } -Seconds 90 -StableSeconds $script:ObserveSeconds
            Mark-Recovered $primary
        }
        planned {
            $script:PgChanged = $true; Save-RecoveryPlan
            Mark-Injection; Switch-Primary (Other-Pg $primary); Mark-Injected
            Wait-Baseline (Other-Pg $primary)
            Mark-Recovered (Other-Pg $primary)
            # Restoration invokes supported former-primary recovery and switchover back.
            # Both transitions have continuous writer + sampled safety observations.
        }
        dcs {
            $script:PgChanged = $true; Mark-Injection
            Add-Undo @{kind='dcs'; node=$primary; chain=$script:DcsChain; done=$false}
            [void](Invoke-NodeScript -Node $primary -Mode dcs-block -Values @($script:DcsChain) -Mutation)
            Mark-Injected; Wait-Promotion $primary
        }
        { $_ -in @('etcd-follower','etcd-leader') } {
            $before = Get-EtcdState -RequireHealth
            $leader = Etcd-Leader $before
            $node = if ($Kind -eq 'etcd-leader') { $leader } else { 'etcd-node-' + $Id.Substring($Id.Length-2) }
            if ($Kind -eq 'etcd-follower' -and $node -eq $leader) { throw 'Follower role changed after scenario selection; no incorrect follower injection attempted.' }
            Mark-Injection; Stop-TestService $node etcd; Mark-Injected
            $remaining = @($script:ET | Where-Object { $_ -ne $node })
            Wait-Condition 'remaining etcd quorum healthy, PG leadership unchanged and VIP routes valid' {
                param($states)
                if ((Get-Primary $states) -ne $script:OriginalPrimary -or -not (Test-Routes)) { return $false }
                try { $state = Get-EtcdState -Nodes $remaining -RequireHealth } catch { return $false }
                Assert-EtcdIdentity $state
                if ($Kind -eq 'etcd-leader' -and @($state.Values | Where-Object { $_.leader -eq $before[$node].member }).Count) { return $false }
                return $true
            } -Seconds 120 -StableSeconds $script:ObserveSeconds
            Mark-Recovered $primary
        }
        'etcd-majority' {
            $script:PgChanged = $true
            $state = Get-EtcdState -RequireHealth; $leader = Etcd-Leader $state
            $stop = @($script:ET | Where-Object { $_ -ne $leader })
            Mark-Injection
            foreach ($node in $stop) { Stop-TestService $node etcd }
            Mark-Injected
            # TTL measured from completed majority-loss injection. The sample window and
            # CLI overhead are included; if too slow to prove the bound, FAIL, not PASS.
            Wait-Condition 'both PG nodes observed nonwritable within TTL after quorum loss' {
                param($states)
                @($states.Values | Where-Object { $_.state -notin @('READ_ONLY','PROCESS_ABSENT','CONTAINER_STOPPED') }).Count -eq 0
            } -Seconds $script:Ttl
            $script:Scenario.nonWritableObservedSeconds = ((UtcNow)-$script:InjectionCompletedUtc).TotalSeconds
            $script:OutageConfirmedUtc = UtcNow
            $health = Invoke-NodeScript -Node $leader -Mode etcd -Values @($leader,$script:Addresses[$leader],'health') -AllowFailure
            if ($health.Code -eq 0) { throw 'Minority etcd endpoint incorrectly passed linearizable health.' }
            if (-not (Test-Routes -NoWrite -NoRead)) {
                # RO may remain healthy on a still-running replica: only RW loss is
                # required for DCS loss. A read endpoint is not a quorum/write proof.
                if ((Vip-Sql 5000 'SELECT pg_is_in_recovery();' -AllowFailure).Code -eq 0) { throw 'RW endpoint still reachable after demotion.' }
            }
            Write-Event 'majority-loss-observation' @{ ttl=$script:Ttl; observed=$script:Scenario.nonWritableObservedSeconds; minorityHealthExit=$health.Code }
            # Quorum recovery is the measured recovery event for intentional total outage.
            Restore-Scenario
            Mark-Recovered (Get-Primary (Get-PgSnapshot))
        }
        'ha-proxy' {
            Mark-Injection; Stop-TestService $owner haproxy; Mark-Injected
            Wait-HaMigration $owner
        }
        'ha-keepalived' {
            Mark-Injection; Stop-TestService $owner keepalived; Mark-Injected
            Wait-HaMigration $owner
            $script:Scenario.vipSurvivor = @(Get-VipOwners)[0]
        }
        'ha-crash' {
            Mark-Injection; Crash-TestNode $owner; Mark-Injected
            Wait-HaMigration $owner
        }
        'ha-inactive' {
            $peer = @($script:HA | Where-Object { $_ -ne $owner })[0]
            Mark-Injection; Crash-TestNode $peer; Mark-Injected
            Wait-Condition 'inactive HA loss leaves original VIP owner and both routes usable' {
                param($states)
                $owners = @(Get-VipOwners)
                $owners.Count -eq 1 -and $owners[0] -eq $script:OriginalVip -and (Test-Routes)
            } -Seconds 90 -StableSeconds $script:ObserveSeconds
            Mark-Recovered $primary
        }
        'ha-both' {
            Mark-Injection
            foreach ($node in $script:HA) { Crash-TestNode $node }
            Mark-Injected
            Wait-Condition 'no VIP owner and both routes fail within client bounds' {
                param($states)
                @(Get-VipOwners).Count -eq 0 -and (Test-Routes -NoRead -NoWrite)
            } -Seconds 90 -StableSeconds $script:ObserveSeconds
            $script:OutageConfirmedUtc = UtcNow
            Restore-Scenario
            Mark-Recovered $primary
        }
        'mix-etcd' {
            $state = Get-EtcdState -RequireHealth; $leader = Etcd-Leader $state
            $follower = @($script:ET | Where-Object { $_ -ne $leader })[0]
            $script:PgChanged = $true; Mark-Injection
            Stop-TestService $follower etcd
            Crash-TestNode $primary
            Mark-Injected; Wait-Promotion $primary
            $remaining = @($script:ET | Where-Object { $_ -ne $follower })
            Assert-EtcdIdentity (Get-EtcdState -Nodes $remaining -RequireHealth)
        }
        'mix-ha' {
            $script:PgChanged = $true; Mark-Injection
            Crash-TestNode $primary
            Crash-TestNode $owner
            Mark-Injected; Wait-Promotion $primary
            Wait-HaMigration $owner -PgTransition
        }
        negative {
            Mark-Injection; Switch-Primary $primary -WrongCandidate; Mark-Injected
            Wait-Baseline $primary
            Mark-Recovered $primary
        }
        default { throw 'Unknown scenario; refusing mutation.' }
    }
}
function Invoke-AcceptanceSuite {
    param([ValidateSet('failover','failback')][string]$Suite, [string[]]$Select = @())
    $script:Results = @(New-TestPlan $Suite)
    if (@($Select | Where-Object { $_ -notin $script:Results.id }).Count) { throw 'Unknown scenario selection.' }
    $suiteFailed = $false
    try {
        # Startup has its own wall-clock budget, including signed client installation.
        $script:Deadline = (UtcNow).AddSeconds(1200)
        Initialize-Suite $Suite
        Save-Results
        foreach ($row in $script:Results) {
            if ($row.kind -eq 'skip' -or ($Select.Count -gt 0 -and $row.id -notin $Select)) { continue }
            if ($row.kind -eq 'etcd-follower') {
                $target = 'etcd-node-' + $row.id.Substring($row.id.Length-2)
                if ((Etcd-Leader (Get-EtcdState -RequireHealth)) -eq $target) {
                    $row.reason = 'NOT RUN as follower: this member is currently leader; ET02 covers the actual current leader.'
                    Save-Results; continue
                }
            }
            if ($row.kind -in @('dcs','etcd-majority') -and @($script:Meta.Values | Where-Object failsafe -eq $true).Count) {
                $row.reason = 'NOT RUN: failsafe_mode is enabled; ordinary TTL-demotion expectations do not apply. Configuration not changed.'
                Save-Results; continue
            }
            if ($row.kind -eq 'dcs') {
                $script:DcsChain = 'PHA_' + ([guid]::NewGuid().ToString('N').Substring(0,16))
                $current = Get-Primary (Get-PgSnapshot)
                $check = Invoke-NodeScript -Node $current -Mode dcs-check -Values @($script:DcsChain) -AllowFailure
                if ($check.Code -ne 0) {
                    $row.reason = 'NOT RUN: isolated firewall capability/unused test chain precheck failed; no network rule changed.'
                    Save-Results; continue
                }
            }
            Invoke-Scenario $row { Invoke-TestBody $row.kind $row.id }
        }
    } catch {
        $suiteFailed = $true
        if ($script:Evidence -and (Test-Path -LiteralPath $script:Evidence)) { Write-Event 'suite-aborted' @{message='A preflight/scenario/restoration failed. Native output is deliberately withheld.'} }
        throw
    } finally {
        $script:Deadline = (UtcNow).AddSeconds(90)
        try { Close-Suite } catch { $suiteFailed = $true; Write-Warning 'Client cleanup failed; preserve exact run-owned client and recovery evidence for manual review.' }
        finally {
            if ($script:Lock) { $script:Lock.Dispose(); $script:Lock = $null }
            if ($script:Evidence -and (Test-Path -LiteralPath $script:Evidence)) {
                Save-Results
                @{suite=$Suite; failed=$suiteFailed; completedUtc=(UtcNow).ToString('o');
                  limitations=@('Docker shared-host fault domains','Sampled safety, not durable fencing','Async RPO may be nonzero',
                    'Client and engine outage interrupts measurement','Journal evidence is sanitized category projection',
                    'Private config retained under ignored ACL-restricted generated/test-config; review and remove manually') } |
                    ConvertTo-Json -Depth 6 | Set-Content (Join-Path $script:Evidence 'summary.json') -Encoding utf8
                Write-Output "Evidence: $script:Evidence"
            }
        }
        $script:Deadline = [datetime]::MaxValue
    }
    if ($suiteFailed) { throw 'Suite/cleanup failed; see retained evidence.' }
}