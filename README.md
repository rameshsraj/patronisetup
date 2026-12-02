# patronisetup

Seven-server PostgreSQL HA installer: three etcd nodes, two PostgreSQL/Patroni nodes,
and two HAProxy/Keepalived nodes. Applications use the VIP: **5000 read/write, 5001 read-only**.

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
database/replication/Patroni credentials and an already **Patroni-managed** pair; no automatic standalone adoption.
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

## Actual fresh run — 2026-12-02

- Private local run ID: `edb18-20261202-115833`; credentials and generated results remain Git-ignored.
- All **seven fresh containers** use a Rocky Linux 9.9 x86_64 OS-only image rebuilt without cache.
- All **12 EDB/vendor/etcd RPMs were downloaded again**, checked against original SHA256 hashes
  and RPM signatures, then served through a credential-free local file mirror.
- OS dependencies, HAProxy and Keepalived came from signed Rocky repositories.
- The host harness seeded the controller SSH key on all seven nodes; **password bootstrap was not tested**.
- Actual configuration command: `bash configure.sh --non-interactive --env-file edb-test/answers.env.example` — **exit 0**.
- `bash deploy.sh --validate-only` — **exit 0**, completed **06:30:37 UTC**.
- `bash deploy.sh --yes` — **exit 0**, completed **06:36:05 UTC**, **all 18 steps PASS**.

| Observed item | Fresh-run result |
|---|---|
| etcd addresses | 172.30.81.11, 172.30.81.12, 172.30.81.13 |
| PostgreSQL addresses | pg-node-01: 172.30.81.21; pg-node-02: 172.30.81.22 |
| HAProxy addresses / VIP | 172.30.81.31, 172.30.81.32 / 172.30.81.100 |
| Installed versions | EDB 18.7.0; Patroni 4.1.5; etcd 3.7.4; HAProxy 2.8.14; Keepalived 2.2.8 |
| Database / quorum | PG1 leader; PG2 streaming, lag 0; etcd healthy 3/3 |
| VIP / SQL routes | VIP on HA1; read/write 5000 → PG1; read-only 5001 → PG2 |
| TLS | PostgreSQL TLS and etcd mutual TLS enabled |

**Limits:** actual RHEL/production, failover and persistence were **not tested in this fresh run**.
These installation results are not production certification or authorization to deploy.
