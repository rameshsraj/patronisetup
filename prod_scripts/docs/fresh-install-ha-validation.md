# Fresh repository installation and disruptive HA validation

## Status: installation, implemented HA suites and idempotency passed; recreation incomplete

### Updated edition scope (2026-12-01)

| Setting | Docker test target | Production target |
|---|---|---|
| Edition and exact release | EDB Advanced Server 18.7.0 | EDB Advanced Server 18.7.0 |
| Package source | Verified vendor RPM file mirror + signed Rocky OS repositories | Approved signed EDB/OS repositories |
| Binary directory | /usr/edb/as18/bin | /usr/edb/as18/bin |
| Data directory | /pg/data | /pg/data |
| WAL directory | /pg/log/activelogs | /pg/log/activelogs |
| OS | Fresh Rocky Linux 9.9 image, simulation only | RHEL 9.x x86_64 |

The earlier community-only Docker decision was superseded by explicit user approval of EDB
testing after authenticated vendor access became available. `PG_EDITION=edb`,
`PG_EXACT_VERSION=18.7.0` and `PATRONI_RPM_PACKAGE=edb-patroni` select the tested adapter.
All nine server components must resolve to one matching version/release/architecture/epoch;
conflicting installed packages are rejected rather than upgraded or replaced.

The test uses **etcd 3.7.4**, the signed available PGDG extras RPM, rather than the old cluster's
3.6.16. Existing clusters and default production pins remain unchanged. See
[authenticated media and actual versions](edb-media-inspection.md). A local file mirror is
not represented as a live authenticated vendor-repository connection on the nodes.

Requested on 2026-12-01: finish development, rebuild a clean Docker environment, install all
components from repositories (including PostgreSQL binaries), establish replication, then validate
separate failover/failback workflows for PostgreSQL, etcd and HAProxy/Keepalived. The user explicitly
authorized these disruptive tests in the test environment. This is not authorization for production
failure injection or removal of unrelated Docker resources.

### Completed installation and first failure scenario

- New isolated Compose project `pgha-edb18`, subnet `172.30.81.0/24`, VIP `172.30.81.100`.
  No resources from existing `pgha`, `pghasim`, hawarden or lucida projects were removed.
- OS-only image built without cache; all seven nodes checked empty before installation.
  Actual database/WAL storage is mounted at `/pg`; all three etcd data directories are mounted.
- Normal wizard/controller deployment completed **2026-12-01T13:40:47Z**. The first attempt
  stopped at test SSH setup, then at an incorrect vendor-driver import assertion; fixes and
  resumed-run evidence are retained. The successful run is not claimed to be first-pass.
- Actual EDB primary, streaming standby, three-member etcd quorum, HAProxy/Keepalived,
  PostgreSQL/etcd TLS, VIP routes and initial/final topology/version reports passed.
- A separate single-scenario **PG01** run completed successfully, including primary-service
  loss, peer promotion, non-destructive rejoin, controlled failback and acknowledgement-ledger
  reconciliation. Evidence identifier: `edb18-failover-20261201-194052-b2aea412`.
- The implemented failover, independent failback and three network-safety cases passed;
  the normal installer rerun also passed preservation checks. The recreation attempt failed
  before container recreation; services were restored. VRRP isolation remains NOT RUN.
  See the [complete verified result record and limitations](edb18-results.md).

### Reproducible test entrypoints

The [test profile](../edb-test/answers.env.example), [isolated topology](../edb-test/compose.yml),
[fresh deployment driver](../edb-test/deploy-test.ps1),
[failover runner](../edb-test/failover-test.ps1) and
[independent failback runner](../edb-test/failback-test.ps1) are separate from normal installation.
The deployment driver requires `-Deploy`; `-Resume` preserves installed state after a failure.
Both failure runners require `-AuthorizeDisruptive`; optional `-Scenario` selects a matrix ID.
They refuse wrong project/container/network identities, run sequentially, retain recovery plans,
restore only their own injected faults, and never invoke destructive resync or volume deletion.

