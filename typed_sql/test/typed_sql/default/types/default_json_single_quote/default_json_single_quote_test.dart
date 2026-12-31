// GENERATED CODE - DO NOT MODIFY BY HAND
//
// See tool/generate_default_tests.dart

import 'package:typed_sql/typed_sql.dart';

import 'package:typed_sql_testing/typed_sql_testing.dart';

part 'default_json_single_quote_test.g.dart';

abstract final class TestDatabase extends Schema {
  Table<Item> get items;
}

const _defaultValue = JsonValue({'description': 'it\'s working', 'count': 42});
const _nonDefaultValue = JsonValue({'count': 43});

@PrimaryKey(['id'])
abstract final class Item extends Row {
  @AutoIncrement()
  int get id;

  @DefaultValue(_defaultValue)
  JsonValue get value;
}

void main() {
  final r = TestRunner<TestDatabase>(
    setup: (db) async {
      await db.createTables();
    },
  );

  r.addTest('.insert() without default', (db) async {
    await db.items
        .insert(
          id: toExpr(1),
          value: toExpr(_nonDefaultValue),
        )
        .execute();

    final item = await db.items.first.fetch();
    check(item).isNotNull().value.deepEquals(_nonDefaultValue);
  });

  r.addTest('.insert() with default', (db) async {
    await db.items
        .insert(
          id: toExpr(1),
        )
        .execute();

    final item = await db.items.first.fetch();
    check(item).isNotNull().value.deepEquals(_defaultValue);
  });

  r.addTest('.update() default value', (db) async {
    await db.items
        .insert(
          id: toExpr(1),
        )
        .execute();

    final item = await db.items.first.fetch();
    check(item).isNotNull().value.deepEquals(_defaultValue);

    await db.items
        .byKey(1)
        .update(
          (item, set) => set(
            value: toExpr(_nonDefaultValue),
          ),
        )
        .execute();

    final updateItem = await db.items.first.fetch();
    check(updateItem).isNotNull().value.deepEquals(_nonDefaultValue);
  });

  r.run();
}
