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

// PROTOTYPE: shared normalizer + renderer for SELECT, parameterized by a
// small grammar. See plan-report.md.

import 'package:collection/collection.dart';

import '../typed_sql.dart';

/// The dialect-specific parts of rendering a SELECT.
abstract class SelectGrammar {
  /// Quote a table name.
  String tableName(String name);

  /// Render [sql] (a table expression) as the source in `FROM <x> AS alias`.
  String fromSource(String sql);

  /// Set operations rendered natively as `(SELECT ..) OP (SELECT ..)`.
  /// If `false`, they are rendered as `SELECT * FROM (..) OP SELECT * FROM (..)`
  bool get nativeSetOps;

  /// `SELECT` over a table-like source: with an alias qualifying the columns
  /// (`true`) or with bare column names (`false`).
  bool get qualifyTableColumns;

  /// Render an ORDER BY key with NULLS LAST semantics.
  String orderKey(String expr, Order order);

  /// Render LIMIT / OFFSET, or `null` when there is no range.
  String? limitOffset(int? limit, int offset);

  /// Quote an identifier (column name).
  String escape(String name);
}

/// Flattened form of a stack of `Limit` / `Offset` / `Distinct` / `Where` /
/// `OrderBy` / `SelectFrom` / `GroupBy` clauses on top of a source.
///
/// Note: filters and ordering keep their [ExpressionContext] (the clause
/// itself), because the field resolver is keyed by the clause handle.
final class SelectBlock {
  final QueryClause source;
  final QueryClause? projection; // SelectFromClause | GroupByClause | null
  final bool distinct;
  final int? limit;
  final int offset;
  final List<WhereClause> filters;
  final OrderByClause? order;

  SelectBlock({
    required this.source,
    required this.projection,
    required this.distinct,
    required this.limit,
    required this.offset,
    required this.filters,
    required this.order,
  });
}

/// Written once: unwinds the clause chain (was copy-pasted in 3 dialects).
SelectBlock normalizeSelect(QueryClause q) {
  final ranging = <QueryClause>[];

  loop:
  while (true) {
    switch (q) {
      case LimitClause():
        ranging.add(q);
        q = q.from;
      case OffsetClause():
        ranging.add(q);
        q = q.from;
      default:
        break loop;
    }
  }

  var distinct = false;
  while (q is DistinctClause) {
    distinct = true;
    q = q.from;
  }

  QueryClause? projection;

  if (q is SelectFromClause) {
    projection = q;
    q = q.from;

    loop:
    while (!distinct) {
      switch (q) {
        case LimitClause():
          ranging.add(q);
          q = q.from;
        case OffsetClause():
          ranging.add(q);
          q = q.from;
        default:
          break loop;
      }
    }
  } else if (q is GroupByClause) {
    projection = q;
    q = q.from;
  }

  final range = _RangeTracker();
  for (final q in ranging.reversed) {
    switch (q) {
      case LimitClause(:final limit):
        range.applyLimit(limit);
      case OffsetClause(:final offset):
        range.applyOffset(offset);
      default:
        throw AssertionError('unreachable');
    }
  }

  OrderByClause? order;
  final filters = <WhereClause>[];

  loop:
  while (true) {
    switch (q) {
      case WhereClause():
        filters.add(q);
        q = q.from;

      case OrderByClause() when projection is! GroupByClause:
        // Only the last orderBy clause as any effect
        order ??= q;
        q = q.from;

      default:
        break loop;
    }
  }

  return SelectBlock(
    source: q,
    projection: projection,
    distinct: distinct,
    limit: range.limit,
    offset: range.offset,
    filters: filters,
    order: order,
  );
}

/// Renders expressions. The dialect still owns the exhaustive `Expr` switch.
typedef ExprRenderer<C> = String Function(ExpressionResolver<C> scope, Expr e);

final class SelectRenderer<C> {
  final SelectGrammar grammar;
  final ExprRenderer<C> expr;

  SelectRenderer(this.grammar, this.expr);

