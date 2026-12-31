## 0.2.0-wip
 * **Breaking**: the SQLite, PostgreSQL and MySQL/MariaDB backends moved to
   `package:typed_sql_sqlite`, `package:typed_sql_postgres` and
   `package:typed_sql_mysql`. `package:typed_sql` no longer depends on the
   database drivers.
 * **Breaking**: `Database` is created from a `Backend`:
   `Database<T>(sqliteBackend(uri))`. The previous `Database(adapter, dialect)`
   is available as `Database.custom`.
 * **Breaking**: removed `DatabaseAdapter.sqlite3`, `.postgres`,
   `.sqlite3TestDatabase`, `.postgresTestDatabase` and `SqlDialect.sqlite`,
   `.postgres`, use the backend packages instead.
 * Added `package:typed_sql/extension.dart` for plugins (function table,
   `CodecColumnType`) and `package:typed_sql/backend.dart` for backends.
 * A `CustomDataType` class may declare `static const sqlType =
   CodecColumnType(...)` to control its SQL type, encoding and decoding.
 * The SELECT renderer is shared between dialects.

## 0.1.14
 * Support `upsertValue` as a shortcut to `insertValue` + `onConflict` + `update`.
 * Support `upsert` as a shortcut to `insert` + `onConflict` + `update`.
 * Added `unixSocket` option to `DatabaseAdapter.postgresTestDatabase`, allowing
   a _relative path_ to be used when connecting over a unix socket.

## 0.1.13
 * Support `CREATE INDEX` DDLs through `@Index` annotations.

## 0.1.12
 * Fixed code generator bug that affected `onConflict` clauses with non-default naming.

## 0.1.11
 * Allow nullable boolean in `.where(...)` clauses.
 * Allow nullable boolean in JOIN `.on(...)` conditions.
 * Support for combining `Expr<bool?>` expressions.
 * `.equals` / `.equalsValue` return `Expr<bool?>`, following SQL semantics.
 * **Breaking change**:
   * removed `.notEquals` and `.notEqualsValue` methods from nullable expressions

## 0.1.10
 * Introduce `.insertValue` which automatically wraps with `toExpr()`, but is
   unfortunately unable to insert _default value_ for nullable fields that
   have a default value other than `NULL`.
 * Introduce `.insert(..).onConflict(..).update(..).where(..).returning(..)`
   enabling upsert-style inserts.
 * Introduce `.insertValuesMapped(..)` for bulk-inserts.
 * Improve performance by using string literals for JSON path expressions in
   generated SQL.
 * Introduce `@SqlOverride` annotation for overriding:
    * Column type,
    * Column name,
    * Default naming convention,
    * Collation, or,
    * Default value expression.

## 0.1.9
 * Fix constraint name generation for `FOREIGN KEY` DDLs.

## 0.1.8
 * Set `PRAGMA foreign_keys = ON;` on all sqlite connections.
 * Use classes in generated files.
 * Add constraint name to `FOREIGN KEY` DDLs.
 * Support `ON DELETE` and `ON UPDATE` actions (e.g. `CASCADE`).

## 0.1.7
 * Removed the debug use of `package:test` from mysql adapter.

## 0.1.6
 * Fixed dependencies in `pubspec.yaml`.

## 0.1.5
 * Upgraded `package:build` dependency to allow `>=3.0.0 <5.0.0`.
 * Added check for a `Row` class not included in the `build.yaml` sources.
 * Support for `@DefaultValue(0)` on fields of type `double` (with value being
   cast during code generation).
 * Initial support for `JSONB` columns with `JsonValue` wrapper.

## 0.1.4
 * Upgraded dependencies (incl. `package:analyzer`).

## 0.1.3
 * Added `TransactionAbortedException.toString()` to render the `reason` when
   printing an exception.
 * Fix postgres support for `DateTime.utc(0)`, which must be encoded as 'BC'
   suffixed date-time.
 * Escaping table names in queries.
 * Fix `.update` / `.delete` for tables with composite primary keys.

## 0.1.2
 * Support for _composite foreign keys_ using the `@ForeignKey` annotation.
 * Extension methods for joining table using _foreign keys_.

## 0.1.1
 * Fixed build issues where it's unable to resolve `CustomDataType`.

## 0.1.0

Initial version.
