# Database metrics collectors

Read-only collectors that connect to a database server, read its diagnostic
data and package everything into one `.tar.gz` bundle you can send for
review. They never write to the server and never run DDL.

| Database | Collector | Tested on | Client needed |
|---|---|---|---|
| MySQL | [`shell/mysql/mysql_collector.sh`](shell/mysql/) | MySQL 8.0, 8.4, 9.7, 26.10, Percona Server, RDS, Aurora, Cloud SQL | `mysql` |
| MariaDB | [`shell/mariadb/mariadb_collector.sh`](shell/mariadb/) | MariaDB 10.6, 10.11, 11.4, 11.8, 12.3, 13.0, 13.1 | `mysql` |
| MongoDB | [`shell/mongodb/mongodb_collector.sh`](shell/mongodb/) | MongoDB 6.0, 7.0, 8.0, 9.0, Atlas | `mongosh` |
| PostgreSQL | [`shell/postgres/`](shell/postgres/) | planned | — |

Each folder has its own README with modes, privileges, options and the
contents of the bundle.

## Why these collectors?

Database performance troubleshooting often starts with collecting information from multiple sources, database status variables, configuration settings, operating system metrics and performance statistics.

These open-source collectors simplify that process by gathering relevant diagnostic information into a structured, portable archive that can be reviewed by DBAs and database performance specialists.

The goal is to make database diagnostics easier, more consistent and repeatable.

**Key principles:**

- **Read-only collection:** Collect diagnostic information without modifying database structures or data.
- **Lightweight:** Gather relevant information without introducing unnecessary overhead.
- **Portable:** Package collected information into a compressed archive for easy transfer and analysis.
- **Transparent:** Open-source scripts that allow you to inspect what is being collected.
- **Practical:** Designed for database health checks, performance troubleshooting and configuration reviews.

## Typical use cases

The collectors can be used in different database administration and performance assessment scenarios:

- **Database health checks:** Gather information needed to evaluate database configuration, workload and overall health.
- **Performance troubleshooting:** Collect metrics and diagnostic information to investigate performance bottlenecks.
- **Configuration reviews:** Review database settings and identify potential configuration improvements.
- **Periodic assessments:** Repeat data collection over time to understand workload patterns and identify changes.
- **Expert analysis:** Prepare diagnostic data for review by internal DBA teams or external database performance specialists.

The collected data can be analyzed manually, integrated into your own diagnostic workflows or shared with database experts for further evaluation.

## Requirements

- Linux environment with Bash.
- Network connectivity to the database server.
- Appropriate database client installed (`mysql` or `mongosh`).
- Database credentials with the required read-only privileges.

See the database-specific README files for detailed requirements.

## Quick start

```bash
git clone https://github.com/databasespa/collectors
cd collectors

./shell/mysql/mysql_collector.sh        # MySQL
./shell/mariadb/mariadb_collector.sh    # MariaDB
./shell/mongodb/mongodb_collector.sh    # MongoDB
```

Each collector is a single file. You can also copy just the one you need to
a host that can reach the database and run it there. Started without options,
it asks for the connection details and opens a menu.

## Implementations

```
shell/    bash collectors (current)
go/       planned
```

Every implementation of a collector writes the same bundle format, so a
bundle reads the same whichever version produced it.

## Safety and privacy

The collectors are designed to minimize their impact on production database environments.

- **Read-only:** Database collection uses read-only operations and does not modify application data or database structures.
- **Optional audits:** Security and schema audits are executed only when explicitly selected.
- **Data redaction:** The `--redact` option hashes host names (and MongoDB replica-set names) and strips SQL text, client host/user and row data from deadlock and foreign-key captures before you share a diagnostic bundle.
- **Transparent collection:** The scripts are open source, allowing you to inspect exactly what is collected.

Always review the contents of a diagnostic bundle before sharing it, especially when working with production environments or sensitive infrastructure.

## License

Copyright 2026 Database SPA.

Licensed under the [Apache License, Version 2.0](LICENSE). You may use,
modify and redistribute the collectors, including commercially, as long as
you keep the license and the [NOTICE](NOTICE) file.


## Need help analyzing your database?

These collectors are part of the Database Spa open-source toolkit.

If you need help interpreting the collected metrics, identifying performance bottlenecks, reviewing database configuration or improving database reliability, check out our professional database health checks and performance reviews.

**Website:** https://databasespa.net/

**Sample Health Check Report:** https://databasespa.net/sample-report
