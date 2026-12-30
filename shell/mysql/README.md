# MySQL metrics collector

A read-only bash script that connects to a MySQL server, reads its
diagnostic data and packages everything into one `.tar.gz` bundle you can
send for review. It never writes to the server and never runs DDL.

Targets MySQL 8.0 and later, including Percona Server for MySQL and DBaaS
(RDS, Aurora, Cloud SQL). Tested against MySQL 8.0, 8.4, 9.7 and 26.10.

## Requirements

- `bash`
- the `mysql` command-line client
- `tar` and `gzip`
- `python3` (optional): used to capture deadlocks and foreign-key errors from
  `SHOW ENGINE INNODB STATUS`, to re-run only the failed queries when you retry
  the schema audit, and to spot a server restart during a pair. Without it the
  rest of the bundle is still collected.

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

The connection wizard opens when none of `--host`, `--socket`,
`--defaults-file` or `--login-path` is given (`--user` alone still opens it),
and asks for the password. With `--mode`, give one of them: without one the
collector exits instead of opening the wizard. With CLI flags there is no
prompt: the password comes from `MYSQL_PWD`, `--defaults-file` or
`--login-path` (an option file or login path is safer). `--attach` is the
exception: it skips the wizard but always asks for the password, so it needs a
terminal.

Run `./mysql_collector.sh --help` for every option.

## How it works

### Modes

| Mode | What it does |
|---|---|
| `oneshot` | Takes one snapshot: global status, global variables, performance checks and InnoDB engine status. Rates are averaged over server uptime. |
| `timeseries` | Takes the same snapshot, then samples `SHOW GLOBAL STATUS` at a fixed interval (default 1 min, 20 s to 10 min). With `--mode=timeseries` it runs in the foreground; menu `[1]` runs it in the background. |
| Pair (menu `[2]`, `[b]`) | Takes snapshot 1 now and snapshot 2 after a wait (default 24 h, at least 1 h). Rates come from the difference between the two, which is more accurate than averaging over a long uptime. |

A sampler started from the menu keeps running after you quit the menu. Run the script again
from the same output directory, or use `--attach=PID-OR-DIR`, to return to the
menu, check progress or stop it.

### Interactive menu

| Key | Action |
|---|---|
| `1` | Time-series sampling |
| `2` | One-time health checks (single snapshot or pair) |
| `3` | Audits: security and schema (default), security only, or schema only |
| `4` | Server info and recent runs |
| `5` | Targets: connect a new target (this one keeps running), finish this one first, or switch to a saved session |
| `6` | Finish and bundle (exits when nothing else is running) |
| `h` / `q` / `x` | Help / quit (sampler keeps running) / abort (listed once something runs or is collected) |

The security and schema audits run only when picked from the menu, never
unattended. Before they run any query, they list every missing privilege as a
ready-to-run `GRANT`.

### Finalizing

The bundle is finalized when you pick `[6] Finish and bundle`, when
`--duration` elapses, or when the sampler receives `kill -TERM <pid>`. Files
are renamed, the time-series NDJSON is gzipped, and one `.tar.gz` appears in
the output directory.

A pair finalizes on its own: when the wait elapses, the background process
takes snapshot 2 and writes the bundle, even if you have quit the menu.

### What is in the bundle

| File | Contents |
|---|---|
| `mysql_global_status_*.json` / `*.ndjson.gz` | `SHOW GLOBAL STATUS` snapshot, or one record per sample in time-series mode |
| `mysql_global_variables_*.json` | Global variables |
| `mysql_checks_*.json` | Server identity, version and performance checks |
| `mysql_innodb_engine_*.json` | InnoDB engine status, plus captured deadlocks and foreign-key errors |
| `mysql_top_queries_*.json` | Top statements by cost from `performance_schema` (when it is enabled) |
| `mysql_security_*.json` | Security audit results (only if `[3]` Audits ran it) |
| `mysql_schema_*.json` | Schema audit results (only if `[3]` Audits ran it) |
| `manifest.json` | What was collected, when and from which server |

Pair-mode bundles contain `snap1/` and `snap2/` folders.

## What each part collects

