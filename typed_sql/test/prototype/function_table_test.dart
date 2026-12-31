// PROTOTYPE (stage 3): a function defined outside core, with per-dialect
// renderers, plus table validation.
import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:typed_sql/extension.dart';
import 'package:typed_sql/typed_sql.dart';
import 'package:typed_sql_mysql/typed_sql_mysql.dart';
import 'package:typed_sql_postgres/typed_sql_postgres.dart';
import 'package:typed_sql_sqlite/typed_sql_sqlite.dart';

abstract final class _S extends Schema {}

const repeatFn = SqlFunction('example.string.repeat');

extension on Expr<String> {
  Expr<String> repeat(Expr<int> n) =>
      CallExpression<String>(repeatFn, [this, n], ColumnType.text);
}

final functions = <String, Map<SqlFunction, FnRenderer>>{
  // SQLite has no REPEAT: needs code, not a template.
  'sqlite': {
    repeatFn: (c, a) =>
        "REPLACE(HEX(ZEROBLOB(${c.expr(a[1])})), '00', ${c.expr(a[0])})",
  },
  'postgres': {
    repeatFn: (c, a) =>
        'REPEAT(${c.expr(a[0])}, CAST(${c.expr(a[1])} AS INTEGER))',
  },
  'mysql': {repeatFn: (c, a) => 'REPEAT(${c.expr(a[0])}, ${c.expr(a[1])})'},
};

void main() {
  final variants =
      <
        String,
        (
          DatabaseAdapter Function(),
          SqlDialect Function(Map<SqlFunction, FnRenderer>),
        )
      >{
        'sqlite': (
          sqliteTestAdapter,
          (f) => sqliteSqlDialect(functions: f),
        ),
        'postgres': (
          () => postgresTestAdapter(
            unixSocket: '.dart_tool/run/postgresql/.s.PGSQL.5432',
          ),
          (f) => postgresSqlDialect(functions: f),
        ),
        'mysql': (
          () => mysqlTestAdapter(
            unixSocket: '.dart_tool/run/mariadb/mysqld.sock',
          ),
          (f) => mysqlSqlDialect(functions: f),
        ),
      };

  for (final MapEntry(key: name, value: (mk, mkDialect)) in variants.entries) {
    group(name, () {
      late DatabaseAdapter adapter;
      setUp(() => adapter = mk());
      tearDown(() => adapter.close());

      test('third-party function', () async {
        final db = Database<_S>(Backend(adapter, mkDialect(functions[name]!)));
        final v = await db.select((toExpr('ab').repeat(toExpr(3)),)).fetch();
        check(v).equals('ababab');
      });

      test('core function through the table', () async {
        final db = Database<_S>(Backend(adapter, mkDialect(const {})));
        final v = await db.select((
          toExpr('hello').startsWithValue('he'),
          toExpr('hello').endsWithValue('lo'),
          toExpr('hello').endsWithValue('he'),
        )).fetch();
        check(v).equals((true, true, false));
      });

      test('missing function is reported and fails loudly', () async {
        final d = mkDialect(const {});
        check(d.missingFunctions()).isEmpty();
        check(d.missingFunctions([repeatFn])).deepEquals([repeatFn]);
        check(
          mkDialect(functions[name]!).missingFunctions([repeatFn]),
        ).isEmpty();
        final db = Database<_S>(Backend(adapter, d));
        await check(
          db.select((toExpr('a').repeat(toExpr(2)),)).fetch(),
        ).throws<UnsupportedError>();
      });

      test('duplicate registration is rejected', () {
        check(
          () => mkDialect({
            CoreFunctions.startsWith: (c, a) => 'x',
          }),
        ).throws<ArgumentError>();
      });
    });
  }
}
