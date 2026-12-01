#!/usr/bin/env bash
# One writer per scenario. Host bind-mounted files are the acknowledgement authority.
set -Eeuo pipefail
umask 077
run=${1:?}; seconds=${2:?}
[[ $run =~ ^[0-9a-f-]{36}$ && $seconds =~ ^[0-9]+$ ]]
dir=/evidence/$run
[[ -d $dir && ! -e $dir/writer.done && ! -e $dir/attempts.tsv ]]
stop=0
trap 'stop=1' TERM INT
trap 'rc=$?; printf "%s\n" "$rc" > "$dir/writer.done"' EXIT
end=$((SECONDS + seconds))
: > "$dir/attempts.tsv"; : > "$dir/ack.tsv"; : > "$dir/ambiguous.tsv"
while (( !stop && SECONDS < end )) && [[ ! -e $dir/stop ]]; do
  id=$(cat /proc/sys/kernel/random/uuid)
  payload=$(cat /proc/sys/kernel/random/uuid)
  checksum=$(printf '%s' "$payload" | md5sum); checksum=${checksum%% *}
  [[ $id =~ ^[0-9a-f-]{36}$ && $payload =~ ^[0-9a-f-]{36}$ && $checksum =~ ^[0-9a-f]{32}$ ]]
  started=$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)
  printf '%s\t%s\t%s\t%s\n' "$started" "$id" "$payload" "$checksum" >> "$dir/attempts.tsv"
  sync -f "$dir/attempts.tsv"
  # -q suppresses command tags. No acknowledgement is recorded until psql exits 0
  # AFTER COMMIT. A killed connection may have committed: preserve it as ambiguous.
  sql="BEGIN; INSERT INTO pgha_acceptance.ledger(run_id,id,payload,checksum) VALUES ('$run','$id','$payload','$checksum'); SELECT host(inet_server_addr()) WHERE NOT pg_is_in_recovery(); COMMIT;"
  rc=0
  server=$(bash /tests/client-sql.sh vip 5000 "$sql" 2>/dev/null) || rc=$?
  finished=$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)
  if (( rc == 0 )) && [[ $server == 172.30.81.21 || $server == 172.30.81.22 ]]; then
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$finished" "$id" "$payload" "$checksum" "$started" "$server" >> "$dir/ack.tsv"
    sync -f "$dir/ack.tsv"
  else
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$finished" "$id" "$payload" "$checksum" "$started" "$rc" >> "$dir/ambiguous.tsv"
    sync -f "$dir/ambiguous.tsv"
  fi
done