#requires -Version 7.0
<#
.SYNOPSIS
Independent, explicitly authorized PG07/NET01/NET02 tests for pgha-edb18 only.
.DESCRIPTION
Do not run concurrently with failover/failback: Initialize-Suite takes the SAME
exclusive suite.lock before any Docker access. No existing harness/source edits.
No force promotion, switchover, resync, reinit, firewall fallback or member removal.
Shared Invoke-Scenario owns baseline, writer, bounded restoration and ledger WAL
barrier reconciliation. This runner owns separate network-recovery JSON files.
Unsupported read-only capability checks yield NOT RUN, never an unsafe substitute.
PG07 intentionally removes write availability; NET01 intentionally accumulates WAL.
Ctrl-C/engine/host failure can leave faults active: preserve BOTH recovery plans.
Backups contain secrets and remain mode600 on the node; never copy them to output.
All safety observations are sampled, not durable fencing or zero-RPO guarantees.
.EXAMPLE
pwsh -NoProfile -File ./prod_scripts/edb-test/network-safety-test.ps1 -AuthorizeDisruptive
.EXAMPLE
pwsh -NoProfile -Command "& './prod_scripts/edb-test/network-safety-test.ps1' -AuthorizeDisruptive -Scenario NET01,NET02"
#>
[CmdletBinding()]
param(
    [switch]$AuthorizeDisruptive,
    [Alias('Scenario')][ValidateSet('PG07','NET01','NET02')][string[]]$ScenariosToRun = @()
)
if (-not $AuthorizeDisruptive) { throw 'No action taken. -AuthorizeDisruptive is required for pgha-edb18 only.' }
$requestedScenarios = $ScenariosToRun
. (Join-Path $PSScriptRoot 'test-common.ps1')
$script:SharedRestoreScenario = ${function:Restore-Scenario}
$script:NetworkActions = [Collections.Generic.List[hashtable]]::new()

