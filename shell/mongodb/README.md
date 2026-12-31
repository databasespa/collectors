# MongoDB metrics collector

A read-only bash script that connects to a MongoDB server or replica set,
reads its diagnostic data and packages everything into `.tar.gz` bundles you
can send for review. It never writes to the server, never runs DDL and never
reads documents.

Targets MongoDB 6.0 and later through `mongosh`. Tested against MongoDB 6.0,
7.0, 8.0 and 9.0 (standalone and replica sets) and MongoDB Atlas.

## Requirements

- `bash`
- `mongosh`
- `tar` and `gzip`
- optional, for OS charts in time-series mode on the database host: `iostat`
  (sysstat), `vmstat` and `free` (procps). Network data is read from
  `/proc/net/dev`.

Nothing to install: copy the script to a host that can reach the database and
run it.

## Quick start

```bash
# Interactive: connection wizard, then the menu
./mongodb_collector.sh

# Single host, password from MDB_PWD or a prompt
read -rs -p 'Password: ' MDB_PWD; echo; export MDB_PWD
./mongodb_collector.sh --mode=oneshot --host=db1.example.com --user=collector

# Replica set or Atlas: keep the full URI in a file only you can read, e.g.
#   mongodb://collector:PASSWORD@rsA:27017,rsB:27017/?replicaSet=rs0&authSource=admin
# (create it with an editor, then: chmod 600 ~/.mdb_uri)
./mongodb_collector.sh --mode=timeseries --interval=30s --duration=1h --uri-file=~/.mdb_uri

# Pair: snapshot 1 now, snapshot 2 after 24 h
./mongodb_collector.sh --mode=pair --duration=24h --uri-file=~/.mdb_uri

# Opt-in audits
./mongodb_collector.sh --mode=security --uri-file=~/.mdb_uri
./mongodb_collector.sh --mode=schema   --uri-file=~/.mdb_uri

# Hash host and replica-set names in every bundle before sharing it
./mongodb_collector.sh --mode=oneshot --redact --uri-file=~/.mdb_uri
```

Run `./mongodb_collector.sh --help` for every option.

## How it works

### Modes

| Mode | What it does |
|---|---|
| `oneshot` | One snapshot: `serverStatus`, parameters and checks (replication, oplog window, storage engine, configuration). Rates are averaged over server uptime. |
| `pair` | Snapshot 1 now and snapshot 2 after a wait (default 24 h, 1 min to 7 days). Rates come from the difference between the two. A detached process takes snapshot 2, so you can quit after it starts. |
| `timeseries` | Samples `serverStatus` at a fixed interval (default 60 s, 20 s to 10 min) in a detached runner, so closing the terminal or losing SSH does not stop it. Each sample also records the oplog window. |
| `security` | Security audit: authorization, users and roles, bind addresses, TLS. |
| `schema` | Schema audit: the 10 largest databases with their largest collections, unused indexes and collections near the index limit; redundant and duplicate indexes in every database, up to `--schema-max-collections` collections (`schema_limits` in `schema.json` says how many were checked). Views and `system.*` collections are left out of every count and size, except `system.buckets.*`, which holds a time-series collection's data. |

Ctrl-C (or `[8]` in the menu) stops a time-series and writes its bundle.
`./mongodb_collector.sh --attach=<PID>` opens the menu for a running
time-series or a pair that is waiting for snapshot 2.

### Replica sets

When the connection string points at a replica set with more than one member,
the collector reads the members from the replica set and collects database
metrics from every member it can reach, with one bundle per member. This is
the same as `--all-members`. It connects to each member directly, so every
member must be reachable from where you run it. The menu asks
`Members: [a] all (default) / [t] this server only`.

- `--this-server-only` collects only the server the connection string reaches.
- Starting needs a primary, so a majority of members must be up.
- A member that is down at the start of a one-time snapshot is skipped and
  named. In a time-series, the other members keep sampling while one is down;
  the down member resumes when it comes back, and the gap is recorded.
- On Atlas every member is found from the cluster name.

### OS metrics

OS metrics and host facts (ulimits, disks, NUMA, transparent huge pages and
similar) come only from a collector run on the database host itself. To get
them, copy the script to each server that runs a `mongod` and run it there
against `127.0.0.1` with `--this-server-only`. A run from a bastion collects
database metrics only, and the bundle notes it.

### Interactive menu

| Key | Action |
|---|---|
| `1` | Time-series sampling |
| `2` | One-time snapshot (single or pair) |
| `3` | Security audit |
| `4` | Schema audit |
| `5` | Show server info |
| `6` | View recent runs |
| `7` | Reconnect, show or add members |
| `8` | Finalize: write the bundles waiting in the session |
| `h` / `q` | Help / quit (a running time-series or pair keeps going) |

