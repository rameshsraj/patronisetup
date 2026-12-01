# EDB 18.7 isolated installation and recovery evidence

## Scope and provenance

Date: **2026-12-01**. Environment: Windows Docker Desktop, isolated Compose project
`pgha-edb18`, Rocky Linux 9.9 x86_64 containers. This is **not actual RHEL validation**,
production deployment approval, independent physical failure domains or a fencing certification.
No production connection was performed. Source publication was explicitly authorized after testing;
private media, credentials and raw evidence are excluded. Existing `pgha`/`pghasim` data,
unrelated applications and shared images were preserved. A new OS-only image was built
without cached application layers instead of globally deleting images or database volumes.

Packages were installed through DNF, not copied binaries, pip wheels or etcd archives:

| Component | Observed RPM version |
|---|---|
| All nine EDB AS18 server components | 18.7.0-1.el9 |
| Vendor Patroni | 4.1.5-1.el9 |
| Vendor Python | 3.12.16-2edb.el9 |
| etcd | 3.7.4-1PGDG.rhel9.9 |
| HAProxy | 2.8.14-3.el9_8.2 |
| Keepalived | 2.2.8-6.el9 |

The EDB/PGDG RPM file mirror contains twelve original signed packages. Vendor access URLs,
tokens and proprietary RPMs remain outside publishable Git files. The locally generated
repository metadata is not separately signed; package signatures are enforced. Public-key
fingerprints and exact media details are in [the provenance record](edb-media-inspection.md).
etcd 3.7.4 is an explicit test-profile choice, not an upgrade of existing 3.6.16 clusters.

## Initial topology and verified flows

| Role | Address | Verified service / storage |
|---|---|---|
| etcd-node-01 | 172.30.81.11 | etcd, persistent /var/lib/etcd |
| etcd-node-02 | 172.30.81.12 | etcd, persistent /var/lib/etcd |
| etcd-node-03 | 172.30.81.13 | etcd, persistent /var/lib/etcd |
| pg-node-01 | 172.30.81.21 | EDB + Patroni; initial primary |
| pg-node-02 | 172.30.81.22 | EDB + Patroni; initial streaming standby |
| haproxy-node-01 | 172.30.81.31 | HAProxy + Keepalived; initial VIP owner |
| haproxy-node-02 | 172.30.81.32 | HAProxy + Keepalived; standby VIP router |
| Application VIP | 172.30.81.100 | 5000 read/write; 5001 read-only |

Both database nodes use `/usr/edb/as18/bin/edb-postgres`, data `/pg/data`, external WAL
`/pg/log/activelogs` and OS/database user `enterprisedb`. The actual `/pg` parent is a named
volume on each node. EDB's client default port is 5444; scripts explicitly use the configured
server port **5432**. Patroni uses the vendor Python environment and bundled psycopg2 2.9.13.

```mermaid
flowchart LR
  C[External acceptance client] -->|TLS: VIP 5000 / 5001| VIP[172.30.81.100]
  VIP --> H[One Keepalived owner with HAProxy]
  H -->|5000: Patroni primary health| P[Current EDB primary: 5432]
  H -->|5001: Patroni replica health| R[Current EDB standby: 5432]
  P -->|Physical WAL streaming, TLS, replication slot| R
  P -. Patroni coordination: mTLS .-> E[etcd three-member quorum]
  R -. Patroni coordination: mTLS .-> E
```

etcd carries coordination state, **not PostgreSQL application data**. HAProxy routes new
connections using Patroni health checks; it does not migrate existing sessions. Keepalived
moves the VIP according to service health and configured preemption policy.

The normal administration-server workflow completed **2026-12-01T13:40:47Z**, including
replication, TLS, quorum, routing, version inventory and per-server connection snapshots.
Cluster PostgreSQL system identifier: **7714329491492172852**. Runtime roles/timelines change
during the scenarios; the initial member names do not permanently designate primary/standby.

## Test method and result interpretation

Separate [failover](../edb-test/failover-test.ps1) and
[failback](../edb-test/failback-test.ps1) runners require explicit disruptive authorization
and validate exact project/container/network ownership. An independent client installs the
signed EDB client RPM, writes through the VIP and retains every attempted ID, payload/checksum,
acknowledgement and ambiguous outcome in host-mounted evidence outside failed nodes.

