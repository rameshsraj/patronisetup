#requires -Version 7.0
<#
.SYNOPSIS
Independent, explicitly authorized EDB18 recovery/failback acceptance suite.
.DESCRIPTION
Does NOT adopt or repair arbitrary failures left by another run. Starts healthy,
creates its own outages, restores only those changes, then verifies supported PG
rejoin/switchover, etcd identity/quorum recovery, and HA preemption/single-VIP policy.
PG04 includes recover-old-primary.sh WITHOUT --resync followed by controlled failback.
PG05 tests both planned directions with the continuous external VIP ledger.
ET04 never forces an old Raft leader. HA05 never rewrites priority/nopreempt policy.
No previous failover run is required. Review safety/limitations in test-common.ps1.
.EXAMPLE
pwsh -NoProfile -File ./prod_scripts/edb-test/failback-test.ps1 -AuthorizeDisruptive
.EXAMPLE
pwsh -NoProfile -File ./prod_scripts/edb-test/failback-test.ps1 -AuthorizeDisruptive -Scenario PG05
#>
[CmdletBinding()]
param([switch]$AuthorizeDisruptive, [Alias('Scenario')][string[]]$ScenariosToRun = @())
if (-not $AuthorizeDisruptive) { throw 'No action taken. -AuthorizeDisruptive is required for isolated pgha-edb18 only.' }
$requestedScenarios = $ScenariosToRun
. (Join-Path $PSScriptRoot 'test-common.ps1')
Invoke-AcceptanceSuite -Suite failback -Select $requestedScenarios