Everything is read with `SELECT` and `SHOW`; table rows are never read. Every
file in the bundle is plain JSON, so you can open it and see exactly what you
share. Time-series samples are gzipped (`.ndjson.gz`): `gzip -dc` shows one
JSON record per line.

Every query has a time limit: 300 s by default, and the schema audit uses its
own (120 s by default, set when the audit starts). The server stops a `SELECT`
that runs longer, so a slow read does not keep running on the server; the
client stops waiting for any other statement 30 s after the limit (when
`timeout` or `gtimeout` is installed). Set
`MC_QUERY_TIMEOUT_SEC` to change the 300 s.

### Snapshot and time series (always)

- `SHOW GLOBAL STATUS` counters (once, or once per sample) and all global
  variables.
- Server identity: version, version comment, host name, connection type and whether the server is Aurora.
- InnoDB internals, in the snapshot and in every sample: history list length,
  active transactions, buffer pool young / not-young rates and the deadlock
  counter.
- Counts only: the replication channels configured on the server, and the
  user InnoDB tablespaces with how many of them are encrypted.
- The latest deadlocks and foreign-key errors from `SHOW ENGINE INNODB STATUS`,
  with lock, table and index names, plus SQL text, client host/user and row
  data. `--redact` removes the last three.
- On a replica, in every time-series sample: each replication channel's name,
  `Seconds_Behind_Source` and whether its IO and SQL threads run (needs the optional
  `REPLICATION CLIENT` grant below). `--redact` hashes channel names.
- At the end of a time-series run, the top queries (below).

### Top queries (time series and schema audit, when `performance_schema` is on)

The 30 statement digests with the highest total latency, from
`performance_schema.events_statements_summary_by_digest`. Transaction control
(`COMMIT`, `BEGIN` and similar) is left out. For each digest: the normalized
statement text with literal values replaced by `?`, the default schema, calls,
total and average latency, rows examined and sent, statements without a usable
index, temp tables on disk, sort merge passes, full joins, and first and last
seen.

### Security audit (menu `[3]`, only when you pick it)

Each account check returns a count and up to 50 `user@host` names
(`remote_users_ssl` returns the count only);
`priv_audit` lists every account it finds. Passwords and password hashes are
never copied out: the comparisons run on the server. Built-in service
accounts and locked accounts are left out; `--ignore-users=` changes the list.

| Check | What it looks for |
|---|---|
| `users_with_password_equal_username` | Password equal to the user name |
| `users_with_empty_password` | Empty password (socket-auth and anonymous accounts excluded) |
| `users_with_native_password_plugin` | Accounts on `mysql_native_password` |
| `users_with_dynamic_admin_privs` | Accounts holding one of the dynamic admin privileges listed under `admins_with_wildcard_host` |
| `anonymous_users` | Accounts with an empty user name |
| `admins_with_wildcard_host` | Accounts holding `SUPER` or one of the dynamic admin privileges the collector checks (`BINLOG_ADMIN`, `REPLICATION_SLAVE_ADMIN`, `GROUP_REPLICATION_ADMIN`, `CONNECTION_ADMIN`, `SET_USER_ID`, `SYSTEM_VARIABLES_ADMIN`, `BACKUP_ADMIN`, `SET_ANY_DEFINER`, `ALLOW_NONEXISTENT_DEFINER`, `ROLE_ADMIN`, `SYSTEM_USER`, `ENCRYPTION_KEY_ADMIN`, `PERSIST_RO_VARIABLES_ADMIN`, `AUDIT_ADMIN`, `AUTHENTICATION_POLICY_ADMIN`, `SESSION_VARIABLES_ADMIN`, `VERSION_TOKEN_ADMIN`, `CLONE_ADMIN`, `INNODB_REDO_LOG_ENABLE`, `BINLOG_ENCRYPTION_ADMIN`, `AUDIT_ABORT_EXEMPT`, `FIREWALL_EXEMPT`), directly or through a role, that can connect from any host (`%`) |
| `remote_users_ssl` | Remote accounts that do not require TLS |
| `priv_audit` | Non-admin accounts holding `FILE`, `PROCESS`, `SHUTDOWN`, `CREATE USER`, `GRANT OPTION`, `REPLICATION SLAVE` or `SUPER`, each with the role it comes from. Accounts holding all seven are listed once as full admins; for them, the role shown is the one granting `SUPER`. `REPLICATION SLAVE` lists only accounts that also hold another global privilege besides `REPLICATION CLIENT`, so a dedicated replication account is not listed. |
| `validate_password`, `password_policy`, `failed_login_protection` | The `validate_password` component or plugin and its settings, password expiry and reuse settings, connection control and accounts with failed-login lockout |
| `ssl_enforcement`, `tls_config` | `require_secure_transport`, `tls_version` and `admin_tls_version` |
| `risky_globals`, `config_audit` | `local_infile`, `secure_file_priv`, `skip_grant_tables`, `general_log`, a `test` schema, `bind_address` and similar settings |

