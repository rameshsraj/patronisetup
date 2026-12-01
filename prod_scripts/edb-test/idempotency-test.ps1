#requires -Version 7.0
# Normal deployment rerun, not a fault injection. Never run concurrently with a failure suite.
param([switch]$AuthorizeTestRerun)
if (-not $AuthorizeTestRerun) { throw 'Use -AuthorizeTestRerun for isolated pgha-edb18 only.' }
. (Join-Path $PSScriptRoot 'test-common.ps1')
$evidenceDir = Join-Path $script:Repo ('prod_scripts/simulation/results/edb18-idempotency-' + (Get-Date -Format yyyyMMdd-HHmmss))
New-Item -ItemType Directory -Path $evidenceDir -Force | Out-Null
$lockDir = Join-Path $script:Repo 'prod_scripts/generated/test-config'
New-Item -ItemType Directory -Path $lockDir -Force | Out-Null
$heldLock = [IO.File]::Open((Join-Path $lockDir 'suite.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
function Capture-State([string]$Phase) {
    Assert-Cluster
    $snapshot = @{}
    foreach ($node in $script:Addresses.Keys) {
        $inventory = Invoke-Docker -Arguments @('exec', (ContainerName $node), 'bash', '-c', 'set -e; rpm -qa --qf "%{NAME}|%{VERSION}|%{RELEASE}|%{ARCH}\n" | sort; echo DNF_HISTORY; dnf -q history list') -Seconds 30
        $snapshot["$node-packages"] = $inventory.Text
        $inventory.Text | Set-Content (Join-Path $evidenceDir "$Phase-$node-packages.txt")
        if ($node -in $script:PG) {
            $sql = "SELECT system_identifier FROM pg_control_system(); SELECT current_setting('data_directory'); SELECT id,payload,checksum FROM pgha_acceptance.ledger ORDER BY id;"
            $data = (Node-Sql $node $sql).Text
            $paths = Invoke-Docker -Arguments @('exec', (ContainerName $node), 'bash', '-c', 'set -e; stat -c "%d:%i %n" /pg/data /pg/data/PG_VERSION /pg/log/activelogs; readlink -f /pg/data/pg_wal')
            $snapshot["$node-data"] = $data + $paths.Text
            $snapshot["$node-data"] | Set-Content (Join-Path $evidenceDir "$Phase-$node-data.txt")
        }
    }
    $snapshot
}
try {
    $before = Capture-State before
    # Separate scope prevents the deployment driver's Invoke-Docker wrapper from
    # replacing this harness's bounded, ownership-aware wrapper.
    & (Join-Path $PSScriptRoot 'deploy-test.ps1') -Deploy -Resume
    $after = Capture-State after
    foreach ($key in $before.Keys) {
        if ($before[$key] -cne $after[$key]) { throw "Idempotency mismatch: $key (before/after retained)." }
    }
    @{ status='PASS'; utc=[datetime]::UtcNow.ToString('o'); assertions=@('All RPM inventories unchanged','DNF history unchanged','Both system identifiers unchanged','All ledger IDs/payloads/checksums unchanged','Data/WAL directories and PG_VERSION inodes unchanged'); evidence=$evidenceDir } |
        ConvertTo-Json -Depth 5 | Set-Content (Join-Path $evidenceDir 'result.json')
    Write-Output "PASS: deployment rerun preserved packages, database identity and ledger. Evidence: $evidenceDir"
} finally { $heldLock.Dispose() }