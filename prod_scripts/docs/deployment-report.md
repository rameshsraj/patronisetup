# Administration-server configuration and final report

## Purpose and current release boundary

The most important handover artifact is the **final connectivity and data-flow report**, not
merely a list of successful installers. It explains what was requested, what the administration
server observed, where applications connect, and which checks remain incomplete.

Reporting is implemented in [deployment-report.sh](../lib/deployment-report.sh), invoked by
[deploy.sh](../deploy.sh). Runtime observations come from
[connection-snapshot.sh](../server-scripts/operations/connection-snapshot.sh) and
[installed-versions.sh](../server-scripts/operations/installed-versions.sh).

**This is not EDB 18.7 production acceptance.** The current EDB adapter, exact vendor RPM and
full acceptance suite remain incomplete. Read the [release restrictions](../../README.md)
and [executed validation evidence](media-inventory-validation.md) before any deployment.

Community PostgreSQL **18.7** is authorized for Docker tests only; production remains **EDB
Advanced Server 18.7**. Test configuration uses /usr/pgsql-18/bin, while production keeps
/usr/edb/as18/bin. Data and WAL defaults are identical. Handover reports must be interpreted
with the actual edition, installed version and environment: community HA evidence is not EDB
package-installation, initialization or rewind certification. See the
[separate test/production targets](fresh-install-ha-validation.md#confirmed-edition-split-2026-12-01).

## 1. Initial configuration on the administration server

Use the [configuration wizard](../configure.sh) to collect the settings. The
[README question reference](../../README.md#every-wizard-question-in-order) lists every question,
default and conditional skip. The [example configuration](../pgha.conf.example) contains no
production credentials and is the reference for unattended input.

The first decisions are:

| Decision | New default | Effect |
|---|---|---|
| PostgreSQL installed on both database nodes? | No | Yes skips PostgreSQL media questions; actual binaries must exist |
| Replication already configured? | No | Yes implies installed-on-both; validate and preserve a healthy Patroni-managed pair |
| Binaries available locally or on another server? | No | Yes asks for source host/directory; missing components still use the selected repository policy |
| Approved YUM/DNF repositories only? | Yes | Resolve each missing component and dependencies without silently enabling other repositories |

New PostgreSQL defaults are major **18**, binary directory **/usr/edb/as18/bin**, data directory
**/pg/data**, and WAL directory **/pg/log/activelogs**. **The three directory questions are not
asked.** Saved/explicit paths win. Never move an existing installation to match a new default.
These defaults do not prove that the exact EDB 18.7 RPM is supported or installed.

Next provide node addresses, VIP/interface, SSH access, versions, current credentials where
reusing an installation, and TLS policy. Keep the protected configuration outside Git. Existing
replication must not receive silently regenerated credentials. Requested primary/standby labels
are initial roles, not a claim about the current leader.

After loading valid configuration, deployment writes `initial-configuration.md` in its private
timestamped run directory under `prod_scripts/logs/`. It refreshes the snapshot after role defaults
are resolved. The snapshot contains an allowlist of settings, a node/address/requested-role table
and the restriction on disruptive tests. It does **not** copy the raw configuration, passwords,
tokens, private-key paths or source URLs. Failure before configuration loads may leave no initial
snapshot; the final failure report must not be interpreted as a complete configuration record.

## 2. Final summary produced by the main server

After installation and normal verification, the administration server queries each role through
SSH. The report probes do not initialize data, install tools, write test rows, promote/demote
PostgreSQL, restart services, or invoke failover/failback. Normal deployment setup itself may
configure/start services; the read-only restriction describes the reporting stage, not deployment.

The run directory contains:

| Local artifact | Purpose |
|---|---|
| `initial-configuration.md` | Non-secret requested settings and resolved defaults |
| `final-report.md` | Main human-readable handover: outcome, diagram, connections, versions and limitations |
| `summary.txt` | Compact execution summary and recorded installed versions |
| `installed-versions.txt` | Actual binaries, package identities, service states, host OS and architecture |
| `topology/<node>.txt` | Timestamped role-specific observations |
| `vip-connectivity.txt` | Read-only query results through write/read endpoints |
| `steps/` and execution logs | Per-step outcome and diagnostic evidence |

The exit handler writes a final report for success, failure and validation-only runs. Successful
installation alone is not sufficient: later verification/inventory/probe errors fail the run.
Unreached probes are labelled **NOT COLLECTED**. Failed probes retain their output and failure
marker. A successful command can still report an unhealthy service/backend; read the actual
observations rather than treating report generation as a health certificate.

The report distinguishes **COMPLETED**, **FAILED / INCOMPLETE**, **VALIDATION ONLY**, and the
test harness's **READ-ONLY OBSERVATION RUN**. A read-only report test is not a deployment.
Early argument errors before the run directory/exit handler is established cannot produce a
run report. An unwritable/full controller filesystem can also prevent report retention.

## 3. What is connected and how

| Source | Destination | Protocol / default port | Purpose / evidence |
|---|---|---|---|
| Administration server | Each cluster server | SSH TCP 22 | Distribute role material and execute setup/probes; not in the application data path |
| Application | VIP | TCP 5000 | Write/read-write sessions; read-only probe must reach a non-recovery backend |
| Application | VIP | TCP 5001 | Standby read sessions; probe must reach a recovery backend |
| Active HAProxy | Current PostgreSQL primary/standby | TCP 5432 | PostgreSQL sessions; runtime backend table and VIP query show routing |
| Both HAProxy servers | Patroni on both database nodes | HTTP TCP 8008 | `/primary` and `/replica` role health checks |
| Standby WAL receiver | Primary WAL sender | PostgreSQL TCP 5432 | Standby opens replication connection; WAL payload flows primary to standby |
| Patroni | Three etcd client endpoints | HTTP(S) TCP 2379 | Leader/coordination metadata, not application rows |
| etcd members | Other etcd members | TCP 2380 | Raft peer traffic; configured design, not a captured packet-flow trace |
| Keepalived pair | Each other | IP protocol 112 (VRRP) | VIP election; **not TCP/UDP port 112** |

Configured non-default ports appear in the report. Firewall policy, VRRP unicast/multicast mode,
TLS and interface behavior must match the generated role configuration and site requirements.

```mermaid
flowchart LR
  Admin[Administration server] -->|SSH setup and observation| Servers[Seven role servers]
  App[Application] -->|write 5000 / read 5001| VIP[Virtual IP]
  KA[Keepalived pair] -.->|one elected owner| VIP
  VIP --> HA[HAProxy on VIP owner]
  HA -->|write route| PGW[Current primary]
  HA -->|read route| PGR[Current standby]
  PGW -->|WAL records| PGR
  HA -.->|role health checks| Patroni[Patroni on database nodes]
  Patroni <-->|coordination metadata| Etcd[Three etcd members]
```

### Write and read data flow

1. The application opens a PostgreSQL session to the VIP's write port. Keepalived determines
   which HA server owns the VIP; HAProxy forwards the session to the current primary based on
   Patroni's role checks. The administration server is not involved in each transaction.
2. PostgreSQL generates WAL. The standby receiver streams it from the primary, stores WAL and
   replays it into standby data files. The report shows the receiver's sender address/slot and
   the primary's client/application name, streaming state, synchronization state and LSN gap.
3. The application can separately open a read session to the VIP's read port. HAProxy routes it
   to an eligible standby. **HAProxy does not parse SQL or split reads and writes within a session.**
   A standby rejects writes; an application requiring read-after-write consistency must choose its
   endpoint deliberately. Asynchronous replication permits stale standby reads.
4. Patroni coordinates leadership through etcd. etcd does not store database rows or WAL.
   Keepalived does not replicate PostgreSQL data; it manages the network endpoint.

The WAL directory is not the PostgreSQL diagnostic-log directory. The report records the
actual resolved `pg_wal` location, rather than assuming a requested path was applied.

### Interpreting observations

- SQL recovery state determines the current role, even if it differs from the node's initial name.
- Matching system identifiers plus streaming sender/receiver observations support the existing-pair
  check. Slots are shown as observed; an inactive slot alone is not proof of a fault.
- `/primary` returning 503 on a standby and `/replica` returning 503 on a primary are expected.
  Similarly, a standby DOWN in HAProxy's **write** backend is normal role filtering, not necessarily
  an unavailable database. Compare both backend groups and PostgreSQL state.
- VIP ownership should be present on exactly one HA node. Snapshots are collected sequentially,
  not atomically; investigate ambiguous observations instead of changing ownership automatically.
- etcd probes show each local client health response. They are not a packet trace or proof that
  every Patroni-to-etcd or etcd-peer network path was independently tested.
- VIP SQL probes originate on configured pg-node-01. They do not prove access from a separate
  application network. External firewalls, DNS, authentication and application privileges still
  require site-specific checks.
- Zero sampled byte gap does not prove zero future lag, zero data loss or tested failover.

## 4. Sanitized final-summary example

**Illustrative only — not production evidence.** Documentation addresses below replace real
environment details. This example reflects a previously switched role layout, not a failover test
performed by reporting.

| Item | Example observation |
|---|---|
| Outcome | READ-ONLY OBSERVATION RUN; no deployment performed |
| Current primary | pg-node-02, 192.0.2.22, PostgreSQL 17.12 |
| Current standby | pg-node-01, 192.0.2.21, streaming from pg-node-02 |
| Replication | Asynchronous; sampled sender-to-replay gap 0 bytes; matching system IDs |
| VIP owner | haproxy-node-01, 192.0.2.31; haproxy-node-02 does not own it |
| Write endpoint | 192.0.2.100:5000 -> 192.0.2.22, recovery=false |
| Read endpoint | 192.0.2.100:5001 -> 192.0.2.21, recovery=true |
| HAProxy routing | Both HA instances report pg-node-02 UP for writes and pg-node-01 UP for reads |
| etcd | All three local HTTPS client health probes healthy |
| Observed versions | PostgreSQL 17.12; Patroni 4.1.5; etcd 3.6.16; HAProxy 2.8.14; Keepalived 2.2.8 |
| Not established | EDB 18.7 installation, RHEL certification, external-client access, failover/failback acceptance |

For real runs the full report embeds the timestamped observations, actual versions and executed
or skipped steps. Do not copy illustrative addresses into a deployment configuration.

## 5. Repository publication and validation

This guide, the question reference, implementation and focused test scripts belong in Git.
Generated configuration, logs and reports stay private and Git-ignored. Reports exclude managed
credentials by selecting fields, **not by sanitizing every possible user-controlled string**:
hostnames, addresses, replication application/slot names and error messages may still be sensitive.
Review and sanitize any environment-specific handover before committing it. No script commits or
pushes reports automatically, and updating the local checkout is not the same as publishing to GitHub.

The [focused runner](../simulation/test-media-inventory.ps1) validates report status handling and
credential exclusion on both node images plus the admin image. Its optional read-only integration
collects the existing Docker cluster's actual topology and VIP routes, then renders both reports.
Its optional repository test installs packages only in disposable containers. See
[validation evidence](media-inventory-validation.md) for results and uncompleted EDB criteria.

**Failover, failback, network partition and deliberate restart tests require an explicit user
request.** They are not part of this final-summary workflow.