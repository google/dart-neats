// PROTOTYPE (stage 3): per-backend renderer table for [SqlFunction]s.

import '../typed_sql.dart';

/// What a function renderer may do. Implemented by the dialects.
abstract interface class FnContext {
  /// Render a sub-expression (resolves fields in the current scope).
  String expr(Expr e);

  /// Add [value] as a bound parameter, returns the placeholder.
  String param(Object? value);

  /// Render [value] as an SQL literal.
  String literal(Object? value);

  /// Static type of the call.
  ColumnType get type;
}

typedef FnRenderer = String Function(FnContext c, List<Expr> args);

final class FunctionTable {
  final Map<SqlFunction, FnRenderer> _renderers;

  FunctionTable(Map<SqlFunction, FnRenderer> renderers)
    : _renderers = Map.unmodifiable(renderers);

  FnRenderer? operator [](SqlFunction f) => _renderers[f];

  /// New table with [more] added. Rejects a function claimed twice.
  FunctionTable extend(Map<SqlFunction, FnRenderer> more) {
    for (final f in more.keys) {
      if (_renderers.containsKey(f)) {
        throw ArgumentError.value(f, 'functions', 'already registered');
      }
    }
    return FunctionTable({..._renderers, ...more});
  }

  /// Functions in [required] without a renderer.
  List<SqlFunction> missing(Iterable<SqlFunction> required) =>
      required.where((f) => !_renderers.containsKey(f)).toList();
}
