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

import 'dart:convert' show json;
import 'dart:typed_data' show Uint8List;

import 'package:collection/collection.dart';
import 'package:typed_sql/backend.dart';

final _coreSqlite = FunctionTable({
  CoreFunctions.startsWith: (c, a) =>
      '( ${c.expr(a[0])} GLOB ${c.expr(a[1])} || \'*\' )',
  CoreFunctions.endsWith: (c, a) =>
      '( ${c.expr(a[0])} GLOB \'*\' || ${c.expr(a[1])} )',
});

SqlDialect sqliteDialect([Map<SqlFunction, FnRenderer> functions = const {}]) =>
    _Sqlite(_coreSqlite.extend(functions));

String _literal(Object? value) => switch (value) {
  null => 'NULL',
  true => 'TRUE',
  false => 'FALSE',
  int i => i.toString(),
  double d => d.toString(),
  String s => _escapeStringLiteral(s),
  DateTime d => '\'${d.toUtc().toIso8601String()}\'',
  JsonValue j =>
    'jsonb(${_escapeStringLiteral(json.encode(normalizeJson(j.value)))})',
  Uint8List b =>
    "x'${b.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}'",
  _ => throw UnsupportedError('Unable to encode "$value" as a literal'),
};

/// Escapes a string literal for safe inlining into SQLite queries.
String _escapeStringLiteral(String input) {
  // 1. Fast Path: Scan for characters that require handling.
  var needsEscaping = false;
  for (var i = 0; i < input.length; i++) {
    final codeUnit = input.codeUnitAt(i);
    // 39 = Single Quote (')
    // 0  = Null Byte (\x00)
    if (codeUnit == 39 || codeUnit == 0) {
      needsEscaping = true;
      break;
    }
  }
  if (!needsEscaping) {
    return "'$input'";
  }
  final sanitized = input.replaceAll('\x00', '');
  return "'${sanitized.replaceAll("'", "''")}'";
}

final class _Sqlite extends SqlDialect {
  final FunctionTable functions;
  _Sqlite(this.functions);

  @override
  List<SqlFunction> missingFunctions([
    Iterable<SqlFunction> required = CoreFunctions.all,
  ]) => functions.missing(required);

  @override
  ScriptSqlTask createTables(List<CreateTableStatement> statements) {
    final resolver = ExpressionResolver(PlainSqlContext(functions));
    final sqlStatements = [
      ...statements.map((table) {
        return [
          'CREATE TABLE ${escape(table.tableName)} (',
          [
            // Columns
            ...table.columns.map((c) {
              final o =
                  c.overrides.lastWhereOrNull((o) => o.dialect == 'sqlite') ??
                  c.overrides.lastWhereOrNull((o) => o.dialect == null);

              final isPrimaryKey =
                  table.primaryKey.contains(c.name) &&
                  table.primaryKey.length == 1;

              if (c.autoIncrement &&
                  table.primaryKey.contains(c.name) &&
                  table.primaryKey.length > 1) {
                throw UnsupportedError(
                  'Sqlite does not support AUTOINCREMENT in composite primary keys',
                );
              }

              final defaultValue = c.defaultValue;
              return [
                escape(c.name),
                o?.columnType ?? c.type.sqlType,
                if (c.isNotNull) 'NOT NULL',
                if (isPrimaryKey) 'PRIMARY KEY',
                if (c.autoIncrement && isPrimaryKey) 'AUTOINCREMENT',
                if (c.autoIncrement && !isPrimaryKey)
                  'GENERATED ALWAYS AS (rowid) STORED',
                if (o?.defaultValue != null)
                  'DEFAULT ${o!.defaultValue}'
                else if (defaultValue != null)
                  'DEFAULT (${resolver.expr(defaultValue)})',
                if (o?.collation != null) 'COLLATE ${o!.collation}',
              ].join(' ');
            }),
            // Primary key
            if (table.primaryKey.length > 1)
              'PRIMARY KEY (${table.primaryKey.map(escape).join(', ')})',
            // Unique constraints
            ...table.unique.map(
              (u) => 'UNIQUE (${u.map(escape).join(', ')})',
            ),
            // Foreign keys
            ...table.foreignKeys.map(
              (fk) => <String>[
                'CONSTRAINT ${escape(foreignKeyConstraintName(table, fk))}',
                'FOREIGN KEY (${fk.columns.map(escape).join(', ')})',
                'REFERENCES ${escape(fk.referencedTable)}',
                '(${fk.referencedColumns.map(escape).join(', ')})',
                defaultReferentialActionClause(
                  onDelete: fk.onDelete,
                  onUpdate: fk.onUpdate,
                ),
              ].join(' '),
            ),
          ].map((l) => '  $l').join(',\n'),
          ')',
        ].join('\n');
      }),
      // Indexes are emitted as separate statements after the tables.
      ...statements.expand((table) => createIndexStatements(table, escape)),
    ];
    return ScriptSqlTask(sqlStatements);
  }

