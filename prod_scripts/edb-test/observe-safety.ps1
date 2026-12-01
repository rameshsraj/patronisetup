#requires -Version 7.0
# Independent bounded observer. Does not stop/start services, take the mutation lock,
# edit configurations or create ledger rows. SQL probes allocate then roll back an XID
# to test actual writability; this is not a strictly transaction-free audit.
param([Parameter(Mandatory)][string]$SuiteEvidence, [ValidateRange(1,90)][int]$MaxMinutes=60)
. (Join-Path $PSScriptRoot 'test-common.ps1')
$root = [IO.Path]::GetFullPath((Join-Path $script:Repo 'prod_scripts/simulation/results'))
$target = [IO.Path]::GetFullPath($SuiteEvidence)
if (-not $target.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -or
    -not (Test-Path -LiteralPath $target -PathType Container)) { throw 'Expected an existing isolated-test evidence directory.' }
$script:Evidence = Join-Path $root ('edb18-independent-observer-' + (Get-Date -Format yyyyMMdd-HHmmss))
New-Item -ItemType Directory -Path $script:Evidence | Out-Null
$script:Deadline = [datetime]::UtcNow.AddMinutes($MaxMinutes)
$samples = 0; $status='INCOMPLETE'; $reason='Observation budget ended before suite completion.'
function Observe-VipOwners {
    $owners=@(); $unavailable=@()
    foreach($node in $script:HA) {
        $c=Assert-Node $node
        if(-not $c.State.Running) { $unavailable+=$node; continue }
        $r=Invoke-Docker -Arguments @('exec',(ContainerName $node),'timeout','5','ip','-j','-4','addr','show','dev','eth0') -AllowFailure
        if($r.Code -ne 0) {
            # The fault runner may kill the router between inspect and exec.
            # Record an unavailable sample only after revalidating its identity/state.
            if(-not (Assert-Node $node).State.Running) { $unavailable+=$node; continue }
            throw 'VIP observation failed on a still-running router; evidence incomplete.'
        }
        foreach($iface in @($r.Text | ConvertFrom-Json -AsHashtable)) {
            if(@($iface.addr_info | Where-Object local -eq '172.30.81.100').Count) { $owners+=$node }
        }
    }
    Write-Event 'independent-vip-sample' @{owners=$owners; unavailable=$unavailable}
    if($owners.Count -gt 1) { throw 'Duplicate reachable VIP owners observed.' }
}
try {
    Assert-Cluster
    while ([datetime]::UtcNow -lt $script:Deadline) {
        [void](Get-PgSnapshot)
        Observe-VipOwners
        $samples++
        if ($samples % 50 -eq 0) { Write-Output "Independent safety samples: $samples; UTC $([datetime]::UtcNow.ToString('o'))" }
        if (Test-Path -LiteralPath (Join-Path $target 'summary.json')) {
            $status='COMPLETED'; $reason='No dual reachable writer or duplicate VIP observed in sampled windows; not proof of durable fencing.'
            break
        }
    }
} catch { $status='FAIL'; $reason=$_.Exception.Message; throw }
finally {
    @{status=$status; samples=$samples; completedUtc=[datetime]::UtcNow.ToString('o'); reason=$reason; observedSuite=(Split-Path $target -Leaf)} |
        ConvertTo-Json | Set-Content (Join-Path $script:Evidence 'summary.json')
    Write-Output "Independent observer $status; evidence: $script:Evidence"
}