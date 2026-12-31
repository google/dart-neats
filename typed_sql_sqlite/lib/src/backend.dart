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

import 'package:typed_sql/backend.dart';

import 'adapter.dart';
import 'dialect.dart';

/// Create an SQLite3 [DatabaseAdapter] from [uri].
///
/// The [uri] must be given in [SQLite3 URI format][1], such as
/// `file://path/to/database.db`.
///
/// The adapter relies on [`package:sqlite3`][2], which requires the dynamic
/// library to be available on the system, or manually specified, see
/// [manually providing sqlite3 libraries][3].
///
/// > [!WARNING]
/// > Do not use `:memory:`, the [DatabaseAdapter] **must** be able to open
/// > concurrent connections. For testing consider using [sqliteTestAdapter].
/// > If you want an in-memory database, use _shared-cache_ with
/// > [URI filename][1], such as: `file:memdb1?mode=memory&cache=shared`.
///
/// [1]: https://www.sqlite.org/uri.html
/// [2]: https://pub.dev/packages/sqlite3
/// [3]: https://pub.dev/packages/sqlite3#manually-providing-sqlite3-libraries
DatabaseAdapter sqliteAdapter(Uri uri) => sqlite3Adapter(uri);

/// Create an SQLite in-memory database for testing.
///
/// You can create multiple databases at the same time, and they will not
/// interfere with each other. When `close` is called the memory is released,
/// and any data stored in the database is gone.
DatabaseAdapter sqliteTestAdapter() =>
    DatabaseAdapter.fromFuture(_sqliteTestAdapter());

Future<DatabaseAdapter> _sqliteTestAdapter() async {
  final u = Uri.parse('file:inmemory-${uuid()}?mode=memory&cache=shared');
  return sqlite3Adapter(u);
}

/// [SqlDialect] for talking to an SQLite3 database.
///
/// Use [functions] to register renderers for plugin functions.
SqlDialect sqliteSqlDialect({
  Map<SqlFunction, FnRenderer> functions = const {},
}) => sqliteDialect(functions);

/// [Backend] for the SQLite3 database at [uri], see [sqliteAdapter].
Backend sqliteBackend(
  Uri uri, {
  Map<SqlFunction, FnRenderer> functions = const {},
}) => Backend(sqliteAdapter(uri), sqliteSqlDialect(functions: functions));

/// [Backend] for a fresh in-memory SQLite3 database, see [sqliteTestAdapter].
Backend sqliteTestBackend({
  Map<SqlFunction, FnRenderer> functions = const {},
}) => Backend(sqliteTestAdapter(), sqliteSqlDialect(functions: functions));
