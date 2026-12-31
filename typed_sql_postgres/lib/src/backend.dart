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

import 'dart:async';
import 'dart:io';

import 'package:postgres/postgres.dart';
import 'package:typed_sql/backend.dart';

import 'adapter.dart';
import 'dialect.dart';

/// Create a Postgres [DatabaseAdapter] using [pool].
///
/// Calling `close` on the returned [DatabaseAdapter] will close [pool].
DatabaseAdapter postgresPoolAdapter(Pool<void> pool) => postgresAdapter(pool);

/// [SqlDialect] for talking to a PostgreSQL database.
///
/// Use [functions] to register renderers for plugin functions.
SqlDialect postgresSqlDialect({
  Map<SqlFunction, FnRenderer> functions = const {},
}) => postgresDialect(functions);

/// [Backend] for the PostgreSQL database behind [pool].
Backend postgresBackend(
  Pool<void> pool, {
  Map<SqlFunction, FnRenderer> functions = const {},
}) => Backend(
  postgresPoolAdapter(pool),
  postgresSqlDialect(functions: functions),
);

/// Create an ephemeral postgres database for testing.
///
/// This assumes that a postgres server is running and admin priviledges are
/// available when connecting with:
///  * [host], read from `$PGHOST` if `null`, and defaults to `'127.0.0.1'`,
///  * [unixSocket], path of a unix socket to connect to, instead of [host]
///    and [port]. Only one of [host] and [unixSocket] can be given,
///  * [port], read from `$PGPORT` if `null`, and defaults to `5432`,
///  * [database], read from `$PGDATABASE` if `null`, and defaults to
///    `'postgres'`,
///  * [user], read from `$PGUSER` if `null`, and defaults to `'postgres'`,
///  * [password], read from `$PGPASSWORD` if `null`, and defaults to
///    `'postgres'`.
///
/// This will connect to postgres, use `CREATE DATABASE "testdb-<uuid>"` to
/// create an empty database for testing, and return a [DatabaseAdapter] for
/// that database. When `close` is called the test database will be deleted.
///
/// You can launch a postgres database for local testing with:
/// ```sh
/// docker run \
///   -ti --rm \
///   -e POSTGRES_PASSWORD=postgres \
///   -p 127.0.0.1:5432:5432 \
///   postgres:17
/// ```
DatabaseAdapter postgresTestAdapter({
  String? host,
  String? unixSocket,
  int? port,
  String? database,
  String? user,
  String? password,
}) => DatabaseAdapter.fromFuture(
  _postgresTestAdapter(
    host: host,
    unixSocket: unixSocket,
    port: port,
    database: database,
    user: user,
    password: password,
  ),
);

/// [Backend] for an ephemeral postgres test database, see
/// [postgresTestAdapter].
Backend postgresTestBackend({
  String? host,
  String? unixSocket,
  int? port,
  String? database,
  String? user,
  String? password,
  Map<SqlFunction, FnRenderer> functions = const {},
}) => Backend(
  postgresTestAdapter(
    host: host,
    unixSocket: unixSocket,
    port: port,
    database: database,
    user: user,
    password: password,
  ),
  postgresSqlDialect(functions: functions),
);

Future<DatabaseAdapter> _postgresTestAdapter({
  String? host,
  String? unixSocket,
  int? port,
  String? database,
  String? user,
  String? password,
}) async {
  if (host != null && unixSocket != null) {
    throw ArgumentError(
      'Only one of `host` and `unixSocket` can be specified',
    );
  }
  if (host == null && unixSocket == null) {
    // `PGHOST` holds a path when connecting over a unix socket, this is the
    // convention used by `libpq` and friends.
    final pghost = Platform.environment['PGHOST'];
    if (pghost != null && isSocketPath(pghost)) {
      unixSocket = pghost;
    } else {
      host = pghost ?? '127.0.0.1';
    }
  }
  port ??= int.tryParse(Platform.environment['PGPORT'] ?? '') ?? 5432;
  database ??= Platform.environment['PGDATABASE'] ?? 'postgres';
  user ??= Platform.environment['PGUSER'] ?? 'postgres';
  password ??= Platform.environment['PGPASSWORD'] ?? 'postgres';

  // Note: `unixSocket` may be a _relative path_, see unix(7).
  final address = unixSocket ?? host!;
  final isUnixSocket = unixSocket != null;

  final admin = Pool<Never>.withEndpoints([
    Endpoint(
      host: address,
      port: port,
      database: database,
      username: user,
      password: password,
      isUnixSocket: isUnixSocket,
    ),
  ], settings: const PoolSettings(sslMode: SslMode.disable));

  final testdb = 'testdb-${uuid()}';

  await admin.execute('CREATE DATABASE "$testdb"');

  final pool = Pool<Never>.withEndpoints([
    Endpoint(
      host: address,
      port: port,
      database: testdb,
      username: user,
      password: password,
      isUnixSocket: isUnixSocket,
    ),
  ], settings: const PoolSettings(sslMode: SslMode.disable));

  var closing = false;
  final closed = Completer<void>();
  final adapter = postgresAdapter(pool);
  return DatabaseAdapter.withOnClose(adapter, ({required bool force}) async {
    try {
      await adapter.close(force: force);
    } finally {
      if (!closing) {
        closing = true;
        closed.complete(() async {
          try {
            await admin.execute('DROP DATABASE "$testdb" WITH (FORCE)');
          } finally {
            try {
              await admin.close(force: true);
            } finally {
              try {
                await pool.close(force: true);
              } catch (e) {
                // ignore
              }
            }
          }
        }());
      }
    }

    return await closed.future;
  });
}
