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

part of 'typed_sql.dart';

sealed class SqlStatement {}

final class CreateTableStatement extends SqlStatement {
  final String tableName;
  final List<String> primaryKey;
  final List<
    ({
      String name,
      ColumnType type,
      bool isNotNull,
      Expr<Object>? defaultValue,
      bool autoIncrement,
      List<
        ({
          String? dialect,
          String? columnType,
          String? defaultValue,
          String? collation,
        })
      >
      overrides,
    })
  >
  columns;
  final List<List<String>> unique;
  final List<ForeignKeyDefinition> foreignKeys;
  final List<IndexDefinition> indexes;

  CreateTableStatement._({
    required this.tableName,
    required this.primaryKey,
    required this.columns,
    required this.unique,
    required this.foreignKeys,
    required this.indexes,
  });
}

final class SelectStatement extends SqlStatement {
  final QueryClause query;

  /// Row-level lock to acquire on the selected rows, if any.
  final RowLock? lock;

  SelectStatement._(this.query, {this.lock});
}

/// Row-level lock to acquire when fetching rows.
///
/// Locks are held until the end of the enclosing transaction, use them only
/// inside [Database.transact]. Outside a transaction the lock is released
/// immediately.
///
/// > [!NOTE]
/// > SQLite does not support row locks and throws [UnsupportedError].
/// > Databases reject locks on queries that don't map result rows to table
/// > rows (`groupBy`, `distinct`, `union`, `intersect`, `except`, or the
/// > nullable side of an outer join). `NOWAIT` and `SKIP LOCKED` require
/// > MySQL 8.0+, and MariaDB does not support the `forShare*` modes.
enum RowLock {
  /// Lock the selected rows for update, using `FOR UPDATE`.
  ///
  /// Prevents other transactions from updating, deleting or locking the rows.
  forUpdate,

  /// Lock the selected rows for sharing, using `FOR SHARE`.
  ///
  /// Prevents other transactions from updating or deleting the rows, but allows
  /// other shared locks.
  forShare,

  /// Like [forUpdate], but fails immediately instead of waiting if a row is
  /// already locked (`FOR UPDATE NOWAIT`).
  forUpdateNoWait,

  /// Like [forUpdate], but skips rows that are already locked
  /// (`FOR UPDATE SKIP LOCKED`).
  forUpdateSkipLocked,

  /// Like [forShare], but fails immediately instead of waiting if a row is
  /// already locked (`FOR SHARE NOWAIT`).
  forShareNoWait,

  /// Like [forShare], but skips rows that are already locked
  /// (`FOR SHARE SKIP LOCKED`).
  forShareSkipLocked,
}

final class InsertStatement extends SqlStatement {
  final String table;
  final ValuesSource values;
  final ConflictClause? onConflict;
  final ReturningClause? returning;

  InsertStatement._(
    this.table,
    this.values,
    this.onConflict,
    this.returning,
  );
}

/// Source of values in an [InsertStatement].
sealed class ValuesSource {
  List<String> get columns;
}

/// Source of values for an [InsertStatement] that inserts a single row from
/// [Expr] objects.
final class ExprValuesSource extends ValuesSource {
  @override
  final List<String> columns;
  final List<Expr> values;

  ExprValuesSource._(this.columns, this.values);
}

/// Source of values for an [InsertStatement] that inserts multiple rows from
/// a list of values for each column.
final class BulkValuesSource extends ValuesSource {
  @override
  final List<String> columns;
  final List<ColumnType> types;

  /// A list with values for each column.
  ///
  /// The `j` row for `columns[i]` has the value `columnValues[i][j]`.
  final List<Iterable<Object?>> columnValues;

  BulkValuesSource._(this.columns, this.types, this.columnValues);
}

sealed class ConflictClause {
  final List<String> conflictTarget;

  ConflictClause._(this.conflictTarget);
}

final class DoNothingOnConflictClause extends ConflictClause {
  DoNothingOnConflictClause._(super.conflictTarget) : super._();
}

final class UpdateOnConflictClause extends ConflictClause
    implements ExpressionContext {
  @override
  final Object _handle;

  final TableClause table;
  final ExpressionContext excluded;
  final List<String> columns;
  final List<Expr> values;
  final Expr<bool?> where;

  UpdateOnConflictClause._(
    this._handle,
    super.conflictTarget,
    this.table,
    this.excluded,
    this.columns,
    this.values,
    this.where,
  ) : super._();
}

final class ReturningClause implements ExpressionContext {
  @override
  final Object _handle;
  final List<String> columns;
  final List<Expr> _projection;

  Iterable<Expr> get projection => _projection.expand((e) => e._explode());

  ReturningClause._(this._handle, this.columns, this._projection);
}

final class UpdateStatement extends SqlStatement implements ExpressionContext {
  @override
  final Object _handle;
  final TableClause table;
  final List<String> columns;
  final List<Expr> values;
  final QueryClause where;
  final ReturningClause? returning;

  UpdateStatement._(
    this.table,
    this.columns,
    this.values,
    this._handle,
    this.where,
    this.returning,
  );
}

final class DeleteStatement extends SqlStatement {
  final TableClause table;
  final QueryClause where;
  final ReturningClause? returning;

  DeleteStatement._(this.table, this.where, this.returning);
}