Each completed scenario restores a stable baseline, stops the writer gracefully, waits for a
standby replay barrier, and reconciles every acknowledged ID/checksum on **both** database nodes.
Ambiguous commits are inspected separately, not silently counted as acknowledged or lost.
RTO is observed application acknowledgement recovery, not just an HTTP role change. Reported
times include probe/CLI overhead. Asynchronous replication permits nonzero RPO; zero observed
loss in a specific run is not a guarantee. Role/VIP samples do not prove continuous fencing
between samples. HAProxy TCP probes have whole-query deadlines as well as connection timeouts.

### Completed failover scenarios

| Scenario | Result | Observed acknowledgement RTO | Evidence run |
|---|---|---:|---|
| PG01: primary Patroni stop, promotion, rejoin, failback | PASS | 10.169 s | edb18-failover-20261201-194543-16de76c0 |
| PG02: primary container crash, recovery, failback | PASS | 36.774 s | edb18-failover-20261201-195930-463af453 |
| PG03: standby outage, RW preserved, RO bounded failure | PASS | 4.405 s | edb18-failover-20261201-195930-463af453 |
| PG06: primary isolated from DCS, demotion/promotion, healing | PASS | 33.772 s | edb18-failover-20261201-195930-463af453 |
| ET01-02: etcd-node-02 follower outage and identity-preserving rejoin | PASS | 11.435 s | edb18-failover-20261201-195930-463af453 |
| ET01-03: etcd-node-03 follower outage and identity-preserving rejoin | PASS | 10.339 s | edb18-failover-20261201-195930-463af453 |
| ET02: current etcd leader loss and election | PASS | 10.744 s | edb18-failover-20261201-195930-463af453 |
| ET03: two-member quorum loss, PG demotion and quorum recovery | PASS | 44.629 s | edb18-failover-20261201-195930-463af453 |
| HA01: HAProxy stopped on VIP owner | PASS | 5.794 s | edb18-failover-20261201-195930-463af453 |
| HA02: Keepalived stopped on VIP owner | PASS | 4.067 s | edb18-failover-20261201-195930-463af453 |
| HA03: VIP-owner container crash | PASS | 4.927 s | edb18-failover-20261201-195930-463af453 |
| HA04: inactive router crash | PASS | 2.936 s | edb18-failover-20261201-195930-463af453 |
| HA06: both routers unavailable and restored | PASS | 58.867 s | edb18-failover-20261201-195930-463af453 |
| MIX01: etcd follower loss plus PG primary crash | PASS | 34.327 s | edb18-failover-20261201-195930-463af453 |
| MIX02: VIP owner loss plus PG primary crash | PASS | 30.978 s | edb18-failover-20261201-195930-463af453 |
| NEG01: invalid switchover candidate rejected | PASS | Not an outage RTO | edb18-failover-20261201-195930-463af453 |

The ET01-01 follower case was skipped in this pass because that member was leader; ET02
targets the actual leader instead. All completed cases restored baseline and reported zero
missing acknowledged rows on primary and standby; ambiguous commits remain separately recorded.
The independent observer completed more than 650 additional samples during the later cases,
without observing dual reachable writers or duplicate VIP ownership. An earlier observer was
interrupted by an inspect/exec race during an intentional router crash; this was corrected to
record verified stopped nodes as unavailable, not as evidence of fencing.

Other cases are **pending/NOT RUN until explicitly added
to the completed result record**, not implicit passes. The full coverage contract remains in
[the validation plan](fresh-install-ha-validation.md).

### Independent failback suite

Run `edb18-failback-20261201-210943-598f3791` completed successfully. Every case restored
baseline and reconciled with zero missing acknowledged rows on both nodes:

| Scenario | Result | Observed acknowledgement recovery |
|---|---|---:|
| PG04: former primary rejoin without resync, then controlled failback | PASS | 11.315 s |
| PG05: planned switchover and explicit return to original primary | PASS | 13.208 s |
| ET04: majority-loss recovery with original member/cluster identities | PASS | 36.941 s |
| HA05-A: supported VIP transfer and preemption recovery | PASS | 3.557 s |
| HA05-B: repeat supported VIP transfer/recovery | PASS | 3.791 s |
| NEG01: invalid candidate rejection | PASS | Not an outage RTO |

These recovery measurements include each scenario's injection/recovery sequence; they are not
all the duration of the final failback sub-operation. Detailed failback timestamps are retained
in the per-scenario JSON. HA05-B repeats the configured preferred-owner policy, not a claim that
arbitrary bidirectional priority changes were tested. An independent observer completed more
than 650 samples during this suite without observing dual reachable writers or duplicate VIPs.