  @override
  SqlTask insertInto(InsertStatement statement) {
    final resolver = ExpressionResolver(StatmentContext(functions));
    final alias = resolver.tableAlias;

    String? conflictClause;
    switch (statement.onConflict) {
      case final DoNothingOnConflictClause c:
        conflictClause = [
          'ON CONFLICT',
          '(${c.conflictTarget.map(escape).join(', ')})',
          'DO NOTHING',
        ].join(' ');
      case final UpdateOnConflictClause c when c.columns.isEmpty:
        // `DO UPDATE SET` requires at least one column, using `DO NOTHING` as no-op.
        conflictClause = [
          'ON CONFLICT',
          '(${c.conflictTarget.map(escape).join(', ')})',
          'DO NOTHING',
        ].join(' ');
      case final UpdateOnConflictClause c:
        final r = resolver
            .withScope(
              c,
              c.table.columns.map((c) => (alias, c)).toList(),
            )
            .withScope(
              c.excluded,
              c.table.columns.map((c) => ('excluded', c)).toList(),
            );
        conflictClause = [
          'ON CONFLICT',
          '(${c.conflictTarget.map(escape).join(', ')})',
          'DO UPDATE SET',
          c.columns
              .mapIndexed(
                (i, column) => '${escape(column)} = (${r.expr(c.values[i])})',
              )
              .join(', '),
          if (c.where != Expr.true$) 'WHERE ${r.expr(c.where)}',
        ].join(' ');
      case null:
      // do nothing
    }

    String? returnProjection;
    final returning = statement.returning;
    if (returning != null) {
      final r = resolver.withScope(
        returning,
        returning.columns.map((c) => (null, c)).toList(),
      );
      returnProjection = returning.projection.map(r.expr).join(', ');
    }

    switch (statement.values) {
      case ExprValuesSource(:final columns, :final values):
        return SingleSqlTask(
          [
            'INSERT INTO ${escape(statement.table)} AS $alias',
            if (columns.isEmpty)
              'DEFAULT VALUES'
            else ...[
              '(${columns.map(escape).join(', ')})',
              'VALUES (${values.map(resolver.expr).join(', ')})',
            ],
            ?conflictClause,
            if (returnProjection != null) 'RETURNING $returnProjection',
          ].join(' '),
          resolver.context.parameters,
        );
      case BulkValuesSource(:final columns, :final columnValues):
        final N = columns.length;
        final placeholders = List<Object?>.generate(N, (_) => Object());
        final sql = [
          'INSERT INTO ${escape(statement.table)} AS $alias',
          if (columns.isEmpty)
            'DEFAULT VALUES'
          else ...[
            '(${columns.map(escape).join(', ')})',
            'VALUES (${placeholders.map(resolver.context.addParameter).join(', ')})',
          ],
          ?conflictClause,
          if (returnProjection != null) 'RETURNING $returnProjection',
        ].join(' ');
        final params = resolver.context.parameters;
        final placeholderIndexes = List.generate(
          N,
          (i) => params.indexOf(placeholders[i]),
        );
        return PipelinedSqlTask(
          sql,
          IterableZip(columnValues).map((row) {
            final rowParams = params.toList(growable: false);
            for (var i = 0; i < N; i++) {
              rowParams[placeholderIndexes[i]] = row[i];
            }
            return rowParams;
          }),
        );
    }
  }

