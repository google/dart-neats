# typed_sql_pgvector

[pgvector](https://github.com/pgvector/pgvector) support for
[`package:typed_sql`](https://pub.dev/packages/typed_sql) on PostgreSQL:
a `Vector` column type and the distance operators `cosineDistance`,
`l2Distance` and `negativeInnerProduct`.

> [!NOTE]
> Prototype. Built only on the public `package:typed_sql/extension.dart`
> library, to validate the extension design.

```dart
abstract final class Item extends Row {
  @PrimaryKey()
  int get id;

  @SqlOverride.field(dialect: 'postgres', columnType: 'vector(3)')
  Vector get embedding;
}

final adapter = postgresPoolAdapter(pool);
final db = Database<MyDatabase>(
  Backend(adapter, postgresSqlDialect(functions: pgVectorFunctions)),
);
await adapter.query(pgVectorSetupSql, []).drain<void>(); // once per database

final nearest = await db.items
    .orderBy((i) => [(i.embedding.cosineDistance(query.asExpr), .ascending)])
    .limit(5)
    .fetch();
```

Values are `float4` in the database; read values are the float32
approximations of what was written. Using a `Vector` on SQLite or MySQL
fails with an `UnsupportedError`.
