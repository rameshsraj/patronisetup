# patronisetup

## Test Case 1 — add HA to existing PostgreSQL replication

**Current Docker deployment — 2026-12-02.**

Started with two running **EDB Advanced Server 18.7.0** servers and native asynchronous
streaming replication. Added five HA servers and migrated the **same databases** to Patroni.

| Node | Address | Role |
|---|---|---|
| pg-node-01 | 172.30.82.21 | PostgreSQL + Patroni leader |
| pg-node-02 | 172.30.82.22 | PostgreSQL + Patroni streaming replica |
| etcd-node-01..03 | 172.30.82.11 / .12 / .13 | etcd, healthy 3/3; quorum 2 |
| haproxy-node-01 | 172.30.82.31 | HAProxy + Keepalived MASTER |
| haproxy-node-02 | 172.30.82.32 | HAProxy + Keepalived BACKUP |

**VIP: 172.30.82.100 — 5000 read/write, 5001 read-only.** Docker-internal addresses;
no database host ports are published. OS: Rocky Linux 9.9 x86_64.
Installed: **EDB 18.7.0, Patroni 4.1.5, etcd 3.7.4, HAProxy 2.8.14, Keepalived 2.2.8**.

Verified original PG container IDs, data/WAL/PG_VERSION inodes, PostgreSQL RPM install times,
system identifier **7714595804600635840**, credentials and pre-adoption marker checksums.
No initdb, base backup or PostgreSQL reinstall during migration. An additional **1,000 rows**
written through the VIP replicated with matching checksums and were read through port 5001.
SQL and replication use TLS `verify-full`; etcd uses mutual TLS. Original five retired
cluster volumes remain unmounted. Credentials, SQL backup and recovery archives stay private.

### Simulation and result

[Standalone profile](prod_scripts/pg-only/compose.yml) and [initialization](prod_scripts/pg-only/setup.sh)
create the starting pair. [HA extension](prod_scripts/pg-only/ha-compose.yml) adds only five nodes;
[preparation](prod_scripts/pg-only/prepare-adoption-test.ps1) captures backups and runs validation.
[Migration](prod_scripts/server-scripts/operations/adopt-postgres.sh) uses the production scripts;
[verification](prod_scripts/pg-only/verify-adoption.ps1) compares the original baseline and tests VIP data flow.

Actual run `adoption-20261202-124112`: validate-only passed; the first migration stopped at a
REST/SQL promotion-readiness race. After correcting that check, explicit phase continuation
completed without replacing data. Physical-slot retention and old-service fencing were also
hardened. HA deployment finished **07:19:20 UTC**; preservation/VIP verification passed
**07:21:04 UTC**. Five refusal tests, two vendor-YAML tests and both old-service fencing tests passed.

**Limits:** this was a corrected-and-resumed Docker run, not an uninterrupted first-pass migration.
Actual RHEL/production, reboot/container recreation and disruptive failover were not tested here.

## Test Case 2 — fresh seven-server HA installation

**Earlier Docker deployment — 2026-12-02; containers subsequently removed.**
Start with seven fresh Rocky Linux 9.9 x86_64 OS-only containers, without an existing database
or replication. Configure and deploy from PG1: **etcd → PostgreSQL + Patroni → HAProxy + Keepalived**.

- Run ID: `edb18-20261202-115833`. All 12 EDB/vendor/etcd RPMs were downloaded again,
  checked against original SHA256 hashes and RPM signatures, and served through a
  credential-free local mirror. OS dependencies came from signed Rocky repositories.
- Configuration completed successfully; validate-only passed at **06:30:37 UTC**.
- Deployment completed at **06:36:05 UTC**, **all 18 steps PASS**.
- SSH keys were seeded by the test harness; password bootstrap was not tested.

| Observed item | Fresh-run result |
|---|---|
| etcd addresses | 172.30.81.11, 172.30.81.12, 172.30.81.13 |
| PostgreSQL addresses | PG1: 172.30.81.21; PG2: 172.30.81.22 |
| HAProxy addresses / VIP | 172.30.81.31, 172.30.81.32 / 172.30.81.100 |
| Installed versions | EDB 18.7.0; Patroni 4.1.5; etcd 3.7.4; HAProxy 2.8.14; Keepalived 2.2.8 |
| Database / quorum | PG1 leader; PG2 streaming, lag 0; etcd healthy 3/3 |
| VIP / SQL routes | VIP on HA1; write 5000 → PG1; read-only 5001 → PG2 |
| TLS | PostgreSQL TLS and etcd mutual TLS enabled |

**Limits:** actual RHEL/production, failover and persistence were not tested in this fresh run.
Neither test case is production certification or authorization to deploy.

## Run from pg-node-01

Place the checkout under /root/patronisetup and run on **pg-node-01** as the controller.
Approved, signed vendor and OS repositories must already be configured on the target servers.
Use root SSH access or a user with passwordless sudo. Production deployment requires approval.

