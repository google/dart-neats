# typed_sql_postgres

PostgreSQL backend for [`package:typed_sql`](../typed_sql).

```dart
final db = Database<MyDatabase>(postgresBackend(pool));
```

For tests, `postgresTestBackend()` creates an isolated, temporary database that is deleted
when `close()` is called on the backend.

Plugins (custom functions and types) are registered with the `functions:`
argument, see `package:typed_sql/extension.dart`.

> [!NOTE]
> This package is not published yet. See `typed_sql/plan.md`.
