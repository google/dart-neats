// Copyright 2026 Google LLC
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

/// [pgvector](https://github.com/pgvector/pgvector) support for
/// `package:typed_sql`.
///
/// ```dart
/// abstract final class Embeddings extends Row {
///   int get id;
///   Vector get embedding;
/// }
///
/// final adapter = postgresPoolAdapter(pool);
/// final db = Database<MyDatabase>(
///   Backend(adapter, postgresSqlDialect(functions: pgVectorFunctions)),
/// );
/// await pgVectorSetup(adapter); // CREATE EXTENSION IF NOT EXISTS vector
///
/// final nearest = await db.embeddings
///     .orderBy((e) => [(e.embedding.cosineDistance(query.asExpr), .ascending)])
///     .limit(5)
///     .fetch();
/// ```
library;

// ignore_for_file: experimental_member_use

import 'dart:typed_data';

import 'package:postgres/postgres.dart' show UndecodedBytes;
import 'package:typed_sql/extension.dart';
import 'package:typed_sql/typed_sql.dart';

/// A pgvector `vector` value.
///
/// Use as a field type in a `Row`. Use an `@SqlOverride` to fix the number of
/// dimensions, for example `columnType: 'vector(3)'`.
final class Vector implements CustomDataType<String> {
  final List<double> values;

  Vector(List<double> values) : values = List.unmodifiable(values);

  /// Parse the text representation `[1,2,3]`.
  factory Vector.fromDatabase(String text) {
    final t = text.trim();
    if (!t.startsWith('[') || !t.endsWith(']')) {
      throw FormatException('Not a vector', text);
    }
    final inner = t.substring(1, t.length - 1).trim();
    if (inner.isEmpty) {
      return Vector(const []);
    }
    return Vector(inner.split(',').map((s) => double.parse(s.trim())).toList());
  }

  @override
  String toDatabase() => '[${values.join(',')}]';

  /// SQL type of `Vector` columns. Read by the code generator.
  static const sqlType = CodecColumnType<String>(
    SqlTypeCodec<String>(
      sqlTypes: {'postgres': 'vector'},
      decode: _decode,
      encode: _encode,
    ),
  );

  @override
  bool operator ==(Object other) =>
      other is Vector &&
      other.values.length == values.length &&
      Iterable<int>.generate(
        values.length,
      ).every((i) => values[i] == other.values[i]);

  @override
  int get hashCode => Object.hashAll(values);

  @override
  String toString() => 'Vector(${toDatabase()})';
}

String _decode(Object raw) => switch (raw) {
  String s => s,
  UndecodedBytes b when b.isBinary => _decodeBinary(b.bytes),
  UndecodedBytes b => b.asString,
  _ => throw UnsupportedError('Unexpected vector value: ${raw.runtimeType}'),
};

/// pgvector binary format: `int16 dim, int16 unused, float4 x dim` (big endian).
///
/// The `postgres` driver has no codec for the `vector` OID and hands the bytes
/// over undecoded. Values are `float4` in the database, so decoded doubles are
/// the float32 approximations of what was written.
String _decodeBinary(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  final dim = data.getUint16(0);
  final values = [for (var i = 0; i < dim; i++) data.getFloat32(4 + 4 * i)];
  return '[${values.join(',')}]';
}

String _encode(String value) => value;

/// Distance functions of pgvector.
abstract final class PgVectorFunctions {
  static const cosineDistance = SqlFunction('pgvector.cosine_distance');
  static const l2Distance = SqlFunction('pgvector.l2_distance');
  static const innerProduct = SqlFunction('pgvector.negative_inner_product');

  static const all = [cosineDistance, l2Distance, innerProduct];
}

/// Renderers to pass as `postgresSqlDialect(functions: pgVectorFunctions)`.
final Map<SqlFunction, FnRenderer> pgVectorFunctions = {
  PgVectorFunctions.cosineDistance: (c, a) =>
      '(${c.expr(a[0])} <=> ${c.expr(a[1])})',
  PgVectorFunctions.l2Distance: (c, a) =>
      '(${c.expr(a[0])} <-> ${c.expr(a[1])})',
  PgVectorFunctions.innerProduct: (c, a) =>
      '(${c.expr(a[0])} <#> ${c.expr(a[1])})',
};

/// SQL to run once per database before using [Vector] columns.
const pgVectorSetupSql = 'CREATE EXTENSION IF NOT EXISTS vector';

/// Distance operators on `Expr<Vector>`.
extension VectorExpr on Expr<Vector> {
  /// Cosine distance, `a <=> b`.
  Expr<double> cosineDistance(Expr<Vector> other) => CallExpression<double>(
    PgVectorFunctions.cosineDistance,
    [this, other],
    ColumnType.real,
  );

  /// Euclidean (L2) distance, `a <-> b`.
  Expr<double> l2Distance(Expr<Vector> other) => CallExpression<double>(
    PgVectorFunctions.l2Distance,
    [this, other],
    ColumnType.real,
  );

  /// Negative inner product, `a <#> b`.
  Expr<double> negativeInnerProduct(Expr<Vector> other) =>
      CallExpression<double>(
        PgVectorFunctions.innerProduct,
        [this, other],
        ColumnType.real,
      );
}
