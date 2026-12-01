# patronisetup

Installs a PostgreSQL high-availability cluster (PostgreSQL + Patroni + etcd + HAProxy + Keepalived)
using an administration machine and seven server roles. The administration machine can be one
of the servers. The signed-repository installer now supports **EDB Advanced Server 18.7.0**.
A fresh seven-node Rocky Linux 9.9 Docker deployment has passed installation, streaming
replication, TLS and VIP routing checks. **This is not production RHEL certification.**

## Release status and deployment restriction

- **Edition scope (updated 2026-12-01):** after authenticated vendor dependencies became
  available, the user approved **EDB Advanced Server 18.7.0 for Docker testing too**. The earlier
  community-only test decision is superseded. Both profiles use `/usr/edb/as18/bin`, `/pg/data`
  and `/pg/log/activelogs`. EDB's actual server executable is `edb-postgres`; no fake `postgres`
  symlink is installed. Patroni receives the explicit binary-name mapping.
- The requested production target is **RHEL 9.x, x86_64**. Existing scripts still contain legacy
  RHEL-family 8/9/10 support. The strict RHEL policy library is independently tested but is not
  wired into every legacy entry point. Do not equate legacy acceptance with production approval.
- Both existing node images, `pgha-node:rocky9` and `pghasim-node:rocky9`, contain **Rocky Linux
  9.9 x86_64**, not actual RHEL. Rocky tests are EL9 simulations, not RHEL certification.
- All nine matching EDB server RPMs, vendor Patroni 4.1.5 and its Python runtime were downloaded
  and signature-verified. Tests use a credential-free **local RPM repository mirror**, not an
  authenticated vendor URL on the nodes. OS dependencies, HAProxy and Keepalived come from Rocky
  repositories. Vendor URLs/tokens and proprietary media are not published to GitHub.
- The fresh test explicitly uses the available signed **PGDG etcd 3.7.4** RPM, not 3.6.16.
  Existing clusters/default production configuration were not upgraded. See
  [media/provenance evidence](prod_scripts/docs/edb-media-inspection.md) and
  [fresh-test status](prod_scripts/docs/fresh-install-ha-validation.md).
- The complete failure matrix, additional standbys, actual RHEL validation and production
  acceptance remain incomplete. **Do not deploy EDB to actual servers
  until the complete Docker acceptance suite passes, a server-specific plan is reviewed, and
  explicit deployment approval is obtained.** The current command-line workflow does not
  enforce a cryptographic test-evidence gate.
- A running standalone PostgreSQL replication pair is **not automatically migrated to Patroni**.
  Existing replication preservation currently requires an already running Patroni-managed pair.

| Server | Installed |
|---|---|
| etcd-node-01, 02, 03 | etcd |
| pg-node-01 | PostgreSQL + Patroni (initial primary; runtime role may differ) |
| pg-node-02 | PostgreSQL + Patroni (initial replica; runtime role may differ) |
| haproxy-node-01, 02 | HAProxy + Keepalived (hold the virtual IP) |

## Workflow and entry points

Use [prod_scripts/configure.sh](prod_scripts/configure.sh) for the wizard and
[prod_scripts/deploy.sh](prod_scripts/deploy.sh) for orchestration. The independent scripts under
[postgres-ha/README.md](postgres-ha/README.md) are the older workflow; they do not automatically
inherit all new wizard options.

The normal command order is shown below for reference, **not authorization to deploy the
unfinished EDB workflow**. The production scripts run on Linux, not directly in PowerShell.

```bash
# 1. get the scripts
git clone https://github.com/rameshsraj/patronisetup.git /root/patronisetup
cd /root/patronisetup/prod_scripts

# 2. enter your settings (asks questions, writes pgha.conf)
bash configure.sh

# 3. check SSH and all servers (see side-effect warning below)
bash deploy.sh --validate-only

# 4. install and configure everything
bash deploy.sh
```

When it finishes, applications connect to the virtual IP:
**port 5000** = read/write, **port 5001** = read-only.

**Important:** the legacy `--validate-only` path can install an SSH authorized key and missing
`tar`/`curl` tools. It is not a strictly read-only production audit. No such command should be
run against real servers during the mandatory Docker-test phase.