```bash
cd /root/patronisetup/prod_scripts
bash configure.sh
bash deploy.sh --validate-only
bash deploy.sh
```

### Existing standalone replication → Patroni

In [prod_scripts/configure.sh](prod_scripts/configure.sh), answer **yes** to installed PostgreSQL
and existing replication. Supply **current database passwords**, the actual owning
`PG_STANDALONE_SERVICE` (including `.service`), correct paths and a new unused Patroni scope.
Then use `bash deploy.sh --adopt-existing --validate-only`, followed during approved maintenance
by `bash deploy.sh --adopt-existing`. **`--yes` alone never authorizes adoption.**

- Back up databases/configuration and **externally fence/disconnect application clients first**.
- Supports a healthy asynchronous primary/standby pair, PostgreSQL 16+, checksums or wal_log_hints,
  an identifiable systemd owner, and at most one physical slot; other topologies are refused.
- Checks both nodes and credentials; installs Patroni without reinstalling PostgreSQL; preserves
  original configuration/includes and HBA rules; adds Patroni/HA routing rules.
- Stops primary, waits for standby replay of its shutdown checkpoint, stops standby, starts
  Patroni on primary then standby. DCS must be empty; its identity is never manually forged.
- Existing storage is mandatory; bootstrap/clone commands are fail-closed. Old services are
  disabled and persistently fenced. Automatic failover participation is enabled after validation.
- On partial failure, **do not reset DCS or restart standalone services**. Inspect saved phases
  on both nodes before explicit continuation. After success, ordinary deployment preserves
  the now Patroni-managed pair; do not repeat `--adopt-existing`.

## Configuration inputs

[prod_scripts/configure.sh](prod_scripts/configure.sh) collects the following; Enter keeps the displayed value.

| Input | What to provide |
|---|---|
| Servers | Seven distinct IPv4 addresses: three etcd, two PostgreSQL, two HAProxy. |
| Names | Cluster/Patroni scope and primary/standby member names. |
| Virtual IP | Unused VIP, interface on both HAProxy nodes, prefix length (default 24). |
| SSH | User, port, private-key path; password is optional when key login already works. |
| Existing installation | PostgreSQL installed on both nodes? Replication configured? Media available? Each defaults to **no**. |
| Repository policy | `YUM_ONLY=yes` by default; use approved signed repositories for missing software. |
| Versions | PostgreSQL major, Patroni and etcd versions; etcd wizard default is **3.6.16**. |
| Media, when selected | Bundle host/directory and component sources; PostgreSQL source is skipped for existing PostgreSQL. |
| Credentials | Database superuser, replication and Patroni REST credentials, VRRP password and etcd token. |
| TLS | PostgreSQL TLS, etcd mutual TLS and optional certificate/key source directory. |

For fresh clusters, missing secrets are generated. Existing replication requires **current**
database credentials; existing Patroni also requires its current REST credential. For standalone
adoption a new REST credential is generated. Without `--adopt-existing`, only an already
Patroni-managed replicated pair is accepted, and both PostgreSQL setup steps are skipped.
The wizard writes a mode-600 configuration, installs no cluster software and does not set up SSH.
Remote bundle intake can use SSH and requires working key authentication and trusted host keys.

PostgreSQL paths are **not prompted**: binary /usr/edb/as18/bin, data /pg/data,
WAL /pg/log/activelogs. Preserve existing paths using protected configuration/answer overrides.
See [prod_scripts/pgha.conf.example](prod_scripts/pgha.conf.example); the generated configuration is named pgha.conf.
The tested advanced EDB profile is `PG_OS_USER=enterprisedb`, `PG_EDITION=edb`,
`PG_EXACT_VERSION=18.7.0`, `PATRONI_RPM_PACKAGE=edb-patroni`.
Select **`ETCD_VERSION=3.7.4`** explicitly for the tested available signed RPM; no hidden production upgrade.
EDB uses approved signed RPM repositories, not direct local-media/wheel installation.
Keep configuration/answer files private and trusted; they contain secrets and are loaded as shell input.

## Validation and deployment

[prod_scripts/deploy.sh](prod_scripts/deploy.sh) with `--validate-only` checks configuration and sources,
generates role files and TLS material if needed, and checks SSH/root or sudo access, OS/systemd/tools,
repository availability, existing PostgreSQL version/data/WAL safety, and the VIP interface.
**It is not read-only:** it can install an SSH authorized key and missing tar/curl.
It does **not** deploy cluster services.

`bash deploy.sh` asks for confirmation, then installs/configures **etcd → PostgreSQL + Patroni
(primary, then standby) → HAProxy + Keepalived**. It verifies SQL routing, replication and quorum,
and writes timestamped execution/per-step logs, configuration/final reports and installed-version inventory.
Keep generated configurations, credentials and recovery archives out of Git.

