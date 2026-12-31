// PROTOTYPE (stage 2): a type unknown to core, defined entirely here,
// round-tripped through sqlite, postgres and mariadb.
import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:typed_sql/typed_sql.dart';
import 'package:typed_sql_mysql/typed_sql_mysql.dart';
import 'package:typed_sql_postgres/typed_sql_postgres.dart';
import 'package:typed_sql_sqlite/typed_sql_sqlite.dart';

final class Uuid {
  final String value;
  Uuid(this.value);
  @override
  bool operator ==(Object other) => other is Uuid && other.value == value;
  @override
  int get hashCode => value.hashCode;
}

const uuidType = CodecColumnType<Uuid>(
  SqlTypeCodec<Uuid>(
    sqlTypes: {'sqlite': 'TEXT', 'postgres': 'UUID', 'mysql': 'UUID'},
    decode: _decode,
    encode: _encode,
  ),
);
Uuid _decode(Object raw) => Uuid(raw.toString());
Object _encode(Uuid v) => v.value;

abstract final class _S extends Schema {}

void main() {
  final id = Uuid('123e4567-e89b-12d3-a456-426614174000');
  final variants = <String, (DatabaseAdapter Function(), SqlDialect)>{
    'sqlite': (sqliteTestAdapter, sqliteSqlDialect()),
    'postgres': (
      () => postgresTestAdapter(
        unixSocket: '.dart_tool/run/postgresql/.s.PGSQL.5432',
      ),
      postgresSqlDialect(),
    ),
    'mariadb': (
      () => mysqlTestAdapter(
        unixSocket: '.dart_tool/run/mariadb/mysqld.sock',
      ),
      mysqlSqlDialect(),
    ),
  };
  for (final MapEntry(key: name, value: (mk, dialect)) in variants.entries) {
    group(name, () {
      late DatabaseAdapter adapter;
      late Database<_S> db;
      setUp(() {
        adapter = mk();
        db = Database<_S>(Backend(adapter, dialect));
      });
      tearDown(() => adapter.close());

      test('parameter round-trip', () async {
        final v = await db.select((
          $ForGeneratedCode.codecValue(id, uuidType),
        )).fetch();
        check(v).equals(id);
      });
      test('literal round-trip', () async {
        final v = await db.select((
          $ForGeneratedCode.codecLiteral(id, uuidType),
        )).fetch();
        check(v).equals(id);
      });
      test('null', () async {
        final v = await db.select((
          $ForGeneratedCode.codecValue<Uuid>(null, uuidType),
        )).fetch();
        check(v).isNull();
      });
      test('cast to custom SQL type', () async {
        final v = await db.select((
          $ForGeneratedCode.castTo(toExpr(id.value), uuidType),
        )).fetch();
        check(v).equals(id);
      });
    });
  }
}