## Every wizard question, in order

Press **Enter** to keep the displayed value. On a new configuration, the defaults below apply.
On reruns, saved values are shown instead. Boolean answers are `yes` or `no`.
Configuration and answer files are trusted shell input: never load an untrusted file.

### 1. Existing PostgreSQL and software availability

| Question | Configuration key | New default / behavior |
|---|---|---|
| Is PostgreSQL already installed on **both** primary and standby machines? | `PG_INSTALLED_BOTH` | **no** |
| Is streaming replication already configured between them? | `PG_REPLICATION_CONFIGURED` | **no**; yes implies PostgreSQL is installed on both |
| Are software binaries available on the home/administration machine or another server? | `BINARIES_AVAILABLE` | **no** |
| On which server is the shared bundle? | `BINARY_SOURCE_HOST` | Empty = this administration machine; asked only when binaries are available |
| What is the shared bundle directory? | `BINARY_SOURCE_DIR` | Empty = use per-component source paths; asked only when binaries are available |
| Use only approved YUM/DNF repositories for missing software? | `YUM_ONLY` | **yes**; no explicitly selects legacy upstream downloads |

**Conditional questions and safety:**

- If PostgreSQL is installed on both machines, the PostgreSQL download/binary **source** question
  is skipped and `PG_SOURCE` is cleared, including a stale value from a previous configuration.
  The existing major version, executable directory, data directory and WAL directory are still
  required. These paths locate existing software; they are not download locations.
- A replication answer of yes also skips the PostgreSQL source question. Actual SQL queries
  must show one primary, one streaming standby, matching system identifiers, correct data/WAL
  paths, the configured peer connection and unpaused replay. Roles may have swapped after failover.
- When existing replication passes those checks, deployment skips PostgreSQL/Patroni software,
  configuration, credential distribution, bootstrap and clone on **both** database nodes.
  It does not repair or adopt an unhealthy or standalone pair automatically.
- If `PG_INSTALLED_BOTH=yes` but a configured binary is absent or incompatible, deployment
  fails. It does not silently download PostgreSQL. Answer no for a mixed installed/missing pair;
  normal per-server inspection still preserves existing binaries and data.
- If binaries are unavailable, individual software-source questions are skipped. Missing software
  uses YUM/DNF by default. Existing explicit media paths require a consistent yes answer; they
  are not silently discarded (except the deliberate PostgreSQL reuse rule above).
- An old configuration with explicit local source paths infers availability=yes. A configuration
  without `YUM_ONLY` defaults to approved YUM/DNF repositories; old configurations receive a
  warning about this default. Explicit `YUM_ONLY=no` is required for legacy upstream downloads.

### 2. Server addresses and virtual IP

| Question | Key | Default |
|---|---|---|
| Cluster name / Patroni scope | `CLUSTER_NAME` | `pgha-cluster` |
| First, second and third etcd IP | `ETCD_NODE_01_IP`, `ETCD_NODE_02_IP`, `ETCD_NODE_03_IP` | Required, distinct IPv4 addresses |
| Primary member name | `PG_PRIMARY_HOSTNAME` | `pg-node-01` |
| Primary server IP | `PG_PRIMARY_IP` | Required |
| Standby member name | `PG_SECONDARY_HOSTNAME` | `pg-node-02` |
| Standby server IP | `PG_SECONDARY_IP` | Required |
| First and second HAProxy IP | `HAPROXY_NODE_01_IP`, `HAPROXY_NODE_02_IP` | Required |
| Application virtual IP | `VIP` | Required, unused address on the HAProxy subnet |
| VIP prefix length | `VIP_PREFIX` | `24` |
| VIP network interface | `VIP_INTERFACE` | `eth0`; must actually exist on both HAProxy nodes |

The seven-role orchestrator currently supports **one** standby. Do not add comma-separated IPs
to the single standby field expecting multiple-standby provisioning.

### 3. SSH access

