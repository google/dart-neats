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
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:typed_sql/backend.dart';

final _coreMysql = FunctionTable({
  CoreFunctions.startsWith: (c, a) =>
      'INSTR(${c.expr(a[0])}, ${c.expr(a[1])}) <=> 1',
  CoreFunctions.endsWith: (c, a) =>
      'INSTR(REVERSE(${c.expr(a[0])}), REVERSE(${c.expr(a[1])})) <=> 1',
});

SqlDialect mysqlDialect([Map<SqlFunction, FnRenderer> functions = const {}]) =>
    _MysqlSqlDialect(_coreMysql.extend(functions));

String _literal(dynamic value) => switch (value) {
  null => 'NULL',
  true => 'TRUE',
  false => 'FALSE',
  int i => i.toString(),
  double d => d.toString(),
  String s => _escapeStringLiteral(s),
  DateTime d =>
    "TIMESTAMP  '${d.toUtc().toIso8601String().replaceFirst('T', ' ').replaceAll('Z', '')}'",
  Uint8List b =>
    "X'${b.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}'",
  JsonValue j =>
    '(${_escapeStringLiteral(json.encode(normalizeJson(j.value)))})',
  _ => throw UnsupportedError('Unable to encode "$value" as a literal'),
};

/// Escapes a string literal for safe inlining into MySQL/MariaDB queries.
/// Assumes standard MySQL behavior (NO_BACKSLASH_ESCAPES is OFF).
String _escapeStringLiteral(String input) {
  // Fast Path
  var needsEscaping = false;
  for (var i = 0; i < input.length; i++) {
    final codeUnit = input.codeUnitAt(i);
    // 39 = '  | 34 = "  | 92 = \  | 0 = \x00
    // 10 = \n | 13 = \r | 26 = \x1A
    if (codeUnit == 39 ||
        codeUnit == 92 ||
        codeUnit == 0 ||
        codeUnit == 10 ||
        codeUnit == 13 ||
        codeUnit == 26 ||
        codeUnit == 34) {
      needsEscaping = true;
      break;
    }
  }

  if (!needsEscaping) {
    return "'$input'";
  }

  final buffer = StringBuffer();
  buffer.write("'");

  for (var i = 0; i < input.length; i++) {
    final char = input[i];
    switch (char) {
      case '\x00':
        buffer.write(r'\0');
        break;
      case '\n':
        buffer.write(r'\n');
        break;
      case '\r':
        buffer.write(r'\r');
        break;
      case '\\':
        buffer.write(r'\\');
        break;
      case "'":
        buffer.write(r"\'");
        break;
      case '"':
        buffer.write(r'\"');
        break;
      case '\x1A':
        buffer.write(r'\Z');
        break;
      default:
        buffer.write(char);
    }
  }

  buffer.write("'");
  return buffer.toString();
}

final class _MysqlSqlDialect extends SqlDialect {
  final FunctionTable functions;
  _MysqlSqlDialect(this.functions);

  @override
  List<SqlFunction> missingFunctions([
    Iterable<SqlFunction> required = CoreFunctions.all,
  ]) => functions.missing(required);