### Network-safety suite

Run `edb18-network-safety-20261201-213540-7d353f0e` passed all three implemented
cases, restored baseline, and reported zero missing acknowledged rows on either node:

| Scenario | Result | Observed acknowledgement recovery |
|---|---|---:|
| PG07: ineligible standby, primary outage, intentionally no writer, recovery | PASS | 79.863 s |
| NET01: replication-only partition, continued writes, heal and replay | PASS | 1.661 s |
| NET02: etcd peer minority partition, majority availability and recovery | PASS | 1.610 s |

An independent observer collected over 450 samples without observing two reachable writers
or duplicate VIP ownership. This remains sampled evidence, not proof of durable fencing.

### Installer idempotency and incomplete persistence test

Run `edb18-idempotency-20261201-215521` **PASS**, completed at
2026-12-01T16:26:40Z: all seven RPM inventories and DNF histories unchanged; both PostgreSQL
system identifiers, full ledger IDs/payloads/checksums, data/WAL directories and PG_VERSION
inodes unchanged after the normal installer rerun.

The preceding attempt exposed a vendor Patroni 4.1.5 CLI validator defect: it interpreted
EDB's `18.7.0` as major `18.7`, whereas PG_VERSION correctly contains `18`. The compatibility
exception removes only that exact diagnostic for the pinned EDB/Patroni versions, after
independent exact RPM/binary, PG_VERSION, control-data and external-WAL checks. Other
validation failures remain fatal. No vendor file, executable output or PG_VERSION was changed.

**PERSIST01 is FAIL/incomplete, not a persistence pass.** Earlier preflights exposed null
Compose defaults and an unavailable `cmp` utility. The subsequent attempt
`2698027c200f415981649c9dfa03a6d8` stopped during the first etcd service-stop phase, before
container recreation. Private backups and original named volumes were retained. Existing
services were restarted in dependency order; at 2026-12-01T16:32:47Z replication checks
passed with zero replay lag, all three etcd endpoints were healthy, both routers' services
were active, and only the preferred router held the VIP. Actual container-recreation
persistence still requires successful execution; the test runner is not production-certified.

## Retained failed attempts and fixes

- Initial installation stopped at test SSH provisioning: PowerShell consumed a Bash positional
  separator, leaving authorized keys empty. Corrected before successful SSH deployment.
- Vendor Patroni validation initially demanded psycopg3. Actual package inspection established
  bundled psycopg2; the corrected signed install resumed without replacing compatible RPMs.
- Harness parameter/shared-state collision prevented the first fault attempt. It was fixed
  without representing that run as a passed outage test.
- Ledger backend address validation originally used `inet_server_addr()::text`, which includes
  `/32`; successful commits were conservatively recorded as ambiguous. `host(...)` corrected
  the address format. Original ambiguous evidence was retained, not rewritten.
- A later suite stopped between completed scenarios on PowerShell deadline arithmetic overflow.
  Floating-point timeout arithmetic fixed that harness bug; the completed scenario evidence
  remains valid and the remaining scenarios resumed in a separate run.

## Separate regression evidence and outstanding gates

- 16 offline EDB adapter fixtures passed on each of three images (48 checks): exact version,
  matching nine-package build, ambiguity/architecture/conflict rejection and active-service guard.
- Earlier focused wizard/media/report tests and real signed HAProxy/Keepalived repository
  installation/idempotency checks remain separately scoped; they are not EDB HA evidence.
- Normal installer resume now refuses implicit container recreation. Actual recreation requires
  the separately gated [persistence test](../edb-test/persistence-test.ps1), including private
  controller/SSH backup, retained-volume checks and full ledger comparison.
- The [network-safety runner](../edb-test/network-safety-test.ps1) passed candidate-ineligibility,
  replication-only partition and etcd-peer partition cases as recorded above.
  VRRP partition/duplicate-VIP behavior remains outside completed coverage.
- Actual RHEL/SELinux/firewalls, independent host/storage failure domains, fencing, production
  repository availability, a second fresh image topology and explicit production approval remain
  unverified. No finite Docker suite establishes correctness for every production failure.

Raw logs, protected configuration, signature manifests and per-scenario JSON/CSV are retained
locally in Git-ignored generated/results directories. This document is a sanitized handover,
not a publication of credentials, proprietary packages or unrestricted runtime logs.