  @override
  SqlTask update(UpdateStatement statement) {
    final resolver = ExpressionResolver(StatmentContext(functions));
    final a1 = resolver.tableAlias1;
    final a2 = resolver.tableAlias2;

    final (sql, _) = resolver.selectExpression(statement.where);

    String? returnProjection;
    final returning = statement.returning;
    if (returning != null) {
      final r = resolver.withScope(
        returning,
        returning.columns.map((c) => (null, c)).toList(),
      );
      returnProjection = returning.projection.map(r.expr).join(', ');
    }

    final r = resolver.withScope(
      statement,
      statement.table.columns.map((c) => (a1, c)).toList(),
    );

    return SingleSqlTask(
      [
        'UPDATE ${escape(statement.table.name)} AS $a1',
        'SET',
        statement.columns
            .mapIndexed(
              (i, column) =>
                  '${escape(column)} = (${r.expr(statement.values[i])})',
            )
            .join(', '),
        'WHERE EXISTS (SELECT TRUE FROM ($sql) AS $a2 WHERE',
        statement.table.primaryKey
            .map((f) => '$a1.${escape(f)} = $a2.${escape(f)}')
            .join(' AND '),
        ')',
        if (returnProjection != null) 'RETURNING $returnProjection',
      ].join(' '),
      resolver.context.parameters,
    );
  }

  @override
  SqlTask delete(DeleteStatement statement) {
    final resolver = ExpressionResolver(StatmentContext(functions));
    final a1 = resolver.tableAlias1;
    final a2 = resolver.tableAlias2;

    final (sql, _) = resolver.selectExpression(statement.where);

    String? returnProjection;
    final returning = statement.returning;
    if (returning != null) {
      final r = resolver.withScope(
        returning,
        returning.columns.map((c) => (null, c)).toList(),
      );
      returnProjection = returning.projection.map(r.expr).join(', ');
    }

    return SingleSqlTask(
      [
        'DELETE FROM ${escape(statement.table.name)} AS $a1',
        'WHERE EXISTS (SELECT TRUE FROM ($sql) AS $a2 WHERE',
        statement.table.primaryKey
            .map((f) => '$a1.${escape(f)} = $a2.${escape(f)}')
            .join(' AND '),
        ')',
        if (returnProjection != null) 'RETURNING $returnProjection',
      ].join(' '),
      resolver.context.parameters,
    );
  }

  @override
  SqlTask select(
    SelectStatement statement,
  ) {
    final resolver = ExpressionResolver(StatmentContext(functions));
    final (sql, columns) = resolver.selectExpression(statement.query);
    return SingleSqlTask(sql, resolver.context.parameters);
  }
}

/// Escape [name] for use as identifier in SQL.
///
/// Example: 'my string' -> '"my string"'
///
/// Throws if [name] cannot be safely escaped.
String escape(String name) => '"${name.replaceAll('"', '""')}"';

abstract class SqlContext {
  final FunctionTable functions;
  SqlContext(this.functions);
  String addParameter(Object? value);
}

final class StatmentContext extends SqlContext {
  StatmentContext(super.functions);
  final parameters = <Object?>[];

  @override
  String addParameter(Object? value) {
    parameters.add(value);
    final index = parameters.length;
    return '?$index';
  }
}

final class PlainSqlContext extends SqlContext {
  PlainSqlContext(super.functions);
  final parameters = <Object?>[];

  @override
  String addParameter(Object? value) => _literal(value);
}

extension on ExpressionResolver<SqlContext> {
  String get tableAlias => 't$depth';
  String get tableAlias1 => 't${depth}_1';
  String get tableAlias2 => 't${depth}_2';

  SelectRenderer<SqlContext> get _select =>
      SelectRenderer(SqliteSelectGrammar(), (r, e) => r.expr(e));

  (String sql, List<String> columns) selectExpression(QueryClause q) =>
      _select.selectExpression(this, q);

  String _call(CallExpression e) {
    final render = context.functions[e.function];
    if (render == null) {
      throw UnsupportedError(
        '${e.function} is not supported on '
        'sqlite',
      );
    }
    return render(_FnCtx(this, e.type), e.args);
  }

