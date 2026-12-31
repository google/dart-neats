# typed_sql_testing

Shared test infrastructure for `package:typed_sql` and its backends.

`TestRunner` registers a test once and runs it against SQLite, PostgreSQL and
MariaDB. Databases are expected on the unix sockets created by
`typed_sql/tool/run_test_databases.sh` (or `POSTGRES_PORT` / `MARIADB_PORT`).

This package is for internal use and is not published.
