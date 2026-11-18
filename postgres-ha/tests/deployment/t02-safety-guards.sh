#!/usr/bin/env bash
# T02 - Safety guards: destructive or wrong operations are refused with exit code 3 (safety)
# or 2 (configuration), and nothing changes in the running cluster.
source "$(dirname "$0")/../lib.sh"
test_begin T02 "Safety guards" \
  "Setup re-runs with bootstrap/clone authorization are no-ops (0); bootstrap over existing data refused (3); join of an unknown cluster refused (3); wrong-role config refused (2); wrong server refused (3); insecure config file refused (2); system ids, roles and data unchanged"
require_healthy_cluster

l_before="$(leader)"
sys1="$(sysid "$PG_PRIMARY_HOSTNAME")"; sys2="$(sysid "$PG_SECONDARY_HOSTNAME")"
ledger_write before 500
pcfg="$REMOTE_DIR/configuration/postgres-primary.env"
cfg="$REMOTE_DIR/configuration/postgres-secondary.env"
primary_setup="$REMOTE_DIR/postgres-primary/setup-postgres-primary.sh"
setup="$REMOTE_DIR/postgres-secondary/setup-postgres-secondary.sh"
on_cleanup "dexec $PG_PRIMARY_HOSTNAME rm -f /root/t02-other-cluster.env"
on_cleanup "dexec $PG_SECONDARY_HOSTNAME rm -f /root/t02-wrong-role.env /root/t02-wrong-server.env /root/t02-perm.env /root/t02-other-cluster.env"

expect_exit 0 "setup-postgres-primary.sh re-run with --authorize-bootstrap: existing member, no new bootstrap" \
  dexec "$PG_PRIMARY_HOSTNAME" bash "$primary_setup" --yes --authorize-bootstrap
expect_exit 0 "setup-postgres-secondary.sh re-run with --authorize-clone: existing member, no new clone" \
  dexec "$PG_SECONDARY_HOSTNAME" bash "$setup" --yes --authorize-clone

dexec "$PG_PRIMARY_HOSTNAME" bash -c "sed \"s/^CLUSTER_NAME=.*/CLUSTER_NAME='t02-unknown-cluster'/\" $pcfg > /root/t02-other-cluster.env && chmod 600 /root/t02-other-cluster.env"
expect_exit 3 "bootstrap of a cluster unknown to etcd refused on a server with running Patroni and data" \
  dexec "$PG_PRIMARY_HOSTNAME" bash "$primary_setup" --yes --authorize-bootstrap --config /root/t02-other-cluster.env
dexec "$PG_SECONDARY_HOSTNAME" bash -c "sed \"s/^CLUSTER_NAME=.*/CLUSTER_NAME='t02-unknown-cluster'/\" $cfg > /root/t02-other-cluster.env && chmod 600 /root/t02-other-cluster.env"
expect_exit 3 "join of a cluster that does not exist in etcd refused" \
  dexec "$PG_SECONDARY_HOSTNAME" bash "$setup" --yes --authorize-clone --config /root/t02-other-cluster.env
assert "patroni.yml still uses cluster '$CLUSTER_NAME' (refusals changed nothing)" \
  dexec "$PG_SECONDARY_HOSTNAME" grep -q "^scope: '$CLUSTER_NAME'" "$PATRONI_CONF_DIR/patroni.yml"

dexec "$PG_SECONDARY_HOSTNAME" bash -c "sed \"s/^PGHA_ROLE=.*/PGHA_ROLE='postgres-primary'/\" $cfg > /root/t02-wrong-role.env && chmod 600 /root/t02-wrong-role.env"
expect_exit 2 "configuration file of another role rejected" \
  dexec "$PG_SECONDARY_HOSTNAME" bash "$setup" --config /root/t02-wrong-role.env

dexec "$PG_SECONDARY_HOSTNAME" bash -c "sed -e \"s/^PG_PRIMARY_IP=.*/PG_PRIMARY_IP='$PG_SECONDARY_IP'/\" -e \"s/^PG_SECONDARY_IP=.*/PG_SECONDARY_IP='$PG_PRIMARY_IP'/\" $cfg > /root/t02-wrong-server.env && chmod 600 /root/t02-wrong-server.env"
expect_exit 3 "script refuses to run on a server that does not own the role IP" \
  dexec "$PG_SECONDARY_HOSTNAME" bash "$setup" --config /root/t02-wrong-server.env

dexec "$PG_SECONDARY_HOSTNAME" bash -c "cp $cfg /root/t02-perm.env && chmod 644 /root/t02-perm.env"
expect_exit 2 "world-readable configuration file (contains secrets) rejected" \
  dexec "$PG_SECONDARY_HOSTNAME" bash "$setup" --config /root/t02-perm.env

expect_exit 2 "unknown option rejected" dexec "$PG_SECONDARY_HOSTNAME" bash "$setup" --delete-everything

assert "system id of $PG_PRIMARY_HOSTNAME unchanged" test "$(sysid "$PG_PRIMARY_HOSTNAME")" == "$sys1"
assert "system id of $PG_SECONDARY_HOSTNAME unchanged" test "$(sysid "$PG_SECONDARY_HOSTNAME")" == "$sys2"
assert "leader unchanged ($l_before)" leader_is "$l_before"
assert "cluster still healthy" cluster_healthy
ledger_write after 500
assert "replica caught up" wait_replicated
test_end