The external client installs the signed EDB client RPM through DNF. It writes through the VIP,
records attempts/acknowledgements/ambiguous outcomes on the Windows host, then compares every
acknowledged ID and payload checksum on both recovered database nodes after a replay barrier.
Each SQL probe has connect/statement/whole-process deadlines. Sampling cannot establish durable
fencing between observations, and asynchronous replication does not guarantee zero RPO.

### Repository prerequisite checks actually executed

**Historical check before approval of the community test profile:** on 2026-12-01, fresh
disposable containers were started from both existing node images. The
checks queried OS identity, architecture, enabled repository IDs and `dnf list --available` for
each required package. They installed no components and enabled no repositories. Containers
were removed after the checks; existing clusters and images were preserved.

| Requirement | pgha-node:rocky9 | pghasim-node:rocky9 |
|---|---|---|
| Actual OS | Rocky Linux 9.9 x86_64 | Rocky Linux 9.9 x86_64 |
| Configured repositories | BaseOS, AppStream, Extras | BaseOS, AppStream, Extras |
| Exact EDB AS18 server 18.7.0-1.el9.x86_64 | No matching package | No matching package |
| Patroni 4.1.5 RPM | No matching package | No matching package |
| etcd 3.6.16 RPM | No matching package | No matching package |
| HAProxy | 2.8.14-3.el9_8.2 available | 2.8.14-3.el9_8.2 available |
| Keepalived | 2.2.8-6.el9 available | 2.2.8-6.el9 available |
| Overall prerequisite result | BLOCKED | BLOCKED |

Local evidence run identifier: `fresh-repository-preflight-20261201-175922`. Probe output is
retained under the ignored simulation results directory. This is a package-discovery check,
not evidence of successful download, signature validation, installation or service operation.
It also does not establish that the missing packages are unavailable in every possible repository.

### Remaining acceptance gates

Finish and publish the exact disruptive result matrix, rerun deployment with data/identity
comparison, and separately validate container recreation and the remaining network cases.
Only one fresh OS image/topology is currently used; do not claim both old node-image variants
were rebuilt or that their complete failure suites passed. Existing databases remain preserved.
Actual RHEL, production repository policy, SELinux/firewalls, independent failure domains and
server-specific deployment approval remain separate gates. There is no production approval.

## Clean-install execution contract

This is the required sequence, not a record of steps already completed:

1. Verify repository metadata, exact versions, dependency closure and trusted signatures in a
   disposable environment **before cleanup**. Preserve this evidence and the package manifest.
   No unsigned installs, version substitutions, invented EDB packages or automatic upstream fallback.
2. Inventory Docker resources by exact Compose project labels and verified image consumers.
   Cleanup must be allowlisted to this project's approved test resources. Never use global
   system/image/volume pruning: unrelated running applications and retained databases exist here.
3. After the development/verification gates and explicit test-data disposal decision, remove
   approved project containers and images; remove test data only within the approved scope.
   Build both node-image variants afresh without cached layers. Preserve unrelated/shared images.
4. Prove the fresh servers contain no PostgreSQL/Patroni/etcd/HAProxy/Keepalived installation or
   initialized cluster. Base OS/systemd/SSH prerequisites are distinct from cluster software.
5. Run the normal administration-server wizard with installed-on-both=No, replication=No,
   binaries-available=No, repository-only=Yes and every component media source empty. Never stage
   an extracted PostgreSQL tree, prebuilt wheels or an etcd archive for this RPM-only case.
6. Use EDB binaries /usr/edb/as18/bin, data /pg/data and WAL
  /pg/log/activelogs, without directory prompts. Mount the actual data/WAL/etcd locations on
   test-owned persistent volumes; a volume mounted elsewhere does not prove persistence.
7. Let the administration server orchestrate signed repository installation on the correct nodes.
   Bring up etcd quorum, PostgreSQL/Patroni primary and streaming standby, then HAProxy and
   Keepalived. Record actual RPM versions, origins, binaries and runtime roles.
8. Validate connections, TLS policy, role placement, system identifiers, WAL paths, replication
   slots, write/read VIP endpoints and the initial/final reports. Re-run deployment and prove data,
   system identifiers and compatible installed versions are preserved.
