# Isolated Docker-only verification. Writes a unique batch to a dedicated test schema.
# No credentials are read or printed. No failover, restart, promotion or deletion.
[CmdletBinding()]
param([switch]$VerifyData)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $VerifyData) { throw 'Specify -VerifyData to authorize test-schema writes on the isolated pair.' }
$primary = 'pgha-pgonly-pg-node-01-1'
$standby = 'pgha-pgonly-pg-node-02-1'
function Invoke-PgSql([string]$Node, [string]$Sql) {
    $result = & docker --context desktop-linux exec -e PGCONNECT_TIMEOUT=5 -e 'PGOPTIONS=-c statement_timeout=5000' $Node runuser -u enterprisedb -- /usr/edb/as18/bin/psql -X -qAt -v ON_ERROR_STOP=1 -h /run/postgresql -p 5432 -d postgres -c $Sql
    if ($LASTEXITCODE) { throw "SQL verification failed on $Node" }
    return ($result -join "`n").Trim()
}
function Assert-PgSql([string]$Node, [string]$Sql) {
    if ((Invoke-PgSql $Node $Sql) -ne 't') { throw "Database assertion failed on $Node" }
}
if ((& docker --context desktop-linux info --format '{{.OperatingSystem}}') -ne 'Docker Desktop') { throw 'Wrong Docker engine' }
foreach ($node in @($primary, $standby)) {
    $details = & docker --context desktop-linux inspect $node | ConvertFrom-Json
    if ($LASTEXITCODE) { throw 'Cannot inspect isolated container' }
    $details = @($details)[0]
    $service = if ($node -eq $primary) { 'pg-node-01' } else { 'pg-node-02' }
    $volume = if ($node -eq $primary) { 'pgha-pgonly_pg01' } else { 'pgha-pgonly_pg02' }
    $ip = if ($node -eq $primary) { '172.30.82.21' } else { '172.30.82.22' }
    if ($details.Config.Labels.'com.docker.compose.project' -ne 'pgha-pgonly' -or $details.Config.Hostname -ne $service -or $details.NetworkSettings.Networks.'pgha-pgonly_pgnet'.IPAddress -ne $ip) { throw 'Unexpected container identity' }
    $mount = @($details.Mounts | Where-Object Destination -eq '/pg')
    if ($mount.Count -ne 1 -or $mount[0].Name -ne $volume -or $mount[0].Type -ne 'volume') { throw 'Unexpected database volume' }
    $checks = @'
set -euo pipefail
systemctl is-active --quiet pgha-postgresql
systemctl is-enabled --quiet pgha-postgresql
test "$(systemctl is-enabled edb-as-18.service)" = masked
test "$(readlink -f /pg/data/pg_wal)" = /pg/log/activelogs
test "$(stat -c '%U:%a' /root/pgha-pgonly.env)" = root:600
test "$(stat -c '%U:%a' /etc/pgha-pgonly/server.key)" = enterprisedb:600
for package in edb-patroni patroni etcd haproxy keepalived; do
  if rpm -q "$package" >/dev/null 2>&1; then exit 1; fi
done
test ! -e /etc/patroni/patroni.yml
for suffix in '' -core -client -libs -contrib -docs -plperl -plpython3 -pltcl; do
  test "$(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}' "edb-as18-server$suffix")" = 18.7.0-1.el9.x86_64
done
/usr/edb/as18/bin/edb-postgres --version
'@
    $version = & docker --context desktop-linux exec $node bash -c $checks
    if ($LASTEXITCODE -or $version -ne 'edb-postgres (EnterpriseDB) 18.7.0') { throw "Service/package/path verification failed on $node" }
}
Assert-PgSql $primary 'SELECT NOT pg_is_in_recovery();'
Assert-PgSql $standby 'SELECT pg_is_in_recovery();'
$systemId = Invoke-PgSql $primary 'SELECT system_identifier FROM pg_control_system();'
if ($systemId -notmatch '^\d+$' -or (Invoke-PgSql $standby 'SELECT system_identifier FROM pg_control_system();') -ne $systemId) { throw 'System identifiers differ' }
$senderCheck = @'
SELECT count(*)=1 FROM pg_stat_replication r
JOIN pg_replication_slots s ON s.active_pid=r.pid
JOIN pg_stat_ssl tls ON tls.pid=r.pid
WHERE r.application_name='pg-node-02' AND r.client_addr='172.30.82.22'::inet
AND r.state='streaming' AND r.sync_state='async' AND s.slot_name='pg_node_02'
AND s.slot_type='physical' AND s.active AND tls.ssl AND tls.version IN ('TLSv1.2','TLSv1.3');
'@
$receiverCheck = @'
SELECT count(*)=1 FROM pg_stat_wal_receiver WHERE status='streaming'
AND slot_name='pg_node_02' AND sender_host='172.30.82.21' AND sender_port=5432
AND conninfo LIKE '%sslmode=verify-full%';
'@
Assert-PgSql $primary $senderCheck
Assert-PgSql $standby $receiverCheck
$batch = [guid]::NewGuid().ToString('N')
$null = Invoke-PgSql $primary "BEGIN; CREATE SCHEMA IF NOT EXISTS pgonly_verification; CREATE TABLE IF NOT EXISTS pgonly_verification.markers (batch text NOT NULL, id integer NOT NULL, payload text NOT NULL, PRIMARY KEY(batch,id)); INSERT INTO pgonly_verification.markers SELECT '$batch', n, md5('$batch' || ':' || n::text) FROM generate_series(1,1000) n; COMMIT;"
$lsn = Invoke-PgSql $primary 'SELECT pg_current_wal_flush_lsn();'
if ($lsn -notmatch '^[0-9A-F]+/[0-9A-F]+$') { throw 'Invalid WAL target' }
$deadline = [DateTime]::UtcNow.AddSeconds(60)
do {
    $replayed = Invoke-PgSql $standby "SELECT COALESCE(pg_last_wal_replay_lsn() >= '$lsn'::pg_lsn, false);"
    if ($replayed -eq 't') { break }
    if ([DateTime]::UtcNow -ge $deadline) { throw 'Standby replay deadline exceeded' }
} while ($true)
$digestQuery = "SELECT count(*)::text || ':' || md5(string_agg(id::text || ':' || payload, ',' ORDER BY id)) FROM pgonly_verification.markers WHERE batch='$batch';"
$digest = Invoke-PgSql $primary $digestQuery
if ($digest -notmatch '^1000:[0-9a-f]{32}$' -or (Invoke-PgSql $standby $digestQuery) -ne $digest) { throw 'Replicated committed row count/checksum mismatch' }
$writeError = & docker --context desktop-linux exec -e PGCONNECT_TIMEOUT=5 -e 'PGOPTIONS=-c statement_timeout=5000' $standby runuser -u enterprisedb -- /usr/edb/as18/bin/psql -X -qAt -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate -h /run/postgresql -p 5432 -d postgres -c "INSERT INTO pgonly_verification.markers VALUES ('$batch',1001,'must-not-commit');" 2>&1
if ($LASTEXITCODE -eq 0 -or ($writeError -join "`n") -notmatch 'ERROR:\s+25006') { throw 'Standby did not reject writing with SQLSTATE 25006' }
Assert-PgSql $primary $senderCheck
Assert-PgSql $standby $receiverCheck
[ordered]@{
    result = 'PASS'; completed_utc = [DateTime]::UtcNow.ToString('o')
    edition = 'EDB Advanced Server'; version = '18.7.0'; system_identifier = $systemId
    primary = '172.30.82.21:5432'; standby = '172.30.82.22:5432'
    replication = 'streaming asynchronous'; slot = 'pg_node_02'; tls = 'verify-full'
    batch = $batch; rows_replayed = 1000; row_digest = $digest; target_wal_lsn = $lsn
    standby_write_sqlstate = '25006'; automatic_failover = $false
} | ConvertTo-Json