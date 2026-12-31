// Copyright 2025 Google LLC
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

import 'package:meta/meta.dart';
import 'package:test/test.dart';
import 'package:typed_sql/typed_sql.dart';
import 'package:typed_sql_mysql/typed_sql_mysql.dart';
import 'package:typed_sql_postgres/typed_sql_postgres.dart';
import 'package:typed_sql_sqlite/typed_sql_sqlite.dart';

final class TestRunner<T extends Schema> {
  final bool _resetDatabaseForEachTest;

  final _tests =
      <
        ({
          String name,
          FutureOr<void> Function(Database<T> db) fn,
          String? skipSqlite,
          String? skipPostgres,
          String? skipMysql,
        })
      >[];

  final FutureOr<void> Function(Database<T> db)? _setup;
  final FutureOr<void> Function(Database<T> db)? _validate;

  TestRunner({
    bool resetDatabaseForEachTest = true,
    FutureOr<void> Function(Database<T> db)? setup,
    FutureOr<void> Function(Database<T> db)? validate,
  }) : _setup = setup,
       _validate = validate,
       _resetDatabaseForEachTest = resetDatabaseForEachTest;

  @isTest
  void addTest(
    String name,
    FutureOr<void> Function(Database<T> db) fn, {
    String? skipSqlite,
    String? skipPostgres,
    String? skipMysql,
  }) => _tests.add((
    name: name,
    fn: fn,
    skipSqlite: skipSqlite,
    skipPostgres: skipPostgres,
    skipMysql: skipMysql,
  ));

  // Note: These paths are deliberately _relative_ to the current working
  //       directory, which `package:test` sets to the package root.
  //       The path of a unix socket is limited to ~107 characters, see unix(7),
  //       and absolute paths easily exceed this limit in nested checkouts.
  late final String? _getPostgresSocket = () {
    final socketFile = File('.dart_tool/run/postgresql/.s.PGSQL.5432');
    if (socketFile.existsSync()) {
      return socketFile.path;
    }
    return null;
  }();
  late final String? _getMariadbSocket = () {
    final socketFile = File('.dart_tool/run/mariadb/mysqld.sock');
    if (socketFile.existsSync()) {
      return socketFile.path;
    }
    return null;
  }();

  DatabaseAdapter _getPostgres() {
    return postgresTestAdapter(
      unixSocket: _getPostgresSocket,
      port: int.tryParse(Platform.environment['POSTGRES_PORT'] ?? ''),
    );
  }

  DatabaseAdapter _getMariadb() {
    return mysqlTestAdapter(
      unixSocket: _getMariadbSocket,
      port: int.tryParse(Platform.environment['MARIADB_PORT'] ?? ''),
    );
  }

  void run() {
    DatabaseAdapter Function() getSqlite;
    DatabaseAdapter Function() getPostgres;
    DatabaseAdapter Function() getMariadb;

    if (_resetDatabaseForEachTest) {
      getSqlite = sqliteTestAdapter;
      getPostgres = _getPostgres;
      getMariadb = _getMariadb;
    } else {
      late DatabaseAdapter sqlite;
      getSqlite = () => DatabaseAdapter.withNopClose(sqlite);

      late DatabaseAdapter postgres;
      getPostgres = () => DatabaseAdapter.withNopClose(postgres);

      late DatabaseAdapter mariadb;
      getMariadb = () => DatabaseAdapter.withNopClose(mariadb);

      setUpAll(() async {
        sqlite = sqliteTestAdapter();
        postgres = _getPostgres();
        mariadb = _getMariadb();
      });
      tearDownAll(() async {
        await sqlite.close();
        await postgres.close();
        await mariadb.close();
      });
    }

    for (final testcase in _tests) {
      test('${testcase.name} (variant: sqlite)', () async {
        if (testcase.skipSqlite != null) {
          markTestSkipped(testcase.skipSqlite!);
          return;
        }

        final adapter = DatabaseAdapter.withLogging(
          getSqlite(),
          printOnFailure,
        );
        final db = Database<T>(Backend(adapter, sqliteSqlDialect()));

        try {
          if (_setup != null) {
            await _setup(db);
          }

          await testcase.fn(db);

          if (_validate != null) {
            await _validate(db);
          }
        } finally {
          await adapter.close();
        }
      });
    }

    for (final testcase in _tests) {
      test('${testcase.name} (variant: postgres)', () async {
        if (testcase.skipPostgres != null) {
          markTestSkipped(testcase.skipPostgres!);
          return;
        }

        final adapter = DatabaseAdapter.withLogging(
          getPostgres(),
          printOnFailure,
        );
        final db = Database<T>(Backend(adapter, postgresSqlDialect()));

        try {
          if (_setup != null) {
            await _setup(db);
          }

          await testcase.fn(db);

          if (_validate != null) {
            await _validate(db);
          }
        } finally {
          await adapter.close(force: true);
        }
      });
    }

    for (final testcase in _tests) {
      test('${testcase.name} (variant: mariadb)', () async {
        if (testcase.skipMysql != null) {
          markTestSkipped(testcase.skipMysql!);
          return;
        }

        final adapter = DatabaseAdapter.withLogging(
          getMariadb(),
          printOnFailure,
        );
        final db = Database<T>(Backend(adapter, mysqlSqlDialect()));

        try {
          if (_setup != null) {
            await _setup(db);
          }

          await testcase.fn(db);

          if (_validate != null) {
            await _validate(db);
          }
        } finally {
          await adapter.close(force: true);
        }
      });
    }
  }
}