function New-NetworkScope {
    $bytes = [byte[]]::new(16)
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    'PNS_' + [BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant()
}
function Save-NetworkRecovery {
    $plan = @{
        project=$script:Project; run=$script:RunId; scenario=$script:Scenario.id
        actions=$script:NetworkActions.ToArray()
        warning='Only exact pinned containers and scope-owned artifacts. Remove these faults before shared recovery. PG07: start only the primary stopped by this run BEFORE removing nofailover. Never overwrite an unexpected YAML digest; never resync/reinit.'
    } | ConvertTo-Json -Depth 12
    foreach ($name in @('network-recovery.json', ($script:Scenario.id + '-network-recovery.json'))) {
        # Replace host recovery metadata atomically; retain per-scenario history.
        $path = Join-Path $script:Evidence $name
        [IO.File]::WriteAllText(($path + '.tmp'), $plan, [Text.UTF8Encoding]::new($false))
        [IO.File]::Move(($path + '.tmp'), $path, $true)
    }
}
function Invoke-NetworkAction {
    param([hashtable]$Action, [string]$Mode, [switch]$AllowFailure)
    Assert-Cluster
    if ($Action.node -notin @($script:PG + $script:ET) -or $Action.scope -cnotmatch '^PNS_[0-9a-f]{32}$') {
        throw 'Invalid specialized action target/scope.'
    }
    if ($Action.ContainsKey('containerId') -and $Action.containerId -ne $script:Pinned[$Action.node]) { throw 'Action container identity changed.' }
    # Remote deadline is shorter than host deadline, including kill grace. Do not
    # inject with a truncated host budget and race restoration against a live exec.
    if (($script:Deadline - (UtcNow)).TotalSeconds -lt 40) { throw 'Insufficient specialized-action deadline budget.' }
    $source = [IO.File]::ReadAllText((Join-Path $script:Here 'network-actions.sh'))
    Invoke-Docker -Arguments @('exec', '-i', (ContainerName $Action.node), 'timeout', '--kill-after=2', '25',
        'bash', '-s', '--', $Mode, $Action.scope, $script:Addresses[$Action.node], $Action.peer,
        $Action.original, $Action.modified) -InputText $source -Seconds 32 -AllowFailure:$AllowFailure
}
function New-NetworkAction([string]$Node, [string]$Kind, [string]$Peer = '-') {
    @{node=$Node; kind=$Kind; scope=(New-NetworkScope); peer=$Peer; original='-'; modified='-'; done=$false;
      containerId=$script:Pinned[$Node]; scenario=$script:Scenario.id}
}
function Register-NetworkAction($Action) {
    # Intent is durable BEFORE injection, including an injection returning failure.
    $script:NetworkActions.Add($Action)
    Save-NetworkRecovery
}
function Test-NetworkCapability($Action, [string]$Mode) {
    $check = Invoke-NetworkAction $Action $Mode -AllowFailure
    if ($check.Code -eq 77) {
        $script:Scenario.unsupported = $true
        $script:Scenario.unsupportedReason = 'NOT RUN: required safe capability/configuration precheck unavailable; no specialized fault injected.'
        return $null
    }
    if ($check.Code -ne 0) { throw 'Specialized capability probe failed at infrastructure level; output withheld.' }
    return $check
}
function Assert-SameWriter($States) {
    if ((Get-Primary $States) -ne $script:OriginalPrimary -or
        $States[(Other-Pg $script:OriginalPrimary)].state -ne 'READ_ONLY') { throw 'PG roles changed during a no-promotion scenario.' }
    if ($script:Writer.Process.HasExited) { throw 'Continuous ledger writer exited.' }
}
function Get-IntervalOutcomes([string]$File, [datetime]$Since) {
    foreach ($line in @(Read-SharedLines (Join-Path $script:LedgerDir $File))) {
        $f = $line.Split("`t")
        # Concurrent append can expose a partial last line; final reconciliation
        # remains strict and authoritative after graceful writer shutdown.
        if ($f.Count -ne 6) { continue }
        $start = [datetimeoffset]::Parse($f[4]).UtcDateTime
        if ($start -ge $Since) {
            @{start=$start; end=[datetimeoffset]::Parse($f[0]).UtcDateTime; outcome=$f[5]}
        }
    }
}
function Assert-PrimaryAcknowledgements([datetime]$Since) {
    $acks = @(Get-IntervalOutcomes 'ack.tsv' $Since)
    if (@($acks | Where-Object outcome -ne $script:Addresses[$script:OriginalPrimary]).Count) { throw 'Ledger acknowledged on an unexpected writer.' }
    return $acks.Count -gt 0
}
function Get-ReplayLag([string]$Primary) {
    $standby = Other-Pg $Primary
    $replay = (Node-Sql $standby 'SELECT pg_last_wal_replay_lsn();').Text.Trim()
    if ($replay -notmatch '^[0-9A-F]+/[0-9A-F]+$') { throw 'Invalid replay LSN.' }
    $lag = (Node-Sql $Primary "SELECT pg_wal_lsn_diff(pg_current_wal_lsn(),'$replay'::pg_lsn)::bigint;").Text.Trim()
    if ($lag -notmatch '^\d+$') { throw 'Invalid measured WAL replay lag.' }
    Write-Event 'replication-replay-lag' @{primary=$Primary; standby=$standby; replay=$replay; bytes=$lag}
    [long]$lag
}
function Restore-NetworkFaults {
    $errors = [Collections.Generic.List[string]]::new()
    foreach ($action in $script:NetworkActions) {
        if ($action.done) { continue }
        try {
            if ($action.kind -eq 'tag') {
                # Never untag the only candidate while its primary is still down.
                # Start only an exact service-stop entry registered by this scenario.
                foreach ($undo in $script:Undo) {
                    if ($undo.kind -eq 'service' -and $undo.node -eq $script:OriginalPrimary -and
                        $undo.service -eq 'patroni' -and -not $undo.done) {
                        Assert-Cluster
                        Invoke-Monitored -Arguments @('exec', (ContainerName $undo.node), 'timeout', '--kill-after=2',
                            '80', 'systemctl', 'start', 'patroni') -Seconds 85
                        $undo.done = $true; Save-RecoveryPlan
                    }
                }
                Wait-Condition 'original primary writable before removing candidate protection' {
                    param($states)
                    (Get-Primary $states) -eq $script:OriginalPrimary -and $states[(Other-Pg $script:OriginalPrimary)].state -eq 'READ_ONLY'
                } -Seconds 180
                [void](Invoke-NetworkAction $action 'pg-undo')
                Wait-Condition 'original local nofailover policy restored by supported reload' {
                    param($states)
                    $r = Invoke-NetworkAction $action 'pg-state'
                    -not ($r.Text | ConvertFrom-Json -AsHashtable).nofailover
                } -Seconds 90
            } elseif ($action.kind -eq 'firewall') {
                [void](Invoke-NetworkAction $action 'net-undo')
            } else { throw 'Unknown specialized undo kind.' }
            $action.done = $true; Save-NetworkRecovery
        } catch { $errors.Add("Own fault restoration failed: $($action.kind)/$($action.node)/$($action.scope); inspect separate recovery JSON (native output withheld).") }
    }
    if ($errors.Count) { throw ($errors -join '; ') }
}
function Restore-Scenario {
    Restore-NetworkFaults
    & $script:SharedRestoreScenario
}
function Invoke-PG07 {
    $primary = $script:OriginalPrimary; $standby = Other-Pg $primary
    $action = New-NetworkAction $standby tag
    $check = Test-NetworkCapability $action 'pg-check'
    if ($null -eq $check) { return }
    $meta = $check.Text | ConvertFrom-Json -AsHashtable
    $action.original = $meta.original; $action.modified = $meta.modified
    $action.backup = $meta.backup; $action.manifest = $meta.manifest
    $holdSeconds = [int]$meta.ttl + [int]$meta.loop_wait + 5
    Register-NetworkAction $action
    Mark-Injection
    [void](Invoke-NetworkAction $action 'pg-apply')
    Wait-Condition 'live standby Patroni advertises nofailover=true' {
        param($states)
        Assert-SameWriter $states
        ( (Invoke-NetworkAction $action 'pg-state').Text | ConvertFrom-Json -AsHashtable ).nofailover -eq $true
    } -Seconds 90
    Stop-TestService $primary patroni
    Mark-Injected
    # Keep PgChanged=false: unexpected promotion must FAIL, never force failback.
    $outageStart = UtcNow
    Wait-Condition 'ineligible standby remains in recovery with no writer for ttl+loop_wait+5' {
        param($states)
        if ($states[$standby].state -ne 'READ_ONLY' -or $states[$primary].state -ne 'PROCESS_ABSENT') {
            throw 'PG07 did not preserve the required no-writer/recovery state.'
        }
        if ($script:Writer.Process.HasExited) { throw 'Ledger writer exited during intentional outage.' }
        if (-not ((Invoke-NetworkAction $action 'pg-state').Text | ConvertFrom-Json -AsHashtable).nofailover) { throw 'Live nofailover protection disappeared.' }
        $probe = Vip-Sql 5000 'SELECT pg_is_in_recovery();' -AllowFailure
        if ($probe.Code -eq 0) { throw 'Writer VIP accepted a connection during no-writer interval.' }
        if (@(Get-IntervalOutcomes 'ack.tsv' $outageStart).Count) { throw 'Unexpected write acknowledgement during no-writer interval.' }
        return $true
    } -Seconds ($holdSeconds + 120) -StableSeconds $holdSeconds
    $failures = @(Get-IntervalOutcomes 'ambiguous.tsv' $outageStart)
    if ($failures.Count -lt 2 -or @($failures | Where-Object {
        $_.outcome -notin @('2','124','137') -or ($_.end - $_.start).TotalSeconds -gt 15 -or $_.end -lt $_.start
    }).Count) { throw 'Continuous bounded writer errors not established during PG07.' }
    Write-Event 'pg07-no-writer-window' @{since=$outageStart.ToString('o'); until=(UtcNow).ToString('o'); minimumSeconds=$holdSeconds; boundedErrors=$failures.Count}
    $script:OutageConfirmedUtc = $outageStart
    Restore-Scenario
    Mark-Recovered $primary
}
function Invoke-NET01 {
    $primary = $script:OriginalPrimary; $standby = Other-Pg $primary
    # Require async/unpaused supported configuration, without changing any tags.
    $guard = New-NetworkAction $standby tag
    if ($null -eq (Test-NetworkCapability $guard 'pg-check')) { return }
    if ((Node-Sql $primary 'SHOW synchronous_standby_names;').Text.Trim()) {
        $script:Scenario.unsupported = $true
        $script:Scenario.unsupportedReason = 'NOT RUN: primary requires synchronous replication; replication-only outage would intentionally block acknowledgements. Configuration not changed.'
        return
    }
    $action = New-NetworkAction $standby firewall $script:Addresses[$primary]
    if ($null -eq (Test-NetworkCapability $action 'net-check')) { return }
    $lagBefore = Get-ReplayLag $primary
    Register-NetworkAction $action; Mark-Injection
    [void](Invoke-NetworkAction $action 'net-apply'); Mark-Injected
    $progress = @{last=$lagBefore; increases=0}
    Wait-Condition 'replication-only partition grows actual replay lag while primary acknowledges writes' {
        param($states)
        Assert-SameWriter $states
        $lag = Get-ReplayLag $primary
        if ($lag -gt $progress.last) { $progress.increases++ }
        $progress.last = $lag
        Assert-EtcdIdentity (Get-EtcdState -RequireHealth)
        if (-not (Test-Routes)) { throw 'Replication-only fault disrupted application routes.' }
        $progress.increases -ge 2 -and $lag -gt $lagBefore -and (Assert-PrimaryAcknowledgements $script:InjectionCompletedUtc)
    } -Seconds 150 -StableSeconds $script:ObserveSeconds
    Mark-Recovered $primary
    Restore-NetworkFaults
    Wait-Baseline $primary
    # Invoke-Scenario stops the writer then reconciles every ack against both nodes
    # after its post-writer WAL barrier. No divergent-history shortcut or resync.
}
function Invoke-NET02 {
    $before = Get-EtcdState -RequireHealth
    $leader = Etcd-Leader $before
    $follower = @($script:ET | Where-Object { $_ -ne $leader })[0]
    $majority = @($script:ET | Where-Object { $_ -ne $follower })
    $action = New-NetworkAction $follower firewall
    if ($null -eq (Test-NetworkCapability $action 'net-check')) { return }
    # Revalidate immediately before registering/injecting, never isolate a leader
    # merely because it was a follower at suite startup.
    if ((Etcd-Leader (Get-EtcdState -RequireHealth)) -eq $follower) { throw 'Selected etcd follower became leader; no incorrect injection attempted.' }
    Register-NetworkAction $action; Mark-Injection
    [void](Invoke-NetworkAction $action 'net-apply'); Mark-Injected
    Wait-Condition 'etcd majority healthy, isolated peer linearizable health fails, PG writer unchanged' {
        param($states)
        Assert-SameWriter $states
        Assert-EtcdIdentity (Get-EtcdState -Nodes $majority -RequireHealth)
        $health = Invoke-NodeScript -Node $follower -Mode etcd -Values @($follower,$script:Addresses[$follower],'health') -AllowFailure
        if ($health.Code -eq 0) { return $false }
        # Reject CLI/config/timeout infrastructure failures as false outage evidence.
        if ($health.Code -ne 1) { throw 'Minority health probe failed outside the expected etcd health contract.' }
        $body = @($health.Text | ConvertFrom-Json -AsHashtable)
        if ($body.Count -ne 1 -or $body[0].health -ne $false -or
            $body[0].endpoint -ne "https://$($script:Addresses[$follower]):2379" -or
            $body[0].error -notmatch 'context deadline exceeded') { throw 'No explicit failed linearizable minority health evidence.' }
        Write-Event 'etcd-peer-minority' @{node=$follower; clientPort=2379; blockedPeerPort=2380; health=$false}
        if (-not (Test-Routes)) { throw 'Peer minority fault disrupted application routes.' }
        Assert-PrimaryAcknowledgements $script:InjectionCompletedUtc
    } -Seconds 180 -StableSeconds $script:ObserveSeconds
    Mark-Recovered $script:OriginalPrimary
    Restore-NetworkFaults
    Wait-Baseline $script:OriginalPrimary
    Assert-EtcdIdentity (Get-EtcdState -RequireHealth)
}

# Use the existing result schema, not Invoke-AcceptanceSuite's accepted suite enum.
$script:Results = @(New-TestPlan 'failover' | Where-Object id -in @('PG07','NET01','NET02'))
foreach ($row in $script:Results) {
    $row.kind = $row.id; $row.reason = 'NOT RUN: not selected, not yet executed, or suite aborted.'
    $row.description = switch ($row.id) {
        PG07 { 'Local nofailover standby, bounded no-writer interval, exact-byte configuration restoration' }
        NET01 { 'Replication-only TCP5432 partition, acknowledged primary writes and growing replay lag, barrier reconciliation' }
        NET02 { 'One current etcd follower TCP2380 peer partition, healthy majority and identity-preserving healing' }
    }
}
$suiteFailed = $false
try {
    $script:Deadline = (UtcNow).AddSeconds(1200)
    Initialize-Suite 'network-safety'
    Save-Results
    foreach ($row in $script:Results) {
        if ($requestedScenarios.Count -and $row.id -notin $requestedScenarios) { continue }
        $script:NetworkActions = [Collections.Generic.List[hashtable]]::new()
        Invoke-Scenario $row {
            Save-NetworkRecovery
            switch ($row.id) { PG07 { Invoke-PG07 } NET01 { Invoke-NET01 } NET02 { Invoke-NET02 } }
        }
        if ($row['unsupported'] -and $row.status -eq 'PASS') {
            $row.status = 'NOT RUN'; $row.reason = $row.unsupportedReason
            Save-Results
        }
    }
} catch {
    $suiteFailed = $true
    throw
} finally {
    $script:Deadline = (UtcNow).AddSeconds(90)
    try { Close-Suite } catch {
        $suiteFailed = $true
        Write-Warning 'Client cleanup failed; retain private evidence and both recovery plans.'
    } finally {
        if ($script:Lock) { $script:Lock.Dispose(); $script:Lock = $null }
        if ($script:Evidence -and (Test-Path -LiteralPath $script:Evidence)) {
            Save-Results
            @{suite='network-safety'; failed=$suiteFailed; completedUtc=(UtcNow).ToString('o');
              limitations=@('Sampled safety, not durable fencing', 'Async WAL accumulation and possible acknowledged loss',
                'Shared-host/engine failure bypasses finally; inspect both recovery plans',
                'Mode600 original YAML backups remain on nodes; host credentials/evidence remain ACL restricted')} |
                ConvertTo-Json -Depth 5 | Set-Content (Join-Path $script:Evidence 'summary.json') -Encoding utf8
            Write-Output "Evidence: $script:Evidence"
        }
    }
    $script:Deadline = [datetime]::MaxValue
}
if ($suiteFailed) { throw 'Network safety suite/cleanup failed; see retained evidence.' }