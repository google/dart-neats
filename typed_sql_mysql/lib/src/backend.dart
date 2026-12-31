// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import 'package:mysql1/mysql1.dart';
import 'package:typed_sql/backend.dart';

import 'adapter.dart';
import 'dialect.dart';

/// Create a MySQL / MariaDB [DatabaseAdapter] that opens connections with
/// [connect].
///
/// [connect] is called for every connection the adapter needs.
DatabaseAdapter mysqlAdapter(Future<MySqlConnection> Function() connect) =>
    mysqlConnectionAdapter(connect);

/// Create an ephemeral MySQL / MariaDB database for testing.
///
/// This connects with admin privileges, creates an empty database
/// `testdb-<uuid>` and returns an adapter for it. When `close` is called the
/// test database is dropped. Defaults are read from `$MYSQL_HOST`,
/// `$MYSQL_PORT`, `$MYSQL_DATABASE`, `$MYSQL_USER` and `$MYSQL_PASSWORD`.
DatabaseAdapter mysqlTestAdapter({
  String? host,
  String? unixSocket,
  int? port,
  String? database,
  String? user,
  String? password,
}) => mysqlTestingAdapter(
  host: host,
  unixSocket: unixSocket,
  port: port,
  database: database,
  user: user,
  password: password,
);

/// [SqlDialect] for talking to a MySQL or MariaDB database.
///
/// Use [functions] to register renderers for plugin functions.
SqlDialect mysqlSqlDialect({
  Map<SqlFunction, FnRenderer> functions = const {},
}) => mysqlDialect(functions);

/// [Backend] for the database reached through [connect].
Backend mysqlBackend(
  Future<MySqlConnection> Function() connect, {
  Map<SqlFunction, FnRenderer> functions = const {},
}) => Backend(mysqlAdapter(connect), mysqlSqlDialect(functions: functions));

/// [Backend] for an ephemeral MySQL / MariaDB test database, see
/// [mysqlTestAdapter].
Backend mysqlTestBackend({
  String? host,
  String? unixSocket,
  int? port,
  String? database,
  String? user,
  String? password,
  Map<SqlFunction, FnRenderer> functions = const {},
}) => Backend(
  mysqlTestAdapter(
    host: host,
    unixSocket: unixSocket,
    port: port,
    database: database,
    user: user,
    password: password,
  ),
  mysqlSqlDialect(functions: functions),
);