  static String _tableAlias(ExpressionResolver r) => 't${r.depth}';
  static List<String> _columnAliases(int n) => List.generate(n, (i) => 'c$i');

  /// Return someting you can use in `SELECT ... FROM <sql>`
  (String sql, List<String> columns) tableExpression(
    ExpressionResolver<C> r,
    QueryClause q,
  ) {
    final g = grammar;
    if (q is TableClause) {
      return (g.tableName(q.name), q.columns);
    }
    if (q is CompositeQueryClause) {
      if (g.nativeSetOps) {
        final (sql, columns) = selectExpression(r, q);
        return ('($sql)', columns);
      }
      final (sql1, columns) = tableExpression(r, q.left);
      final (sql2, _) = tableExpression(r, q.right);
      return (
        '(SELECT * FROM ($sql1) ${_operator(q)} SELECT * FROM ($sql2))',
        columns,
      );
    }
    if (q is JoinClause) {
      final (sql1, columns1) = tableExpression(r, q.from);
      final (sql2, columns2) = tableExpression(r, q.join);

      final a1 = 't${r.depth}_1';
      final a2 = 't${r.depth}_2';

      final ctx = r.withScope(q, [
        ...columns1.map((c) => (a1, c)),
        ...columns2.map((c) => (a2, c)),
      ]);
      final columns = _columnAliases(columns1.length + columns2.length);
      return (
        [
          '(SELECT',
          [
            ...columns1.map((c) => '$a1.${g.escape(c)}'),
            ...columns2.map((c) => '$a2.${g.escape(c)}'),
          ].mapIndexed((i, e) => '$e AS ${columns[i]}').join(', '),
          'FROM $sql1 AS $a1',
          _joinKind(q.type),
          'JOIN $sql2 AS $a2',
          'ON ${expr(ctx, q.on)})',
        ].join(' '),
        columns,
      );
    }

    final (sql, columns) = selectExpression(r, q);
    return ('($sql)', columns);
  }

  /// Return something on the form `SELECT ...`
  (String sql, List<String> columns) selectExpression(
    ExpressionResolver<C> r,
    QueryClause q,
  ) {
    final g = grammar;
    if (q is CompositeQueryClause && g.nativeSetOps) {
      final (sql1, columns) = selectExpression(r, q.left);
      final (sql2, _) = selectExpression(r, q.right);
      return ('($sql1) ${_operator(q)} ($sql2)', columns);
    }
    if (q is TableClause || q is CompositeQueryClause || q is JoinClause) {
      final (sql, columns) = tableExpression(r, q);
      if (g.qualifyTableColumns) {
        final alias = _tableAlias(r);
        return (
          'SELECT ${columns.map((c) => '$alias.${g.escape(c)}').join(', ')} FROM $sql AS $alias',
          columns,
        );
      }
      return (
        'SELECT ${columns.map(g.escape).join(', ')} FROM $sql',
        columns,
      );
    }

    if (q is SelectClause) {
      final columns = _columnAliases(q.expressions.length);
      return (
        [
          'SELECT',
          q.expressions
              .mapIndexed((i, e) => '${expr(r, e)} AS ${columns[i]}')
              .join(', '),
        ].join(' '),
        columns,
      );
    }

    final alias = _tableAlias(r);
    final b = normalizeSelect(q);

    final (sql, columns) = tableExpression(r, b.source);
    final columnsAndAlias = columns.map((c) => (alias, c)).toList();

    final List<String> resultColumns;
    final String selection;
    String? grouping;
    final projection = b.projection;
    if (projection == null) {
      resultColumns = columns;
      selection = columns.map((c) => '$alias.${g.escape(c)}').join(', ');
    } else if (projection case SelectFromClause p) {
      resultColumns = _columnAliases(p.projection.length);
      final ctx = r.withScope(p, columnsAndAlias);
      selection = p.projection
          .mapIndexed((i, e) => '(${expr(ctx, e)}) AS ${resultColumns[i]}')
          .join(', ');
    } else if (projection case GroupByClause gb) {
      resultColumns = _columnAliases(gb.projection.length);
      final ctx = r.withScope(gb, columnsAndAlias);
      selection = gb.projection
          .mapIndexed((i, e) => '(${expr(ctx, e)}) AS ${resultColumns[i]}')
          .join(', ');
      // gb.groupBy is always a prefix of gb.projection
      grouping = gb.groupBy.mapIndexed((i, _) => '${i + 1}').join(', ');
    } else {
      throw AssertionError('unreachable');
    }

    String? ordering;
    final order = b.order;
    if (order != null) {
      final ctx = r.withScope(order, columnsAndAlias);
      ordering = order.orderBy
          .map((key) => g.orderKey(expr(ctx, key.$1), key.$2))
          .join(', ');
    }

    String? where;
    if (b.filters.isNotEmpty) {
      where = b.filters
          .map((w) {
            final ctx = r.withScope(w, columnsAndAlias);
            return '( ${expr(ctx, w.where)} )';
          })
          .join(' AND ');
    }

    final range = g.limitOffset(b.limit, b.offset);
    return (
      [
        'SELECT',
        if (b.distinct) 'DISTINCT',
        selection,
        'FROM',
        '${g.fromSource(sql)} AS $alias',
        if (where != null) 'WHERE $where',
        if (grouping != null) 'GROUP BY $grouping',
        if (ordering != null) 'ORDER BY $ordering',
        ?range,
      ].join(' '),
      resultColumns,
    );
  }
}

