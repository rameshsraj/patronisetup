# Verify the actual migration against the private pre-adoption baseline.
# Does not restart/promote any node. Writes a unique post-migration test batch via VIP.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$EvidencePath, [switch]$VerifyData)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $VerifyData) { throw 'Use -VerifyData to authorize a post-migration SQL marker batch.' }
function D { & docker --context desktop-linux @args; if ($LASTEXITCODE) { throw 'Docker verification failed' } }
function Sql([string]$Node,[string]$Query) {
    # Invoke the native executable directly: a PowerShell function wrapper consumes
    # runuser's -- delimiter as its own end-of-parameters marker.
    $result = & docker --context desktop-linux exec -e PGCONNECT_TIMEOUT=5 -e 'PGOPTIONS=-c statement_timeout=10000' $Node runuser -u enterprisedb -- /usr/edb/as18/bin/psql -XAtq -v ON_ERROR_STOP=1 -h /run/postgresql -p 5432 -d postgres -c $Query
    if ($LASTEXITCODE) { throw 'Post-adoption SQL verification failed' }
    return ($result -join "`n").Trim()
}
if ((D info --format '{{.OperatingSystem}}') -ne 'Docker Desktop') { throw 'Wrong Docker engine' }
$before = Get-Content (Join-Path $EvidencePath 'before.json') -Raw | ConvertFrom-Json -AsHashtable
$primary='pgha-pgonly-pg-node-01-1'; $standby='pgha-pgonly-pg-node-02-1'
foreach ($node in @($primary,$standby)) {
    if ((D inspect $node --format '{{.Id}}') -ne $before[$node].id) { throw 'Existing PG container was recreated' }
    $snapshot = @'
set -euo pipefail
systemctl is-active --quiet patroni
systemctl is-enabled --quiet patroni
! systemctl is-active --quiet pgha-postgresql
test "$(systemctl is-enabled pgha-postgresql || true)" = disabled
grep -qxF 'ConditionPathExists=!/var/lib/pgha/adoption-pgha-adopted/stopped' /etc/systemd/system/pgha-postgresql.service.d/90-pgha-adopted.conf
stat -c '%d:%i' /pg/data /pg/log/activelogs /pg/data/PG_VERSION
rpm -qa 'edb-as18*' --qf '%{NAME}|%{VERSION}-%{RELEASE}|%{INSTALLTIME}\n' | sort
sha256sum /root/pgha-pgonly.env
runuser -u enterprisedb -- /usr/edb/as18/bin/psql -XAtq -h /run/postgresql -p 5432 -d postgres -c "SELECT system_identifier FROM pg_control_system(); SELECT count(*)::text || ':' || md5(string_agg(batch || ':' || id::text || ':' || payload, ',' ORDER BY batch,id)) FROM pgonly_verification.markers;"
test "$(readlink -f /pg/data/pg_wal)" = /pg/log/activelogs
test -f /var/lib/pgha/adoption-pgha-adopted/complete
test "$(rpm -q --qf '%{VERSION}' edb-patroni)" = 4.1.5
/opt/edb/patroni/venv/bin/python3 -c 'import yaml; d=yaml.safe_load(open("/etc/patroni/patroni.yml")); assert d["bootstrap"]["method"] == "existing_only"; assert d["bootstrap"]["existing_only"]["command"] == "/bin/false"; assert d["postgresql"]["create_replica_methods"] == ["existing_only"]; assert d["tags"]["nofailover"] is False'
'@
    $observed = @(D exec $node bash -c $snapshot)
    if (($observed -join "`n") -ne ($before[$node].snapshot -join "`n")) { throw "Original storage/RPM install times/credentials/database identity or preexisting data changed on $node" }
}
if ((Sql $primary 'SELECT NOT pg_is_in_recovery();') -ne 't' -or (Sql $standby 'SELECT pg_is_in_recovery();') -ne 't') { throw 'Incorrect roles after adoption' }
$sender = "SELECT count(*)=1 FROM pg_stat_replication r JOIN pg_replication_slots s ON s.active_pid=r.pid JOIN pg_stat_ssl t ON t.pid=r.pid WHERE r.application_name='pg-node-02' AND r.state='streaming' AND r.sync_state='async' AND s.slot_name='pg_node_02' AND s.active AND s.slot_type='physical' AND t.ssl;"
$receiver = "SELECT count(*)=1 FROM pg_stat_wal_receiver WHERE status='streaming' AND sender_host='172.30.82.21' AND slot_name='pg_node_02' AND conninfo LIKE '%sslmode=verify-full%';"
if ((Sql $primary $sender) -ne 't' -or (Sql $standby $receiver) -ne 't') { throw 'Streaming slot mapping/TLS failed' }
foreach ($i in @('01','02','03')) {
    D exec "pgha-adoption-etcd-node-$i-1" systemctl is-active --quiet etcd
    if ((D exec "pgha-adoption-etcd-node-$i-1" rpm -q --qf '%{VERSION}' etcd) -ne '3.7.4') { throw 'Unexpected etcd version' }
}
D exec pgha-adoption-etcd-node-01-1 bash /opt/pgha/operations/check-etcd-quorum.sh | Out-Host
foreach ($i in @('01','02')) {
    D exec "pgha-adoption-haproxy-node-$i-1" systemctl is-active --quiet haproxy keepalived
    D exec "pgha-adoption-haproxy-node-$i-1" bash /opt/pgha/operations/check-haproxy.sh | Out-Host
}
$vipOwners=@()
foreach ($i in @('01','02')) {
    $addresses = (D exec "pgha-adoption-haproxy-node-$i-1" ip -o -4 addr show dev eth0) -join "`n"
    if ($addresses -match '\b172\.30\.82\.100/24\b') { $vipOwners += "haproxy-node-$i" }
}
if ($vipOwners.Count -ne 1) { throw 'Expected exactly one VIP owner' }
$vipSql = @'
set -euo pipefail
source /opt/pgha/configuration/postgres-primary.env
export PGPASSWORD="$PG_SUPERUSER_PASSWORD" PGCONNECT_TIMEOUT=5 PGOPTIONS='-c statement_timeout=10000'
exec timeout 20 "$PG_BIN_DIR/psql" -XAtq -v ON_ERROR_STOP=1 -d "host=172.30.82.100 port=$1 user=$PG_OS_USER dbname=postgres sslmode=verify-full sslrootcert=$PG_SSL_CA_FILE" -c "$2"
'@
$endpointQuery = 'SELECT host(inet_server_addr()), pg_is_in_recovery(), ssl FROM pg_stat_ssl WHERE pid=pg_backend_pid();'
$writeRoute=(D exec $primary bash -c $vipSql probe 5000 $endpointQuery) -join ''
$readRoute=(D exec $primary bash -c $vipSql probe 5001 $endpointQuery) -join ''
if ($writeRoute -ne '172.30.82.21|f|t' -or $readRoute -ne '172.30.82.22|t|t') { throw 'TLS VIP routing failed' }
$batch=[guid]::NewGuid().ToString('N')
$null=D exec $primary bash -c $vipSql probe 5000 "BEGIN; CREATE SCHEMA IF NOT EXISTS adoption_verification; CREATE TABLE IF NOT EXISTS adoption_verification.markers(batch text,id integer,payload text,PRIMARY KEY(batch,id)); INSERT INTO adoption_verification.markers SELECT '$batch',n,md5('$batch'||':'||n::text) FROM generate_series(1,1000)n; COMMIT;"
$target=Sql $primary 'SELECT pg_current_wal_flush_lsn();'
if ($target -notmatch '^[0-9A-F]+/[0-9A-F]+$') { throw 'Invalid target WAL LSN' }
$deadline=[DateTime]::UtcNow.AddSeconds(60)
while ((Sql $standby "SELECT COALESCE(pg_last_wal_replay_lsn()>='$target'::pg_lsn,false)") -ne 't') {
    if ([DateTime]::UtcNow -gt $deadline) { throw 'Post-migration replay timeout' }
}
$digestQuery="SELECT count(*)::text||':'||md5(string_agg(id::text||':'||payload,',' ORDER BY id)) FROM adoption_verification.markers WHERE batch='$batch';"
$digest=Sql $primary $digestQuery
if ($digest -notmatch '^1000:[0-9a-f]{32}$' -or (Sql $standby $digestQuery) -ne $digest) { throw 'Post-migration row integrity mismatch' }
$readDigest=(D exec $primary bash -c $vipSql probe 5001 $digestQuery) -join ''
if ($readDigest -ne $digest) { throw 'VIP read route did not return committed replicated data' }
[ordered]@{
 result='PASS'; completed_utc=[DateTime]::UtcNow.ToString('o'); system_identifier=(Sql $primary 'SELECT system_identifier FROM pg_control_system();')
 preserved=@('PG container IDs','data/WAL/PG_VERSION inodes','EDB RPM versions and install times','existing credentials','all pre-adoption marker rows and checksum')
 primary='172.30.82.21'; standby='172.30.82.22'; etcd_healthy=3; vip='172.30.82.100'; vip_owner=$vipOwners[0]
 write_route=$writeRoute; read_route=$readRoute; tls='verify-full'; new_rows_replayed=1000; digest=$digest; target_wal_lsn=$target
 disruptive_failover_tested=$false
} | ConvertTo-Json | Tee-Object -FilePath (Join-Path $EvidencePath 'verification.json')