| Question | Key | Default |
|---|---|---|
| SSH username | `SSH_USER` | `root`; otherwise passwordless sudo is required for deployment |
| SSH password | `SSH_PASSWORD` | Empty; hidden input with confirmation |
| SSH port | `SSH_PORT` | `22` |
| Private-key path | `SSH_IDENTITY` | Current user's home SSH directory, `id_ed25519` |
| Remove password after key login works? | `SSH_CLEAR_PASSWORD` | `yes` |

Remote bundle intake uses the same SSH user, port and identity, but requires **already working
key/agent authentication and a trusted known-host entry**. It does not install keys, disable host
verification, use the SSH password, or modify the source server. A failure stops configuration.
Any incomplete copy is retained in a uniquely named controller intake directory for diagnosis.

### 4. Component versions and sources

| Question | Key | Default / accepted source |
|---|---|---|
| PostgreSQL major version | `PG_VERSION` | `18` for the supplied EDB path; existing saved versions are preserved. This alone is not an EDB 18.7 package/version validation |
| PostgreSQL software source | `PG_SOURCE` | Empty for EDB signed repository installation; legacy community supports PGDG RPMs/binaries/source; skipped for existing PostgreSQL |
| Patroni version | `PATRONI_VERSION` | `4.1.5` |
| Patroni software source | `PATRONI_SOURCE` | Empty for EDB vendor RPMs; wheels are supported only by explicit legacy community profiles |
| etcd version | `ETCD_VERSION` | `3.6.16` |
| etcd software source | `ETCD_SOURCE` | Empty; matching Linux release archive with adjacent checksum manifest |
| HAProxy software source | `HAPROXY_SOURCE` | Empty; HAProxy RPM or RPM directory, including dependencies for offline use |
| Keepalived software source | `KEEPALIVED_SOURCE` | Empty; Keepalived RPM or RPM directory |

An entered source must exist and pass component-specific checks. Enter `-` to clear a source
when its question is displayed. Controller validation is not a replacement for target RPM
signature, dependency and runtime validation. The legacy source-screening tests include
synthetic file fixtures; they are not proof that those files are installable packages.

Advanced EDB settings are `PG_EDITION=edb`, `PG_EXACT_VERSION=18.7.0`,
`PATRONI_RPM_PACKAGE=edb-patroni` and the tested `PG_OS_USER=enterprisedb`.
Edition/vendor package defaults are derived from the EDB binary path; saved explicit settings
are preserved. The [example configuration](prod_scripts/pgha.conf.example) declares them explicitly.
EDB local media and wheel sources are rejected: prepare an approved signed RPM repository instead.

**Shared bundle layout:** provide a directory containing `postgresql/`, `patroni/`, `etcd/`,
`haproxy/`, and `keepalived/`. Use the source types above inside each component directory.
The etcd directory contains one matching release archive and its checksum manifest. Multiple
etcd archives require an explicit `ETCD_SOURCE` selection. Omitted components use the selected
download policy. Explicit per-component paths override bundle-derived paths. Bundles must not
contain symlinks and must remain unchanged during intake. Remote content is checked for symlinks
before SCP transfer. Files are copied to a new controller staging
directory, validated, then distributed only to the roles that need them.

**YUM/DNF-only behavior:** on RHEL 9, YUM is the DNF frontend. The scripts use `dnf` to install
from administrator-approved, already configured repositories, enforcing RPM signature checking.
They analyze each component independently: preserve compatible installations, use supplied
media for that component, and resolve omitted components from approved repositories. Missing
package names/file capabilities are looked up using DNF/YUM `list`/`provides`; failed metadata
lookup triggers one refresh and a clear failure if still unresolved. The package manager resolves
dependencies, downloads and installs the signed RPM transaction, and verifies the requested
packages are actually installed. The existing role scripts then configure their services.
They request the selected etcd and Patroni versions, refuse implicit upgrades/downgrades, and
stop clearly if those RPMs or dependencies are absent. They do not automatically enable EPEL,
add an EDB subscription, or fall back to GitHub/PyPI. The current repository adapters expect
the `etcd` RPM to own its three executables and the selected `patroni` or `edb-patroni` RPM
to own both entry points. Vendor Patroni uses its own bundled interpreter and psycopg2.
Executable locations are discovered from each installed RPM's file manifest, rather than assuming
the system binary directory. Ambiguous/missing executable locations are blocked. Repositories
with different split-package layouts require a reviewed adapter.

