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

import 'package:test/test.dart';
import 'package:typed_sql/src/adapter/adapter.dart';
import 'package:typed_sql/src/dialect/mysql_dialect.dart';
import 'package:typed_sql/typed_sql.dart';
import 'model.dart';

/// Adapter that records the SQL of every query, and returns no rows.
final class _RecordingAdapter extends DatabaseAdapter {
  final queries = <String>[];

  @override
  Stream<RowReader> query(String sql, List<Object?> params) {
    queries.add(sql);
    return const Stream.empty();
  }

  @override
  Future<void> close({bool force = false}) async {}

  @override
  Future<QueryResult> execute(String sql, List<Object?> params) =>
      throw UnimplementedError();

  @override
  Future<void> script(String sql) => throw UnimplementedError();

  @override
  Future<T> transact<T>(Future<T> Function(DatabaseTransaction tx) fn) =>
      throw UnimplementedError();
}

void main() {
  final suffixes = {
    null: '',
    RowLock.forUpdate: ' FOR UPDATE',
    RowLock.forShare: ' FOR SHARE',
    RowLock.forUpdateNoWait: ' FOR UPDATE NOWAIT',
    RowLock.forUpdateSkipLocked: ' FOR UPDATE SKIP LOCKED',
    RowLock.forShareNoWait: ' FOR SHARE NOWAIT',
    RowLock.forShareSkipLocked: ' FOR SHARE SKIP LOCKED',
  };

  final dialects = {
    'postgres': SqlDialect.postgres,
    'mysql': mysqlDialect,
  };

  for (final MapEntry(key: name, value: dialect) in dialects.entries) {
    group('$name lock SQL', () {
      late _RecordingAdapter adapter;
      late Database<LockDb> db;

      setUp(() {
        adapter = _RecordingAdapter();
        db = Database<LockDb>(adapter, dialect());
      });

      for (final MapEntry(key: lock, value: suffix) in suffixes.entries) {
        test('$lock', () async {
          // The lock suffix is appended to the unlocked query.
          await db.items.fetch();
          final plain = adapter.queries.removeLast();

          await db.items.fetch(lock: lock);
          await db.items.stream(lock: lock).toList();
          await db.items.orderBy((i) => [(i.id, .ascending)]).fetch(lock: lock);
          await db.items.select((i) => (i.id, i.name)).fetch(lock: lock);
          await db.items
              .select((i) => (id: i.id, name: i.name))
              .fetch(lock: lock);
          await db.items.byKey(1).fetch(lock: lock);
          await db.items
              .select((i) => (i.id, i.name))
              .first
              .fetchOrNulls(lock: lock);

          expect(adapter.queries, hasLength(7));
          expect(adapter.queries.first, '$plain$suffix');
          for (final sql in adapter.queries) {
            expect(sql, endsWith(suffix));
            if (lock != null) {
              expect('FOR '.allMatches(sql), hasLength(1));
            }
          }
        });
      }

      test('lock follows LIMIT and OFFSET', () async {
        await db.items.offset(2).limit(1).fetch(lock: RowLock.forUpdate);
        expect(
          adapter.queries.single,
          matches(r'LIMIT 1 OFFSET 2 FOR UPDATE$'),
        );
      });
    });
  }

  test('sqlite throws UnsupportedError', () async {
    final db = Database<LockDb>(_RecordingAdapter(), SqlDialect.sqlite());
    await expectLater(
      db.items.fetch(lock: RowLock.forUpdate),
      throwsA(isA<UnsupportedError>()),
    );
    await db.items.fetch(); // no lock: fine
  });
}