9. Run the separately gated disruptive suite below against each fresh image variant. Restore a
   healthy baseline between scenarios. A pre-existing cluster run is supplementary, not a substitute.
10. Publish a sanitized result matrix with PASS/FAIL/BLOCKED/NOT RUN for every scenario, actual
    timestamps and durations, package provenance, restoration outcome and unresolved limitations.

The legacy full simulation prepares copied PostgreSQL binaries, Patroni wheels and an etcd
archive. It must not be used unchanged to claim this repository-only scenario passed.

## Separate operational scripts and test runners

Keep operational actions distinct from fault injection and from normal installation:

- **PostgreSQL planned failover/switchover:** precheck quorum, candidate readiness, replication
  state and explicit cluster/member confirmation; invoke supported Patroni operations, never an
  independent promotion while an unfenced primary may still write.
- **PostgreSQL failback:** verify the former primary has rejoined as a healthy standby, caught up,
  and belongs to the same system identifier, then perform a controlled switchover. Returning a
  crashed node is not itself failback. Resync/data replacement must require separate explicit consent.
- **etcd recovery:** recover the stopped member and verify quorum/member identity; etcd elects its
  own leader. Do not equate “failback” with forcing the old leader or recreating a cluster.
- **HAProxy/Keepalived recovery:** verify service recovery, backend health and exactly one VIP owner;
  return VIP ownership only according to the configured preemption policy or an approved action.
- **Disruptive Docker test runners:** separate from operational scripts, explicit test authorization,
  exact project/container ownership checks, no production SSH targets, evidence collection and
  recovery handling. They must never be invoked implicitly by normal installation.

Existing [controlled switchover](../server-scripts/operations/controlled-switchover.sh) and
[former-primary recovery](../server-scripts/operations/recover-old-primary.sh) are starting points
for the separate EDB acceptance runners; single-scenario success is not full certification. Legacy failure tests also require review
for coverage, cleanup, deadlines and compatibility with the new fresh-install harness.

## Required scenario matrix — coverage contract (results recorded separately)

| ID | Injection / operation | Required assertions and recovery |
|---|---|---|
| PG01 | Stop current primary Patroni/service | One eligible standby becomes primary; bounded write-endpoint recovery; no simultaneous writers |
| PG02 | Crash current primary container | Same role/routing assertions under abrupt loss; record acknowledged-write loss and RTO, not just role change |
| PG03 | Stop standby | Primary write endpoint remains usable; read endpoint with only one standby fails within its deadline rather than routing to an invented replica |
| PG04 | Recover former primary after promotion | Rejoins as standby on current timeline, same system identifier, streaming receiver and active sender/slot; no automatic destructive reinitialization |
| PG05 | Planned switchover and explicit failback | Test both directions; caught-up target, one primary, VIP routing follows role, acknowledged ledger reconciles |
| PG06 | Primary isolation from DCS/peer | Old primary becomes non-writable according to actual Patroni safety policy; at most one writable member; heal and verify rewind/rejoin |
| PG07 | Lagged/paused/ineligible standby | Do not promote an ineligible member to satisfy an availability assertion; rejection and safe outage are valid expected results |
| ET01 | Stop one follower etcd member, each in turn | Remaining quorum serves requests; PostgreSQL leadership and writes remain valid; member rejoins with unchanged identity |
| ET02 | Stop current etcd leader | Remaining members elect one leader; quorum and client access recover; no unnecessary PostgreSQL promotion |
| ET03 | Lose two of three etcd members | Quorum unavailable; verify configured Patroni demotion/failsafe behavior and bounded errors; never expect ordinary quorum writes to succeed |
| ET04 | Restore etcd quorum after majority loss | Existing cluster identity retained; Patroni state converges; exactly one writable PostgreSQL member; no force-new-cluster reset |
| HA01 | Stop HAProxy on VIP owner | Keepalived tracking reacts; VIP/routes recover on eligible peer; existing connections may fail, new bounded connections must recover |
| HA02 | Stop Keepalived on VIP owner | Exactly one remaining owner; both application endpoints recover; restore service under configured preemption policy |
| HA03 | Stop entire VIP-owner container | Remaining HA node owns VIP and routes correctly; restore and verify no duplicate owner |
| HA04 | Fail inactive HA node | Current VIP and writes remain available; recover peer and verify its backend state |
| HA05 | Deliberate VIP return/failback | Apply only supported policy/action; one owner throughout convergence; test both directions without claiming sessions migrate |
| HA06 | Both HA nodes unavailable | Endpoints fail within bounds; no claim of HA with no surviving router; recovery restores both routes |
| NET01 | Controlled replication partition | Measure write/replication effects and configured RPO; heal and establish streaming without hiding data divergence |
| NET02 | Controlled etcd partition | Majority/minority behavior, no dual writable primary, all members converge after healing |
| NET03 | VRRP communication isolation | Observe duplicate-VIP risk; do not promise split-brain prevention from two-node VRRP alone; recover and document required network safeguards |
| MIX01 | One etcd member lost during PostgreSQL failure | Surviving quorum permits correct database transition; reconcile data and restore both components |
| MIX02 | VIP-owner loss during PostgreSQL transition | Bounded application recovery after both routing and role converge; no false success from direct-node SQL only |
| NEG01 | Unsafe operational request | Wrong cluster/target, absent quorum, unhealthy candidate or missing confirmation rejected without destructive changes |
| ID01 | Re-run deployment after full recovery | Preserve system ID, data/WAL contents, replication and installed compatible packages |
| PERSIST01 | Recreate test-owned containers with retained volumes | Prove actual PG data/WAL and etcd persistence, not merely a process restart or an unused volume |

