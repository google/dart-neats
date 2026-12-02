Use `JsonValue` for a column containing JSON, or implement
`CustomDataType<JsonValue>` to expose a Dart type backed by a JSON column.

## JSON columns

A row can declare `JsonValue get data` for a non-nullable column, or
`JsonValue? get data` for a column that also accepts SQL `NULL`. Generate the
schema code as described in [Schema definition](01_schema.md).

Wrap decoded JSON values rather than encoded JSON strings:

```dart
const data = JsonValue({
  'theme': 'dark',
  'favorites': ['books', 'music'],
});
```

`JsonValue` can hold JSON primitives (`null`, `bool`, `int`, `double`, and
`String`), lists of JSON values, or maps with string keys and JSON values.
The wrapper does not recursively validate a collection: its contents must still
be JSON-serializable. A `DateTime`, for example, needs an application-defined
encoding before it can be placed in the JSON value.

Pass the wrapper to a generated `insertValue` parameter, or use `data.asExpr`
with `insert`. Fetched values expose the decoded Dart value through `.value`.
Passing `JsonValue('{"theme":"dark"}')` stores a JSON string, not an object;
use `JsonValue(jsonDecode(text))` to wrap an encoded document after decoding it.

The SQLite and PostgreSQL dialects use `JSONB` columns; the MySQL dialect uses
`JSON`. The Dart API uses the same `JsonValue` wrapper for each.

## JSON null and SQL NULL

These are distinct values:

| Dart value | Database meaning |
| --- | --- |
| `null` in a nullable column | SQL `NULL`: no value |
| `const JsonValue(null)` | The JSON value `null` |

On `Expr<JsonValue?>`, `isNull()` tests SQL `NULL`, not JSON `null`.
Likewise, `orElse` and `orElseValue` replace SQL `NULL`, not `JsonValue(null)`.
After fetching a non-null wrapper, inspect `.value` to read its JSON value,
including JSON `null`.

## Accessing fields in queries

Use a string key for an object property or an integer index for an array element.
For an `Expr<JsonValue>` named `data`, these expressions access nested values:

```dart
final theme = data['theme'].asString();
final firstFavorite = data['favorites'][0].asString();
```

Each path lookup produces an `Expr<JsonValue?>`; a missing path can yield SQL
`NULL`. Extract scalar values with `asString()`, `asInt()`, `asDouble()`, or
`asBool()`. These operations run in the database. Numeric and boolean casts
follow the selected dialect's rules and can fail or produce unexpected values
when the JSON has the wrong shape; they do not validate an application schema.

## Custom Dart types stored as JSON

A custom type must provide `toDatabase()` and a factory named `fromDatabase`,
both using `JsonValue` as the database representation:

```dart
final class Preferences implements CustomDataType<JsonValue> {
  final String theme;

  Preferences(this.theme);

  factory Preferences.fromDatabase(JsonValue value) {
    final data = value.value as Map<String, dynamic>;
    return Preferences(data['theme'] as String);
  }

  @override
  JsonValue toDatabase() => JsonValue({'theme': theme});
}
```

Declare `Preferences get preferences` on the row and regenerate the schema code.
The generated code converts values when inserting and fetching rows. It also
provides `.asExpr` for `Preferences` values and `.asEncoded()` for
`Expr<Preferences>`, so queries can access the JSON representation:

```dart
final theme = preferences.asEncoded()['theme'].asString();
```

This example expects every stored object to have a string `theme` property. If
older records or external writers use another shape, handle validation and
migration in your application instead of assuming that deserialization succeeds.

A `CustomDataType<JsonValue>` must not implement `Comparable`: JSON does not
provide the portable ordering required by the custom-type contract. See
[Custom data types](10_custom_data_types.md) for the general conversion rules.
