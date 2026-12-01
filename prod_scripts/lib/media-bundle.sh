#!/usr/bin/env bash
# Controller-side bundle intake. This never installs software or changes a source server.
# Bundle layout: postgresql/, patroni/, etcd/<release>.tar.gz, haproxy/, keepalived/.
media_bundle_prepare() {
  local root="$BINARY_SOURCE_DIR" tmp entry var sub links
  [[ "$root" =~ ^/[A-Za-z0-9_./+-]+$ && "$root" != / && "$root" != *'/../'* && "$root" != */.. ]] \
    || { echo 'Bundle path must be a non-root absolute path without spaces or traversal' >&2; return 2; }
  if [[ -n "${BINARY_SOURCE_HOST:-}" ]]; then
    is_ipv4 "$BINARY_SOURCE_HOST" || { echo 'Bundle server must be an IPv4 address' >&2; return 2; }
    [[ "$SSH_USER" =~ ^[A-Za-z_][A-Za-z0-9_-]*$ ]] || return 2
    is_port "$SSH_PORT" || return 2
    command -v scp >/dev/null && command -v ssh >/dev/null || return 2
    # scp -r dereferences source symlinks. Reject them before transfer rather than
    # discovering only their copied contents on the controller. Source must remain
    # immutable during intake; signatures/content checks still run afterwards.
    links="$(ssh -p "$SSH_PORT" -i "$SSH_IDENTITY" -o BatchMode=yes \
      -o StrictHostKeyChecking=yes -o ConnectTimeout=10 -o ConnectionAttempts=1 \
      "$SSH_USER@$BINARY_SOURCE_HOST" "set -e; test -d '$root'; test ! -L '$root'; find '$root' -type l -print -quit")" \
      || { echo 'Cannot inspect remote bundle using trusted key-based SSH' >&2; return 2; }
    [[ -z "$links" ]] || { echo 'Remote bundle must not contain symbolic links' >&2; return 2; }
    mkdir -p "$HERE/generated/media"
    tmp="$(mktemp -d "$HERE/generated/media/intake.XXXXXX")" || return 2
    # Existing trusted host key and key/agent login are required. No password/key bootstrap.
    if ! scp -r -B -P "$SSH_PORT" -i "$SSH_IDENTITY" \
        -o StrictHostKeyChecking=yes -o ConnectTimeout=10 -o ConnectionAttempts=1 \
        "$SSH_USER@$BINARY_SOURCE_HOST:${root%/}" "$tmp/bundle"; then
      echo "Bundle copy failed; partial intake retained at $tmp (not used)" >&2
      return 2
    fi
    root="$tmp/bundle"
  fi
  [[ -d "$root" && ! -L "$root" ]] || { echo "Bundle directory missing or symlinked: $root" >&2; return 2; }
  links="$(find "$root" -type l -print -quit)" || return 2
  [[ -z "$links" ]] || { echo 'Bundle must not contain symbolic links' >&2; return 2; }
  for entry in PG_SOURCE:postgresql PATRONI_SOURCE:patroni HAPROXY_SOURCE:haproxy KEEPALIVED_SOURCE:keepalived; do
    var="${entry%%:*}"; sub="${entry#*:}"
    # Explicit per-component paths take precedence; omitted components use repositories.
    [[ -n "${!var:-}" || ! -d "$root/$sub" ]] || printf -v "$var" '%s' "$root/$sub"
  done
  if [[ -z "${ETCD_SOURCE:-}" ]]; then
    local archives=()
    while IFS= read -r -d '' entry; do archives+=("$entry"); done < <(find "$root" -maxdepth 2 -type f -name 'etcd-v*-linux-*.tar.gz' -print0)
    (( ${#archives[@]} <= 1 )) || { echo 'Multiple etcd archives: set ETCD_SOURCE explicitly' >&2; return 2; }
    (( ${#archives[@]} == 0 )) || ETCD_SOURCE="${archives[0]}"
  fi
  printf 'Bundle staged from %s; component contents will be validated before deployment\n' "${BINARY_SOURCE_HOST:-controller}" >&2
}