### Evidence and assertions required for every scenario

- Baseline: exactly one writable PostgreSQL primary, eligible streaming standby, healthy etcd
  quorum, one VIP owner and usable write/read routes. Capture actual role names, not assumed names.
- Record failure-injection time, detection/promotion time, first successful application connection
  and first acknowledged transaction after recovery. Use wall-clock deadlines for the entire
  wait, plus bounded individual network/SQL commands. No unbounded polling or blocked test clients.
- A test-owned ledger writer runs through the VIP and retains acknowledgements outside the failed
  container. Reconcile acknowledged IDs/payload checksums, duplicates and ambiguous commit results
  against the recovered primary and standby. Row counts alone are insufficient.
- Asynchronous replication does **not** guarantee zero acknowledged-write loss during a crash.
  Record observed RPO separately. A zero-loss claim requires a supported synchronous policy and
  appropriate tests; do not discard lost acknowledgements to make a run pass.
- Inspect SQL roles on every reachable PG node during transitions and correlate fencing/demotion
  logs for isolated nodes. A successful VIP query alone cannot establish absence of split brain.
- Retain relevant Patroni/PostgreSQL/etcd/Keepalived/HAProxy logs and runtime routing snapshots,
  while excluding credentials and connection strings. Record whether restart policies masked an
  injection; a process that immediately restarts is not a sustained-node-outage test.
- Recover only resources changed by the test. Cleanup traps attempt restoration, but cannot make
  SIGKILL/host-power-loss recovery automatic; retain a manual recovery record. A failed cleanup
  fails the scenario and stops subsequent injections. Never use destructive resync as silent cleanup.
- Observe multiple health cycles after recovery, catch-up and log convergence before proceeding.
  A one-time successful probe is not proof that a crash loop or intermittent routing issue is fixed.

## Scope limits

Docker containers on one engine share a host and do not simulate independent physical failure
domains, real switch behavior, power fencing, disks, SELinux policy or all production firewalls.
Record these limits along with untested TLS/synchronous-mode combinations. No finite suite proves
“all perspectives”; the matrix defines the concrete required coverage and leaves exclusions visible.

The [configuration/final-report guide](deployment-report.md) remains the handover format.
The [earlier validation evidence](media-inventory-validation.md) remains valid only for its
explicitly recorded focused, package-install and read-only checks, not for this pending suite.