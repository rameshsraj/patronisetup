# EDB 18.7 media authentication and installation

## Updated result — 2026-12-01

The user subsequently supplied authenticated vendor download access and explicitly approved
EDB for the isolated Docker test as well as the production target. All nine matching server
RPMs below were downloaded together with `edb-patroni` 4.1.5-1.el9 and `edb-python312`
3.12.16-2edb.el9. The original metapackage remains unchanged. The private download location
and access token are deliberately omitted from code, documentation, images and repository metadata.

Every RPM passed signature and digest verification with the key retrieved from the official
authenticated vendor setup source. The setup script was inspected, **not executed**.

| Publisher | Full signing-key fingerprint |
|---|---|
| EDB / Cloudsmith enterprise packages | `31A4 CF09 0B3A E265 F131 58DE E71E B082 9F1E F813` |
| PGDG RHEL packages | `D4BF 08AE 67A0 B4C7 A1DB CCD2 40BC A2B4 08B4 0D20` |

The signed PGDG extras package `etcd-3.7.4-1PGDG.rhel9.9.x86_64` was also downloaded and
verified. This version is an explicit **fresh-test profile choice**; existing etcd 3.6.16
clusters and the production default were not upgraded.

A local, credential-free file repository was generated with `createrepo_c`. Nodes install
through DNF with package GPG verification enabled; original vendor RPM signatures are retained.
The locally generated metadata is not separately signed (`repo_gpgcheck=0`); this is not a
claim of authenticated upstream metadata. The mirror is mounted read-only into nodes.
OS dependency closure comes from signed Rocky 9 repositories. SHA-256 checksums for all twelve
RPMs and full verification output are retained locally under ignored generated/results paths.

The actual seven-node deployment completed **2026-12-01T13:40:47Z**, using a newly built OS-only
image (no cached application layer), initially empty hosts and persistent `/pg` and etcd volumes:

| Observed component | Version / details |
|---|---|
| EDB server | `18.7.0-1.el9`, executable `/usr/edb/as18/bin/edb-postgres` |
| Vendor Patroni | `4.1.5-1.el9`, vendor venv `/opt/edb/patroni/venv` |
| Bundled database driver | psycopg2 `2.9.13`, not psycopg3 |
| Vendor Python | `3.12.16-2edb.el9` |
| etcd | `3.7.4-1PGDG.rhel9.9` |
| HAProxy | `2.8.14-3.el9_8.2` |
| Keepalived | `2.2.8-6.el9` |
| OS | Rocky Linux 9.9 x86_64 — not actual RHEL |

Patroni initialized EDB with checksums, separate WAL, the test OS/database user `enterprisedb`
and the real `edb-postgres` mapping. The default `postgres` database exists. The standby cloned
and streamed successfully; PostgreSQL and etcd TLS, one VIP owner, write/read routing and
installed-version/connection reports passed. A vendor service is not stopped automatically to
adopt an unmanaged database. Local EDB `PG_SOURCE` media remains deliberately unsupported:
use a preconfigured signed repository (including an approved mirror), not extracted binaries.

An initial driver check incorrectly required psycopg3; runtime inspection established bundled
psycopg2 and the check was corrected. The resumed installation preserved already installed RPMs.
That failed attempt is retained rather than represented as an uninterrupted first-pass success.

No production connection, Git commit/push, global image cleanup or existing database removal
was performed. Failure/recovery results are separate from installation evidence; see
[the acceptance status](fresh-install-ha-validation.md).

## Historical single-metapackage inspection (before vendor access)

Inspected on 2026-12-01 without installation. The local root-level file
`edb-as18-server-18.7.0-1.el9.x86_64.rpm` is 12,354 bytes. Inspection used RPM queries
inside an offline, read-only disposable Rocky Linux 9 container with the workspace mounted
read-only. No package scripts were executed, repositories enabled or cluster services changed.

SHA-256: `B9AB49D373F5D18FA9B90FCD287A1DA2419E73BE562DE24DF030A3E652E3E4C5`

## Observed identity and contents

| Field | Observed value |
|---|---|
| Name | edb-as18-server |
| Version / release | 18.7.0 / 1.el9 |
| Architecture | x86_64 |
| Declared packager | EnterpriseDB, Inc. |
| Declared license | Proprietary |
| Description | Meta package installing the EDBAS components |
| Payload file | /usr/edb/as18/share/contrib/dbms_job.upgrade.script.sql |
| Installed payload size | 5,118 bytes |
| Signing key ID | e71eb0829f1ef813 |
| Signature result | NOKEY — trusted vendor signing key absent in inspection container |
| Digest results | Header SHA256/SHA1, payload SHA256 and MD5 reported OK |

This is a **metapackage, not the PostgreSQL server binary payload**. It contains neither
`postgres` nor `initdb` nor `pg_rewind`. Metadata and valid digests do not authenticate the
publisher: the signature must be verified with a trusted vendor key before installation.
Do not use `--nogpgcheck` to bypass NOKEY or trust a key solely by its short ID.

## Exact vendor dependencies declared by the package

Each of these x86_64 packages is required at exactly **18.7.0-1.el9**:

- edb-as18-server-core
- edb-as18-server-client
- edb-as18-server-libs
- edb-as18-server-contrib
- edb-as18-server-docs
- edb-as18-server-plperl
- edb-as18-server-plpython3
- edb-as18-server-pltcl

The metapackage also declares OS dependencies including libzstd >= 1.4.0, lz4, numactl-libs,
systemd, systemd-sysv, ldconfig and update-alternatives. The component RPMs can introduce
additional dependencies; this is not a complete dependency-closure manifest.

Only this one RPM was found in the workspace at that initial inspection time. To use it for EDB installation,
provide either an accessible approved EDB repository or the matching component RPMs and their
dependency closure, plus a trusted vendor signing key. Keep credentials outside Git and images.
The current PGDG-specific installation adapter must also be extended and tested against these
actual vendor packages; this inspection does not establish that it accepts EDB media.

## Historical next gate (subsequently resolved as described above)

- The supplied metapackage is usable as input to dependency/signature validation once its missing
  prerequisites are available; it cannot install a working EDB server on its own.
- At this historical stage community PostgreSQL was the Docker target. The later explicit EDB
  test approval supersedes that decision; it does not authorize production deployment.
- Binary layout, initialization, replication and Patroni management were then unvalidated.
  The updated installation result above resolves those specific checks, not all failure modes.
- Root-level EDB AS18 RPMs are Git-ignored to prevent accidental publication of proprietary media.
  The original file was not altered or removed.