# Wizard, media intake and version inventory: validation evidence

Date: 2026-12-01. Scope: the incremental configuration questions, repository-only policy,
software-bundle intake, existing-replication preservation, fixed path defaults, real repository
installation of HAProxy/Keepalived, and initial/final topology reporting.
**This is not completion evidence for the full EDB Advanced Server 18.7 implementation story.**

## Images actually inspected and tested

| Existing image | Image ID prefix | Actual OS | Architecture | RPM/DNF/YUM |
|---|---|---|---|---|
| `pgha-node:rocky9` | `a5aafd8cfbee` | Rocky Linux 9.9 | x86_64 | Available |
| `pghasim-node:rocky9` | `4a8ded87c135` | Rocky Linux 9.9 | x86_64 | Available |
| `pghasim-admin:rocky9` | `af145b6da7d4` | Rocky Linux 9.9 | x86_64 | Available |

The first two are the existing node test images; the administration image was additionally tested.
All three are EL9 simulations, **not actual RHEL**. The strict production platform predicate
rejected each image's Rocky identity. Fixture tests covered RHEL 9.6 and incorrect architecture.
These do not constitute vendor EDB package-compatibility certification.

## Executed focused regression coverage

The original coverage included the following 23 checks per image:

1. Actual Rocky 9 simulation policy succeeds.
2. Actual Rocky identity is rejected by the strict RHEL policy.
3. RHEL 9 minor-version fixture succeeds.
4. Wrong-architecture fixture is rejected.
5. New configuration defaults to No for existing PostgreSQL/replication/media and Yes for YUM-only.
6. Repository-only policy reaches every PostgreSQL/etcd role configuration.
7. Contradictory media answers fail without replacing an existing configuration.
8. Installed-on-both skips PostgreSQL source validation and clears stale media.
9. Existing replication implies installed-on-both and skips PostgreSQL media.
10. Existing replication does not generate replacement credentials.
11. Repeated configuration preserves explicit repository-only policy.
12. Missing binaries with installed=yes fail before download.
13. Local bundle components map to their expected source variables.
14. Explicit per-component source overrides are preserved.
15. Symlinked local bundle content is rejected.
16. Root-directory bundle selection is rejected.
17. Exact installed RPM skips the DNF transaction (unit fixture).
18. Conflicting installed RPM version is rejected (unit fixture).
19. Missing repository package fails without fallback (unit fixture).
20. Pinned DNF transaction enables GPG checking (unit fixture).
21. Inventory rejects unknown roles.
22. Missing required binaries are reported as failures, not configured versions.
23. Read-only discovery reports genuinely absent software in clean images.

The latest run adds five checks: EDB18 binary/data/WAL defaults without supplied paths;
preservation of saved custom paths; package file-capability resolution; fail-closed RPM database
errors; and initial/final report credential exclusion, failure/validation status and observed-role
rendering. **28 checks passed on each of three images (84 total).** Repository unit fixtures
remain explicitly distinct from actual installations.

Additionally executed:

- Bash syntax validation of all current production script files.
- Actual SCP transfer from a uniquely named disposable node-image container to an admin-image
  container over a new internal Docker network, using a generated test-only key and trusted host
  public key. Private staging mode verified. Transfer payload was explicitly a **transfer-only
  fixture, not an installable RPM**.
- Removing the test host trust caused the transfer to fail closed. No insecure SSH fallback.
- A symlink in the remote source bundle was rejected before SCP could dereference it.
- The disposable containers/network were removed. Existing simulation containers were not restarted.
- Read-only version inventory on all seven existing simulation servers.
- Read-only SQL topology validation on both existing PostgreSQL nodes: matching system identifier
  `7713118935345771240`, one primary, one streaming standby, correct existing data/WAL paths,
  running version number `170012`, receiver not paused.
- Actual signed-repository installation of HAProxy, socat, Keepalived and their dependencies in
  disposable containers from **both node images**; no services started. A second installer call
  skipped all repository transactions and left the installed RPM set unchanged. The real rendered
  HAProxy configuration passed `haproxy -c`, and executable discovery used the installed RPM manifest.
- Read-only connection snapshots on all seven existing servers and SQL probes through both VIP
  ports. Both HAProxy instances routed writes to pg-node-02 and reads to pg-node-01; only
  haproxy-node-01 owned the VIP. All three etcd TLS client health endpoints reported healthy.
- Actual report rendering from these observations. PostgreSQL reported asynchronous streaming,
  matching system identifiers and a sampled sent-to-replay byte gap of zero. This single sample
  does not establish zero future lag, durability or failover recovery guarantees.