String _operator(CompositeQueryClause q) => switch (q) {
  UnionClause() => 'UNION',
  UnionAllClause() => 'UNION ALL',
  IntersectClause() => 'INTERSECT',
  ExceptClause() => 'EXCEPT',
};

String _joinKind(JoinType t) => switch (t) {
  JoinType.inner => 'INNER',
  JoinType.left => 'LEFT',
  JoinType.right => 'RIGHT',
};

final class _RangeTracker {
  int offset = 0;
  int? limit;

  void applyLimit(int value) {
    final l = limit;
    if (l == null || l > value) {
      limit = value;
    }
  }

  void applyOffset(int value) {
    offset += value;
    var l = limit;
    if (l != null) {
      l = l - value;
      if (l < 0) {
        l = 0;
      }
      limit = l;
    }
  }
}

/// Grammars for the three dialects: this is *all* that differs.
final class SqliteSelectGrammar extends SelectGrammar {
  @override
  String tableName(String name) => name; // unquoted (as in the original)
  @override
  String fromSource(String sql) => '($sql)';
  @override
  bool get nativeSetOps => false;
  @override
  bool get qualifyTableColumns => false;
  @override
  String orderKey(String e, Order o) =>
      '$e ${o == Order.descending ? 'DESC' : 'ASC'} NULLS LAST';
  @override
  String? limitOffset(int? limit, int offset) => (offset > 0 || limit != null)
      ? 'LIMIT ${limit ?? -1} OFFSET $offset'
      : null;
  @override
  String escape(String name) => '"${name.replaceAll('"', '""')}"';
}

final class PostgresSelectGrammar extends SqliteSelectGrammar {
  @override
  String tableName(String name) => escape(name);
  @override
  String fromSource(String sql) => sql;
  @override
  String? limitOffset(int? limit, int offset) {
    final parts = [
      if (limit != null) 'LIMIT $limit',
      if (offset != 0) 'OFFSET $offset',
    ];
    return parts.isEmpty ? null : parts.join(' ');
  }
}

final class MysqlSelectGrammar extends PostgresSelectGrammar {
  @override
  bool get nativeSetOps => true;
  @override
  bool get qualifyTableColumns => true;
  @override
  String orderKey(String e, Order o) =>
      '($e IS NULL) ASC, $e ${o == Order.descending ? 'DESC' : 'ASC'}';
  @override
  String escape(String name) => '`$name`';
}