  @override
  ScriptSqlTask createTables(List<CreateTableStatement> statements) {
    final resolver = ExpressionResolver(PlainSqlContext(functions));
    final sqlStatements = [
      ...statements.map((table) {
        final resolvedColumnDefinitions = table.columns.map((c) {
          final o =
              c.overrides.lastWhereOrNull((o) => o.dialect == 'mysql') ??
              c.overrides.lastWhereOrNull((o) => o.dialect == null);
          return (
            name: c.name,
            sqlType: o?.columnType ?? c.type.sqlType,
            isNotNull: c.isNotNull,
            autoIncrement: c.autoIncrement,
            defaultValue: c.defaultValue,
            defaultValueOverride: o?.defaultValue,
            collation: o?.collation,
          );
        }).toList();

        final indexedColumnNames = {
          ...table.primaryKey,
          ...table.unique.expand((u) => u),
          ...table.foreignKeys.expand((fk) => fk.columns),
          ...table.indexes.expand((idx) => idx.columns),
        }.toSet();
        final indexedTextColumns = resolvedColumnDefinitions.where(
          (c) => indexedColumnNames.contains(c.name) && c.sqlType == 'TEXT',
        );
        if (indexedTextColumns.isNotEmpty) {
          final c = indexedTextColumns.first;
          throw ArgumentError(
            'Column \'${c.name}\' in table \'${table.tableName}\' cannot be '
            'of type TEXT because it is used in a key constraint. MySQL '
            'does not support indexing full TEXT columns. Consider using an '
            '"@SqlOverride(dialect: \'mysql\', columnType: \'VARCHAR(255)\')" '
            'annotation on the field to specify an indexable type.',
          );
        }

        return [
          'CREATE TABLE ${escape(table.tableName)} (',
          [
            // Columns
            ...resolvedColumnDefinitions.map((c) {
              final defaultValue = c.defaultValue;
              return [
                escape(c.name),
                c.sqlType,
                if (c.collation != null) 'COLLATE ${c.collation}',
                if (c.isNotNull) 'NOT NULL',
                if (c.defaultValueOverride != null)
                  'DEFAULT ${c.defaultValueOverride}'
                else if (defaultValue != null)
                  'DEFAULT ${resolver.expr(defaultValue)}',
                if (c.autoIncrement) 'AUTO_INCREMENT',
              ].join(' ');
            }),
            // Primary key (composite)
            'PRIMARY KEY (${table.primaryKey.map(escape).join(', ')})',
            // Unique constraints - MySQL uses UNIQUE KEY syntax
            ...table.unique.map(
              (u) => 'UNIQUE KEY (${u.map(escape).join(', ')})',
            ),
          ].map((l) => '  $l').join(',\n'),
          ')',
        ].join('\n');
      }),
      ...statements.expand((table) {
        return table.foreignKeys.map(
          (fk) => <String>[
            'ALTER TABLE ${escape(table.tableName)}',
            'ADD',
            'CONSTRAINT ${escape(foreignKeyConstraintName(table, fk))}',
            'FOREIGN KEY (${fk.columns.map(escape).join(', ')})',
            'REFERENCES ${escape(fk.referencedTable)}',
            '(${fk.referencedColumns.map(escape).join(', ')})',
            defaultReferentialActionClause(
              onDelete: fk.onDelete,
              onUpdate: fk.onUpdate,
            ),
          ].join(' '),
        );
      }),
      // Indexes are emitted as separate statements after the tables.
      ...statements.expand((table) => createIndexStatements(table, escape)),
    ];
    return ScriptSqlTask(sqlStatements.toList());
  }