  String resolveField<T>(FieldExpression<T> field) {
    final (alias, column) = resolve(field);
    if (alias == null) {
      return escape(column);
    }
    return '$alias.${escape(column)}';
  }

  String expr<T>(Expr<T> e) => switch (e) {
    CallExpression<T>() => _call(e),
    FieldExpression<T>() => resolveField(e),
    SubQueryExpression<T>(:final query) => '(${selectExpression(query).$1})',
    LiteralExpression<CustomDataType?>(value: final value) => _literal(
      value?.toDatabase(),
    ),
    LiteralExpression<T>(value: final value, type: final CodecColumnType t) =>
      _literal(t.encodeOrNull(value)),
    LiteralExpression<T>(value: final value) => _literal(value),
    ValueExpression<CustomDataType?>(value: final value) =>
      context.addParameter(
        value?.toDatabase(),
      ),
    ValueExpression<T>(value: final value, type: final CodecColumnType t) =>
      context.addParameter(t.encodeOrNull(value)),
    ValueExpression<T>(value: final value) => context.addParameter(value),
    ExpressionBlobLength(:final value) => 'LENGTH(${expr(value)})',
    ExpressionBlobToHex(:final value) => 'HEX(${expr(value)})',
    ExpressionBlobDecodeUtf8(:final value) => 'CAST(${expr(value)} AS TEXT)',
    ExpressionBlobSublist(:final value, :final start, :final length) =>
      'SUBSTR(${expr(value)}, ${expr(start)} + 1 ${length != null ? ', ${expr(length)}' : ''})',
    ExpressionBlobConcat(:final left, :final right) =>
      'CAST(${expr(left)} || ${expr(right)} AS BLOB)',
    final ExpressionNumDivide e =>
      '( CAST(${expr(e.left)} AS REAL) ${e.operator} ${expr(e.right)} )',
    final BinaryOperationExpression e =>
      '( ${expr(e.left)} ${e.operator} ${expr(e.right)} )',
    ExpressionIsTrue(value: final value) => '( ${expr(value)} ) IS TRUE',
    ExpressionIsFalse(value: final value) => '( ${expr(value)} ) IS FALSE',
    ExpressionBoolNot<bool?>(value: final value) => '( NOT ${expr(value)} )',
    ExpressionStringIsEmpty(value: final value) => '( ${expr(value)} = \'\' )',
    ExpressionStringLength(value: final value) => 'LENGTH( ${expr(value)} )',
    ExpressionStringLike(value: final value, pattern: final pattern) =>
      '( ${expr(value)} LIKE ${context.addParameter(pattern)} )',
    ExpressionStringContains(value: final value, needle: final needle) =>
      '( INSTR( ${expr(value)} , ${expr(needle)} ) > 0 )',
    ExpressionStringToUpperCase(value: final value) =>
      'UPPER( ${expr(value)} )',
    ExpressionStringToLowerCase(value: final value) =>
      'LOWER( ${expr(value)} )',
    RowExpression<Row>() => throw AssertionError(
      'RowExpression exist in a context where they are rendered',
    ),
    ExistsExpression(:final query) => 'EXISTS (${selectExpression(query).$1})',
    SumExpression<num>(:final value) =>
      'TOTAL(${expr(value)})', // We'll need to use COALESCE(SUM(a), 0.0) in postgres!
    AvgExpression(:final value) => 'AVG(${expr(value)})',
    MinExpression<Comparable>(:final value) => 'MIN(${expr(value)})',
    MaxExpression<Comparable>(:final value) => 'MAX(${expr(value)})',
    CountAllExpression() => 'COUNT(*)',
    OrElseExpression<T>(:final value, :final orElse) =>
      'COALESCE(${expr(value)}, ${expr(orElse)})',
    NotNullExpression<T>(:final value) => expr(value),
    final CastExpression e => 'CAST(${expr(e.value)} AS ${e.type.sqlType})',
    EncodedCustomDataTypeExpression(:final value) => expr(value),
    CurrentTimestampExpression _ => 'strftime(\'%Y-%m-%dT%H:%M:%SZ\', \'now\')',
    ExpressionJsonRef e => extractJsonRef(e),
    ExpressionJsonExtract(:final ExpressionJsonRef value) =>
      extractJsonRefAsText(value),
    ExpressionJsonExtract(:final value) =>
      'json_extract(${expr(value)}, \'\$\')',
  };