### Schema audit (menu `[3]`, only when you pick it)

Reads `information_schema`, `sys` and `performance_schema` views only and
returns database, table, index and column names with sizes and counts.
System schemas (`mysql`, `sys`, `information_schema`, `performance_schema`,
`mysql_innodb_cluster_metadata`) are left out.

| Check | What it returns |
|---|---|
| Storage, databases, top tables | Data and index size per engine and per database; the 20 largest tables with engine, estimated rows and sizes |
| Tables without a primary or unique key | Count, plus database and table names (first 200). |
| Auto-increment fill | Columns over 70% of their type's maximum: table, column, type, current value and fill % |
| Fragmentation | Count, plus the 20 tables with the most free space (over 10 MB free and over half of data plus index) |
| Indexes larger than data | Tables whose indexes are larger than their data and at least 1 GB, with sizes |
| Tables over 500 GB | Count, plus how many of them are partitioned |
| Tables with full scans | Count, plus per table: rows read by full scans and their latency (first 200), from `sys` |
| Unused indexes | Count, plus every index with no reads since startup (database, table, index), from `sys`. Indexes whose names start with `fk_` are left out |
| Redundant indexes | Count, plus every redundant index with the index that covers it and both column lists, from `sys` |
| Tables with 40+ secondary indexes | Count, plus every such table with its secondary index count |
| Tables with 800+ columns | Count, plus every such table with its column count |
| Triggers | Count, plus table, trigger name, timing and event (first 200). Trigger bodies are never read |
| Foreign keys | Count, plus table, constraint, columns, referenced table and columns, `ON UPDATE` / `ON DELETE` (first 200). |

Unused indexes and full scans need `performance_schema`; when it is off, both
are marked as not measured and not run.

## Privileges

Create a dedicated user:

```sql
CREATE USER 'collector'@'%' IDENTIFIED BY 'choose-a-strong-password';
GRANT PROCESS, SELECT ON *.* TO 'collector'@'%';
-- Optional, shows primary / replica role in [4] Server info and lets a
-- time-series run chart replication lag on a replica:
GRANT REPLICATION CLIENT ON *.* TO 'collector'@'%';
```

| Part | Privileges |
|---|---|
| Snapshot and time series | `PROCESS` |
| Schema audit | `SELECT` on `*.*`, `sys.*`, `performance_schema.*` |
| Security audit | `SELECT` on `mysql.user`, `mysql.global_grants`, `mysql.role_edges`, `mysql.component` |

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
| `--redact` | Hash the server host name, the connection host and the security audit's account hosts in JSON, file and folder names, and strip SQL text, client host/user and row data from deadlock and foreign-key captures |
| `--attach=PID-OR-DIR` | Return to a running sampler or a saved session |

Environment: `MYSQL_PWD`, `MYSQL_HOST`, `NO_COLOR`, `MC_QUERY_TIMEOUT_SEC`.

## Safety

- Read-only: only `SELECT`, `SHOW` and status queries; each session sets only
  its own `max_execution_time`.
- Audits never run on their own.
- `--redact` hashes the server host name (`hostname`, `report_host` and
  where it appears in other variable values), the connection host and the
  security audit's account hosts, and removes SQL text, client host/user and
  row data from deadlock and foreign-key captures. Other values that can name
  a host, such as `bind_address`, are kept: inspect the bundle before you
  share it.
- `--redact` does not hide database, table, index or column names: the schema
  audit lists them, and digest text in top queries can contain them.
- Avoid `MYSQL_PWD` on shared hosts: it is visible in the process list.
