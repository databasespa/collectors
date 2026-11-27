# MySQL and MariaDB metrics collectors

Two read-only bash scripts that connect to a database server, read its
diagnostic data and package everything into one `.tar.gz` bundle you can
send for review. They never write to the server and never run DDL.

| Script | Target |
|---|---|
| `mysql_collector.sh` | MySQL 8.0 and later, including Percona Server for MySQL and DBaaS (RDS, Aurora, Cloud SQL) |
| `mariadb_collector.sh` | MariaDB 10.6 and later |

Both scripts share the same interface, menu and bundle layout. They differ
only where the servers differ (system tables, privileges, version handling).

Tested against MySQL 8.0, 8.4, 9.7 and 26.10, and MariaDB 10.6, 10.11, 11.4,
11.8, 12.3, 13.0 and 13.1.

## Requirements

- `bash`
- the `mysql` command-line client (for MariaDB, a client that installs the
  `mysql` command; the script tells you if it finds only `mariadb`)
- `tar` and `gzip`
- `python3` (optional): used only to capture deadlocks and foreign-key errors
  from `SHOW ENGINE INNODB STATUS`. Without it the rest of the bundle is still
  collected.

Nothing to install: copy the script to a host that can reach the database and
run it.

## Quick start

```bash
# Interactive: connection wizard, then the menu
./mysql_collector.sh

# Local server, credentials in a defaults file, one snapshot
./mysql_collector.sh --defaults-file=~/.my.cnf --mode=oneshot

# Remote or DBaaS host, sample every 30 s for one hour
./mysql_collector.sh \
    --host=db.example.com --port=3306 --user=collector \
    --ssl-mode=REQUIRED --mode=timeseries --interval=30s --duration=1h
```

Use `mariadb_collector.sh` the same way for MariaDB. The password comes from
`MYSQL_PWD`, the defaults file or login path, or a prompt.

Run `./mysql_collector.sh --help` for every option.

## How it works

### Modes

| Mode | What it does |
|---|---|
| `oneshot` | Takes one snapshot: global status, global variables, performance checks and InnoDB engine status. Rates are averaged over server uptime. |
| `timeseries` | Takes the same snapshot, then samples `SHOW GLOBAL STATUS` at a fixed interval (default 1 min, 20 s to 10 min) in the background. |
| Pair (menu `[2]`, `[b]`) | Takes snapshot 1 now and snapshot 2 after a wait (default 24 h, at least 1 h). Rates come from the difference between the two, which is more accurate than averaging over a long uptime. |

The background sampler survives the terminal closing. Run the script again
from the same output directory, or use `--attach=PID-OR-DIR`, to return to the
menu, check progress or stop it.

### Interactive menu

| Key | Action |
|---|---|
| `1` | Time-series sampling |
| `2` | One-time health checks (single snapshot or pair) |
| `3` | Security audit |
| `4` | Schema audit |
| `5` | Show server info |
| `6` | View recent runs |
| `7` | Reconnect / change target |
| `8` | End collector and finalize the bundle |
| `9` | Add another source |
| `h` / `q` / `x` | Help / quit (sampler keeps running) / abort |

The security and schema audits run only when picked from the menu, never
unattended. Before they run any query, they list every missing privilege as a
ready-to-run `GRANT`.

### Finalizing

The bundle is finalized when you pick `[8] End collector and finalize`, when
`--duration` elapses, or when the sampler receives `kill -TERM <pid>`. Files
are renamed, the time-series NDJSON is gzipped, and one `.tar.gz` appears in
the output directory.

### What is in the bundle

| File | Contents |
|---|---|
| `mysql_global_status_*.json` / `*.ndjson.gz` | `SHOW GLOBAL STATUS` snapshot, or one record per sample in time-series mode |
| `mysql_global_variables_*.json` | Global variables |
| `mysql_checks_*.json` | Server identity, version and performance checks |
| `mysql_innodb_engine_*.json` | InnoDB engine status, plus captured deadlocks and foreign-key errors |
| `mysql_top_queries_*.json` | Top statements by cost from `performance_schema` (when it is enabled) |
| `mysql_security_*.json` | Security audit results (only if `[3]` was run) |
| `mysql_schema_*.json` | Schema audit results (only if `[4]` was run) |
| `manifest.json` | What was collected, when and from which server |

Pair-mode bundles contain `snap1/` and `snap2/` folders.

## Privileges

Create a dedicated user. On MySQL:

```sql
CREATE USER 'collector'@'%' IDENTIFIED BY 'choose-a-strong-password';
GRANT PROCESS, SELECT ON *.* TO 'collector'@'%';
-- Optional, shows primary / replica role in [5] Server info:
GRANT REPLICATION CLIENT ON *.* TO 'collector'@'%';
```

On MariaDB:

```sql
CREATE USER 'collector'@'%' IDENTIFIED BY 'choose-a-strong-password';
GRANT PROCESS, SELECT ON *.* TO 'collector'@'%';
GRANT EXECUTE ON sys.* TO 'collector'@'%';
-- Optional, shows primary / replica role in [5] Server info:
GRANT REPLICA MONITOR ON *.* TO 'collector'@'%';
```

| Part | MySQL | MariaDB |
|---|---|---|
| Snapshot and time series | `PROCESS` | `PROCESS` |
| Schema audit | `SELECT` on `*.*`, `sys.*`, `performance_schema.*` | same, plus `EXECUTE` on `sys.*` |
| Security audit | `SELECT` on `mysql.user`, `mysql.global_grants`, `mysql.role_edges`, `mysql.component` | `SELECT` on `mysql.user`, `mysql.roles_mapping` |

Restrict `'%'` to your bastion or application subnet where possible. On DBaaS
the admin user usually has all of these already.

## Options

| Option | Purpose |
|---|---|
| `--host`, `--port`, `--socket`, `--user` | Connection (default `127.0.0.1:3306`, or `$MYSQL_HOST`) |
| `--defaults-file=PATH`, `--login-path=NAME` | Reuse client credentials |
| `--ssl-mode`, `--ssl-ca`, `--ssl-cert`, `--ssl-key` | TLS |
| `--mode=oneshot\|timeseries` | Skip the menu |
| `--interval=SPEC`, `--duration=SPEC` | Sampling interval and total run time |
| `--output-dir=PATH` | Where the bundle is written (default: current directory) |
| `--ignore-users=CSV` | Accounts left out of the security audit |
| `--redact` | Hash host names in JSON, file and folder names, and strip SQL text, client host/user and row data from deadlock and foreign-key captures |
| `--attach=PID-OR-DIR` | Return to a running sampler or a saved session |

Environment: `MYSQL_PWD`, `MYSQL_HOST`, `NO_COLOR`.

## Safety

- Read-only: only `SELECT`, `SHOW` and status queries.
- Audits never run on their own.
- `--redact` removes host names and statement text before you share a bundle.
- Avoid `MYSQL_PWD` on shared hosts: it is visible in the process list.

## License

Copyright 2026 Database SPA.

Licensed under the [Apache License, Version 2.0](LICENSE). You may use,
modify and redistribute the collectors, including commercially, as long as
you keep the license and the [NOTICE](NOTICE) file.