  String extractJsonRef(ExpressionJsonRef ref) {
    final (root, path) = jsonPath(ref);
    // There is no way to follow a JSON Path from JSONB and get JSONB in sqlite.
    // There is jsonb_extract, but it returns scalars as raw values instead of
    // JSONB, so we can't use that here.
    //
    // This follows the JSON Path returns string encoded JSON and then
    // re-encodes as JSONB.
    return 'jsonb(${expr(root)} -> ${_escapeStringLiteral(path)})';
  }

  String extractJsonRefAsText(ExpressionJsonRef ref) {
    final (root, path) = jsonPath(ref);
    // This is an efficient implementation of ExpressionJsonExtract for
    // ExpressionJsonRef, since ExpressionJsonRef otherwise has to be converted
    // to JSON string and then re-encoded as JSONB.
    return '(${expr(root)} ->> ${_escapeStringLiteral(path)})';
  }

  /// Get root and path from [ref].
  (Expr<JsonValue?>, String) jsonPath(ExpressionJsonRef ref) {
    switch (ref) {
      case ExpressionJsonRefRoot(:final value):
        return (value, r'$');
      case ExpressionJsonRefKey(:final value, :final key):
        final (root, path) = jsonPath(value);
        return (root, '$path.${_escapeJsonPathKey(key)}');
      case ExpressionJsonRefIndex(:final value, :final index):
        final (root, path) = jsonPath(value);
        return (root, '$path[$index]');
    }
  }

  String _escapeJsonPathKey(String key) {
    if (RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*$').hasMatch(key)) {
      return key;
    }
    // Escape backslash first, then quote
    final escaped = key.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
    return '"$escaped"';
  }
}

extension on BinaryOperationExpression {
  String get operator => switch (this) {
    // TODO: Consider if some sort of type hierachy could possibly make this
    //       even smarter.
    ExpressionBoolAnd() => 'AND',
    ExpressionBoolOr() => 'OR',
    ExpressionEquals() => '=',
    ExpressionNotEquals() => '<>',
    ExpressionIsNotDistinctFrom() => 'IS NOT DISTINCT FROM',
    ExpressionLessThan() => '<',
    ExpressionLessThanOrEqual() => '<=',
    ExpressionGreaterThan() => '>',
    ExpressionGreaterThanOrEqual() => '>=',
    ExpressionNumAdd<num>() => '+',
    ExpressionNumSubtract<num>() => '-',
    ExpressionNumMultiply<num>() => '*',
    ExpressionNumDivide<num>() => '/',
    ExpressionBlobConcat() => throw AssertionError(
      'ExpressionBlobConcat must be explicitly handled',
    ),
  };
}

extension on ColumnType {
  String get sqlType => switch (this) {
    CodecColumnType c =>
      c.codec.sqlTypes['sqlite'] ??
          (throw UnsupportedError('$this has no sqlite mapping')),
    ColumnType<Uint8List> _ => 'BLOB',
    ColumnType<bool> _ => 'BOOLEAN',
    ColumnType<DateTime> _ => 'DATETIME',
    ColumnType<int> _ => 'INTEGER',
    ColumnType<double> _ => 'REAL',
    ColumnType<String> _ => 'TEXT',
    ColumnType<JsonValue> _ => 'JSONB',
    ColumnType<Null> _ => throw AssertionError(
      'Null type cannot be used as column type',
    ),
  };
}

final class _FnCtx implements FnContext {
  final ExpressionResolver<SqlContext> _r;
  @override
  final ColumnType type;
  _FnCtx(this._r, this.type);

  @override
  String expr(Expr e) => _r.expr(e);
  @override
  String param(Object? value) => _r.context.addParameter(value);
  @override
  String literal(Object? value) => _literal(value);
}