  @override
  SqlTask insertInto(InsertStatement statement) {
    final resolver = ExpressionResolver(StatmentContext(functions));

    if (statement.onConflict != null) {
      throw UnsupportedError('mysql does not support ON CONFLICT clauses');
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
            'INSERT INTO ${escape(statement.table)}',
            '(${columns.map(escape).join(', ')})',
            'VALUES (${values.map(resolver.expr).join(', ')})',
            if (returnProjection != null) 'RETURNING $returnProjection',
          ].join(' '),
          resolver.context.parameters,
        );
      case BulkValuesSource(:final columns, :final columnValues):
        final N = columns.length;
        final placeholders = List<Object?>.generate(N, (_) => Object());
        final sql = [
          'INSERT INTO ${escape(statement.table)}',
          '(${columns.map(escape).join(', ')})',
          'VALUES (${placeholders.map(resolver.context.addParameter).join(', ')})',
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
/// Example: 'my string' -> '`my string`'
///
/// Throws if [name] cannot be safely escaped.
String escape(String name) => '`$name`'; // TODO: escape `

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
    switch (value) {
      case bool _:
        parameters.add(value);
        final index = parameters.length;
        return 'CAST(?$index AS SIGNED)';
      case int _:
        parameters.add(value);
        final index = parameters.length;
        return 'CAST(?$index AS SIGNED)';
      case double _:
        parameters.add(value);
        final index = parameters.length;
        return 'CAST(?$index AS DOUBLE)';
      case Uint8List _:
        parameters.add(value);
        final index = parameters.length;
        return 'CAST(?$index AS BINARY)';
      case DateTime _:
        parameters.add(value.toUtc());
        final index = parameters.length;
        return 'CAST(?$index AS DATETIME)';
      case String _:
        parameters.add(value);
        final index = parameters.length;
        return 'CAST(?$index AS CHAR)';
    }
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
  String get tableAlias1 => 't${depth}_1';
  String get tableAlias2 => 't${depth}_2';

  SelectRenderer<SqlContext> get _select =>
      SelectRenderer(MysqlSelectGrammar(), (r, e) => r.expr(e));

  (String sql, List<String> columns) selectExpression(QueryClause q) =>
      _select.selectExpression(this, q);

  String _call(CallExpression e) {
    final render = context.functions[e.function];
    if (render == null) {
      throw UnsupportedError(
        '${e.function} is not supported on '
        'mysql',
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
    ExpressionBlobDecodeUtf8(:final value) =>
      'CONVERT(${expr(value)} USING utf8mb4)',
    ExpressionBlobSublist(:final value, :final start, :final length) =>
      'CAST(SUBSTRING(${expr(value)}, ${expr(start)} + 1 ${length != null ? ', ${expr(length)}' : ''}) AS BINARY)',
    ExpressionBlobConcat(left: final l, right: final r) =>
      'CAST(CONCAT(${expr(l)}, ${expr(r)}) AS BINARY)',
    final ExpressionNumDivide e =>
      '( CAST(${expr(e.left)} AS DOUBLE) ${e.operator} ${expr(e.right)} )',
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
    SumExpression<int>(:final value) =>
      'CAST(COALESCE(SUM(${expr(value)}), 0.0) AS SIGNED)',
    SumExpression<num>(:final value) =>
      'CAST(COALESCE(SUM(${expr(value)}), 0.0) AS DOUBLE)',
    // database driver can't read DECIMAL so we cast to DOUBLE
    AvgExpression(:final value) => 'CAST(AVG(${expr(value)}) AS DOUBLE)',
    MinExpression<Comparable>(:final value) => 'MIN(${expr(value)})',
    MaxExpression<Comparable>(:final value) => 'MAX(${expr(value)})',
    CountAllExpression() => 'COUNT(*)',
    OrElseExpression<T>(:final value, :final orElse) =>
      'COALESCE(${expr(value)}, ${expr(orElse)})',
    NotNullExpression<T>(:final value) => expr(value),
    // We need CAST true|false TO BOOLEAN to work for JSON extraction!
    CastExpression(:final Expr<String?> value, type: ColumnType.boolean) =>
      'CASE LOWER(${expr(value)}) WHEN \'true\' THEN 1 WHEN \'false\' THEN 0 ELSE CAST(${expr(value)} AS SIGNED) END',
    final CastExpression e => 'CAST(${expr(e.value)} AS ${e.type.sqlCastType})',
    EncodedCustomDataTypeExpression(:final value) => expr(value),
    CurrentTimestampExpression _ => 'UTC_TIMESTAMP()',
    ExpressionJsonRef e => extractJsonRef(e),
    ExpressionJsonExtract(:final value) =>
      'CASE WHEN JSON_TYPE(${expr(value)}) = \'NULL\' THEN NULL ELSE JSON_UNQUOTE(${expr(value)}) END',
  };

  String extractJsonRef(ExpressionJsonRef ref) {
    final (root, path) = _compileJsonPath(ref);
    return 'JSON_EXTRACT(${expr(root)}, ${_escapeStringLiteral(path)})';
  }

  /// Recursively builds the root expression and the MySQL JSON path string.
  (Expr<JsonValue?>, String) _compileJsonPath(ExpressionJsonRef ref) {
    switch (ref) {
      case ExpressionJsonRefRoot(:final value):
        return (value, r'$');

      case ExpressionJsonRefKey(:final value, :final key):
        final (root, path) = _compileJsonPath(value);
        // MySQL requires double quotes for keys with spaces, dots, etc.
        // We strictly quote all keys for safety.
        return (root, '$path.${_escapeJsonPathKey(key)}');

      case ExpressionJsonRefIndex(:final value, :final index):
        final (root, path) = _compileJsonPath(value);
        return (root, '$path[$index]');
    }
  }

  String _escapeJsonPathKey(String key) {
    // Simple identifier check: strictly alphanumeric + underscore
    if (RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*$').hasMatch(key)) {
      return key;
    }
    // Escape backslash first, then quote.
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
    ExpressionIsNotDistinctFrom() => '<=>',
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
      c.codec.sqlTypes['mysql'] ??
          (throw UnsupportedError('$this has no mysql mapping')),
    ColumnType<Uint8List> _ => 'BLOB',
    ColumnType<bool> _ => 'BOOLEAN',
    ColumnType<DateTime> _ => 'DATETIME(6)',
    ColumnType<int> _ => 'BIGINT',
    ColumnType<double> _ => 'DOUBLE',
    ColumnType<String> _ => 'TEXT',
    ColumnType<JsonValue> _ => 'JSON',
    ColumnType<Null> _ => throw AssertionError(
      'Null type cannot be used as column type',
    ),
  };

  String get sqlCastType => switch (this) {
    CodecColumnType _ => 'CHAR',
    ColumnType<Uint8List> _ => 'BINARY',
    ColumnType<bool> _ => 'SIGNED',
    ColumnType<DateTime> _ => 'DATETIME',
    ColumnType<int> _ => 'SIGNED',
    ColumnType<double> _ => 'DOUBLE',
    ColumnType<String> _ => 'CHAR',
    ColumnType<JsonValue> _ => 'CHAR',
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
