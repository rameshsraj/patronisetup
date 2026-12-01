#requires -Version 7.0
<#
.SYNOPSIS
Explicitly authorized, isolated EDB18 failure-injection acceptance tests.
.DESCRIPTION
Starts from a healthy pgha-edb18 cluster; refuses pre-existing faults and another
client/suite. Tests are sequential and restore original PG role and configured HA
policy. A failure stops subsequent injections. No SSH, deployment, resync, reinit,
container recreation, volume removal, or unrelated project access.
Each selected scenario retains host-side acknowledgements and ambiguous outcomes.
Async loss is reported as FAIL, not suppressed or explained away as zero RPO.
NOT RUN entries remain visible in JSON/CSV even with -Scenario selection.
Requires the existing signed vendor mirror, Docker engine, and PowerShell 7 on Windows.
Review all six new test files before authorizing. Ctrl-C/engine/host failure can leave
faults active; use the ignored run's recovery-plan.json and do not resync automatically.
.EXAMPLE
pwsh -NoProfile -File ./prod_scripts/edb-test/failover-test.ps1 -AuthorizeDisruptive
.EXAMPLE
pwsh -NoProfile -File ./prod_scripts/edb-test/failover-test.ps1 -AuthorizeDisruptive -Scenario PG01
#>
[CmdletBinding()]
param([switch]$AuthorizeDisruptive, [Alias('Scenario')][string[]]$ScenariosToRun = @())
if (-not $AuthorizeDisruptive) { throw 'No action taken. -AuthorizeDisruptive is required for isolated pgha-edb18 only.' }
$requestedScenarios = $ScenariosToRun
. (Join-Path $PSScriptRoot 'test-common.ps1')
Invoke-AcceptanceSuite -Suite failover -Select $requestedScenarios