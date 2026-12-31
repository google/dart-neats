import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:typed_sql/typed_sql.dart';
import 'package:typed_sql_pgvector/typed_sql_pgvector.dart';
import 'package:typed_sql_postgres/typed_sql_postgres.dart';

part 'pgvector_test.g.dart';

abstract final class TestDatabase extends Schema {
  Table<Item> get items;
}

@PrimaryKey(['id'])
abstract final class Item extends Row {
  @AutoIncrement()
  int get id;

  String get name;

  @SqlOverride.field(dialect: 'postgres', columnType: 'vector(3)')
  Vector get embedding;

  Vector? get other;
}

void main() {
  late DatabaseAdapter adapter;
  late Database<TestDatabase> db;

  setUp(() async {
    adapter = postgresTestAdapter(
      unixSocket: '.dart_tool/run/postgresql/.s.PGSQL.5432',
    );
    await adapter.query(pgVectorSetupSql, []).drain<void>();
    db = Database<TestDatabase>(
      Backend(adapter, postgresSqlDialect(functions: pgVectorFunctions)),
    );
    await db.createTables();
  });
  tearDown(() => adapter.close());

  Future<void> seed() async {
    await db.items
        .insertValue(
          id: 1,
          name: 'x',
          embedding: Vector([1, 0, 0]),
          other: null,
        )
        .execute();
    await db.items
        .insertValue(
          id: 2,
          name: 'y',
          embedding: Vector([0, 1, 0]),
          other: Vector([0.5, 0.5, 0]),
        )
        .execute();
    await db.items
        .insertValue(
          id: 3,
          name: 'z',
          embedding: Vector([1, 1, 0]),
          other: null,
        )
        .execute();
  }

  test('insert + read back (incl. nullable)', () async {
    await seed();
    final item = await db.items.byKey(2).fetch();
    check(item).isNotNull()
      ..has((i) => i.embedding, 'embedding').equals(Vector([0, 1, 0]))
      ..has((i) => i.other, 'other').equals(Vector([0.5, 0.5, 0]));
    final x = await db.items.byKey(1).fetch();
    check(x).isNotNull().has((i) => i.other, 'other').isNull();
  });

  test('nearest neighbour by cosine distance', () async {
    await seed();
    final query = Vector([0.9, 0.1, 0]);
    final nearest = await db.items
        .orderBy(
          (i) => [(i.embedding.cosineDistance(query.asExpr), .ascending)],
        )
        .limit(2)
        .fetch();
    check(nearest.map((i) => i.id)).deepEquals([1, 3]);
  });

  test('distance in projection and where', () async {
    await seed();
    final query = Vector([1, 0, 0]);
    final rows = await db.items
        .where((i) => i.embedding.l2Distance(query.asExpr).lessThanValue(1.2))
        .orderBy((i) => [(i.id, .ascending)])
        .select((i) => (i.id, i.embedding.l2Distance(query.asExpr)))
        .fetch();
    check(rows).deepEquals([(1, 0.0), (3, 1.0)]);
  });

  test('bulk insert (UNNEST path)', () async {
    final rows = [
      (id: 10, name: 'a', v: Vector([1, 2, 3])),
      (id: 11, name: 'b', v: Vector([4, 5, 6])),
    ];
    await db.items
        .insertValuesMapped(
          rows,
          id: (r) => r.id,
          name: (r) => r.name,
          embedding: (r) => r.v,
          other: (r) => null,
        )
        .execute();
    final item = await db.items.byKey(11).fetch();
    check(
      item,
    ).isNotNull().has((i) => i.embedding, 'e').equals(Vector([4, 5, 6]));
  });

  test('dialect without the plugin functions fails loudly', () async {
    final plain = Database<TestDatabase>(
      Backend(adapter, postgresSqlDialect()),
    );
    await seed();
    await check(
      plain.items
          .select((i) => (i.embedding.cosineDistance(i.embedding),))
          .fetch(),
    ).throws<UnsupportedError>();
  });
}