For community profiles with explicit `YUM_ONLY=no`, the older paths remain available: PostgreSQL via PGDG, Patroni
via PyPI and etcd via GitHub. HAProxy/Keepalived and system dependencies still use DNF.
Supplying binaries is not a guarantee of fully offline installation: missing system libraries,
Python packages and other dependencies must also be available locally or in approved repos.

### 5. Storage and executable paths

| Question | Key | Current wizard default |
|---|---|---|
| PostgreSQL executable directory | `PG_BIN_DIR` | `/usr/edb/as18/bin` — applied without prompting |
| PostgreSQL data directory | `PG_DATA_DIR` | `/pg/data` — applied without prompting |
| PostgreSQL WAL directory | `PG_WAL_DIR` | `/pg/log/activelogs` — applied without prompting |
| etcd data directory | `ETCD_DATA_DIR` | `/var/lib/etcd` |

The three PostgreSQL directory questions are **not asked**. Saved paths and explicit overrides
in a protected answer/configuration file or `KEY=VALUE` take precedence. Existing directories
are never moved to match a new default. These are PostgreSQL binary/data/WAL locations;
`PG_WAL_DIR` is not a diagnostic-log setting. For an existing deployment, retain its **current**
paths. A rerun is not a directory migration. Empty values receive the defaults above.
Data and WAL must be separate, non-nested paths. Existing data and WAL are inspected and must
not be overwritten. WAL uses the supported initialization/base-backup mechanism and a `pg_wal`
symlink, not an invented PostgreSQL setting. A missing/mismatched existing WAL location is an
error, not permission to create a replacement. The current existing-replication inspector uses
peer-authenticated local sockets under `/run/postgresql` and IP-based receiver connection info;
different socket/authentication/DNS arrangements require a reviewed extension, not a bypass.

### 6. Credentials and TLS

| Question | Key | New-cluster default |
|---|---|---|
| PostgreSQL superuser password | `PG_SUPERUSER_PASSWORD` | Generate on empty |
| Replication username | `PG_REPLICATION_USER` | `replicator` |
| Replication password | `PG_REPLICATION_PASSWORD` | Generate on empty |
| Patroni REST username | `PATRONI_RESTAPI_USER` | `patroni` |
| Patroni REST password | `PATRONI_RESTAPI_PASSWORD` | Generate on empty |
| VRRP authentication password | `KEEPALIVED_AUTH_PASS` | Generate, maximum 8 alphanumeric characters |
| etcd initial cluster token | `ETCD_CLUSTER_TOKEN` | Generate |
| Enable PostgreSQL TLS? | `PG_SSL_ENABLED` | `no` for the local simulation default; choose production policy deliberately |
| Enable etcd mutual TLS? | `ETCD_TLS_ENABLED` | `no` for the local simulation default |
| TLS certificate/key directory | `TLS_SOURCE_DIR` | Empty; internal CA generation when TLS is enabled |

For **existing replication**, provide the current database/replication/Patroni credentials.
Missing values are errors; new passwords are not generated or rotated behind the operator's back.
Keep the current etcd token, TLS material, endpoints and scope when reusing infrastructure.
Configuration files contain secrets and must remain mode 600 (or 400), outside version control.
VRRP authentication is not a replacement for network isolation or encryption.

## Configuration changes and unattended input

Rerun the wizard to keep/review existing values. `--show` masks managed passwords.
The wizard supports `--non-interactive`, `--env-file`, `--config`, and `KEY=VALUE` overrides.
Do not pass secrets on a shell command line; use a protected answer file or the SSH-password
environment mechanism. See [prod_scripts/pgha.conf.example](prod_scripts/pgha.conf.example).
Advanced server settings include `PG_PORT`, `PG_OS_USER`, `PATRONI_INSTALL_DIR`, `ETCD_BIN_DIR`
and the variables declared by the role configuration collector. Current data/bin/WAL paths
must be the same on the two PG nodes for this orchestrator.

## Initial configuration and final connectivity report

