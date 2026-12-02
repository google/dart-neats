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

import 'package:glob/glob.dart' show Glob;
import 'package:path/path.dart' as p;
import 'package:source_span/source_span.dart'
    show SourceSpan, SourceSpanFormatException;
import 'package:yaml/yaml.dart';

/// Parses [yaml] and returns its top-level mapping.
///
/// An empty document is an empty mapping.
///
/// Throws [FormatException] if [yaml] is not a mapping.
YamlReader readYamlMap(String yaml, {Uri? sourceUrl}) {
  final node = loadYamlNode(yaml, sourceUrl: sourceUrl);
  if (node is YamlScalar && node.value == null) {
    return YamlReader._(YamlMap(sourceUrl: sourceUrl));
  }
  if (node is! YamlMap) {
    throw SourceSpanFormatException('Expected a mapping', node.span);
  }
  return YamlReader._(node);
}

/// Reads typed values from a YAML mapping.
///
/// The accessors throw [FormatException] pointing at the offending node when
/// a value does not have the expected type. Call [done] after reading to
/// reject keys that were not read.
final class YamlReader {
  final YamlMap _map;
  final _read = <String>{};

  YamlReader._(this._map);

  /// Location of the mapping, for error messages.
  SourceSpan get span => _map.span;

  /// Keys of the mapping, in source order.
  Iterable<String> get keys sync* {
    for (final key in _map.nodes.keys) {
      final value = (key as YamlNode).value;
      if (value is! String) {
        throw SourceSpanFormatException('Expected a string key', key.span);
      }
      yield value;
    }
  }

  /// Location of the value of [key], or of the mapping when [key] is missing.
  SourceSpan spanOf(String key) => _map.nodes[key]?.span ?? _map.span;

  /// Whether the mapping has [key] with a value other than `null`.
  bool has(String key) => _map[key] != null;

  YamlNode? _node(String key) {
    _read.add(key);
    final node = _map.nodes[key];
    return (node == null || node.value == null) ? null : node;
  }

  YamlNode _required(String key) =>
      _node(key) ??
      (throw SourceSpanFormatException('Missing "$key"', _map.span));

  /// The string at [key], or `null` if [key] is missing.
  String? string(String key) {
    final node = _node(key);
    if (node == null) {
      return null;
    }
    final value = node.value;
    if (value is! String) {
      throw SourceSpanFormatException('"$key" must be a string', node.span);
    }
    return value;
  }

  /// The string at [key], which must be present.
  String requiredString(String key) {
    _required(key);
    return string(key)!;
  }

  /// The scalar at [key] as written in the source, without quotes.
  ///
  /// This reads `3.10` as `3.10`, where YAML makes it the number 3.1.
  String? scalarText(String key) {
    final node = _node(key);
    if (node == null) {
      return null;
    }
    if (node is! YamlScalar) {
      throw SourceSpanFormatException('"$key" must be a scalar', node.span);
    }
    final value = node.value;
    return value is String ? value : node.span.text.trim();
  }

  /// The mapping at [key], or `null` if [key] is missing.
  YamlReader? map(String key) {
    final node = _node(key);
    if (node == null) {
      return null;
    }
    if (node is! YamlMap) {
      throw SourceSpanFormatException('"$key" must be a mapping', node.span);
    }
    return YamlReader._(node);
  }

  /// The mapping at [key], which must be present.
  YamlReader requiredMap(String key) {
    _required(key);
    return map(key)!;
  }

  /// The mapping from strings to strings at [key], empty if [key] is missing.
  Map<String, String> stringMap(String key) {
    final reader = map(key);
    if (reader == null) {
      return const {};
    }
    return {for (final k in reader.keys) k: reader.requiredString(k)};
  }

  /// The list of strings at [key], or `null` if [key] is missing.
  List<String>? stringList(String key) {
    final node = _node(key);
    if (node == null) {
      return null;
    }
    if (node is! YamlList) {
      throw SourceSpanFormatException('"$key" must be a list', node.span);
    }
    return [
      for (final item in node.nodes)
        if (item.value case final String value)
          value
        else
          throw SourceSpanFormatException('Expected a string', item.span),
    ];
  }

  /// The list of glob patterns at [key], or `null` if [key] is missing.
  List<String>? globList(String key) {
    final patterns = stringList(key);
    for (final pattern in patterns ?? const <String>[]) {
      try {
        Glob(pattern, context: p.posix);
      } on FormatException catch (e) {
        throw SourceSpanFormatException(
          '"$pattern" is not a glob pattern: ${e.message}',
          spanOf(key),
        );
      }
    }
    return patterns;
  }

  /// Throws [FormatException] if the mapping has keys that were not read.
  void done() {
    for (final key in _map.nodes.keys) {
      if (!_read.contains((key as YamlNode).value)) {
        throw SourceSpanFormatException(
          'Unrecognized key "${key.value}"',
          key.span,
        );
      }
    }
  }
}
