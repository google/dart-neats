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

import 'package:test/test.dart';
import 'package:typed_sql/typed_sql.dart';
import '../testrunner.dart';
import 'model.dart';

void main() {
  final r = TestRunner<LockDb>(
    setup: (db) async {
      await db.createTables();
      await db.items.insertValue(name: 'a').execute();
    },
  );

  void addLockTests(
    String name,
    List<RowLock> locks, {
    String? skipPostgres,
    String? skipMysql,
  }) {
    r.addTest(
      'fetch with $name',
      (db) async {
        await db.transact(() async {
          for (final lock in locks) {
            expect(await db.items.fetch(lock: lock), hasLength(1));
            expect(
              await db.items
                  .where((i) => i.id.equalsValue(1))
                  .first
                  .fetch(
                    lock: lock,
                  ),
              isNotNull,
            );
            expect(
              await db.items.select((i) => (i.name,)).fetch(lock: lock),
              ['a'],
            );
          }
        });
      },
      skipSqlite: 'SQLite does not support row locks',
      skipPostgres: skipPostgres,
      skipMysql: skipMysql,
    );

    r.addTest(
      'lock on stream, ordered, multi-column and record queries ($name)',
      (db) async {
        await db.transact(() async {
          for (final lock in locks) {
            expect(await db.items.stream(lock: lock).toList(), hasLength(1));

            expect(
              await db.items
                  .orderBy((i) => [(i.id, .ascending)])
                  .fetch(
                    lock: lock,
                  ),
              hasLength(1),
            );
            expect(
              await db.items
                  .orderBy((i) => [(i.id, .ascending)])
                  .stream(lock: lock)
                  .toList(),
              hasLength(1),
            );

            expect(
              await db.items.select((i) => (i.id, i.name)).fetch(lock: lock),
              [(1, 'a')],
            );

            expect(
              await db.items
                  .select((i) => (id: i.id, name: i.name))
                  .fetch(lock: lock),
              [(id: 1, name: 'a')],
            );
            expect(
              await db.items
                  .select((i) => (id: i.id, name: i.name))
                  .stream(lock: lock)
                  .toList(),
              [(id: 1, name: 'a')],
            );

            expect(
              await db.items
                  .where((i) => i.id.equalsValue(1))
                  .select((i) => (i.id, i.name))
                  .first
                  .fetchOrNulls(lock: lock),
              (1, 'a'),
            );
            expect(
              await db.items
                  .where((i) => i.id.equalsValue(42))
                  .select((i) => (i.id, i.name))
                  .first
                  .fetchOrNulls(lock: lock),
              (null, null),
            );
            expect(
              await db.items
                  .where((i) => i.id.equalsValue(42))
                  .first
                  .fetch(lock: lock),
              isNull,
            );
          }
        });
      },
      skipSqlite: 'SQLite does not support row locks',
      skipPostgres: skipPostgres,
      skipMysql: skipMysql,
    );
  }

  addLockTests(
    'all lock modes',
    RowLock.values,
    skipMysql: 'MariaDB does not support FOR SHARE',
  );
  addLockTests(
    'update lock modes',
    [
      RowLock.forUpdate,
      RowLock.forUpdateNoWait,
      RowLock.forUpdateSkipLocked,
    ],
    skipPostgres: 'covered by all lock modes',
  );

  r.addTest(
    'locked rows can be updated in the same transaction',
    (db) async {
      await db.transact(() async {
        final item = await db.items.byKey(1).fetch(lock: RowLock.forUpdate);
        expect(item, isNotNull);
        await db.items
            .where((i) => i.id.equalsValue(1))
            .update((i, set) => set(name: toExpr('b')))
            .execute();
        expect(await db.items.fetch(lock: .forUpdate), hasLength(1));
      });
      expect((await db.items.fetch()).single.name, 'b');
    },
    skipSqlite: 'SQLite does not support row locks',
  );

  /// Runs [fn] while another transaction holds a `FOR UPDATE` lock on item 1.
  ///
  /// The lock is released after [fn] completes (or throws).
  Future<void> withLockedRow(
    Database<LockDb> db,
    Future<void> Function() fn,
  ) async {
    final locked = Completer<void>();
    final release = Completer<void>();
    final holder = db.transact(() async {
      await db.items.byKey(1).fetch(lock: RowLock.forUpdate);
      locked.complete();
      await release.future;
    });
    try {
      await locked.future;
      await fn();
    } finally {
      release.complete();
      await holder;
    }
  }

  r.addTest(
    'forUpdateNoWait fails when the row is locked by another transaction',
    (db) async {
      await withLockedRow(db, () async {
        await expectLater(
          db.transact(() async {
            await db.items.fetch(lock: RowLock.forUpdateNoWait);
          }),
          throwsA(isA<Exception>()),
        );
      });
      // Succeeds once the lock has been released.
      await db.transact(() async {
        expect(
          await db.items.fetch(lock: RowLock.forUpdateNoWait),
          hasLength(1),
        );
      });
    },
    skipSqlite: 'SQLite does not support row locks',
    // The server replies with error 1205 immediately, but package:mysql1 never
    // completes the prepared statement when it fails with a lock error.
    skipMysql: 'package:mysql1 hangs on lock errors of prepared statements',
  );

  r.addTest(
    'forUpdateSkipLocked skips rows locked by another transaction',
    (db) async {
      await db.items.insertValue(name: 'b').execute();
      await withLockedRow(db, () async {
        await db.transact(() async {
          final rows = await db.items.fetch(lock: RowLock.forUpdateSkipLocked);
          expect(rows.map((i) => i.name), ['b']);
        });
      });
    },
    skipSqlite: 'SQLite does not support row locks',
  );

  r.addTest(
    'forUpdate blocks until the other transaction releases the lock',
    (db) async {
      var acquired = false;
      late Future<void> waiter;
      await withLockedRow(db, () async {
        // Reads without a lock are not blocked.
        expect(await db.items.fetch(), hasLength(1));

        waiter = db.transact(() async {
          await db.items.byKey(1).fetch(lock: RowLock.forUpdate);
          acquired = true;
        });
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(acquired, isFalse);
      });
      await waiter.timeout(const Duration(seconds: 10));
      expect(acquired, isTrue);
    },
    skipSqlite: 'SQLite does not support row locks',
  );

  r.addTest(
    'fetch with lock throws on SQLite',
    (db) async {
      await expectLater(
        db.items.fetch(lock: RowLock.forUpdate),
        throwsA(isA<UnsupportedError>()),
      );
    },
    skipPostgres: 'only SQLite',
    skipMysql: 'only SQLite',
  );

  r.addTest(
    'stream and fetchOrNulls with lock throw on SQLite',
    (db) async {
      await expectLater(
        db.items.stream(lock: RowLock.forShare).toList(),
        throwsA(isA<UnsupportedError>()),
      );
      await expectLater(
        db.items
            .select((i) => (i.id, i.name))
            .first
            .fetchOrNulls(lock: RowLock.forShare),
        throwsA(isA<UnsupportedError>()),
      );
    },
    skipPostgres: 'only SQLite',
    skipMysql: 'only SQLite',
  );

  r.run();
}
