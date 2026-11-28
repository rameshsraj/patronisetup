# patronisetup

Installs a PostgreSQL high-availability cluster (PostgreSQL + Patroni + etcd + HAProxy + Keepalived)
on seven RHEL 8/9/10 servers. You run everything from **one** of those servers.

| Server | Installed |
|---|---|
| etcd-node-01, 02, 03 | etcd |
| pg-node-01 | PostgreSQL + Patroni (primary) |
| pg-node-02 | PostgreSQL + Patroni (replica) |
| haproxy-node-01, 02 | HAProxy + Keepalived (hold the virtual IP) |

## What to run, in order

On one of the seven servers (e.g. pg-node-01), as root:

```bash
# 1. get the scripts
git clone https://github.com/rameshsraj/patronisetup.git /root/patronisetup
cd /root/patronisetup/prod_scripts

# 2. enter your settings (asks questions, writes pgha.conf)
bash configure.sh

# 3. check SSH and all servers (installs nothing)
bash deploy.sh --validate-only

# 4. install and configure everything
bash deploy.sh
```

When it finishes, applications connect to the virtual IP:
**port 5000** = read/write, **port 5001** = read-only.

## What you need to configure

`configure.sh` asks for these. Press **Enter** to keep the value shown in `[brackets]`.

**1. Server IPs**
- IP of each of the seven servers
- a free IP for the virtual IP (VIP), in the same subnet as the HAProxy servers
- the network interface name on the HAProxy servers (e.g. `eth0`)

**2. SSH**
- SSH user (`root`, or a user with passwordless sudo) and its password - the same on all seven
  servers. The password is used once to set up SSH keys, then removed.

**3. Software** - for each component, a local file/folder on this server, or **empty to download
from the internet**
- `PG_SOURCE` - PostgreSQL: binaries, RPMs or source code. If you give binaries, they are installed
  from there; nothing is downloaded.
- `PATRONI_SOURCE`, `ETCD_SOURCE`, `HAPROXY_SOURCE`, `KEEPALIVED_SOURCE`

**4. PostgreSQL folders (required)**
- `PG_BIN_DIR` - where the PostgreSQL programs go, ending in `/bin`
  - RPMs or download: `/usr/pgsql-17/bin`
  - binaries: your choice, e.g. `/opt/postgresql/17/bin`
- `PG_DATA_DIR` - where the database is stored, e.g. `/pgdata/17/data` (must be empty)
- `PG_WAL_DIR` - press Enter for the default (next to the data folder)

**5. Passwords** - press Enter to generate them automatically.

**6. TLS** - `no` is fine to start with.

## Changing a value

Run `bash configure.sh` again - it shows the current values, change only what you need.
Then run `bash deploy.sh` again.

To see the current settings: `bash configure.sh --show`
