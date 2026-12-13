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

## Safety

- Read-only: status, configuration and metadata queries only.
- The security and schema audits run only when you pick them.
- `--redact` hashes host names before you share a bundle.

## License

Copyright 2026 Database SPA.

Licensed under the [Apache License, Version 2.0](LICENSE). You may use,
modify and redistribute the collectors, including commercially, as long as
you keep the license and the [NOTICE](NOTICE) file.