The first extended test run failed because its existing-replication fixture omitted existing
credentials. The fixture was corrected to reuse generated test credentials, then the **entire
focused suite** was rerun on all three images. No production credential validation was weakened.

## Observed installed versions — existing Docker simulation only

| Nodes | Component | Observed version | Packaging/service |
|---|---|---|---|
| pg-node-01, pg-node-02 | PostgreSQL | 17.12 | Extracted binaries; Patroni service active |
| pg-node-01, pg-node-02 | Patroni | 4.1.5 | Non-RPM; active |
| etcd-node-01, etcd-node-02, etcd-node-03 | etcd | 3.6.16 | Non-RPM; active |
| haproxy-node-01, haproxy-node-02 | HAProxy | 2.8.14-c23fe91 | RPM `2.8.14-3.el9_8.2.x86_64`; active |
| haproxy-node-01, haproxy-node-02 | Keepalived | 2.2.8 | RPM `2.2.8-6.el9.x86_64`; active |

Observed current roles were **pg-node-02 primary**, **pg-node-01 standby**. The inspector follows
runtime roles rather than assuming the node with “01” in its name is still primary.
These components were already installed on the running cluster; this task did not install or
upgrade them there. The repository installations above affected only disposable test containers.

## Evidence retention and reproduction

Runner: [test-media-inventory.ps1](../simulation/test-media-inventory.ps1), with optional
`-InspectRunning`, `-TestBundleSsh` and `-TestRepositories`. It retains a transcript plus native
stdout/stderr logs for each image's checks and repository installation, inventory, topology
snapshots, VIP SQL evidence and Markdown reports under the local simulation results directory.

Latest full integration run: `media-inventory-20261201-171142`, ending **11:43:03 UTC**, used
`-TestRepositories -InspectRunning`. All 84 focused checks, both real package-install tests and
the read-only topology/report integration passed. SSH bundle tests passed in the earlier
`media-inventory-20261201-170056` run; they were not repeated in this latest run. Directory names
use controller local time. No failover/failback, deliberate network interruption, service restart,
production deployment or production-server contact was performed by these checks.

After correcting report links for absent artifacts, the focused-only rerun
`media-inventory-20261201-171554` ended at **11:46:15 UTC**, again passing all 84 checks.
The full-integration report was re-rendered from its retained snapshots; rendering did not
refresh the observations or contact the running cluster. Use each snapshot's own timestamp.

The scripts and this evidence summary belong in the repository; environment-specific generated
results remain ignored and are **not available from GitHub**. See the
[report guide](deployment-report.md) for a sanitized, portable example.

Bash syntax checks passed. ShellCheck at error severity passed for tracked and new non-ignored
repository shell scripts; warning-level findings remain. A broader local scan also found SC2145
in an unrelated Git-ignored platform-policy test fixture, which was not modified. Git diff
whitespace validation passed. Editor diagnostics reported no errors in the new report code,
runner or reporting documentation.

Fixtures: [media-inventory-test.sh](../simulation/media-inventory-test.sh).
Wizard reference: [README.md](../../README.md).

## Uncompleted acceptance criteria and blockers

| Requirement | Status / reason |
|---|---|
| EDB `edb-as18-server-18.7.0-1.el9.x86_64.rpm` | Not supplied; disposable-node repository query returned no matching package |
| etcd 3.6.16 and Patroni 4.1.5 RPM downloads | No matching packages in configured Rocky BaseOS/AppStream/Extras; approved additional repositories or media needed |
| EDB package signature/dependency/installation validation | Blocked by absent exact RPM, trusted signing key/source and repository access |
| Full TC01–TC30 suite against EDB 18.7 in both images | **Not executed / not passed**; focused guards and existing PostgreSQL 17 observations are not substitutes |
| Actual RHEL 9 vendor compatibility | Not demonstrated by Rocky containers |
| EDB naming, executable paths and exact version integration | Fixed defaults are now major 18 and the EDB binary path, but installation adapters still contain PGDG assumptions; exact vendor integration is not complete |
| More than one standby / arbitrary existing topology adoption | Not implemented by the seven-role orchestrator |
| Actual-server predeployment, plan approval, deployment | Not performed; no production server access or modification |

Production deployment must remain withheld until these requirements are resolved. Existing
configuration hints do not authorize downloads, reinitialization, topology replacement, password
rotation or destructive remediation on servers that fail inspection.