The administration server now produces **two Markdown reports for every deployment run**:

- **Initial configuration:** allowlisted non-secret settings, addresses, requested roles, ports,
  storage paths, selected versions and reuse/download policy. It is refreshed after defaults are
  resolved. Requested configuration is clearly distinguished from observed state.
- **Final summary:** run outcome, a connection/data-flow diagram, application endpoints, current
  primary/standby, WAL sender/receiver and slots, VIP ownership on both HA servers, HAProxy backend
  status, etcd endpoint health, installed versions, completed/skipped steps and limitations.

Reports are saved locally in the timestamped deployment log directory and the final report's
location is printed when deployment exits. Failed and validation-only runs are labelled explicitly;
missing observations say **NOT COLLECTED**, not healthy. Reporting does not run failover/failback.
Read-only VIP SQL probes identify the actual backend reached on both application ports.

See the [initial configuration and final summary guide](prod_scripts/docs/deployment-report.md)
for the report layout, connection matrix, data-flow explanation and sanitized example.
Generated reports exclude managed credentials and remain Git-ignored. Review addresses,
hostnames and runtime metadata before sharing; there is no automatic commit or push.

### Installed-version evidence

After successful cluster verification, deployment queries **each server's actual executable**
and records PostgreSQL, Patroni, etcd, HAProxy and Keepalived versions where applicable. It also
records hostname, OS release, architecture, executable path, service state and RPM identity
(or `non-RPM` for extracted binaries/wheels). Missing or failing required version queries fail
the inventory; configured versions are never substituted as installed-version evidence.

The deployment run directory contains the execution log, per-step logs, a final summary, and
the installed-version inventory. The inventory is included in the final summary. If a run fails
before inventory collection, the summary explicitly says it was not collected.

The read-only standalone inventory is
[prod_scripts/server-scripts/operations/installed-versions.sh](prod_scripts/server-scripts/operations/installed-versions.sh).
It does not install packages, source credentials or restart services. PostgreSQL binary version
and service state are reported separately; the binary version alone is not proof of server health.

## Testing and evidence

The requested **fresh repository-only installation and separate failover/failback acceptance**
are tracked in the [clean-install and HA validation plan](prod_scripts/docs/fresh-install-ha-validation.md).
The 2026-12-01 request authorizes that isolated disruptive test campaign, not production failure
injection. EDB 18.7.0 is now the approved Docker target and its fresh seven-node installation
has completed. Separate outage/recovery results and remaining cases are recorded in that plan.
No global Docker cleanup is performed: unrelated applications and retained database volumes
exist on this engine. New scripts use their own project rather than destroying those resources.

**Do not run failover/failback tests unless explicitly requested by the user.** Ordinary
validation uses configuration checks, observed replication state and read-only VIP SQL probes.
The VIP probes use `PG_BIN_DIR/psql` (by default `/usr/edb/as18/bin/psql`), the configured VIP
and ports 5000/5001, with connection and total query deadlines. They do not promote/demote nodes
or restart services. PostgreSQL's normal HA behavior is not disabled by this testing policy.
Legacy disruptive suite runners now require `--allow-disruptive-tests`; do not supply this flag
without an explicit request. This restriction also covers deliberate quorum loss, network
partitions and restart tests that could cause failover. Full HA acceptance remains pending
until those scenarios are explicitly authorized and executed.

Focused regression tests are in
[prod_scripts/simulation/media-inventory-test.sh](prod_scripts/simulation/media-inventory-test.sh).
They execute real configuration generation in disposable containers and explicitly label mocked
RPM transaction guards. Run them on **both existing node images**, retaining stdout/stderr.
Current EDB installation, HA suites and idempotency results, including the incomplete recreation
test and production limitations, are recorded in [the verified results](prod_scripts/docs/edb18-results.md).

They are not substitutes for the full EDB installation, WAL, persistence, network interruption,
data-integrity and replication suite. Production deployment remains blocked by the release-status
items above; no EDB success or RHEL certification should be inferred from these focused tests.

See [validation evidence and installed versions](prod_scripts/docs/media-inventory-validation.md)
for the executed checks, observed test-cluster versions and outstanding acceptance blockers.