Results wait in `<output dir>/session/` until `[8]` packages them. The audits
run only when picked, never unattended.

### What is in a bundle

| Mode | Bundle | Contents |
|---|---|---|
| oneshot | `mongodb_collector_<host>_<ts>.tar.gz` | `manifest.json`, `server_status.json`, `parameters.json`, `checks.json`, plus `host_facts.json` when run on the database host |
| pair | `mongodb_collector_pair_<host>_<ts>.tar.gz` | `manifest.json`, `snap1/`, `snap2/`, `parameters.json` |
| timeseries | `mongodb_collector_timeseries_<host>_<ts>.tar.gz` | `manifest.json`, `server_status.ndjson.gz`, `parameters.json`, `checks.json`, plus `os_{iostat,vmstat,free,net}.ndjson.gz` for each OS tool present |
| security | `mongodb_collector_security_<host>_<ts>.tar.gz` | `manifest.json`, `security.json` |
| schema | `mongodb_collector_schema_<host>_<ts>.tar.gz` | `manifest.json`, `schema.json` |

`manifest.json` records the mode, the server, every file with its schema
version, and warnings such as missing OS tools, restarts or sampling gaps.
Time-series records keep raw `serverStatus` counters.

## Privileges

One user covers every mode: the built-in `clusterMonitor` role plus two small
additions. No `read` role is needed.

```js
use admin
db.createRole({
  role: "hcCollector",
  privileges: [
    { resource: { cluster: true }, actions: ["viewUser"] },
    { resource: { db: "", collection: "" }, actions: ["listCollections", "viewRole"] }
  ],
  roles: [{ role: "clusterMonitor", db: "admin" }]
})
db.createUser({ user: "hccollector", pwd: passwordPrompt(), roles: ["hcCollector"] })
```

| Part | Needed for |
|---|---|
| `clusterMonitor` | `serverStatus`, `hello`, `getCmdLineOpts`, `getParameter`, `hostInfo`, `replSetGetStatus`, `replSetGetConfig`, oplog window, `listDatabases`, `dbStats`, `collStats`, `$indexStats` |
| `listCollections` on all databases | Schema audit: per-collection lists |
| `viewUser` on the cluster | Security audit: users of every database |
| `viewRole` on all databases | Security audit: custom roles of every database |

A missing privilege never stops the collector: the affected check is recorded
as an error and the rest is collected. At the end, the collector names the
commands the user may not run, and the bundle's manifest records them. With
`viewUser` and `viewRole` on `admin` only, the security audit covers the
`admin` database only.

## Options

| Option | Purpose |
|---|---|
| `--uri=URI`, `--uri-file=PATH` | Connection string (`mongodb://` or `mongodb+srv://`), or a `chmod 600` file holding it |
| `--host`, `--port`, `--user`, `--auth-db`, `--auth-mech`, `--replica-set` | Connection by parts (default `127.0.0.1:27017`, auth database `admin`); for X.509 use `--uri` with `tlsCertificateKeyFile=PATH` |
| `--tls`, `--tls-ca-file=PATH`, `--tls-allow-invalid` | TLS |
| `--mode=oneshot\|pair\|timeseries\|security\|schema` | Skip the menu |
| `--interval=SPEC`, `--duration=SPEC` | Time-series interval and run time; for pair, the wait between snapshots |
| `--all-members`, `--this-server-only` | Every replica-set member, or only the connected server |
| `--attach=PID` | Open the menu for a running time-series or a waiting pair |
| `--output-dir=PATH` | Where bundles are written (default: current directory) |
| `--ignore-users=CSV` | Users left out of the security audit |
| `--redact` | Replace every host name with `host-<salted sha256 prefix>` and every replica-set name with `rs-<salted sha256 prefix>` in all bundle files and names; the files inside the archive are recorded as owned by `root` (the `.tar.gz` file itself stays yours; user, database and collection names and paths stay) |
| `--js-timeout=TIME` | Stop any one collection step after TIME (default `30m`) |
| `--schema-max-collections=N` | Schema audit: at most N collections per pass (default 2000) |
| `--skip-missing-tools` | Continue without the optional OS tools in non-interactive runs |
| `--collect-host-facts` | Collect host facts even when the target is not `localhost` (Linux) |

Precedence: `--uri` > `--uri-file` > `--host`/`--user` > the interactive
wizard. Environment: `MDB_PWD`, `MONGOSH` (path to `mongosh`), `NO_COLOR`.

## Safety

- Read-only: diagnostic commands only, no document reads.
- Credentials stay off the command line: the connection string is passed to
  `mongosh` through the environment. A password inside `--uri` is visible in
  the process list, so prefer `--uri-file` or `--user` with `MDB_PWD` or the
  prompt.
- Audits never run on their own.
- `--redact` removes host and replica-set names before you share a bundle.
  User, database and collection names and file paths stay as they are.
