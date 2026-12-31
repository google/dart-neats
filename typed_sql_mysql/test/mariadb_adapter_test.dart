// test/adapter/mysql_adapter_test.dart
import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:typed_sql/backend.dart';
import 'package:typed_sql_mysql/typed_sql_mysql.dart';

// Helper to wait for stream results
extension on Stream<RowReader> {
  Future<List<List<Object?>>> toIntStr() async =>
      (await toList()).map((row) => [row.readInt(), row.readString()]).toList();
}

// Note: deliberately a _relative_ path, the path of a unix socket is limited
//       to ~107 characters, see unix(7).
final String? _getMariadbSocket = () {
  for (final path in [
    '.dart_tool/run/mariadb/mysqld.sock',
    '../typed_sql/.dart_tool/run/mariadb/mysqld.sock',
  ]) {
    if (File(path).existsSync()) {
      return path;
    }
  }
  return null;
}();

void main() {
  late final DatabaseAdapter adapter;

  setUp(() async {
    adapter = mysqlTestAdapter(
      unixSocket: _getMariadbSocket,
      port: int.tryParse(Platform.environment['MARIADB_PORT'] ?? ''),
    );
  });

  tearDown(() async {
    await adapter.close();
  });

  test('create table, insert and select, drop table', () async {
    await adapter.execute('CREATE TABLE users (id INT, name TEXT)', []);

    await adapter.execute(
      'INSERT INTO users (id, name) VALUES (?1, ?2)',
      [1, 'Alice'],
    );

    final result = await adapter
        .query(
          'SELECT id, name FROM users',
          [],
        )
        .toIntStr();
    check(result).deepEquals([
      [1, 'Alice'],
    ]);

    await adapter.execute('DROP TABLE users', []);
  });
}
