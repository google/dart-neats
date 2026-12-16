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

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:re2dart/compiler.dart';
import 'package:re2dart/re2dart.dart';
import 'package:test/test.dart';

// ===========================================================================
// Deterministic Property-Testing Harness & Counterexample Shrinkers
// ===========================================================================

int _seedOffsetFromEnv() {
  final raw = Platform.environment['RE2DART_PROP_SEED'];
  if (raw == null || raw.isEmpty) {
    return 0;
  }
  return int.tryParse(raw) ?? raw.hashCode;
}

int _effectiveSeed(int baseSeed) =>
    (baseSeed ^ _seedOffsetFromEnv()) & 0x7FFFFFFF;

/// Runs [trials] deterministic seeded property checks and automatically shrinks
/// any failing test case to a minimal reproducible counterexample.
void _runProperty<T>({
  required String name,
  required int baseSeed,
  required int trials,
  required T Function(Random rng, int trial) generate,
  required String? Function(T value) check,
  required T Function(T value, bool Function(T) fails) shrink,
  required String Function(T value) describe,
}) {
  final masterSeed = _effectiveSeed(baseSeed);
  final masterRng = Random(masterSeed);

  for (var trial = 0; trial < trials; trial++) {
    final trialSeed =
        (masterRng.nextInt(0x7FFFFFFF) ^ (trial * 0x045D9F3B)) & 0x7FFFFFFF;
    final rng = Random(trialSeed);
    final candidate = generate(rng, trial);
    final initialError = check(candidate);
    if (initialError != null) {
      final shrunk = shrink(candidate, (c) => check(c) != null);
      final shrunkError = check(shrunk) ?? initialError;
      fail(
        'Property "$name" failed at trial $trial/$trials '
        '(baseSeed: 0x${masterSeed.toRadixString(16)}, '
        'trialSeed: 0x${trialSeed.toRadixString(16)}).\n'
        '--- Minimal Shrunk Counterexample ---\n'
        '${describe(shrunk)}\n'
        'Failure: $shrunkError\n'
        '--- Original Unshrunk Case ---\n'
        '${describe(candidate)}\n'
        'Original failure: $initialError',
      );
    }
  }
}

/// Delta-debugging UTF-16 string shrinker (chunk halving + single-unit deletion
/// + code-unit simplification toward `'a'`, `'0'`, `' '`).
String _shrinkUtf16String(String input, bool Function(String) fails) {
  var cur = input;

  // Phase 1: Binary chunk deletion (including surrogate-pair-sized chunks).
  var chunkSize = cur.length ~/ 2;
  while (chunkSize >= 1) {
    var i = 0;
    var changed = false;
    while (i + chunkSize <= cur.length) {
      final next = cur.substring(0, i) + cur.substring(i + chunkSize);
      if (next.length < cur.length && fails(next)) {
        cur = next;
        changed = true;
      } else {
        i++;
      }
    }
    if (!changed) {
      chunkSize ~/= 2;
    } else if (chunkSize > cur.length ~/ 2 && cur.length >= 2) {
      chunkSize = cur.length ~/ 2;
    }
  }

  // Phase 2: Simplify individual code units toward readable ASCII bases.
  const simplerUnits = <int>[0x61 /* a */, 0x30 /* 0 */, 0x20 /* ' ' */];
  for (var i = 0; i < cur.length; i++) {
    final orig = cur.codeUnitAt(i);
    for (final target in simplerUnits) {
      if (orig <= target) continue;
      final next =
          '${cur.substring(0, i)}'
          '${String.fromCharCode(target)}'
          '${cur.substring(i + 1)}';
      if (fails(next)) {
        cur = next;
        break;
      }
    }
  }
  return cur;
}

/// Shrinks a list down to a minimal failing sublist of length `>= minLength`.
List<T> _shrinkList<T>(
  List<T> items,
  bool Function(List<T>) fails, {
  int minLength = 1,
}) {
  var cur = List<T>.of(items);
  var chunk = cur.length ~/ 2;
  while (chunk >= 1) {
    var i = 0;
    var removed = false;
    while (i + chunk <= cur.length && cur.length - chunk >= minLength) {
      final next = <T>[...cur.sublist(0, i), ...cur.sublist(i + chunk)];
      if (fails(next)) {
        cur = next;
        removed = true;
      } else {
        i++;
      }
    }
    if (!removed) {
      chunk ~/= 2;
    }
  }
  return cur;
}

String _escapeDebugString(String s) {
  final buf = StringBuffer('"');
  for (var i = 0; i < s.length; i++) {
    final u = s.codeUnitAt(i);
    switch (u) {
      case 0x09:
        buf.write(r'\t');
      case 0x0A:
        buf.write(r'\n');
      case 0x0D:
        buf.write(r'\r');
      case 0x22:
        buf.write(r'\"');
      case 0x5C:
        buf.write(r'\\');
      default:
        if (u >= 0x20 && u <= 0x7E) {
          buf.writeCharCode(u);
        } else {
          buf.write('\\u${u.toRadixString(16).padLeft(4, '0')}');
        }
    }
  }
  buf.write('"');
  return buf.toString();
}

// ===========================================================================
// Structured Regular-Subset AST (`_PNode`) & Structural AST Shrinker
// ===========================================================================

/// Structured regular-subset pattern AST node used for grammar-guided random
/// generation, boundary-token extraction, and validity-preserving shrinking.
sealed class _PNode {
  const _PNode();
}

final class _PEmpty extends _PNode {
  const _PEmpty();
}

final class _PLit extends _PNode {
  const _PLit(this.patternToken, this.samples);

  final String patternToken;
  final List<String> samples;
}

final class _PDot extends _PNode {
  const _PDot();
}

final class _PClass extends _PNode {
  const _PClass({
    required this.negated,
    required this.items,
    required this.samples,
  });

  final bool negated;
  final List<String> items;
  final List<String> samples;
}

final class _PProp extends _PNode {
  const _PProp({
    required this.negated,
    required this.property,
    required this.samples,
  });

  final bool negated;
  final String property;
  final List<String> samples;
}

final class _PShorthand extends _PNode {
  const _PShorthand(this.escape, this.samples);

  final String escape;
  final List<String> samples;
}

final class _PAssert extends _PNode {
  const _PAssert(this.syntax);

  final String syntax;
}

final class _PQuant extends _PNode {
  const _PQuant({
    required this.body,
    required this.min,
    required this.max,
    required this.greedy,
  });

  final _PNode body;
  final int min;
  final int? max;
  final bool greedy;
}

final class _PCap extends _PNode {
  const _PCap({required this.named, required this.body});

  final bool named;
  final _PNode body;
}

final class _PSeq extends _PNode {
  const _PSeq(this.parts);

  final List<_PNode> parts;
}

final class _PAlt extends _PNode {
  const _PAlt(this.branches);

  final List<_PNode> branches;
}

final class _PRoot extends _PNode {
  const _PRoot({required this.body, this.trailingLookahead});

  final _PNode body;
  final _PNode? trailingLookahead;
}

extension _PNodeRenderExtension on _PNode {
  /// Serializes this [_PNode] into valid regular-subset Dart `RegExp` syntax,
  /// assigning fresh unique capture names `(?<g0>...)`, `(?<g1>...)`.
  String render({required bool unicode}) {
    var nextCap = 0;

    bool isAtomic(_PNode n) => switch (n) {
      _PLit(:final patternToken) =>
        patternToken.length == 1 ||
            (patternToken.startsWith(r'\') &&
                !patternToken.contains(r'\uD8') &&
                patternToken.indexOf(r'\') == patternToken.lastIndexOf(r'\')),
      _PDot() || _PClass() || _PShorthand() || _PCap() => true,
      _PProp() => unicode,
      _PEmpty() ||
      _PAssert() ||
      _PQuant() ||
      _PSeq() ||
      _PAlt() ||
      _PRoot() => false,
    };

    String emit(_PNode node) {
      switch (node) {
        case _PEmpty():
          return '(?:)';
        case _PLit(:final patternToken):
          return patternToken;
        case _PDot():
          return '.';
        case _PClass(:final negated, :final items):
          final prefix = negated ? '^' : '';
          return '[$prefix${items.join()}]';
        case _PProp(:final negated, :final property):
          if (!unicode) {
            return negated ? '[^a-z]' : '[a-z]';
          }
          final p = negated ? 'P' : 'p';
          return '\\$p{$property}';
        case _PShorthand(:final escape):
          return escape;
        case _PAssert(:final syntax):
          return syntax;
        case _PQuant(:final body, :final min, :final max, :final greedy):
          if (body is _PAssert) {
            return emit(body);
          }
          // Bound group quantifiers when unbounded to prevent exponential
          // backtracking in the reference `dart:core` RegExp oracle.
          final isComplexGroup =
              body is _PAlt ||
              body is _PSeq ||
              body is _PCap ||
              body is _PQuant;
          final effMax = (isComplexGroup && max == null) ? min + 2 : max;
          final core = isAtomic(body) ? emit(body) : '(?:${emit(body)})';
          final q = switch ((min, effMax)) {
            (0, null) => '*',
            (1, null) => '+',
            (0, 1) => '?',
            (_, final int m) when min == m => '{$min}',
            (_, null) => '{$min,}',
            (_, final int m) => '{$min,$m}',
          };
          return '$core$q${greedy ? '' : '?'}';
        case _PCap(:final named, :final body):
          final id = nextCap++;
          final inner = emit(body);
          return named ? '(?<g$id>$inner)' : '($inner)';
        case _PSeq(:final parts):
          if (parts.isEmpty) return '(?:)';
          final buf = StringBuffer();
          for (final p in parts) {
            if (p is _PAlt) {
              buf.write('(?:${emit(p)})');
            } else {
              buf.write(emit(p));
            }
          }
          return buf.toString();
        case _PAlt(:final branches):
          if (branches.isEmpty) return '(?:)';
          return branches.map(emit).join('|');
        case _PRoot(:final body, :final trailingLookahead):
          final b = body is _PAlt && trailingLookahead != null
              ? '(?:${emit(body)})'
              : emit(body);
          if (trailingLookahead == null) {
            return b;
          }
          return '$b(?=${emit(trailingLookahead)})';
      }
    }

    return emit(this);
  }

  /// Collects boundary and literal sample strings from this AST so input
  /// generators target transitions, lookaheads, and edge boundaries directly.
  List<String> collectVocabulary() {
    final out = <String>{'a', 'b', '0', ' ', '\n', '\r', '_'};

    void walk(_PNode node) {
      switch (node) {
        case _PEmpty():
          break;
        case _PLit(:final samples):
        case _PClass(:final samples):
        case _PProp(:final samples):
        case _PShorthand(:final samples):
          out.addAll(samples);
        case _PDot():
          out.addAll(const <String>['a', '\n', '\r', '\u2028', '😀', '\uD800']);
        case _PAssert(:final syntax):
          if (syntax == '^' || syntax == r'$') {
            out.addAll(const <String>['\n', '\r', '\r\n', '\u2028', '\u2029']);
          } else {
            out.addAll(const <String>['a', '_', '1', ' ', '!', 'ſ', 'K', '😀']);
          }
        case _PQuant(:final body):
        case _PCap(:final body):
          walk(body);
        case _PSeq(:final parts):
          for (final p in parts) {
            walk(p);
          }
        case _PAlt(:final branches):
          for (final b in branches) {
            walk(b);
          }
        case _PRoot(:final body, :final trailingLookahead):
          walk(body);
          if (trailingLookahead != null) {
            walk(trailingLookahead);
          }
      }
    }

    walk(this);
    return out.toList();
  }
}

/// Structural shrinker over [_PNode] preserving syntactic validity.
_PNode _shrinkPNode(_PNode root, bool Function(_PNode) fails) {
  Iterable<_PNode> candidates(_PNode node) sync* {
    if (node is! _PEmpty && node is! _PLit) {
      yield const _PLit('a', <String>['a']);
    }
    switch (node) {
      case _PEmpty():
      case _PLit():
      case _PDot():
      case _PShorthand():
      case _PAssert():
      case _PProp():
        break;
      case _PClass(:final negated, :final items, :final samples):
        if (negated) {
          yield _PClass(negated: false, items: items, samples: samples);
        }
        if (items.length > 1) {
          for (var i = 0; i < items.length; i++) {
            yield _PClass(
              negated: negated,
              items: <String>[...items.sublist(0, i), ...items.sublist(i + 1)],
              samples: samples,
            );
          }
        }
      case _PQuant(:final body, :final min, :final max, :final greedy):
        yield body;
        if (!greedy) {
          yield _PQuant(body: body, min: min, max: max, greedy: true);
        }
        if (max == null || max > min) {
          yield _PQuant(
            body: body,
            min: min,
            max: min == 0 ? 1 : min,
            greedy: greedy,
          );
        }
        if (min > 1) {
          yield _PQuant(body: body, min: 1, max: max, greedy: greedy);
        }
        for (final sb in candidates(body)) {
          yield _PQuant(body: sb, min: min, max: max, greedy: greedy);
        }
      case _PCap(:final named, :final body):
        yield body;
        if (named) {
          yield _PCap(named: false, body: body);
        }
        for (final sb in candidates(body)) {
          yield _PCap(named: named, body: sb);
        }
      case _PSeq(:final parts):
        if (parts.length == 1) {
          yield parts[0];
        } else if (parts.length > 1) {
          for (final p in parts) {
            yield p;
          }
          for (var i = 0; i < parts.length; i++) {
            yield _PSeq(<_PNode>[
              ...parts.sublist(0, i),
              ...parts.sublist(i + 1),
            ]);
          }
        }
        for (var i = 0; i < parts.length; i++) {
          for (final sp in candidates(parts[i])) {
            yield _PSeq(<_PNode>[
              ...parts.sublist(0, i),
              sp,
              ...parts.sublist(i + 1),
            ]);
          }
        }
      case _PAlt(:final branches):
        for (final b in branches) {
          yield b;
        }
        if (branches.length > 2) {
          for (var i = 0; i < branches.length; i++) {
            yield _PAlt(<_PNode>[
              ...branches.sublist(0, i),
              ...branches.sublist(i + 1),
            ]);
          }
        }
        for (var i = 0; i < branches.length; i++) {
          for (final sb in candidates(branches[i])) {
            yield _PAlt(<_PNode>[
              ...branches.sublist(0, i),
              sb,
              ...branches.sublist(i + 1),
            ]);
          }
        }
      case _PRoot(:final body, :final trailingLookahead):
        if (trailingLookahead != null) {
          yield _PRoot(body: body);
          for (final sl in candidates(trailingLookahead)) {
            yield _PRoot(body: body, trailingLookahead: sl);
          }
        }
        for (final sb in candidates(body)) {
          yield _PRoot(body: sb, trailingLookahead: trailingLookahead);
        }
    }
  }

  var cur = root;
  var improved = true;
  while (improved) {
    improved = false;
    for (final next in candidates(cur)) {
      if (fails(next)) {
        cur = next;
        improved = true;
        break;
      }
    }
  }
  return cur;
}

// ===========================================================================
// Shared Generators & Reference Oracles
// ===========================================================================

const List<(String prop, List<String> samples)> _unicodePropertyCatalog =
    <(String, List<String>)>[
      ('ASCII', <String>['a', '0', '\x7F', '\x80', '😀']),
      ('ASCII_Hex_Digit', <String>['0', '9', 'a', 'f', 'A', 'F', 'g']),
      ('White_Space', <String>[' ', '\t', '\n', '\u00A0', '\u2028', 'a']),
      ('Emoji', <String>['😀', '🚀', '#', 'a', '\uD83D']),
      ('Emoji_Presentation', <String>['😀', '🚀', '1', 'a']),
      ('Nd', <String>['0', '9', '٠', '९', 'a']),
      ('Lu', <String>['A', 'Z', 'Ω', '𐐀', 'a', 'ſ']),
      ('Ll', <String>['a', 'z', 'α', '𐐨', 'ſ', 'ß', 'A']),
      ('Cs', <String>['\uD800', '\uDBFF', '\uDC00', '\uDFFF', '😀', 'a']),
      ('Any', <String>['a', '\n', '😀', '\uD800', '\uDC00']),
      ('Script=Greek', <String>['α', 'Ω', 'a', 'Д']),
      ('Script=Deseret', <String>['𐐀', '𐐨', '😀', 'a']),
    ];

const List<(String esc, List<String> samples)> _shorthandCatalog =
    <(String, List<String>)>[
      (r'\d', <String>['0', '5', '9', 'a', '٠']),
      (r'\D', <String>['a', ' ', '😀', '\uD800', '0']),
      (r'\w', <String>['a', 'Z', '0', '_', 'ſ', 'K', '-', '😀']),
      (r'\W', <String>['-', ' ', '\n', '😀', '\uD800', 'a', 'ſ', 'K']),
      (r'\s', <String>[' ', '\t', '\n', '\r', '\u2028', 'a']),
      (r'\S', <String>['a', '0', '😀', '\uD800', ' ', '\n']),
    ];

final class _GrammarConfig {
  const _GrammarConfig({
    required this.unicode,
    this.surrogateHeavy = false,
    this.tagHeavy = false,
    this.allowLookahead = true,
    this.allowReluctant = true,
    this.maxDepth = 2,
    this.maxCaptures = 5,
  });

  final bool unicode;
  final bool surrogateHeavy;
  final bool tagHeavy;
  final bool allowLookahead;
  final bool allowReluctant;
  final int maxDepth;
  final int maxCaptures;
}

final class _AstGenerator {
  _AstGenerator(this._rng, this._cfg);

  final Random _rng;
  final _GrammarConfig _cfg;
  int _capturesUsed = 0;

  _PRoot generateRoot() {
    _capturesUsed = 0;
    final body = _genAlt(depth: 0);
    _PNode? lookahead;
    if (_cfg.allowLookahead && _rng.nextInt(_cfg.tagHeavy ? 3 : 4) == 0) {
      lookahead = _genSeq(depth: _cfg.maxDepth - 1, minParts: 1);
    }
    return _PRoot(body: body, trailingLookahead: lookahead);
  }

  _PNode _genAlt({required int depth}) {
    final branchCount = 1 + _rng.nextInt(depth == 0 ? 3 : 2);
    if (branchCount == 1) {
      return _genSeq(depth: depth);
    }
    return _PAlt(<_PNode>[
      for (var i = 0; i < branchCount; i++) _genSeq(depth: depth + 1),
    ]);
  }

  _PNode _genSeq({required int depth, int minParts = 1}) {
    final len = minParts + _rng.nextInt(3);
    final parts = <_PNode>[];
    for (var i = 0; i < len; i++) {
      if (_rng.nextInt(6) == 0) {
        const asserts = <String>['^', r'$', r'\b', r'\B'];
        parts.add(_PAssert(asserts[_rng.nextInt(asserts.length)]));
        continue;
      }
      var term = _genAtom(depth: depth);
      if (_rng.nextInt(_cfg.tagHeavy ? 2 : 3) == 0) {
        term = _wrapQuantifier(term);
      }
      parts.add(term);
    }
    return parts.length == 1 ? parts[0] : _PSeq(parts);
  }

  _PNode _genAtom({required int depth}) {
    // Under `tagHeavy`, bias strongly toward nested/optional/parallel captures.
    if (_cfg.tagHeavy &&
        depth < _cfg.maxDepth &&
        _capturesUsed < _cfg.maxCaptures &&
        _rng.nextInt(10) < 5) {
      return _genCaptureOrGroup(depth: depth);
    }

    // Under `surrogateHeavy`, bias strongly toward astral, surrogate-spanning
    // BMP classes, lone surrogates, `.`, `[^...]`, and `\p{...}`/`\P{...}`.
    if (_cfg.surrogateHeavy) {
      return _genSurrogateAtom(depth: depth);
    }

    final roll = _rng.nextInt(100);
    if (roll < 30) {
      return _pickBasicLiteral();
    }
    if (roll < 42) {
      return _pickUnicodeOrSurrogateLiteral();
    }
    if (roll < 52) {
      return const _PDot();
    }
    if (roll < 64) {
      final (esc, samples) =
          _shorthandCatalog[_rng.nextInt(_shorthandCatalog.length)];
      return _PShorthand(esc, samples);
    }
    if (roll < 78) {
      return _genCharClass();
    }
    if (_cfg.unicode && roll < 88) {
      final (prop, samples) =
          _unicodePropertyCatalog[_rng.nextInt(_unicodePropertyCatalog.length)];
      return _PProp(negated: _rng.nextBool(), property: prop, samples: samples);
    }
    if (depth < _cfg.maxDepth) {
      return _genCaptureOrGroup(depth: depth);
    }
    return _pickBasicLiteral();
  }

  _PNode _genSurrogateAtom({required int depth}) {
    final roll = _rng.nextInt(100);
    if (roll < 16) {
      return const _PDot();
    }
    if (roll < 38) {
      return _pickSurrogateHeavyLiteral();
    }
    if (roll < 66) {
      return _genSurrogateHeavyCharClass();
    }
    if (_cfg.unicode && roll < 82) {
      final (prop, samples) =
          _unicodePropertyCatalog[_rng.nextInt(_unicodePropertyCatalog.length)];
      return _PProp(negated: _rng.nextBool(), property: prop, samples: samples);
    }
    if (roll < 90) {
      final (esc, samples) =
          _shorthandCatalog[_rng.nextInt(_shorthandCatalog.length)];
      return _PShorthand(esc, samples);
    }
    if (depth < _cfg.maxDepth) {
      return _genCaptureOrGroup(depth: depth);
    }
    return _pickSurrogateHeavyLiteral();
  }

  _PNode _genCaptureOrGroup({required int depth}) {
    // Occasionally synthesize nullable bodies like `a?` or `(?:(a)|b?)` to
    // stress ECMA-262 RepeatMatcher empty-iteration capture clearing.
    final _PNode inner;
    if (_rng.nextInt(4) == 0 && _capturesUsed < _cfg.maxCaptures) {
      _capturesUsed++;
      final capLeaf = _PCap(named: _rng.nextBool(), body: _pickBasicLiteral());
      final altRight = _PQuant(
        body: _pickBasicLiteral(),
        min: 0,
        max: 1,
        greedy: !_cfg.allowReluctant || _rng.nextBool(),
      );
      inner = _PAlt(<_PNode>[capLeaf, altRight]);
    } else {
      inner = _genAlt(depth: depth + 1);
    }

    if (_capturesUsed < _cfg.maxCaptures && _rng.nextInt(4) != 0) {
      _capturesUsed++;
      return _PCap(named: _rng.nextBool(), body: inner);
    }
    return inner;
  }

  _PNode _wrapQuantifier(_PNode body) {
    final greedy = !_cfg.allowReluctant || _rng.nextInt(3) != 0;
    final isGroup = body is _PAlt || body is _PSeq || body is _PCap;
    if (isGroup) {
      switch (_rng.nextInt(4)) {
        case 0:
          return _PQuant(body: body, min: 0, max: 1, greedy: greedy);
        case 1:
          final m = _rng.nextInt(3);
          return _PQuant(body: body, min: m, max: m + 1, greedy: greedy);
        case 2:
          final m = _rng.nextInt(2);
          return _PQuant(body: body, min: m, max: m + 2, greedy: greedy);
        default:
          return _PQuant(body: body, min: 1, max: 3, greedy: greedy);
      }
    }
    switch (_rng.nextInt(6)) {
      case 0:
        return _PQuant(body: body, min: 0, max: null, greedy: greedy);
      case 1:
        return _PQuant(body: body, min: 1, max: null, greedy: greedy);
      case 2:
        return _PQuant(body: body, min: 0, max: 1, greedy: greedy);
      case 3:
        final n = _rng.nextInt(4);
        return _PQuant(body: body, min: n, max: n, greedy: greedy);
      case 4:
        return _PQuant(
          body: body,
          min: _rng.nextInt(3),
          max: null,
          greedy: greedy,
        );
      default:
        final m = _rng.nextInt(3);
        return _PQuant(
          body: body,
          min: m,
          max: m + 1 + _rng.nextInt(3),
          greedy: greedy,
        );
    }
  }

  _PLit _pickBasicLiteral() {
    const pool = <(String, List<String>)>[
      ('a', <String>['a', 'A', 'b']),
      ('b', <String>['b', 'B', 'a', 'c']),
      ('c', <String>['c', 'C', 'b']),
      ('k', <String>['k', 'K', 'K']),
      ('s', <String>['s', 'S', 'ſ', 'ß']),
      ('0', <String>['0', '1', '9']),
      ('1', <String>['1', '0', '2']),
      ('_', <String>['_', 'a', '-']),
      (' ', <String>[' ', '\t', '\n']),
      (r'\n', <String>['\n', '\r', '\r\n']),
      (r'\r', <String>['\r', '\n', '\r\n']),
      (r'\x00', <String>['\x00', 'a']),
      (r'\.', <String>['.', 'a']),
    ];
    final (tok, samples) = pool[_rng.nextInt(pool.length)];
    return _PLit(tok, samples);
  }

  _PLit _pickUnicodeOrSurrogateLiteral() {
    final unicodePool = <(String, List<String>)>[
      ('ſ', const <String>['ſ', 's', 'S']),
      ('K', const <String>['K', 'k', 'K']),
      ('ß', const <String>['ß', 's', 'S', 'SS']),
      ('α', const <String>['α', 'Α', 'β']),
      ('Ω', const <String>['Ω', 'ω', 'α']),
      ('😀', const <String>['😀', '\uD83D', '\uDE00', '😁']),
      ('𐐀', const <String>['𐐀', '𐐨', '\uD801', '\uDC00']),
      (r'\u{1F600}', const <String>['😀', '\uD83D', '\uDE00']),
      (r'\u{10000}', const <String>['\u{10000}', '\uD800', '\uDC00']),
      (r'\uD800', const <String>['\uD800', '\uDC00', '\u{10000}', '😀']),
      (r'\uDC00', const <String>['\uDC00', '\uD800', '\u{10000}', '😀']),
      (r'\u2028', const <String>['\u2028', '\u2029', '\n']),
    ];
    final legacyPool = <(String, List<String>)>[
      ('ſ', const <String>['ſ', 's', 'S']),
      ('K', const <String>['K', 'k', 'K']),
      ('α', const <String>['α', 'Α']),
      ('Ω', const <String>['Ω', 'ω']),
      (r'\uD800', const <String>['\uD800', '\uDC00', '\u{10000}']),
      (r'\uDC00', const <String>['\uDC00', '\uD800', '\u{10000}']),
      (r'\uD83D', const <String>['\uD83D', '\uDE00', '😀']),
      (r'\uDE00', const <String>['\uDE00', '\uD83D', '😀']),
      (r'\u2028', const <String>['\u2028', '\n']),
    ];
    final pool = _cfg.unicode ? unicodePool : legacyPool;
    final (tok, samples) = pool[_rng.nextInt(pool.length)];
    return _PLit(tok, samples);
  }

  _PLit _pickSurrogateHeavyLiteral() {
    final unicodePool = <(String, List<String>)>[
      (r'\uD800', const <String>['\uD800', '\uDC00', '\u{10000}']),
      (r'\uD83D', const <String>['\uD83D', '\uDE00', '😀']),
      (r'\uDBFF', const <String>['\uDBFF', '\uDFFF', '\u{10FFFF}']),
      (r'\uDC00', const <String>['\uDC00', '\uD800', '\u{10000}']),
      (r'\uDE00', const <String>['\uDE00', '\uD83D', '😀']),
      (r'\uDFFF', const <String>['\uDFFF', '\uDBFF', '\u{10FFFF}']),
      (r'\u{D800}', const <String>['\uD800', '\uDC00', '\u{10000}']),
      (r'\u{DC00}', const <String>['\uDC00', '\uD800', '\u{10000}']),
      (r'\uD83D\uDE00', const <String>['😀', '\uD83D', '\uDE00']),
      (r'\u{10000}', const <String>['\u{10000}', '\uD800', '\uDC00']),
      (r'\u{10FFFF}', const <String>['\u{10FFFF}', '\uDBFF', '\uDFFF']),
      ('𐐀', const <String>['𐐀', '𐐨', '\uD801', '\uDC00']),
      ('a', const <String>['a', 'A']),
    ];
    final legacyPool = <(String, List<String>)>[
      (r'\uD800', const <String>['\uD800', '\uDC00', '\u{10000}']),
      (r'\uD83D', const <String>['\uD83D', '\uDE00', '😀']),
      (r'\uDBFF', const <String>['\uDBFF', '\uDFFF', '\u{10FFFF}']),
      (r'\uDC00', const <String>['\uDC00', '\uD800', '\u{10000}']),
      (r'\uDE00', const <String>['\uDE00', '\uD83D', '😀']),
      (r'\uDFFF', const <String>['\uDFFF', '\uDBFF', '\u{10FFFF}']),
      (r'\uD83D\uDE00', const <String>['😀', '\uD83D', '\uDE00']),
      ('a', const <String>['a', 'A']),
    ];
    final pool = _cfg.unicode ? unicodePool : legacyPool;
    final (tok, samples) = pool[_rng.nextInt(pool.length)];
    return _PLit(tok, samples);
  }

  _PClass _genCharClass() {
    final negated = _rng.nextInt(3) == 0;
    final count = _rng.nextInt(4);
    if (count == 0) {
      return _PClass(
        negated: negated,
        items: const <String>[],
        samples: const <String>['a', '\n', '😀', '\uD800'],
      );
    }
    const baseItems = <(String, List<String>)>[
      ('a-c', <String>['a', 'b', 'c', 'd', 'A']),
      ('0-9', <String>['0', '5', '9', '/']),
      ('A-Z', <String>['A', 'K', 'S', 'Z', 'a', 'K', 'ſ']),
      ('k-s', <String>['k', 's', 'K', 'S', 'K', 'ſ']),
      ('_', <String>['_', 'a']),
      (r'\d', <String>['0', '9', 'a']),
      (r'\w', <String>['a', '_', 'ſ', 'K', '-']),
      (r'\s', <String>[' ', '\n', '\u2028', 'a']),
      (r'\uD800-\uDBFF', <String>['\uD800', '\uD83D', '\uDC00', '😀']),
      (r'\uDC00-\uDFFF', <String>['\uDC00', '\uDE00', '\uD800', '😀']),
    ];
    final items = <String>[];
    final samples = <String>[];
    for (var i = 0; i < count; i++) {
      if (_cfg.unicode && _rng.nextInt(5) == 0) {
        final (prop, pSamples) =
            _unicodePropertyCatalog[_rng.nextInt(
              _unicodePropertyCatalog.length,
            )];
        final p = _rng.nextBool() ? 'p' : 'P';
        items.add('\\$p{$prop}');
        samples.addAll(pSamples);
      } else {
        final (it, itSamples) = baseItems[_rng.nextInt(baseItems.length)];
        items.add(it);
        samples.addAll(itSamples);
      }
    }
    return _PClass(negated: negated, items: items, samples: samples);
  }

  _PClass _genSurrogateHeavyCharClass() {
    final negated = _rng.nextBool();
    final count = 1 + _rng.nextInt(3);
    final unicodeRanges = <(String, List<String>)>[
      (
        r'\u{10000}-\u{10FFFF}',
        const <String>['\u{10000}', '😀', '𐐀', '\u{10FFFF}', '\uD800', 'a'],
      ),
      (
        r'\u{10000}-\u{1044F}',
        const <String>['\u{10000}', '𐐀', '𐐨', '😀', '\uD801', '\uDC00'],
      ),
      (
        r'\u{1F600}-\u{1F64F}',
        const <String>['😀', '🙏', '🚀', '\uD83D', '\uDE00'],
      ),
      (
        r'\u{D7FF}-\u{E000}',
        const <String>[
          '\uD7FF',
          '\uD800',
          '\uDBFF',
          '\uDC00',
          '\uDFFF',
          '\uE000',
          '😀',
        ],
      ),
      (
        r'\u{D7FE}-\u{D802}',
        const <String>['\uD7FE', '\uD800', '\uD802', '\u{10000}', '\uDC00'],
      ),
      (
        r'\u{DFFE}-\u{E002}',
        const <String>['\uDFFE', '\uDFFF', '\uE000', '\u{10FFFF}', '\uDBFF'],
      ),
      (
        r'\u{D800}-\u{DBFF}',
        const <String>['\uD800', '\uD83D', '\uDBFF', '😀', '\uDC00'],
      ),
      (
        r'\u{DC00}-\u{DFFF}',
        const <String>['\uDC00', '\uDE00', '\uDFFF', '😀', '\uD83D'],
      ),
      (r'\u{D800}-\u{DFFF}', const <String>['\uD800', '\uDC00', '😀', 'a']),
      (r'\p{Cs}', const <String>['\uD800', '\uDC00', '😀', 'a']),
      (r'\P{Cs}', const <String>['\uD800', '\uDC00', '😀', 'a']),
      ('a-z', const <String>['a', 'z', 'A']),
    ];
    final legacyRanges = <(String, List<String>)>[
      (
        r'\uD7FF-\uE000',
        const <String>[
          '\uD7FF',
          '\uD800',
          '\uDBFF',
          '\uDC00',
          '\uDFFF',
          '\uE000',
          '😀',
        ],
      ),
      (
        r'\uD7FE-\uD802',
        const <String>['\uD7FE', '\uD800', '\uD802', '\u{10000}'],
      ),
      (
        r'\uDFFE-\uE002',
        const <String>['\uDFFE', '\uDFFF', '\uE000', '\u{10FFFF}'],
      ),
      (
        r'\uD800-\uDBFF',
        const <String>['\uD800', '\uD83D', '\uDBFF', '😀', '\uDC00'],
      ),
      (
        r'\uDC00-\uDFFF',
        const <String>['\uDC00', '\uDE00', '\uDFFF', '😀', '\uD83D'],
      ),
      (r'\uD800-\uDFFF', const <String>['\uD800', '\uDC00', '😀', 'a']),
      ('a-z', const <String>['a', 'z', 'A']),
    ];
    final pool = _cfg.unicode ? unicodeRanges : legacyRanges;
    final items = <String>[];
    final samples = <String>[];
    for (var i = 0; i < count; i++) {
      final (it, itSamples) = pool[_rng.nextInt(pool.length)];
      items.add(it);
      samples.addAll(itSamples);
    }
    return _PClass(negated: negated, items: items, samples: samples);
  }
}

/// Synthesizes adversarial inputs from [vocabulary] by combining random draws,
/// prefix truncations, repetitions, and surrogate/boundary splices.
List<String> _synthesizeAdversarialInputs(
  Random rng,
  List<String> vocabulary, {
  required int count,
  int maxTokens = 9,
  bool injectSurrogateMutations = false,
}) {
  final results = <String>[''];
  for (var i = 0; i < count; i++) {
    final n = 1 + rng.nextInt(maxTokens);
    final buf = StringBuffer();
    for (var k = 0; k < n; k++) {
      final tok = vocabulary[rng.nextInt(vocabulary.length)];
      buf.write(tok);
      if (rng.nextInt(6) == 0) {
        buf.write(tok);
      }
    }
    var s = buf.toString();
    if (injectSurrogateMutations && s.isNotEmpty) {
      s = _mutateSurrogateString(rng, s);
    }
    results.add(s);
    // Also include a half-prefix truncation to trigger fallback/marker paths!
    if (s.length >= 2 && rng.nextInt(3) == 0) {
      results.add(s.substring(0, s.length - 1));
    }
  }
  return results;
}

/// Injects lone surrogates, swapped surrogates (`\uDC00\uD800`), and adjacent
/// lead surrogates (`\uD83D\uD83D\uDE00`) at start, middle, and EOF.
String _mutateSurrogateString(Random rng, String base) {
  const fragments = <String>[
    '😀', // valid astral pair: \uD83D\uDE00
    '𐐀', // Deseret astral pair: \uD801\uDC00
    '\u{10000}', // lowest astral: \uD800\uDC00
    '\u{10FFFF}', // highest astral: \uDBFF\uDFFF
    '\uDC00\uD800', // swapped trail + lead
    '\uDE00\uD83D', // swapped emoji trail + lead
    '\uD83D\uD83D\uDE00', // adjacent lead surrogates before trail
    '\uD800\uD83D\uDE00', // mixed lead before valid pair
    '\uD83D\uDE00\uDE00', // valid pair followed by lone trail
    '\uD800', // lone minimal lead
    '\uDBFF', // lone maximal lead
    '\uDC00', // lone minimal trail
    '\uDFFF', // lone maximal trail
  ];
  var cur = base;
  final ops = 1 + rng.nextInt(3);
  for (var i = 0; i < ops; i++) {
    final frag = fragments[rng.nextInt(fragments.length)];
    switch (rng.nextInt(4)) {
      case 0:
        cur = '$frag$cur'; // start of input
      case 1:
        cur = '$cur$frag'; // EOF
      case 2:
        final mid = cur.isEmpty ? 0 : rng.nextInt(cur.length + 1);
        cur = '${cur.substring(0, mid)}$frag${cur.substring(mid)}';
      default:
        // Split an existing surrogate pair if present.
        if (cur.length >= 2) {
          final cut = 1 + rng.nextInt(cur.length - 1);
          cur = '${cur.substring(0, cut)}$frag${cur.substring(cut)}';
        } else {
          cur = '$cur$frag';
        }
    }
  }
  return cur;
}

/// Checks exact single-rule `leftmostFirst` parity between [ir] and
/// `dart:core` [RegExp.matchAsPrefix] across every UTF-16 offset `0..length`.
/// Returns `null` if identical, or a detailed mismatch diagnostic.
String? _checkLeftmostFirstParity(
  ScannerIr ir,
  String pattern, {
  required bool unicode,
  required bool caseSensitive,
  required bool multiLine,
  required bool dotAll,
  required String input,
  Set<int> nonNullGroups = const <int>{},
}) {
  final re = RegExp(
    pattern,
    unicode: unicode,
    caseSensitive: caseSensitive,
    multiLine: multiLine,
    dotAll: dotAll,
  );
  final ruleMeta = ir.rules[0];
  final hasLookahead = ruleMeta.matchEndReg != null;

  for (var start = 0; start <= input.length; start++) {
    final expected = re.matchAsPrefix(input, start) as RegExpMatch?;
    final actual = interpretScannerIr(ir, input, start);
    if (expected == null) {
      if (actual != null) {
        return 'Unexpected match at start=$start on ${_escapeDebugString(input)}: '
            'got (${actual.start}..${actual.end}, caps=${actual.captures}), '
            'expected null';
      }
      continue;
    }
    if (actual == null) {
      return 'Missed match at start=$start on ${_escapeDebugString(input)}: '
          'expected (${expected.start}..${expected.end})';
    }
    if (actual.ruleId != 0 ||
        actual.start != expected.start ||
        actual.end != expected.end) {
      return 'Span mismatch at start=$start on ${_escapeDebugString(input)}: '
          'got (${actual.start}..${actual.end}), '
          'expected (${expected.start}..${expected.end})';
    }
    if (actual.captures.length != expected.groupCount) {
      return 'Capture count mismatch: got ${actual.captures.length}, '
          'expected ${expected.groupCount}';
    }
    final maxCapEnd = hasLookahead ? input.length : actual.end;
    for (var g = 1; g <= expected.groupCount; g++) {
      final expText = expected.group(g);
      final span = actual.captures[g - 1];
      if (nonNullGroups.contains(g) && span == null) {
        return 'nonNullCaptureGroups guaranteed group $g non-null, '
            'but got null at start=$start on ${_escapeDebugString(input)}';
      }
      if (expText == null) {
        if (span != null) {
          return 'Capture $g expected null at start=$start on '
              '${_escapeDebugString(input)}, got $span';
        }
        continue;
      }
      if (span == null) {
        return 'Capture $g expected ${_escapeDebugString(expText)} at '
            'start=$start on ${_escapeDebugString(input)}, got null';
      }
      if (span.$1 < actual.start || span.$1 > span.$2 || span.$2 > maxCapEnd) {
        return 'Capture $g span $span out of bounds '
            '[${actual.start}..$maxCapEnd]';
      }
      final actText = input.substring(span.$1, span.$2);
      if (actText != expText) {
        return 'Capture $g text mismatch at start=$start on '
            '${_escapeDebugString(input)}: got ${_escapeDebugString(actText)}, '
            'expected ${_escapeDebugString(expText)}';
      }
      final capName = ruleMeta.captures[g - 1].name;
      if (capName != null && expected.namedGroup(capName) != actText) {
        return 'Named capture "$capName" mismatch: got '
            '${_escapeDebugString(actText)}, '
            'expected ${_escapeDebugString(expected.namedGroup(capName) ?? '')}';
      }
    }
  }
  return null;
}

bool _isLeadSurrogate(int u) => (u & 0xFC00) == 0xD800;
bool _isTrailSurrogate(int u) => (u & 0xFC00) == 0xDC00;

/// Builds a regex fragment matching the exact suffix `input.substring(candEnd)`
/// anchored to true end-of-string `$(?![\s\S])` (which holds ONLY at
/// `offset == input.length` even when `multiLine: true` or mid-surrogate!).
String _exactSuffixAnchorRegex(
  String input,
  int candEnd, {
  required bool unicode,
}) {
  final buf = StringBuffer();
  var i = candEnd;
  while (i < input.length) {
    final u0 = input.codeUnitAt(i);
    if (unicode &&
        i + 1 < input.length &&
        _isLeadSurrogate(u0) &&
        _isTrailSurrogate(input.codeUnitAt(i + 1))) {
      final u1 = input.codeUnitAt(i + 1);
      final cp = 0x10000 + ((u0 - 0xD800) << 10) + (u1 - 0xDC00);
      buf.write('\\u{${cp.toRadixString(16)}}');
      i += 2;
    } else {
      buf.write('\\u${u0.toRadixString(16).padLeft(4, '0')}');
      i += 1;
    }
  }
  buf.write(r'$(?![\s\S])');
  return buf.toString();
}

final class _OracleRuleSpec {
  const _OracleRuleSpec({
    required this.name,
    required this.isLiteral,
    required this.rawSource,
    required this.bodySource,
    this.lookaheadSource,
    this.caseSensitive = true,
    this.multiLine = false,
    this.dotAll = false,
  });

  final String name;
  final bool isLiteral;
  final String rawSource;
  final String bodySource;
  final String? lookaheadSource;
  final bool caseSensitive;
  final bool multiLine;
  final bool dotAll;

  RuleSpec toRuleSpec() => RuleSpec(
    name,
    isLiteral
        ? RulePattern.string(rawSource, caseSensitive: caseSensitive)
        : RulePattern.regexp(
            rawSource,
            caseSensitive: caseSensitive,
            multiLine: multiLine,
            dotAll: dotAll,
          ),
  );
}

/// Ground-truth brute-force `dart:core` `RegExp` reference oracle for
/// `MatchPolicy.longestMatch` at exact UTF-16 offset [pos] (`matchAt` /
/// `stickySurrogateStepBack: false`).
///
/// Evaluates every rule `R_i` independently at [pos] across all candidate
/// effective match ends `candEnd` from `input.length` down to `pos`, preserving
/// true surrounding lookbehind (`^`, `\b`, `\B`) and lookahead (`$`, `\b`,
/// `\B`, `(?=r2)`) context in [input], and returns `(winningRuleId, maxEnd)`.
(int ruleId, int end)? _bruteForceLongestMatchAt(
  List<_OracleRuleSpec> rules,
  String input,
  int pos, {
  required bool unicode,
}) {
  final isPosMidSurrogate =
      unicode &&
      pos > 0 &&
      pos < input.length &&
      _isLeadSurrogate(input.codeUnitAt(pos - 1)) &&
      _isTrailSurrogate(input.codeUnitAt(pos));

  for (var candEnd = input.length; candEnd >= pos; candEnd--) {
    final isCandMidSurrogate =
        unicode &&
        candEnd > 0 &&
        candEnd < input.length &&
        _isLeadSurrogate(input.codeUnitAt(candEnd - 1)) &&
        _isTrailSurrogate(input.codeUnitAt(candEnd));

    // In `unicode: true`:
    // 1. From a mid-surrogate `pos`, `afterLeadSurrogate` blocks lone trail
    //    surrogates and `input[pos]` is `0xDC00..0xDFFF`, so zero consuming
    //    transitions exist (`candEnd` can only equal `pos`).
    // 2. No consuming transition starting at `<= candEnd - 1` can split a valid
    //    surrogate pair to stop at a mid-surrogate `candEnd`.
    if ((isPosMidSurrogate && candEnd > pos) ||
        (isCandMidSurrogate && candEnd != pos)) {
      continue;
    }

    for (var rIdx = 0; rIdx < rules.length; rIdx++) {
      final r = rules[rIdx];
      if (_doesRuleMatchExactSpanInContext(
        r,
        input,
        pos,
        candEnd,
        unicode: unicode,
        isPosMidSurrogate: isPosMidSurrogate,
      )) {
        return (rIdx, candEnd);
      }
    }
  }
  return null;
}

bool _doesRuleMatchExactSpanInContext(
  _OracleRuleSpec rule,
  String input,
  int pos,
  int candEnd, {
  required bool unicode,
  required bool isPosMidSurrogate,
}) {
  final bodyPat = rule.isLiteral
      ? RegExp.escape(rule.rawSource)
      : rule.bodySource;
  final laGuard = rule.lookaheadSource != null
      ? '(?=${rule.lookaheadSource})'
      : '';

  if (isPosMidSurrogate) {
    assert(candEnd == pos);
    // At `pos - 1`, `(input[pos - 1], input[pos])` is a valid astral surrogate
    // pair (`\u{10000}-\u{10FFFF}`), whereas at `pos` (`0xDC00..0xDFFF`) it is
    // not. Prepending `(?![\u{10000}-\u{10FFFF}])` forces Irregexp's sticky
    // `OptionallyStepBackToLeadSurrogate` attempt at `pos - 1` to fail
    // immediately and fall back to evaluating at exact `pos`!
    final re = RegExp(
      r'(?![\u{10000}-\u{10FFFF}])'
      '(?:$bodyPat)$laGuard',
      unicode: unicode,
      caseSensitive: rule.caseSensitive,
      multiLine: rule.multiLine,
      dotAll: rule.dotAll,
    );
    final m = re.matchAsPrefix(input, pos);
    return m != null && m.start == pos && m.end == pos;
  }

  final tailAnchor = _exactSuffixAnchorRegex(input, candEnd, unicode: unicode);
  final fullPattern = '(?:$bodyPat)$laGuard(?=$tailAnchor)';
  final re = RegExp(
    fullPattern,
    unicode: unicode,
    caseSensitive: rule.caseSensitive,
    multiLine: rule.multiLine,
    dotAll: rule.dotAll,
  );
  final m = re.matchAsPrefix(input, pos);
  return m != null && m.start == pos;
}

// ===========================================================================
// Temp Workspace Helpers for Family 5 Batched Cross-Mode Execution
// ===========================================================================

String _dartSingleQuoted(String raw) {
  final buf = StringBuffer("'");
  for (var i = 0; i < raw.length; i++) {
    final u = raw.codeUnitAt(i);
    switch (u) {
      case 0x08:
        buf.write(r'\b');
      case 0x09:
        buf.write(r'\t');
      case 0x0A:
        buf.write(r'\n');
      case 0x0B:
        buf.write(r'\v');
      case 0x0C:
        buf.write(r'\f');
      case 0x0D:
        buf.write(r'\r');
      case 0x24:
        buf.write(r'\$');
      case 0x27:
        buf.write(r'\x27');
      case 0x5C:
        buf.write(r'\\');
      default:
        if (u >= 0x20 && u <= 0x7E) {
          buf.writeCharCode(u);
        } else if (u <= 0xFF) {
          buf.write('\\x${u.toRadixString(16).padLeft(2, '0')}');
        } else {
          buf.write('\\u${u.toRadixString(16).padLeft(4, '0')}');
        }
    }
  }
  buf.write("'");
  return buf.toString();
}

void _writeTempWorkspaceConfig(Directory tempDir) {
  final configUri = Isolate.packageConfigSync!;
  final raw =
      jsonDecode(
            File.fromUri(configUri).readAsStringSync(),
          )
          as Map<String, Object?>;
  final packages = (raw['packages']! as List<Object?>)
      .whereType<Map<String, Object?>>()
      .toList();
  final rewritten = <Map<String, Object?>>[
    for (final pkg in packages)
      <String, Object?>{
        ...pkg,
        'rootUri': configUri.resolve(pkg['rootUri']! as String).toString(),
      },
  ];
  File('${tempDir.path}/.dart_tool/package_config.json')
    ..createSync(recursive: true)
    ..writeAsStringSync(
      jsonEncode(<String, Object?>{...raw, 'packages': rewritten}),
    );
  File('${tempDir.path}/analysis_options.yaml').writeAsStringSync(
    'include: package:dart_flutter_team_lints/analysis_options.yaml\n'
    'analyzer:\n'
    '  errors:\n'
    '    lines_longer_than_80_chars: ignore\n'
    '    unreachable_from_main: ignore\n',
  );
}

final RegExp _decodeTableCallRe = RegExp(
  r"decodeScannerTable\(\s*((?:'[^']*'\s*)+)\)",
);
final RegExp _singleQuotedChunkRe = RegExp(r"'([^']*)'");
final RegExp _base64CharsRe = RegExp(r'^[A-Za-z0-9+/=]*$');

void _assert15BitSafeDartSource(String dartSource, {required String label}) {
  for (var i = 0; i < dartSource.length; i++) {
    final u = dartSource.codeUnitAt(i);
    if (u > 0x7F) {
      fail(
        '$label emitted non-ASCII code unit 0x${u.toRadixString(16)} at $i',
      );
    }
  }
  if (dartSource.contains(r'\u')) {
    fail('$label emitted \\u escape instead of pure Base64 ASCII');
  }
  for (final call in _decodeTableCallRe.allMatches(dartSource)) {
    final buf = StringBuffer();
    for (final chunk in _singleQuotedChunkRe.allMatches(call.group(1)!)) {
      final s = chunk.group(1)!;
      if (!_base64CharsRe.hasMatch(s)) {
        fail('$label emitted non-Base64 table chunk "$s"');
      }
      buf.write(s);
    }
    decodeScannerTable(buf.toString());
  }
}

// ===========================================================================
// Family 6 Sub-Grammar Generators (`int`, `double`, `BigInt`)
// ===========================================================================

final RegExp _exactIntTargetSyntax = RegExp(
  r'^[+-]?(?:[0-9]+|0[xX][0-9a-fA-F]+)$(?!['
  r'\s\S])',
);
final RegExp _exactDoubleTargetSyntax = RegExp(
  r'^[+-]?(?:(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?|Infinity|NaN)$(?!['
  r'\s\S])',
);

final BigInt _minSigned64 = BigInt.parse('-9223372036854775808');
final BigInt _maxSigned64 = BigInt.parse('9223372036854775807');

final class _NumericSubGrammar {
  const _NumericSubGrammar({
    required this.pattern,
    required this.caseSensitive,
    required this.samples,
    required this.extremalSamples,
  });

  final String pattern;
  final bool caseSensitive;
  final List<String> samples;
  final List<String> extremalSamples;
}

/// Generates a random non-empty sub-grammar guaranteed to be a subset of valid
/// zero-whitespace Dart `int` / `BigInt` syntax, along with random samples and
/// extremal max-magnitude boundary strings (such as `999...` and `fff...`).
_NumericSubGrammar _genValidIntSubGrammar(Random rng) {
  final branchCount = 1 + rng.nextInt(3);
  final branches = <String>[];
  final samples = <String>[];
  final extremals = <String>[];
  // Only use `caseSensitive: false` when all branches remain valid under `/i`
  // (`0x`/`0X` and `a-f`/`A-F` are valid in both cases for int/BigInt!).
  final caseSensitive = rng.nextInt(4) != 0;

  for (var b = 0; b < branchCount; b++) {
    final kind = rng.nextInt(6);
    switch (kind) {
      case 0:
        // Bounded or unbounded decimal integer.
        final signChoice = rng.nextInt(4);
        final (signPat, signSamples) = switch (signChoice) {
          0 => ('', const <String>['']),
          1 => (r'\+', const <String>['+']),
          2 => ('-', const <String>['-']),
          _ => ('[+-]?', const <String>['', '+', '-']),
        };
        final leadZeros = rng.nextInt(3) == 0 ? '0*' : '';
        final maxHi = 1 + rng.nextInt(9); // '1'..'9'
        final hiChar = String.fromCharCode(0x30 + maxHi);
        final unbounded = rng.nextInt(4) == 0;
        if (unbounded) {
          branches.add('$signPat$leadZeros[0-$hiChar]+');
          for (final s in signSamples) {
            samples.add('${s}0');
            samples.add('$s$hiChar');
            extremals.add('$s${hiChar * 22}');
          }
        } else {
          // Focus heavily around the 18..20 digit 64-bit boundary!
          final lenChoices = <int>[1, 4, 10, 17, 18, 19, 20, 21];
          final maxLen = lenChoices[rng.nextInt(lenChoices.length)];
          final minLen = 1 + rng.nextInt(min(3, maxLen));
          branches.add('$signPat$leadZeros[0-$hiChar]{$minLen,$maxLen}');
          for (final s in signSamples) {
            samples.add('$s${'0' * minLen}');
            extremals.add('$s${hiChar * maxLen}');
            if (leadZeros.isNotEmpty) {
              extremals.add('${s}000${hiChar * maxLen}');
            }
          }
        }
      case 1:
        // Exact 64-bit signed decimal boundary neighborhood!
        final exactBoundary = rng.nextInt(4);
        switch (exactBoundary) {
          case 0:
            // Max positive 64-bit: 9223372036854775807 (valid 64-bit).
            branches.add(r'\+?0*922337203685477580[0-7]');
            samples.add('9223372036854775800');
            extremals.add('9223372036854775807');
            extremals.add('+009223372036854775807');
          case 1:
            // Positive overflow by 1: 9223372036854775808 (overflows int64!).
            branches.add('922337203685477580[0-8]');
            samples.add('9223372036854775807');
            extremals.add('9223372036854775808');
          case 2:
            // Min negative 64-bit: -9223372036854775808 (valid 64-bit!).
            branches.add('-0*922337203685477580[0-8]');
            samples.add('-9223372036854775800');
            extremals.add('-9223372036854775808');
            extremals.add('-009223372036854775808');
          default:
            // Negative overflow by 1: -9223372036854775809 (overflows int64!).
            branches.add('-922337203685477580[0-9]');
            samples.add('-9223372036854775808');
            extremals.add('-9223372036854775809');
        }
      case 2:
        // Hexadecimal integer (`0x` / `0X`) around 15..17 nybbles.
        final signChoice = rng.nextInt(3);
        final (signPat, signSamples) = switch (signChoice) {
          0 => ('', const <String>['']),
          1 => ('-', const <String>['-']),
          _ => ('[+-]?', const <String>['', '+', '-']),
        };
        final xPat = rng.nextBool() ? '0[xX]' : '0x';
        final leadZeros = rng.nextBool() ? '0*' : '';
        final nybbles = <int>[1, 4, 8, 15, 16, 17][rng.nextInt(6)];
        final hexClass = rng.nextBool() ? '[0-9a-fA-F]' : '[0-7]';
        final maxHex = hexClass == '[0-7]' ? '7' : 'f';
        branches.add('$signPat$xPat$leadZeros$hexClass{1,$nybbles}');
        for (final s in signSamples) {
          samples.add('${s}0x0');
          extremals.add('${s}0x${maxHex * nybbles}');
        }
      case 3:
        // Exact 64-bit signed hex boundary (`0x7fffffffffffffff` vs `-0x8000000000000000`).
        if (rng.nextBool()) {
          final hi = rng.nextBool() ? '[0-7]' : '[0-8]';
          final maxFirst = hi == '[0-7]' ? '7' : '8';
          branches.add('0x0*$hi[0-9a-fA-F]{15}');
          samples.add('0x1000000000000000');
          extremals.add('0x$maxFirst${'f' * 15}');
        } else {
          final tail = rng.nextBool() ? '0{15}' : '[01]0{14}';
          final maxTail = tail == '0{15}' ? '0' * 15 : '1${'0' * 14}';
          branches.add('-0X0*8$tail');
          samples.add('-0X8${'0' * 15}');
          extremals.add('-0X008$maxTail');
        }
      case 4:
        // `\d` shorthand (ASCII `[0-9]` in Dart RegExp even under `unicode: true`).
        final k = 1 + rng.nextInt(19);
        branches.add('\\d{1,$k}');
        samples.add('0');
        extremals.add('9' * k);
      default:
        // Exact signed/unsigned integer literal.
        final v = rng.nextInt(1000000) - 500000;
        final lit = v >= 0 && rng.nextBool() ? '\\+$v' : '$v';
        final valStr = v >= 0 && lit.startsWith(r'\+') ? '+$v' : '$v';
        branches.add(lit);
        samples.add(valStr);
        extremals.add(valStr);
    }
  }

  final pattern = branches.length == 1 ? branches[0] : branches.join('|');
  return _NumericSubGrammar(
    pattern: pattern,
    caseSensitive: caseSensitive,
    samples: samples,
    extremalSamples: extremals,
  );
}

/// Generates a random non-empty sub-grammar guaranteed to be a subset of valid
/// zero-whitespace Dart `double` syntax.
_NumericSubGrammar _genValidDoubleSubGrammar(Random rng) {
  final branchCount = 1 + rng.nextInt(3);
  final branches = <String>[];
  final samples = <String>[];
  var allowCaseInsensitive = true;

  for (var b = 0; b < branchCount; b++) {
    final signChoice = rng.nextInt(4);
    final (signPat, signSample) = switch (signChoice) {
      0 => ('', ''),
      1 => (r'\+', '+'),
      2 => ('-', '-'),
      _ => ('[+-]?', '-'),
    };
    final expChoice = rng.nextInt(3);
    final (expPat, expSample) = switch (expChoice) {
      0 => ('', ''),
      1 => ('[eE][0-9]{1,3}', 'e12'),
      _ => ('[eE][+-]?[0-9]{1,2}', 'E-5'),
    };

    switch (rng.nextInt(6)) {
      case 0:
        // Integer with optional exponent (`123`, `-42e10`).
        branches.add('$signPat[0-9]{1,8}$expPat');
        samples.add('${signSample}42$expSample');
      case 1:
        // `digits.digits` with optional exponent (`3.14`, `+0.5E-2`).
        branches.add('$signPat[0-9]+\\.[0-9]+$expPat');
        samples.add('${signSample}3.14$expSample');
      case 2:
        // Trailing dot `digits.` with optional exponent (`10.`, `0.e5`).
        branches.add('$signPat[0-9]+\\.[0-9]*$expPat');
        samples.add('${signSample}10.$expSample');
        samples.add('${signSample}10.25$expSample');
      case 3:
        // Leading dot `.digits` with optional exponent (`.5`, `-.125e+3`).
        branches.add('$signPat\\.[0-9]+$expPat');
        samples.add('$signSample.5$expSample');
      case 4:
        // Exact case-sensitive `Infinity`.
        allowCaseInsensitive = false;
        branches.add('${signPat}Infinity');
        samples.add('${signSample}Infinity');
      default:
        // Exact case-sensitive `NaN`.
        allowCaseInsensitive = false;
        branches.add('${signPat}NaN');
        samples.add('${signSample}NaN');
    }
  }

  final caseSensitive = !allowCaseInsensitive || rng.nextInt(3) != 0;
  final pattern = branches.length == 1 ? branches[0] : branches.join('|');
  return _NumericSubGrammar(
    pattern: pattern,
    caseSensitive: caseSensitive,
    samples: samples,
    extremalSamples: samples,
  );
}

/// Generates a mutated capture pattern around numeric syntax (mixing subtle
/// invalid mutations with occasional benign mutations) without zero-width
/// assertions so `L(capture)` equals its plain language.
(String pattern, bool caseSensitive, List<String> probeSamples)
_genMutatedNumericCandidate(Random rng, CaptureTargetType target) {
  final isDouble = target == CaptureTargetType.doubleType;
  final base = isDouble
      ? _genValidDoubleSubGrammar(rng)
      : _genValidIntSubGrammar(rng);

  final mutation = rng.nextInt(14);
  switch (mutation) {
    case 0:
      // Make entire pattern nullable (admits `""`).
      return (
        '(?:${base.pattern})?',
        base.caseSensitive,
        <String>['', ...base.samples],
      );
    case 1:
      // Make digits after sign optional (admits bare `+` / `-` or `""`).
      return (r'[+-][0-9]*', true, const <String>['+', '-', '+0', '-9']);
    case 2:
      // Incomplete hex prefix (`0x` with `*` instead of `+`, or hex in double!).
      return (
        r'[+-]?0[xX][0-9a-fA-F]*',
        true,
        const <String>['0x', '-0X', '0x1F'],
      );
    case 3:
      // Out-of-range hex digit `g`.
      return (
        r'0x[0-9a-g]+',
        base.caseSensitive,
        const <String>['0x1', '0xg', '0x1g'],
      );
    case 4:
      // Incomplete scientific exponent (`1e`, `1e+`).
      return (
        r'[0-9]+[eE][+-]?[0-9]*',
        true,
        const <String>['1e', '1e+', '1e2'],
      );
    case 5:
      // Bare dot `.` (`[0-9]*\.[0-9]*` admits `.`).
      return (r'[0-9]*\.[0-9]*', true, const <String>['.', '0.', '.5', '1.2']);
    case 6:
      // Double decimal point (`1.2.3`).
      return (r'[0-9]+(?:\.[0-9]+){1,2}', true, const <String>['1.2', '1.2.3']);
    case 7:
      // Case-insensitive `Infinity` / `NaN` (admits `infinity` / `nan`, which
      // `double.parse` rejects in Dart!).
      return (
        'Infinity|NaN',
        false,
        const <String>['Infinity', 'infinity', 'NaN', 'nan'],
      );
    case 8:
      // Digit separator underscore (`1_000` is Dart source syntax, NOT accepted
      // by `int.parse` / `BigInt.parse` / `double.parse`!).
      return (r'[0-9]+(?:_[0-9]+)?', true, const <String>['42', '1_0']);
    case 9:
      // Unicode `\p{Nd}+` (admits Arabic-Indic `'٠'` U+0660, rejected by Dart
      // `int.parse` / `BigInt.parse` / `double.parse`!).
      return (r'\p{Nd}+', true, const <String>['0', '9', '٠', '९']);
    case 10:
      // Double sign (`--1` or `+-2`).
      return (r'[+-]{1,2}[0-9]+', true, const <String>['+1', '-1', '--1']);
    case 11:
      // Trailing unit suffix (`42px` / `42n`).
      return (
        '(?:${base.pattern})n?',
        base.caseSensitive,
        <String>[...base.samples, '${base.samples.first}n'],
      );
    case 12:
      // Valid decimal integer (`123`) tested against all 3 target types
      // (actually VALID for `int`, `BigInt`, AND `double`!).
      return (r'[+-]?[0-9]{1,6}', true, const <String>['0', '+42', '-999999']);
    default:
      // Valid hex integer (`0x1A`) — valid for `int`/`BigInt`, INVALID for `double`!
      return (r'0x[0-9a-fA-F]{1,4}', true, const <String>['0x0', '0x1A']);
  }
}

bool _canParseForTarget(String s, CaptureTargetType target) {
  // Target syntax in `re2dart` intentionally forbids leading/trailing whitespace
  // even though Dart's `*.parse` trims whitespace.
  if (s.trim() != s) {
    return false;
  }
  try {
    switch (target) {
      case CaptureTargetType.intType:
      case CaptureTargetType.bigIntType:
        BigInt.parse(s);
        return _exactIntTargetSyntax.hasMatch(s);
      case CaptureTargetType.doubleType:
        double.parse(s);
        return _exactDoubleTargetSyntax.hasMatch(s);
    }
  } on FormatException {
    return false;
  }
}

// ===========================================================================
// Top-Level Property Case Record Typedefs
// ===========================================================================

typedef _SurrogateCase = ({
  _PNode ast,
  bool unicode,
  bool caseSensitive,
  bool multiLine,
  bool dotAll,
  List<String> inputs,
});

typedef _LongestOracleCase = ({
  List<_OracleRuleSpec> rules,
  bool unicode,
  List<String> inputs,
});

typedef _PermCase = ({
  List<RuleSpec> rules,
  List<String> keywords,
  bool caseSensitive,
  List<String> inputs,
});

typedef _LeftmostCase = ({
  _PNode ast,
  bool unicode,
  bool caseSensitive,
  bool multiLine,
  bool dotAll,
  List<String> inputs,
});

typedef _FourWayCase = ({
  List<(_PNode ast, bool cs, bool ml, bool da)> rules,
  bool unicode,
  MatchPolicy policy,
  List<String> inputs,
});

typedef _PositiveSubsetCase = ({
  CaptureTargetType target,
  _NumericSubGrammar grammar,
  bool unicode,
});

typedef _MutatedSubsetCase = ({
  CaptureTargetType target,
  String pattern,
  bool unicode,
  bool caseSensitive,
  List<String> probes,
});

// ===========================================================================
// Main Test Entry Point — All 6 Property Families
// ===========================================================================

void main() {
  group('Harness Self-Test — Deterministic AST, String & List Shrinkers', () {
    test('shrinkers deterministically minimize synthetic failing cases', () {
      // 1. UTF-16 string shrinker preserves surrogate-triggered predicates and
      // reduces surrounding noise to minimal witness.
      final noisy = 'hello_world_\uDC00\uD800_trailing_stuff_12345';
      final shrunkStr = _shrinkUtf16String(
        noisy,
        (s) => s.contains('\uDC00\uD800'),
      );
      expect(shrunkStr, equals('\uDC00\uD800'));

      // 2. AST shrinker reduces complex tree to minimal failing node while
      // preserving valid regular-subset syntax.
      const tree = _PRoot(
        body: _PAlt(<_PNode>[
          _PSeq(<_PNode>[
            _PCap(named: true, body: _PLit('x', <String>['x'])),
            _PQuant(body: _PDot(), min: 1, max: 4, greedy: false),
          ]),
          _PClass(
            negated: true,
            items: <String>['a-z', '0-9', r'\uD800-\uDBFF'],
            samples: <String>['!'],
          ),
        ]),
        trailingLookahead: _PLit('z', <String>['z']),
      );
      final shrunkTree = _shrinkPNode(
        tree,
        (n) => n.render(unicode: true).contains(r'\uD800-\uDBFF'),
      );
      expect(shrunkTree.render(unicode: true), equals(r'[\uD800-\uDBFF]'));

      // 3. Rule-list shrinker reduces multi-rule list to minimal failing pair.
      final shrunkRules = _shrinkList<String>(
        const <String>['r0', 'needA', 'r2', 'r3', 'needB', 'r5'],
        (l) => l.contains('needA') && l.contains('needB'),
        minLength: 2,
      );
      expect(shrunkRules, equals(const <String>['needA', 'needB']));
    });
  });

  // -------------------------------------------------------------------------
  // Property Family 1: UTF-16 / Astral / Lone-Surrogate Handling
  // -------------------------------------------------------------------------
  group('Property Family 1 — UTF-16, Astral & Lone-Surrogate Handling', () {
    test('140 surrogate-heavy ASTs across unicode: true/false match RegExp & '
        'table runner on valid pairs, swapped/adjacent/lone surrogates, and '
        'mid-surrogate start offsets', () {
      _runProperty<_SurrogateCase>(
        name: 'UTF-16 / Astral / Lone-Surrogate Parity',
        baseSeed: 0x51A1_0001,
        trials: 140,
        generate: (rng, trial) {
          final unicode = trial.isEven;
          final caseSensitive = rng.nextBool();
          final multiLine = rng.nextBool();
          final dotAll = rng.nextBool();
          final ast = _AstGenerator(
            rng,
            _GrammarConfig(
              unicode: unicode,
              surrogateHeavy: true,
              maxDepth: 2,
              maxCaptures: 3,
            ),
          ).generateRoot();
          final vocab = ast.collectVocabulary();
          final inputs = <String>[
            // Always include canonical mid-surrogate, swapped, adjacent-lead,
            // and lone-surrogate boundary probes!
            '😀', // start=1 is mid-surrogate!
            'a😀b', // start=2 is mid-surrogate!
            '\uDC00\uD800', // swapped trail + lead
            '\uD83D\uD83D\uDE00', // adjacent lead before valid pair
            '\uD83D\uDE00\uDE00', // valid pair before lone trail
            '\uD800', // lone lead at start & EOF
            '\uDC00', // lone trail at start & EOF
            'a\uD800b\uDC00c', // lone surrogates in middle
            '\u{10000}\u{10FFFF}', // min & max astral code points
            ..._synthesizeAdversarialInputs(
              rng,
              vocab,
              count: 6,
              maxTokens: 7,
              injectSurrogateMutations: true,
            ),
          ];
          return (
            ast: ast,
            unicode: unicode,
            caseSensitive: caseSensitive,
            multiLine: multiLine,
            dotAll: dotAll,
            inputs: inputs,
          );
        },
        check: (tc) {
          final pattern = tc.ast.render(unicode: tc.unicode);
          final CompiledScanner compiled;
          try {
            compiled = compileScanner(
              <RuleSpec>[
                RuleSpec(
                  'r0',
                  RulePattern.regexp(
                    pattern,
                    caseSensitive: tc.caseSensitive,
                    multiLine: tc.multiLine,
                    dotAll: tc.dotAll,
                  ),
                ),
              ],
              unicode: tc.unicode,
              matchPolicy: MatchPolicy.leftmostFirst,
              allowEmptyMatch: true,
              checkShadowing: false,
              maxTdfaStates: 6000,
            );
          } on ScannerCompileException {
            return null;
          }

          final ir = compiled.toIr()..validate();
          final nonNull = compiled.nonNullCaptureGroups(0);

          // Check both table layouts on both sticky (`runTableMatch`) and
          // non-sticky (`runTableMatchAt`) entry points at every UTF-16 offset,
          // including mid-surrogate `start = 1` inside `'😀'`!
          final tableEq = buildScannerTable(
            ir,
            layout: TableLayout.equivalenceStride,
          );
          final tableRd = buildScannerTable(
            ir,
            layout: TableLayout.rowDisplacement,
          );
          final regsEq = createTableRegisters(tableEq);
          final regsRd = createTableRegisters(tableRd);
          final outEq = createTableMatchOut();
          final outRd = createTableMatchOut();

          for (final input in tc.inputs) {
            final err = _checkLeftmostFirstParity(
              ir,
              pattern,
              unicode: tc.unicode,
              caseSensitive: tc.caseSensitive,
              multiLine: tc.multiLine,
              dotAll: tc.dotAll,
              input: input,
              nonNullGroups: nonNull,
            );
            if (err != null) return err;

            for (var pos = 0; pos <= input.length; pos++) {
              final irSticky = interpretScannerIr(
                ir,
                input,
                pos,
                stickySurrogateStepBack: true,
              );
              final rEqSticky = runTableMatch(
                tableEq,
                input,
                pos,
                regsEq,
                outEq,
              );
              final rRdSticky = runTableMatch(
                tableRd,
                input,
                pos,
                regsRd,
                outRd,
              );
              final expStickyRule = irSticky?.ruleId ?? -1;
              if (rEqSticky != expStickyRule || rRdSticky != expStickyRule) {
                return 'Sticky table rule mismatch at pos=$pos on '
                    '${_escapeDebugString(input)}: ir=$expStickyRule, '
                    'eq=$rEqSticky, rd=$rRdSticky';
              }
              if (irSticky != null) {
                if (outEq[0] != irSticky.start ||
                    outEq[1] != irSticky.end ||
                    outRd[0] != irSticky.start ||
                    outRd[1] != irSticky.end) {
                  return 'Sticky table span mismatch at pos=$pos on '
                      '${_escapeDebugString(input)}';
                }
              }

              final irExact = interpretScannerIr(
                ir,
                input,
                pos,
                stickySurrogateStepBack: false,
              );
              final rEqExact = runTableMatchAt(
                tableEq,
                input,
                pos,
                regsEq,
                outEq,
              );
              final rRdExact = runTableMatchAt(
                tableRd,
                input,
                pos,
                regsRd,
                outRd,
              );
              final expExactRule = irExact?.ruleId ?? -1;
              if (rEqExact != expExactRule || rRdExact != expExactRule) {
                return 'Non-sticky matchAt mismatch at pos=$pos on '
                    '${_escapeDebugString(input)}: ir=$expExactRule, '
                    'eq=$rEqExact, rd=$rRdExact';
              }
              if (irExact != null) {
                if (outEq[0] != irExact.start ||
                    outEq[1] != irExact.end ||
                    outRd[0] != irExact.start ||
                    outRd[1] != irExact.end) {
                  return 'Non-sticky matchAt span mismatch at pos=$pos on '
                      '${_escapeDebugString(input)}';
                }
              }
            }
          }
          return null;
        },
        shrink: (tc, fails) {
          // Shrink failing input list to 1 input, then shrink AST & string.
          final oneInputList = _shrinkList<String>(
            tc.inputs,
            (ins) => fails((
              ast: tc.ast,
              unicode: tc.unicode,
              caseSensitive: tc.caseSensitive,
              multiLine: tc.multiLine,
              dotAll: tc.dotAll,
              inputs: ins,
            )),
          );
          final shrunkAst = _shrinkPNode(
            tc.ast,
            (n) => fails((
              ast: n,
              unicode: tc.unicode,
              caseSensitive: tc.caseSensitive,
              multiLine: tc.multiLine,
              dotAll: tc.dotAll,
              inputs: oneInputList,
            )),
          );
          final shrunkInput = _shrinkUtf16String(
            oneInputList.first,
            (s) => fails((
              ast: shrunkAst,
              unicode: tc.unicode,
              caseSensitive: tc.caseSensitive,
              multiLine: tc.multiLine,
              dotAll: tc.dotAll,
              inputs: <String>[s],
            )),
          );
          return (
            ast: shrunkAst,
            unicode: tc.unicode,
            caseSensitive: tc.caseSensitive,
            multiLine: tc.multiLine,
            dotAll: tc.dotAll,
            inputs: <String>[shrunkInput],
          );
        },
        describe: (tc) =>
            'pattern: /${tc.ast.render(unicode: tc.unicode)}/ '
            '(unicode=${tc.unicode}, caseSensitive=${tc.caseSensitive}, '
            'multiLine=${tc.multiLine}, dotAll=${tc.dotAll})\n'
            'inputs: ${tc.inputs.map(_escapeDebugString).toList()}',
      );
    });
  });

  // -------------------------------------------------------------------------
  // Property Family 2: `MatchPolicy.longestMatch` Tie-Breaking & Prefix Dominance
  // -------------------------------------------------------------------------
  group('Property Family 2 — longestMatch Tie-Breaking & Prefix Dominance', () {
    test('Property 2A: 100 multi-rule scanners (shared prefixes, trailing '
        'lookahead, literals, /i, flags) match brute-force RegExp longestMatch '
        'oracle at every offset', () {
      const sharedPrefixTemplates =
          <(String body, String? la, bool isLit, List<String> samples)>[
            ('if', null, true, <String>['if', 'ifelse', 'ifx']),
            ('ifelse', null, true, <String>['ifelse', 'if']),
            ('in', null, true, <String>['in', 'int', 'into']),
            ('int', null, true, <String>['int', 'into', 'in']),
            ('==', null, true, <String>['==', '===', '=']),
            ('===', null, true, <String>['===', '==']),
            ('[a-c]+', null, false, <String>['a', 'ab', 'abc', 'cab']),
            ('a|ab|abc', null, false, <String>['a', 'ab', 'abc', 'abcd']),
            ('a+?', null, false, <String>['a', 'aa', 'aaa']),
            ('a', 'bc', false, <String>['abc', 'ab', 'abcd']),
            ('ab', 'c', false, <String>['abc', 'ab', 'abx']),
            ('[ab]+', 'x+', false, <String>['ax', 'abxx', 'ab', 'aba']),
            (r'\b[a-z]+\b', null, false, <String>['if', 'int', 'if else']),
            ('^[a-c]+', null, false, <String>['ab\nbc', 'cab']),
            ('[a-c]+\\\$', null, false, <String>['ab\nbc', 'abc']),
          ];

      _runProperty<_LongestOracleCase>(
        name: 'Multi-Rule longestMatch Brute-Force Oracle Parity',
        baseSeed: 0x51A2_0001,
        trials: 100,
        generate: (rng, trial) {
          final unicode = trial % 3 != 0;
          final ruleCount = 2 + rng.nextInt(4); // 2..5 rules
          final rules = <_OracleRuleSpec>[];
          final vocab = <String>{
            'a',
            'b',
            'c',
            'x',
            'i',
            'f',
            'n',
            't',
            '=',
            ' ',
            '\n',
            '😀',
            '\uD800',
          };

          for (var r = 0; r < ruleCount; r++) {
            final caseSensitive = rng.nextInt(3) != 0;
            final multiLine = rng.nextBool();
            final dotAll = rng.nextBool();
            if (rng.nextBool()) {
              final (body, la, isLit, samples) =
                  sharedPrefixTemplates[rng.nextInt(
                    sharedPrefixTemplates.length,
                  )];
              // Unescape `\$` in template literal above (`[a-c]+\$` -> `[a-c]+$`).
              final cleanBody = body.replaceAll(r'\$', r'$');
              final raw = la == null ? cleanBody : '$cleanBody(?=$la)';
              rules.add(
                _OracleRuleSpec(
                  name: 'r$r',
                  isLiteral: isLit,
                  rawSource: raw,
                  bodySource: cleanBody,
                  lookaheadSource: la,
                  caseSensitive: caseSensitive,
                  multiLine: !isLit && multiLine,
                  dotAll: !isLit && dotAll,
                ),
              );
              vocab.addAll(samples);
            } else {
              final gen = _AstGenerator(
                rng,
                _GrammarConfig(unicode: unicode, maxDepth: 1, maxCaptures: 2),
              ).generateRoot();
              final bodyStr = _PRoot(body: gen.body).render(unicode: unicode);
              final laStr = gen.trailingLookahead?.render(unicode: unicode);
              final raw = gen.render(unicode: unicode);
              rules.add(
                _OracleRuleSpec(
                  name: 'r$r',
                  isLiteral: false,
                  rawSource: raw,
                  bodySource: bodyStr,
                  lookaheadSource: laStr,
                  caseSensitive: caseSensitive,
                  multiLine: multiLine,
                  dotAll: dotAll,
                ),
              );
              vocab.addAll(gen.collectVocabulary());
            }
          }

          final inputs = _synthesizeAdversarialInputs(
            rng,
            vocab.toList(),
            count: 7,
            maxTokens: 7,
            injectSurrogateMutations: rng.nextInt(3) == 0,
          );
          return (rules: rules, unicode: unicode, inputs: inputs);
        },
        check: (tc) {
          final CompiledScanner compiled;
          try {
            compiled = compileScanner(
              <RuleSpec>[for (final r in tc.rules) r.toRuleSpec()],
              unicode: tc.unicode,
              matchPolicy: MatchPolicy.longestMatch,
              allowEmptyMatch: true,
              checkShadowing: false,
              maxTdfaStates: 6000,
            );
          } on ScannerCompileException {
            return null;
          }

          final ir = compiled.toIr()..validate();
          final tableRd = buildScannerTable(
            ir,
            layout: TableLayout.rowDisplacement,
          );
          final regsRd = createTableRegisters(tableRd);
          final outRd = createTableMatchOut();

          for (final input in tc.inputs) {
            for (var pos = 0; pos <= input.length; pos++) {
              final actual = interpretScannerIr(
                ir,
                input,
                pos,
                stickySurrogateStepBack: false,
              );
              final expected = _bruteForceLongestMatchAt(
                tc.rules,
                input,
                pos,
                unicode: tc.unicode,
              );
              if (expected == null) {
                if (actual != null) {
                  return 'Unexpected match at pos=$pos on '
                      '${_escapeDebugString(input)}: got rule=${actual.ruleId} '
                      '(${actual.start}..${actual.end}), expected null';
                }
              } else {
                if (actual == null) {
                  return 'Missed match at pos=$pos on '
                      '${_escapeDebugString(input)}: expected rule=${expected.$1} '
                      '($pos..${expected.$2})';
                }
                if (actual.start != pos ||
                    actual.end != expected.$2 ||
                    actual.ruleId != expected.$1) {
                  return 'longestMatch mismatch at pos=$pos on '
                      '${_escapeDebugString(input)}: got '
                      '(rule=${actual.ruleId}, ${actual.start}..${actual.end}), '
                      'expected (rule=${expected.$1}, $pos..${expected.$2})';
                }
              }

              // Confirm table runner agrees on the exact winner & span.
              final tRule = runTableMatchAt(tableRd, input, pos, regsRd, outRd);
              if (tRule != (expected?.$1 ?? -1)) {
                return 'Table runner rule mismatch at pos=$pos: '
                    'got $tRule, expected ${expected?.$1 ?? -1}';
              }
              if (expected != null &&
                  (outRd[0] != pos || outRd[1] != expected.$2)) {
                return 'Table runner span mismatch at pos=$pos: '
                    'got ${outRd[0]}..${outRd[1]}, expected $pos..${expected.$2}';
              }
            }
          }
          return null;
        },
        shrink: (tc, fails) {
          final minRules = _shrinkList<_OracleRuleSpec>(
            tc.rules,
            (rs) => fails((rules: rs, unicode: tc.unicode, inputs: tc.inputs)),
          );
          final minInputs = _shrinkList<String>(
            tc.inputs,
            (ins) => fails((rules: minRules, unicode: tc.unicode, inputs: ins)),
          );
          final minStr = _shrinkUtf16String(
            minInputs.first,
            (s) => fails((
              rules: minRules,
              unicode: tc.unicode,
              inputs: <String>[s],
            )),
          );
          return (
            rules: minRules,
            unicode: tc.unicode,
            inputs: <String>[minStr],
          );
        },
        describe: (tc) =>
            'unicode=${tc.unicode}\n'
            'rules: ${tc.rules.map((r) => '${r.name}:${r.isLiteral ? 'str' : 're'}(${r.rawSource}, cs=${r.caseSensitive}, ml=${r.multiLine}, da=${r.dotAll})').toList()}\n'
            'inputs: ${tc.inputs.map(_escapeDebugString).toList()}',
      );
    });

    test('Property 2B: rule-order permutation flips equal-length tie-breaks '
        'deterministically & strict-prefix keywords yield to longer [a-z]+', () {
      const kwSyllables = <String>['in', 'to', 'if', 'el', 'se', 'do', 'for'];

      _runProperty<_PermCase>(
        name: 'Rule Permutation Tie-Breaking & Keyword Prefix Dominance',
        baseSeed: 0x51A2_0002,
        trials: 100,
        generate: (rng, _) {
          final caseSensitive = rng.nextBool();
          // Build a random prefix-chained keyword set, e.g. ['in', 'into', 'if'].
          final kwSet = <String>{};
          final kwCount = 2 + rng.nextInt(4);
          var prev = '';
          for (var i = 0; i < kwCount; i++) {
            final syl = kwSyllables[rng.nextInt(kwSyllables.length)];
            final kw = (i.isOdd && prev.length <= 6) ? '$prev$syl' : syl;
            kwSet.add(kw);
            prev = kw;
          }
          final keywords = kwSet.toList();

          // Build rules: all keywords first, then a duplicate/overlapping
          // regex rule `[a-z]{2,4}`, then general identifier `[a-z]+`, plus
          // optional trailing-lookahead competing rule!
          final rules = <RuleSpec>[
            for (var i = 0; i < keywords.length; i++)
              RuleSpec(
                'kw$i',
                RulePattern.string(keywords[i], caseSensitive: caseSensitive),
              ),
            RuleSpec(
              'shortWord',
              RulePattern.regexp(r'[a-z]{2,4}', caseSensitive: caseSensitive),
            ),
            RuleSpec(
              'ident',
              RulePattern.regexp(r'[a-z]+', caseSensitive: caseSensitive),
            ),
            if (rng.nextBool())
              RuleSpec(
                'kwLook',
                RulePattern.regexp(
                  '${keywords.first}(?= )',
                  caseSensitive: caseSensitive,
                ),
              ),
          ];

          final inputs = <String>[
            for (final kw in keywords) ...<String>[
              kw,
              '$kw ',
              '${kw}z',
              '${kw}xyz!',
              kw.toUpperCase(),
              '${kw.toUpperCase()}q',
            ],
            'abcd',
            'abcdef',
          ];
          return (
            rules: rules,
            keywords: keywords,
            caseSensitive: caseSensitive,
            inputs: inputs,
          );
        },
        check: (tc) {
          final forward = compileScanner(
            tc.rules,
            matchPolicy: MatchPolicy.longestMatch,
            checkShadowing: false,
          ).toIr();

          // Reversed rule order: `(R_{k-1}, ..., R_0)`.
          final reversedSpecs = tc.rules.reversed.toList();
          final reversed = compileScanner(
            reversedSpecs,
            matchPolicy: MatchPolicy.longestMatch,
            checkShadowing: false,
          ).toIr();

          // Single-rule per-rule IRs to compute exact individual rule match
          // lengths at `(input, 0)`.
          final singleIrs = <ScannerIr>[
            for (final r in tc.rules)
              compileScanner(
                <RuleSpec>[r],
                matchPolicy: MatchPolicy.longestMatch,
                checkShadowing: false,
              ).toIr(),
          ];

          final identRuleId = tc.keywords.length + 1;

          for (final input in tc.inputs) {
            final mFwd = interpretScannerIr(
              forward,
              input,
              0,
              stickySurrogateStepBack: false,
            );
            final mRev = interpretScannerIr(
              reversed,
              input,
              0,
              stickySurrogateStepBack: false,
            );

            // 1. Reversing rule order MUST preserve nullness and exact
            // `(start, end)` maximal span!
            if ((mFwd == null) != (mRev == null)) {
              return 'Forward vs reversed nullness diverged on '
                  '${_escapeDebugString(input)}';
            }
            if (mFwd == null || mRev == null) continue;
            if (mFwd.start != mRev.start || mFwd.end != mRev.end) {
              return 'Forward vs reversed span diverged on '
                  '${_escapeDebugString(input)}: fwd=${mFwd.start}..${mFwd.end}, '
                  'rev=${mRev.start}..${mRev.end}';
            }

            // 2. Find all rules that individually achieve `mFwd.end` (or
            // check tied winners): `mFwd.ruleId` must be the smallest-indexed
            // rule achieving `mFwd.end`, and `k - 1 - mRev.ruleId` must be the
            // largest-indexed rule achieving `mFwd.end`!
            final tiedRules = <int>[];
            for (var i = 0; i < singleIrs.length; i++) {
              final mSingle = interpretScannerIr(
                singleIrs[i],
                input,
                0,
                stickySurrogateStepBack: false,
              );
              if (mSingle != null && mSingle.end == mFwd.end) {
                tiedRules.add(i);
              }
            }
            if (tiedRules.isNotEmpty) {
              if (mFwd.ruleId != tiedRules.first) {
                return 'Forward tie-break picked rule ${mFwd.ruleId} instead '
                    'of earliest tied rule ${tiedRules.first} on '
                    '${_escapeDebugString(input)} (tied=$tiedRules)';
              }
              final revOrigIdx = tc.rules.length - 1 - mRev.ruleId;
              if (revOrigIdx != tiedRules.last) {
                return 'Reversed tie-break picked original rule $revOrigIdx '
                    'instead of latest tied rule ${tiedRules.last} on '
                    '${_escapeDebugString(input)} (tied=$tiedRules)';
              }
            }

            // 3. Keyword vs identifier prefix dominance check!
            final alphaMatch = RegExp(
              r'^[a-z]+',
              caseSensitive: tc.caseSensitive,
            ).matchAsPrefix(input);
            if (alphaMatch != null) {
              final fullToken = alphaMatch.group(0)!;
              final matchingKwIdx = tc.keywords.indexWhere(
                (kw) => tc.caseSensitive
                    ? kw == fullToken
                    : kw.toLowerCase() == fullToken.toLowerCase(),
              );
              if (matchingKwIdx >= 0) {
                // Exact keyword MUST beat `shortWord` and `ident`!
                if (mFwd.ruleId != matchingKwIdx ||
                    mFwd.end != fullToken.length) {
                  return 'Exact keyword "$fullToken" failed to win with '
                      'kw$matchingKwIdx on ${_escapeDebugString(input)}: '
                      'got rule=${mFwd.ruleId}, end=${mFwd.end}';
                }
              } else {
                // Longer identifier NOT in `keywords`: must NOT match any
                // shorter strict-prefix keyword rule!
                if (mFwd.end != fullToken.length) {
                  return 'Longer identifier "$fullToken" truncated to '
                      'end=${mFwd.end} (rule=${mFwd.ruleId}) on '
                      '${_escapeDebugString(input)}';
                }
                if (fullToken.length > 4 && mFwd.ruleId != identRuleId) {
                  return 'Identifier "$fullToken" (>4 chars, non-keyword) '
                      'expected ident rule $identRuleId, got ${mFwd.ruleId}';
                }
              }
            }
          }
          return null;
        },
        shrink: (tc, fails) {
          final minInputs = _shrinkList<String>(
            tc.inputs,
            (ins) => fails((
              rules: tc.rules,
              keywords: tc.keywords,
              caseSensitive: tc.caseSensitive,
              inputs: ins,
            )),
          );
          return (
            rules: tc.rules,
            keywords: tc.keywords,
            caseSensitive: tc.caseSensitive,
            inputs: minInputs,
          );
        },
        describe: (tc) =>
            'caseSensitive=${tc.caseSensitive}, keywords=${tc.keywords}\n'
            'inputs=${tc.inputs.map(_escapeDebugString).toList()}',
      );
    });
  });

  // -------------------------------------------------------------------------
  // Property Family 3: `MatchPolicy.leftmostFirst` Parity with `dart:core` RegExp
  // -------------------------------------------------------------------------
  group(
    'Property Family 3 — leftmostFirst Parity with dart:core RegExp.matchAsPrefix',
    () {
      test(
        '240 grammar-guided ASTs across all 16 flag combinations + adversarial '
        'boundary-derived inputs match RegExp.matchAsPrefix with 2D AST/input shrinking',
        () {
          _runProperty<_LeftmostCase>(
            name: 'Grammar-Guided leftmostFirst vs RegExp.matchAsPrefix',
            baseSeed: 0x51A3_0001,
            trials: 240,
            generate: (rng, trial) {
              // Cycle uniformly through all 16 (unicode, caseSensitive, multiLine, dotAll) tuples.
              final unicode = (trial & 8) != 0;
              final caseSensitive = (trial & 4) != 0;
              final multiLine = (trial & 2) != 0;
              final dotAll = (trial & 1) != 0;
              final ast = _AstGenerator(
                rng,
                _GrammarConfig(
                  unicode: unicode,
                  tagHeavy: trial % 3 == 0,
                  maxDepth: 2,
                  maxCaptures: 4,
                ),
              ).generateRoot();
              final vocab = ast.collectVocabulary();
              final inputs = _synthesizeAdversarialInputs(
                rng,
                vocab,
                count: 9,
                maxTokens: 9,
                injectSurrogateMutations: rng.nextInt(3) == 0,
              );
              return (
                ast: ast,
                unicode: unicode,
                caseSensitive: caseSensitive,
                multiLine: multiLine,
                dotAll: dotAll,
                inputs: inputs,
              );
            },
            check: (tc) {
              final pattern = tc.ast.render(unicode: tc.unicode);
              final CompiledScanner compiled;
              try {
                compiled = compileScanner(
                  <RuleSpec>[
                    RuleSpec(
                      'r0',
                      RulePattern.regexp(
                        pattern,
                        caseSensitive: tc.caseSensitive,
                        multiLine: tc.multiLine,
                        dotAll: tc.dotAll,
                      ),
                    ),
                  ],
                  unicode: tc.unicode,
                  matchPolicy: MatchPolicy.leftmostFirst,
                  allowEmptyMatch: true,
                  checkShadowing: false,
                  maxTdfaStates: 6000,
                );
              } on ScannerCompileException {
                return null;
              }

              final ir = compiled.toIr()..validate();
              final nonNull = compiled.nonNullCaptureGroups(0);
              for (final input in tc.inputs) {
                final err = _checkLeftmostFirstParity(
                  ir,
                  pattern,
                  unicode: tc.unicode,
                  caseSensitive: tc.caseSensitive,
                  multiLine: tc.multiLine,
                  dotAll: tc.dotAll,
                  input: input,
                  nonNullGroups: nonNull,
                );
                if (err != null) return err;
              }
              return null;
            },
            shrink: (tc, fails) {
              final oneInput = _shrinkList<String>(
                tc.inputs,
                (ins) => fails((
                  ast: tc.ast,
                  unicode: tc.unicode,
                  caseSensitive: tc.caseSensitive,
                  multiLine: tc.multiLine,
                  dotAll: tc.dotAll,
                  inputs: ins,
                )),
              );
              var shrunkAst = _shrinkPNode(
                tc.ast,
                (n) => fails((
                  ast: n,
                  unicode: tc.unicode,
                  caseSensitive: tc.caseSensitive,
                  multiLine: tc.multiLine,
                  dotAll: tc.dotAll,
                  inputs: oneInput,
                )),
              );
              final shrunkStr = _shrinkUtf16String(
                oneInput.first,
                (s) => fails((
                  ast: shrunkAst,
                  unicode: tc.unicode,
                  caseSensitive: tc.caseSensitive,
                  multiLine: tc.multiLine,
                  dotAll: tc.dotAll,
                  inputs: <String>[s],
                )),
              );
              // Second AST pass after input minimization!
              shrunkAst = _shrinkPNode(
                shrunkAst,
                (n) => fails((
                  ast: n,
                  unicode: tc.unicode,
                  caseSensitive: tc.caseSensitive,
                  multiLine: tc.multiLine,
                  dotAll: tc.dotAll,
                  inputs: <String>[shrunkStr],
                )),
              );
              return (
                ast: shrunkAst,
                unicode: tc.unicode,
                caseSensitive: tc.caseSensitive,
                multiLine: tc.multiLine,
                dotAll: tc.dotAll,
                inputs: <String>[shrunkStr],
              );
            },
            describe: (tc) =>
                'pattern: /${tc.ast.render(unicode: tc.unicode)}/ '
                '(unicode=${tc.unicode}, caseSensitive=${tc.caseSensitive}, '
                'multiLine=${tc.multiLine}, dotAll=${tc.dotAll})\n'
                'inputs: ${tc.inputs.map(_escapeDebugString).toList()}',
          );
        },
      );
    },
  );

  // -------------------------------------------------------------------------
  // Property Family 4: Minimization & CFG Register-Allocation 4-Way Invariance
  // -------------------------------------------------------------------------
  group(
    'Property Family 4 — Minimization & CFG Register-Allocation 4-Way Invariance',
    () {
      test('60 tag-heavy single- & multi-rule scanners preserve 100% 4-way match '
          '& capture equivalence AND satisfy minStates <= rawStates & allocRegs <= rawRegs', () {
        _runProperty<_FourWayCase>(
          name: '4-Way (minimize x allocateRegisters) Invariance & Bounds',
          baseSeed: 0x51A4_0001,
          trials: 60,
          generate: (rng, trial) {
            final unicode = trial % 3 != 0;
            final isSingleRule = trial.isEven;
            final policy = isSingleRule && rng.nextBool()
                ? MatchPolicy.leftmostFirst
                : MatchPolicy.longestMatch;
            final ruleCount = isSingleRule ? 1 : (2 + rng.nextInt(3));

            final rules = <(_PNode, bool, bool, bool)>[];
            final vocab = <String>{'a', 'b', 'c', '0', ' ', '\n', '😀'};
            for (var r = 0; r < ruleCount; r++) {
              final ast = _AstGenerator(
                rng,
                _GrammarConfig(
                  unicode: unicode,
                  tagHeavy: true,
                  maxDepth: 2,
                  maxCaptures: 5,
                ),
              ).generateRoot();
              vocab.addAll(ast.collectVocabulary());
              rules.add((ast, rng.nextBool(), rng.nextBool(), rng.nextBool()));
            }
            final inputs = _synthesizeAdversarialInputs(
              rng,
              vocab.toList(),
              count: 8,
              maxTokens: 8,
              injectSurrogateMutations: rng.nextInt(3) == 0,
            );
            return (
              rules: rules,
              unicode: unicode,
              policy: policy,
              inputs: inputs,
            );
          },
          check: (tc) {
            final specs = <RuleSpec>[
              for (var i = 0; i < tc.rules.length; i++)
                RuleSpec(
                  'r$i',
                  RulePattern.regexp(
                    tc.rules[i].$1.render(unicode: tc.unicode),
                    caseSensitive: tc.rules[i].$2,
                    multiLine: tc.rules[i].$3,
                    dotAll: tc.rules[i].$4,
                  ),
                ),
            ];

            final CompiledScanner cFF;
            final CompiledScanner cTF;
            final CompiledScanner cFT;
            final CompiledScanner cTT;
            try {
              cFF = compileScanner(
                specs,
                unicode: tc.unicode,
                matchPolicy: tc.policy,
                allowEmptyMatch: true,
                checkShadowing: false,
                maxTdfaStates: 5000,
                minimize: false,
                allocateRegisters: false,
              );
              cTF = compileScanner(
                specs,
                unicode: tc.unicode,
                matchPolicy: tc.policy,
                allowEmptyMatch: true,
                checkShadowing: false,
                maxTdfaStates: 5000,
                minimize: true,
                allocateRegisters: false,
              );
              cFT = compileScanner(
                specs,
                unicode: tc.unicode,
                matchPolicy: tc.policy,
                allowEmptyMatch: true,
                checkShadowing: false,
                maxTdfaStates: 5000,
                minimize: false,
                allocateRegisters: true,
              );
              cTT = compileScanner(
                specs,
                unicode: tc.unicode,
                matchPolicy: tc.policy,
                allowEmptyMatch: true,
                checkShadowing: false,
                maxTdfaStates: 5000,
                minimize: true,
                allocateRegisters: true,
              );
            } on ScannerCompileException {
              return null;
            }

            final irFF = cFF.toIr()..validate();
            final irTF = cTF.toIr()..validate();
            final irFT = cFT.toIr()..validate();
            final irTT = cTT.toIr()..validate();

            // 1. State-count & register-count monotonicity invariants!
            if (irTF.states.length > irFF.states.length) {
              return 'Minimization increased states: '
                  'minStates=${irTF.states.length} > rawStates=${irFF.states.length}';
            }
            if (irTT.states.length > irFF.states.length ||
                irTT.states.length > irFT.states.length) {
              return 'Post-regalloc minimization increased states: '
                  'optStates=${irTT.states.length}, rawStates=${irFF.states.length}, '
                  'ftStates=${irFT.states.length}';
            }
            if (irFT.registerCount > irFF.registerCount) {
              return 'CFG regalloc increased registers on raw TDFA: '
                  'allocRegs=${irFT.registerCount} > rawRegs=${irFF.registerCount}';
            }
            if (irTT.registerCount > irTF.registerCount ||
                irTT.registerCount > irFF.registerCount) {
              return 'CFG regalloc increased registers on minimized TDFA: '
                  'optRegs=${irTT.registerCount}, minRawRegs=${irTF.registerCount}, '
                  'rawRegs=${irFF.registerCount}';
            }

            // 2. Pass 6 nonNullCaptureGroups invariance across all 4 points.
            for (var r = 0; r < specs.length; r++) {
              final base = cFF.nonNullCaptureGroups(r);
              if (!base.containsAll(cTF.nonNullCaptureGroups(r)) ||
                  !cTF.nonNullCaptureGroups(r).containsAll(base) ||
                  !base.containsAll(cFT.nonNullCaptureGroups(r)) ||
                  !cFT.nonNullCaptureGroups(r).containsAll(base) ||
                  !base.containsAll(cTT.nonNullCaptureGroups(r)) ||
                  !cTT.nonNullCaptureGroups(r).containsAll(base)) {
                return 'nonNullCaptureGroups($r) differed across 4-way matrix';
              }
            }

            // 3. JSON round-trip equality on optimized IR.
            final decodedTT = ScannerIr.fromJson(
              jsonDecode(cTT.toJson(pretty: false)) as Map<String, Object?>,
            )..validate();
            if (decodedTT != irTT) {
              return 'ScannerIr JSON round-trip mismatch on (min=true, reg=true)';
            }

            // 4. Exact behavioral equivalence at every UTF-16 offset under
            // both sticky and non-sticky surrogate modes!
            for (final input in tc.inputs) {
              for (var pos = 0; pos <= input.length; pos++) {
                for (final sticky in const <bool>[true, false]) {
                  final mFF = interpretScannerIr(
                    irFF,
                    input,
                    pos,
                    stickySurrogateStepBack: sticky,
                  );
                  final mTF = interpretScannerIr(
                    irTF,
                    input,
                    pos,
                    stickySurrogateStepBack: sticky,
                  );
                  final mFT = interpretScannerIr(
                    irFT,
                    input,
                    pos,
                    stickySurrogateStepBack: sticky,
                  );
                  final mTT = interpretScannerIr(
                    irTT,
                    input,
                    pos,
                    stickySurrogateStepBack: sticky,
                  );
                  if (mTF != mFF) {
                    return '(min=true, reg=false) != raw at pos=$pos '
                        '(sticky=$sticky) on ${_escapeDebugString(input)}: '
                        'got $mTF vs $mFF';
                  }
                  if (mFT != mFF) {
                    return '(min=false, reg=true) != raw at pos=$pos '
                        '(sticky=$sticky) on ${_escapeDebugString(input)}: '
                        'got $mFT vs $mFF';
                  }
                  if (mTT != mFF) {
                    return '(min=true, reg=true) != raw at pos=$pos '
                        '(sticky=$sticky) on ${_escapeDebugString(input)}: '
                        'got $mTT vs $mFF';
                  }
                }
              }
            }
            return null;
          },
          shrink: (tc, fails) {
            final minRules = _shrinkList<(_PNode, bool, bool, bool)>(
              tc.rules,
              (rs) => fails((
                rules: rs,
                unicode: tc.unicode,
                policy: tc.policy,
                inputs: tc.inputs,
              )),
            );
            final minInputs = _shrinkList<String>(
              tc.inputs,
              (ins) => fails((
                rules: minRules,
                unicode: tc.unicode,
                policy: tc.policy,
                inputs: ins,
              )),
            );
            final shrunkRules = List<(_PNode, bool, bool, bool)>.of(minRules);
            for (var i = 0; i < shrunkRules.length; i++) {
              final curRule = shrunkRules[i];
              final shrunkNode = _shrinkPNode(curRule.$1, (n) {
                final next = List<(_PNode, bool, bool, bool)>.of(shrunkRules)
                  ..[i] = (n, curRule.$2, curRule.$3, curRule.$4);
                return fails((
                  rules: next,
                  unicode: tc.unicode,
                  policy: tc.policy,
                  inputs: minInputs,
                ));
              });
              shrunkRules[i] = (shrunkNode, curRule.$2, curRule.$3, curRule.$4);
            }
            final shrunkStr = _shrinkUtf16String(
              minInputs.first,
              (s) => fails((
                rules: shrunkRules,
                unicode: tc.unicode,
                policy: tc.policy,
                inputs: <String>[s],
              )),
            );
            return (
              rules: shrunkRules,
              unicode: tc.unicode,
              policy: tc.policy,
              inputs: <String>[shrunkStr],
            );
          },
          describe: (tc) =>
              'unicode=${tc.unicode}, policy=${tc.policy.name}\n'
              'rules: ${tc.rules.map((r) => '/${r.$1.render(unicode: tc.unicode)}/ (cs=${r.$2}, ml=${r.$3}, da=${r.$4})').toList()}\n'
              'inputs: ${tc.inputs.map(_escapeDebugString).toList()}',
        );
      });
    },
  );

  // -------------------------------------------------------------------------
  // Property Family 5: Cross-Mode 8-Engine Batched Compilation Equivalence
  // -------------------------------------------------------------------------
  group('Property Family 5 — Cross-Mode 8-Engine Batched Equivalence '
      '(4 code + 2 table + regexp + json)', () {
    test('30 seeded random single-rule, multi-rule Scanner<T> & Scanner<void> '
        'scanners compile into a single batched Dart runner, analyze cleanly, '
        'and behave 100% identically across all 8 engines', () {
      final seed = _effectiveSeed(0x51A5_0001);
      final rng = Random(seed);

      final tempDir = Directory.systemTemp.createTempSync(
        're2dart_prop_family5_',
      );
      addTearDown(() => tempDir.deleteSync(recursive: true));
      _writeTempWorkspaceConfig(tempDir);

      const modeSuffixes = <(String key, String suffix)>[
        ('loopSwitch', 'Ls'),
        ('nestedIfs', 'Ni'),
        ('classSwitch', 'Cs'),
        ('stateFunctions', 'Sf'),
        ('tableEq', 'Teq'),
        ('tableRd', 'Trd'),
        ('regexp', 'Re'),
      ];

      final standaloneBuf = StringBuffer()
        ..writeln("import 'package:re2dart/re2dart.dart';")
        ..writeln();
      final boundDeclBuf = StringBuffer()
        ..writeln("import 'package:re2dart/re2dart.dart';")
        ..writeln("import 'package:source_span/source_span.dart';")
        ..writeln()
        ..writeln("part 'batch_scanners.g.dart';")
        ..writeln();
      final boundPartBuf = StringBuffer()
        ..writeln("part of 'batch_scanners.dart';")
        ..writeln();
      final mainChecksBuf = StringBuffer();

      // --- Part A: 10 Random Single-Rule Standalone Matchers ---
      // (6 `leftmostFirst` + 4 `longestMatch`, mixing captures, lookahead,
      // Unicode properties, surrogates, and flags!)
      var standaloneIdx = 0;
      var attempts = 0;
      while (standaloneIdx < 10 && attempts < 200) {
        attempts++;
        final unicode = standaloneIdx % 4 != 0;
        final policy = standaloneIdx < 6
            ? MatchPolicy.leftmostFirst
            : MatchPolicy.longestMatch;
        final cs = rng.nextBool();
        final ml = rng.nextBool();
        final da = rng.nextBool();
        final ast = _AstGenerator(
          rng,
          _GrammarConfig(
            unicode: unicode,
            allowLookahead: standaloneIdx % 3 != 0,
            allowReluctant: policy == MatchPolicy.leftmostFirst,
            maxDepth: 2,
            maxCaptures: 3,
          ),
        ).generateRoot();
        final pattern = ast.render(unicode: unicode);

        final pad = standaloneIdx.toString().padLeft(2, '0');
        CompiledScanner compiled;
        String reSrc;
        try {
          compiled = compileScanner(
            <RuleSpec>[
              RuleSpec(
                's$standaloneIdx',
                RulePattern.regexp(
                  pattern,
                  caseSensitive: cs,
                  multiLine: ml,
                  dotAll: da,
                ),
              ),
            ],
            unicode: unicode,
            matchPolicy: policy,
            allowEmptyMatch: true,
            checkShadowing: false,
            maxTdfaStates: 4000,
          );
          reSrc = compiled.toDartRegExp(
            standaloneClassName: 'StandaloneS${pad}Re',
          );
        } on ScannerCompileException {
          // Skip draws hitting documented `regexp`-mode capture-in-loop or
          // irreducible `longestMatch` branch diagnostics.
          continue;
        }

        final ir = compiled.toIr()..validate();
        final lsSrc = compiled.toDartCode(
          strategy: CodeStrategy.loopSwitch,
          standaloneClassName: 'StandaloneS${pad}Ls',
        );
        final niSrc = compiled.toDartCode(
          strategy: CodeStrategy.nestedIfs,
          standaloneClassName: 'StandaloneS${pad}Ni',
        );
        final csSrc = compiled.toDartCode(
          strategy: CodeStrategy.classSwitch,
          standaloneClassName: 'StandaloneS${pad}Cs',
        );
        final sfSrc = compiled.toDartCode(
          strategy: CodeStrategy.stateFunctions,
          standaloneClassName: 'StandaloneS${pad}Sf',
        );
        final teqSrc = compiled.toDartTable(
          layout: TableLayout.equivalenceStride,
          standaloneClassName: 'StandaloneS${pad}Teq',
        );
        final trdSrc = compiled.toDartTable(
          layout: TableLayout.rowDisplacement,
          standaloneClassName: 'StandaloneS${pad}Trd',
        );

        _assert15BitSafeDartSource(
          csSrc,
          label: 'standalone_$standaloneIdx:classSwitch (seed=$seed)',
        );
        _assert15BitSafeDartSource(
          teqSrc,
          label: 'standalone_$standaloneIdx:tableEq (seed=$seed)',
        );
        _assert15BitSafeDartSource(
          trdSrc,
          label: 'standalone_$standaloneIdx:tableRd (seed=$seed)',
        );
        validateScannerTable(
          buildScannerTable(ir, layout: TableLayout.equivalenceStride),
        );
        validateScannerTable(
          buildScannerTable(ir, layout: TableLayout.rowDisplacement),
        );

        for (final src in <String>[
          lsSrc,
          niSrc,
          csSrc,
          sfSrc,
          teqSrc,
          trdSrc,
          reSrc,
        ]) {
          final bodyOnly = src.replaceFirst(
            "import 'package:re2dart/re2dart.dart';\n\n",
            '',
          );
          standaloneBuf
            ..writeln(bodyOnly)
            ..writeln();
        }

        final inputs = _synthesizeAdversarialInputs(
          rng,
          ast.collectVocabulary(),
          count: 6,
          maxTokens: 7,
          injectSurrogateMutations: true,
        );
        final irJsonLit = _dartSingleQuoted(compiled.toJson(pretty: false));
        final inputsLit = inputs.map(_dartSingleQuoted).join(', ');

        mainChecksBuf
          ..writeln('  verifyStandalone(')
          ..writeln("    label: 'S$pad (policy=${policy.name}, u=$unicode)',")
          ..writeln('    irJson: $irJsonLit,')
          ..writeln('    prefixMatchers: <String, MatchFn>{')
          ..writeln(
            "      'loopSwitch': StandaloneS${pad}Ls().matchAsPrefix,",
          )
          ..writeln(
            "      'nestedIfs': StandaloneS${pad}Ni().matchAsPrefix,",
          )
          ..writeln(
            "      'classSwitch': StandaloneS${pad}Cs().matchAsPrefix,",
          )
          ..writeln(
            "      'stateFunctions': StandaloneS${pad}Sf().matchAsPrefix,",
          )
          ..writeln(
            "      'tableEq': StandaloneS${pad}Teq().matchAsPrefix,",
          )
          ..writeln(
            "      'tableRd': StandaloneS${pad}Trd().matchAsPrefix,",
          )
          ..writeln(
            "      'regexp': StandaloneS${pad}Re().matchAsPrefix,",
          )
          ..writeln('    },')
          ..writeln('    exactMatchers: <String, MatchFn>{')
          ..writeln("      'loopSwitch': StandaloneS${pad}Ls().matchAt,")
          ..writeln("      'nestedIfs': StandaloneS${pad}Ni().matchAt,")
          ..writeln("      'classSwitch': StandaloneS${pad}Cs().matchAt,")
          ..writeln("      'stateFunctions': StandaloneS${pad}Sf().matchAt,")
          ..writeln("      'tableEq': StandaloneS${pad}Teq().matchAt,")
          ..writeln("      'tableRd': StandaloneS${pad}Trd().matchAt,")
          ..writeln("      'regexp': StandaloneS${pad}Re().matchAt,")
          ..writeln('    },')
          ..writeln('    inputs: <String>[$inputsLit],')
          ..writeln('  );');

        standaloneIdx++;
      }
      expect(
        standaloneIdx,
        equals(10),
        reason: 'Expected all 10 standalone scanners to generate cleanly',
      );

      // --- Part B: 15 Random Multi-Rule `Scanner<String>` Pull Scanners
      //     + 5 Random Multi-Rule `Scanner<void>` Push/Sink Scanners
      //     (20 bound scanners + 10 standalone = 30 total scanners!) ---
      const ruleTemplates =
          <
            ({
              String tag,
              RulePattern Function(Random) makePat,
              String actionDecl,
              List<CaptureParamBinding> params,
              RuleReturnKind kind,
              List<String> goodTokens,
              List<String> overflowOrEdgeTokens,
            })
          >[
            (
              tag: 'kwIf',
              makePat: _patKwIf,
              actionDecl: "String onKwIf() => 'IF@\$matchStart..\$matchEnd';",
              params: <CaptureParamBinding>[],
              kind: RuleReturnKind.value,
              goodTokens: <String>['if', 'IF'],
              overflowOrEdgeTokens: <String>['ifelse'],
            ),
            (
              tag: 'kwInt',
              makePat: _patKwInt,
              actionDecl:
                  "String onKwInt() => 'INTKW@\$matchStart..\$matchEnd';",
              params: <CaptureParamBinding>[],
              kind: RuleReturnKind.value,
              goodTokens: <String>['int', 'in'],
              overflowOrEdgeTokens: <String>['into'],
            ),
            (
              tag: 'ident',
              makePat: _patIdent,
              actionDecl:
                  "String onIdent(FileSpan id) => 'ID(\${id.text}:\${id.start.offset}..\${id.end.offset})';",
              params: <CaptureParamBinding>[
                CaptureParamBinding(
                  paramName: 'id',
                  captureGroup: 1,
                  dartType: CaptureDartType.fileSpan,
                  isNullable: false,
                ),
              ],
              kind: RuleReturnKind.value,
              goodTokens: <String>['foo', 'bar_1', 'ifx', 'into'],
              overflowOrEdgeTokens: <String>['_'],
            ),
            (
              tag: 'intUnbounded',
              makePat: _patIntUnbounded,
              actionDecl:
                  "String onIntUnbounded(int v, {String? u}) => 'I(\$v,\${u ?? \"-\"})@\$matchStart..\$matchEnd';",
              params: <CaptureParamBinding>[
                CaptureParamBinding(
                  paramName: 'v',
                  captureGroup: 1,
                  dartType: CaptureDartType.intType,
                  isNullable: false,
                  needsOverflowCheck: true,
                ),
                CaptureParamBinding(
                  paramName: 'u',
                  captureGroup: 2,
                  dartType: CaptureDartType.string,
                  isNullable: true,
                  isNamed: true,
                ),
              ],
              kind: RuleReturnKind.value,
              goodTokens: <String>['0', '42ms', '-9223372036854775808'],
              overflowOrEdgeTokens: <String>[
                '9223372036854775808',
                '99999999999999999999999px',
              ],
            ),
            (
              tag: 'intBounded',
              makePat: _patIntBounded,
              actionDecl:
                  "String onIntBounded(int port) => 'P(\$port)@\$matchStart..\$matchEnd';",
              params: <CaptureParamBinding>[
                CaptureParamBinding(
                  paramName: 'port',
                  captureGroup: 1,
                  dartType: CaptureDartType.intType,
                  isNullable: false,
                ),
              ],
              kind: RuleReturnKind.value,
              goodTokens: <String>['#0', '#8080', '#99999'],
              overflowOrEdgeTokens: <String>['#1'],
            ),
            (
              tag: 'floatVal',
              makePat: _patFloat,
              actionDecl:
                  "String onFloatVal(double d) => 'D(\$d)@\$matchStart..\$matchEnd';",
              params: <CaptureParamBinding>[
                CaptureParamBinding(
                  paramName: 'd',
                  captureGroup: 1,
                  dartType: CaptureDartType.doubleType,
                  isNullable: false,
                ),
              ],
              kind: RuleReturnKind.value,
              goodTokens: <String>['3.14', '0.5e-2', '12.0E+3'],
              overflowOrEdgeTokens: <String>['0.0'],
            ),
            (
              tag: 'bigVal',
              makePat: _patBigInt,
              actionDecl:
                  "String onBigVal(BigInt b) => 'B(\$b)@\$matchStart..\$matchEnd';",
              params: <CaptureParamBinding>[
                CaptureParamBinding(
                  paramName: 'b',
                  captureGroup: 1,
                  dartType: CaptureDartType.bigIntType,
                  isNullable: false,
                ),
              ],
              kind: RuleReturnKind.value,
              goodTokens: <String>['0xdeadbeefn', '0xFFFFFFFFFFFFFFFFFFFFn'],
              overflowOrEdgeTokens: <String>['0x0n'],
            ),
            (
              tag: 'lookColon',
              makePat: _patLookColon,
              actionDecl:
                  "String onLookColon(SourceSpan la) => 'COL(\${la.text}:\${la.start.offset}..\${la.end.offset})@\$matchStart..\$matchEnd';",
              params: <CaptureParamBinding>[
                CaptureParamBinding(
                  paramName: 'la',
                  captureGroup: 1,
                  dartType: CaptureDartType.sourceSpan,
                  isNullable: false,
                ),
              ],
              kind: RuleReturnKind.value,
              goodTokens: <String>[':abc', ':z'],
              overflowOrEdgeTokens: <String>[':if'],
            ),
            (
              tag: 'opLadder',
              makePat: _patOpLadder,
              actionDecl:
                  "String onOpLadder() => 'OP(\${source.substring(matchStart, matchEnd)})@\$matchStart..\$matchEnd';",
              params: <CaptureParamBinding>[],
              kind: RuleReturnKind.value,
              goodTokens: <String>['=', '==', '===', '=>', '+', '++', '+='],
              overflowOrEdgeTokens: <String>['===='],
            ),
            (
              tag: 'optComment',
              makePat: _patComment,
              actionDecl:
                  "String? onOptComment() => source.startsWith('//!', matchStart) ? 'DOC@\${match.start.offset}..\${match.end.offset}' : null;",
              params: <CaptureParamBinding>[],
              kind: RuleReturnKind.nullableValue,
              goodTokens: <String>['//skip\n', '//!keep\n'],
              overflowOrEdgeTokens: <String>['//eof'],
            ),
            (
              tag: 'wsSkip',
              makePat: _patWs,
              actionDecl: 'void onWsSkip() { triviaCount++; }',
              params: <CaptureParamBinding>[],
              kind: RuleReturnKind.voidSkip,
              goodTokens: <String>[' ', '\t\r\n'],
              overflowOrEdgeTokens: <String>['  '],
            ),
          ];

      for (var bIdx = 0; bIdx < 20; bIdx++) {
        final isSink = bIdx >= 15;
        final unicode = bIdx % 5 != 0;
        final className = isSink ? 'SinkProp$bIdx' : 'PullProp$bIdx';
        final baseGen = '_\$$className';

        if (!isSink) {
          // Pick a random subset of 4..8 non-shadowed rules (always keeping
          // keywords BEFORE `ident`, `intBounded`/`floatVal`/`bigVal` BEFORE
          // `intUnbounded`/`ident`, and including `wsSkip`).
          final chosenIndices = <int>{};
          while (chosenIndices.length < 4 + rng.nextInt(4)) {
            chosenIndices.add(rng.nextInt(ruleTemplates.length - 1));
          }
          chosenIndices.add(ruleTemplates.length - 1); // always include wsSkip
          final sortedIdx = chosenIndices.toList()..sort();

          final ruleSpecs = <RuleSpec>[];
          final actionBindings = <RuleActionBinding>[];
          final methodDecls = <String>[];
          final tokenPool = <String>[];
          final edgePool = <String>[];

          for (final idx in sortedIdx) {
            final tpl = ruleTemplates[idx];
            ruleSpecs.add(RuleSpec(tpl.tag, tpl.makePat(rng)));
            final methodName =
                'on${tpl.tag[0].toUpperCase()}${tpl.tag.substring(1)}';
            actionBindings.add(
              RuleActionBinding(
                methodName: methodName,
                returnKind: tpl.kind,
                params: tpl.params,
              ),
            );
            methodDecls.add('  ${tpl.actionDecl}');
            tokenPool.addAll(tpl.goodTokens);
            edgePool.addAll(tpl.overflowOrEdgeTokens);
          }

          final compiled = compileScanner(
            ruleSpecs,
            unicode: unicode,
            matchPolicy: MatchPolicy.longestMatch,
          );
          final ir = compiled.toIr()..validate();

          ScannerBindingSpec makeBind(String genName) => ScannerBindingSpec(
            className: className,
            generatedClassName: genName,
            tokenType: 'String',
            isVoidScanner: false,
            rules: actionBindings,
          );

          final emitted = _emit7BoundVariants(
            compiled,
            baseGen,
            makeBind,
            modeSuffixes,
            seed: seed,
          );
          for (final code in emitted) {
            boundPartBuf
              ..writeln(code)
              ..writeln();
          }

          boundDeclBuf.writeln(
            'abstract class $className extends Scanner<String> {',
          );
          for (final (key, suffix) in modeSuffixes) {
            boundDeclBuf.writeln(
              '  factory $className.$key(String source, {Uri? sourceUrl}) = '
              '$baseGen$suffix;',
            );
          }
          boundDeclBuf
            ..writeln('  $className._(super.source, {super.sourceUrl});')
            ..writeln('  int triviaCount = 0;')
            ..writeln(methodDecls.join('\n'))
            ..writeln('}')
            ..writeln();

          // Build valid token-stream inputs, 64-bit overflow inputs, and
          // unmatched-character inputs (ASCII `@`, astral `😀`, lone `\uD800`)!
          final streamInputs = <String>[''];
          for (var k = 0; k < 5; k++) {
            final parts = <String>[
              for (var t = 0; t < 1 + rng.nextInt(6); t++)
                tokenPool[rng.nextInt(tokenPool.length)],
            ];
            streamInputs.add(parts.join(' '));
          }
          for (final edge in edgePool) {
            streamInputs.add('${tokenPool.first} $edge ${tokenPool.last}');
          }
          // Unmatched astral emoji vs lone surrogate vs ASCII `~`!
          streamInputs.addAll(<String>[
            '${tokenPool.first} 😀',
            '${tokenPool.first} \uD800',
            '${tokenPool.first} \uDC00',
            '~',
          ]);

          final irJsonLit = _dartSingleQuoted(compiled.toJson(pretty: false));
          final inputsLit = streamInputs.map(_dartSingleQuoted).join(', ');
          final ruleTagsLit = sortedIdx
              .map((idx) => _dartSingleQuoted(ruleTemplates[idx].tag))
              .join(', ');
          validateScannerTable(
            buildScannerTable(ir, layout: TableLayout.equivalenceStride),
          );
          validateScannerTable(
            buildScannerTable(ir, layout: TableLayout.rowDisplacement),
          );

          mainChecksBuf
            ..writeln('  verifyPullScanner(')
            ..writeln("    label: '$className (u=$unicode)',")
            ..writeln('    irJson: $irJsonLit,')
            ..writeln('    ruleTags: <String>[$ruleTagsLit],')
            ..writeln(
              '    factories: <String, (Scanner<String>, int Function()) Function(String)>{',
            )
            ..writeln(
              <String>[
                for (final (key, _) in modeSuffixes)
                  "      '$key': (src) { final s = $className.$key(src); return (s, () => s.triviaCount); },",
              ].join('\n'),
            )
            ..writeln('    },')
            ..writeln('    inputs: <String>[$inputsLit],')
            ..writeln('  );');
        } else {
          // `Scanner<void>` push/sink scanner with random multi-flag rules!
          final csWord = rng.nextBool();
          final specs = <RuleSpec>[
            RuleSpec(
              'word',
              RulePattern.regexp(r'(?<w>[a-z]+)', caseSensitive: csWord),
            ),
            const RuleSpec('num', RulePattern.regexp(r'(?<n>[0-9]+)')),
            if (unicode)
              const RuleSpec(
                'emoji',
                RulePattern.regexp(r'\p{Emoji_Presentation}+'),
              )
            else
              const RuleSpec('punct', RulePattern.regexp(r'[+-]+')),
            const RuleSpec('ws', RulePattern.regexp(r'\s+')),
          ];
          final compiled = compileScanner(
            specs,
            unicode: unicode,
            matchPolicy: MatchPolicy.longestMatch,
          );

          ScannerBindingSpec makeSinkBind(String genName) => ScannerBindingSpec(
            className: className,
            generatedClassName: genName,
            tokenType: 'void',
            isVoidScanner: true,
            constructorParams: const <ConstructorParamBinding>[
              ConstructorParamBinding(
                name: 'source',
                kind: ConstructorParamKind.requiredPositional,
              ),
              ConstructorParamBinding(
                name: 'sink',
                kind: ConstructorParamKind.requiredPositional,
              ),
            ],
            rules: <RuleActionBinding>[
              RuleActionBinding(
                methodName: 'onWord',
                returnKind: RuleReturnKind.voidSkip,
                params: const <CaptureParamBinding>[
                  CaptureParamBinding(
                    paramName: 'w',
                    captureGroup: 1,
                    dartType: CaptureDartType.string,
                    isNullable: false,
                  ),
                ],
              ),
              RuleActionBinding(
                methodName: 'onNum',
                returnKind: RuleReturnKind.voidSkip,
                params: const <CaptureParamBinding>[
                  CaptureParamBinding(
                    paramName: 'n',
                    captureGroup: 1,
                    dartType: CaptureDartType.intType,
                    isNullable: false,
                    needsOverflowCheck: true,
                  ),
                ],
              ),
              RuleActionBinding(
                methodName: 'onSym',
                returnKind: RuleReturnKind.voidSkip,
              ),
              RuleActionBinding(
                methodName: 'onWs',
                returnKind: RuleReturnKind.voidSkip,
              ),
            ],
          );

          final emitted = _emit7BoundVariants(
            compiled,
            baseGen,
            makeSinkBind,
            modeSuffixes,
            seed: seed,
          );
          for (final code in emitted) {
            boundPartBuf
              ..writeln(code)
              ..writeln();
          }

          boundDeclBuf.writeln(
            'abstract class $className extends Scanner<void> {',
          );
          for (final (key, suffix) in modeSuffixes) {
            boundDeclBuf.writeln(
              '  factory $className.$key(String source, List<String> sink) = '
              '$baseGen$suffix;',
            );
          }
          boundDeclBuf
            ..writeln('  $className._(super.source, this.sink);')
            ..writeln('  final List<String> sink;')
            ..writeln(
              "  void onWord(String w) => sink.add('W(\$w)@\$matchStart..\$matchEnd');",
            )
            ..writeln(
              "  void onNum(int n) => sink.add('N(\$n)@\$matchStart..\$matchEnd');",
            )
            ..writeln(
              "  void onSym() => sink.add('S(\${source.substring(matchStart, matchEnd)})@\$matchStart..\$matchEnd');",
            )
            ..writeln('  void onWs() {}')
            ..writeln('}')
            ..writeln();

          final sinkInputs = <String>[
            '',
            unicode ? 'Hello 42 😀🚀 world' : 'Hello 42 +- world',
            'abc 9223372036854775808 def',
            'abc @ def',
            'abc \uD800 def',
          ];
          final irJsonLit = _dartSingleQuoted(compiled.toJson(pretty: false));
          final inputsLit = sinkInputs.map(_dartSingleQuoted).join(', ');

          mainChecksBuf
            ..writeln('  verifySinkScanner(')
            ..writeln("    label: '$className (u=$unicode)',")
            ..writeln('    irJson: $irJsonLit,')
            ..writeln(
              '    runners: <String, void Function(String, List<String>)>{',
            )
            ..writeln(
              <String>[
                for (final (key, _) in modeSuffixes)
                  "      '$key': (src, out) => $className.$key(src, out).scan(),",
              ].join('\n'),
            )
            ..writeln('    },')
            ..writeln('    inputs: <String>[$inputsLit],')
            ..writeln('  );');
        }
      }

      File(
        '${tempDir.path}/batch_standalone.dart',
      ).writeAsStringSync(standaloneBuf.toString());
      File(
        '${tempDir.path}/batch_scanners.dart',
      ).writeAsStringSync(boundDeclBuf.toString());
      File(
        '${tempDir.path}/batch_scanners.g.dart',
      ).writeAsStringSync(boundPartBuf.toString());

      final runnerCode =
          '''
import 'dart:convert';

import 'package:re2dart/compiler.dart';
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

import 'batch_scanners.dart';
import 'batch_standalone.dart';

typedef MatchRec = ({int ruleId, int start, int end, List<(int, int)?> captures});
typedef MatchFn = MatchRec? Function(String, [int]);

bool _sameCaptures(List<(int, int)?> a, List<(int, int)?> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

void verifyStandalone({
  required String label,
  required String irJson,
  required Map<String, MatchFn> prefixMatchers,
  required Map<String, MatchFn> exactMatchers,
  required List<String> inputs,
}) {
  final ir = ScannerIr.fromJson(jsonDecode(irJson) as Map<String, Object?>)
    ..validate();
  for (final input in inputs) {
    for (var pos = 0; pos <= input.length; pos++) {
      final expPrefix = interpretScannerIr(
        ir,
        input,
        pos,
        stickySurrogateStepBack: true,
      );
      for (final entry in prefixMatchers.entries) {
        final got = entry.value(input, pos);
        if ((got == null) != (expPrefix == null)) {
          throw StateError(
            '\$label [\${entry.key}] matchAsPrefix null mismatch at \$pos on '
            '\${jsonEncode(input)}: got=\$got exp=\$expPrefix',
          );
        }
        if (got != null && expPrefix != null) {
          if (got.ruleId != expPrefix.ruleId ||
              got.start != expPrefix.start ||
              got.end != expPrefix.end ||
              !_sameCaptures(got.captures, expPrefix.captures)) {
            throw StateError(
              '\$label [\${entry.key}] matchAsPrefix mismatch at \$pos on '
              '\${jsonEncode(input)}: got=\$got exp=\$expPrefix',
            );
          }
        }
      }

      final expExact = interpretScannerIr(
        ir,
        input,
        pos,
        stickySurrogateStepBack: false,
      );
      for (final entry in exactMatchers.entries) {
        final got = entry.value(input, pos);
        if ((got == null) != (expExact == null)) {
          throw StateError(
            '\$label [\${entry.key}] matchAt null mismatch at \$pos on '
            '\${jsonEncode(input)}: got=\$got exp=\$expExact',
          );
        }
        if (got != null && expExact != null) {
          if (got.ruleId != expExact.ruleId ||
              got.start != expExact.start ||
              got.end != expExact.end ||
              !_sameCaptures(got.captures, expExact.captures)) {
            throw StateError(
              '\$label [\${entry.key}] matchAt mismatch at \$pos on '
              '\${jsonEncode(input)}: got=\$got exp=\$expExact',
            );
          }
        }
      }
    }
  }
}

(List<String> tokens, int trivia, String? errSpan) _runPullOracle(
  ScannerIr ir,
  List<String> ruleTags,
  String src,
) {
  final out = <String>[];
  var trivia = 0;
  var pos = 0;
  while (pos < src.length) {
    final m = interpretScannerIr(ir, src, pos, stickySurrogateStepBack: false);
    if (m == null) {
      final c = src.codeUnitAt(pos);
      final uEnd = ir.unicode &&
              pos + 1 < src.length &&
              (c & 0xFC00) == 0xD800 &&
              (src.codeUnitAt(pos + 1) & 0xFC00) == 0xDC00
          ? pos + 2
          : pos + 1;
      return (out, trivia, 'ERR(\$pos..\$uEnd:\${src.substring(pos, uEnd)})');
    }
    final s = m.start;
    final e = m.end;
    pos = e;
    final tag = ruleTags[m.ruleId];
    switch (tag) {
      case 'kwIf':
        out.add('IF@\$s..\$e');
      case 'kwInt':
        out.add('INTKW@\$s..\$e');
      case 'ident':
        final c0 = m.captures[0]!;
        out.add('ID(\${src.substring(c0.\$1, c0.\$2)}:\${c0.\$1}..\${c0.\$2})');
      case 'intUnbounded':
        final c0 = m.captures[0]!;
        final rawInt = src.substring(c0.\$1, c0.\$2);
        final int v;
        try {
          v = int.parse(rawInt);
        } on FormatException {
          return (out, trivia, 'ERR(\${c0.\$1}..\${c0.\$2}:\$rawInt)');
        }
        final c1 = m.captures[1];
        final u = c1 == null ? '-' : src.substring(c1.\$1, c1.\$2);
        out.add('I(\$v,\$u)@\$s..\$e');
      case 'intBounded':
        final c0 = m.captures[0]!;
        final port = int.parse(src.substring(c0.\$1, c0.\$2));
        out.add('P(\$port)@\$s..\$e');
      case 'floatVal':
        final c0 = m.captures[0]!;
        final d = double.parse(src.substring(c0.\$1, c0.\$2));
        out.add('D(\$d)@\$s..\$e');
      case 'bigVal':
        final c0 = m.captures[0]!;
        final b = BigInt.parse(src.substring(c0.\$1, c0.\$2));
        out.add('B(\$b)@\$s..\$e');
      case 'lookColon':
        final c0 = m.captures[0]!;
        out.add('COL(\${src.substring(c0.\$1, c0.\$2)}:\${c0.\$1}..\${c0.\$2})@\$s..\$e');
      case 'opLadder':
        out.add('OP(\${src.substring(s, e)})@\$s..\$e');
      case 'optComment':
        if (src.startsWith('//!', s)) {
          out.add('DOC@\$s..\$e');
        }
      case 'wsSkip':
        trivia++;
      default:
        throw StateError('Unknown tag \$tag');
    }
  }
  return (out, trivia, null);
}

void verifyPullScanner({
  required String label,
  required String irJson,
  required List<String> ruleTags,
  required Map<String, (Scanner<String>, int Function()) Function(String)> factories,
  required List<String> inputs,
}) {
  final ir = ScannerIr.fromJson(jsonDecode(irJson) as Map<String, Object?>)
    ..validate();
  for (final input in inputs) {
    final (expTokens, expTrivia, expErr) = _runPullOracle(ir, ruleTags, input);
    for (final entry in factories.entries) {
      final (scanner, readTrivia) = entry.value(input);
      final gotTokens = <String>[];
      String? gotErr;
      try {
        while (true) {
          final tok = scanner.scan();
          if (tok == null) break;
          gotTokens.add(tok);
        }
      } on SourceSpanFormatException catch (e) {
        final sp = e.span!;
        gotErr = 'ERR(\${sp.start.offset}..\${sp.end.offset}:\${sp.text})';
      }
      if (gotTokens.join('|') != expTokens.join('|') ||
          readTrivia() != expTrivia ||
          gotErr != expErr) {
        throw StateError(
          '\$label [\${entry.key}] pull mismatch on \${jsonEncode(input)}:\\n'
          '  got: tokens=\$gotTokens trivia=\${readTrivia()} err=\$gotErr\\n'
          '  exp: tokens=\$expTokens trivia=\$expTrivia err=\$expErr',
        );
      }
    }
  }
}

(List<String> events, String? errSpan) _runSinkOracle(ScannerIr ir, String src) {
  final out = <String>[];
  var pos = 0;
  while (pos < src.length) {
    final m = interpretScannerIr(ir, src, pos, stickySurrogateStepBack: false);
    if (m == null) {
      final c = src.codeUnitAt(pos);
      final uEnd = ir.unicode &&
              pos + 1 < src.length &&
              (c & 0xFC00) == 0xD800 &&
              (src.codeUnitAt(pos + 1) & 0xFC00) == 0xDC00
          ? pos + 2
          : pos + 1;
      return (out, 'ERR(\$pos..\$uEnd:\${src.substring(pos, uEnd)})');
    }
    final s = m.start;
    final e = m.end;
    pos = e;
    switch (m.ruleId) {
      case 0:
        final c0 = m.captures[0]!;
        out.add('W(\${src.substring(c0.\$1, c0.\$2)})@\$s..\$e');
      case 1:
        final c0 = m.captures[0]!;
        final rawN = src.substring(c0.\$1, c0.\$2);
        final int n;
        try {
          n = int.parse(rawN);
        } on FormatException {
          return (out, 'ERR(\${c0.\$1}..\${c0.\$2}:\$rawN)');
        }
        out.add('N(\$n)@\$s..\$e');
      case 2:
        out.add('S(\${src.substring(s, e)})@\$s..\$e');
      case 3:
        break;
    }
  }
  return (out, null);
}

void verifySinkScanner({
  required String label,
  required String irJson,
  required Map<String, void Function(String, List<String>)> runners,
  required List<String> inputs,
}) {
  final ir = ScannerIr.fromJson(jsonDecode(irJson) as Map<String, Object?>)
    ..validate();
  for (final input in inputs) {
    final (expEvents, expErr) = _runSinkOracle(ir, input);
    for (final entry in runners.entries) {
      final gotEvents = <String>[];
      String? gotErr;
      try {
        entry.value(input, gotEvents);
      } on SourceSpanFormatException catch (e) {
        final sp = e.span!;
        gotErr = 'ERR(\${sp.start.offset}..\${sp.end.offset}:\${sp.text})';
      }
      if (gotEvents.join('|') != expEvents.join('|') || gotErr != expErr) {
        throw StateError(
          '\$label [\${entry.key}] sink mismatch on \${jsonEncode(input)}:\\n'
          '  got: events=\$gotEvents err=\$gotErr\\n'
          '  exp: events=\$expEvents err=\$expErr',
        );
      }
    }
  }
}

void main() {
$mainChecksBuf
}
''';
      File('${tempDir.path}/run_batch.dart').writeAsStringSync(runnerCode);

      // 1. Execute all 30 * 8 = 240 engines in a single VM invocation!
      final runRes = Process.runSync(Platform.resolvedExecutable, <String>[
        '--enable-asserts',
        '--packages=${tempDir.path}/.dart_tool/package_config.json',
        '${tempDir.path}/run_batch.dart',
      ]);
      expect(
        runRes.exitCode,
        equals(0),
        reason:
            'Batched 8-engine cross-mode runner failed '
            '(seed=0x${seed.toRadixString(16)}):\n'
            'STDOUT:\n${runRes.stdout}\nSTDERR:\n${runRes.stderr}',
      );

      // 2. Static analysis gate across all 30 * 7 = 210 generated classes!
      final analyzeRes = Process.runSync(Platform.resolvedExecutable, <String>[
        'analyze',
        '--fatal-infos',
        tempDir.path,
      ]);
      expect(
        analyzeRes.exitCode,
        equals(0),
        reason:
            'dart analyze --fatal-infos failed (seed=0x${seed.toRadixString(16)}):\n'
            'STDOUT:\n${analyzeRes.stdout}\nSTDERR:\n${analyzeRes.stderr}',
      );
    });
  });

  // -------------------------------------------------------------------------
  // Property Family 6: Soundness & Completeness of `checkCaptureSubset`
  // -------------------------------------------------------------------------
  group('Property Family 6 — Soundness & Completeness of checkCaptureSubset '
      '(int / double / BigInt)', () {
    test('Property 6A (Positive Generator): 200 valid int/BigInt/double '
        'sub-grammars pass checkCaptureSubset and obey exact 64-bit int bounds '
        'on extremal max-magnitude strings', () {
      _runProperty<_PositiveSubsetCase>(
        name: 'Positive Numeric Sub-Grammar Completeness & 64-Bit Proof',
        baseSeed: 0x51A6_0001,
        trials: 200,
        generate: (rng, trial) {
          final target = CaptureTargetType.values[trial % 3];
          final unicode = rng.nextBool();
          final grammar = target == CaptureTargetType.doubleType
              ? _genValidDoubleSubGrammar(rng)
              : _genValidIntSubGrammar(rng);
          return (target: target, grammar: grammar, unicode: unicode);
        },
        check: (tc) {
          final ast = parseRegex(
            tc.grammar.pattern,
            unicode: tc.unicode,
            caseSensitive: tc.grammar.caseSensitive,
          );
          final res = checkCaptureSubset(
            ast,
            tc.target,
            unicode: tc.unicode,
            caseSensitive: tc.grammar.caseSensitive,
          );
          if (!res.isValid || res.counterexample != null) {
            return 'Expected valid sub-grammar /${tc.grammar.pattern}/ for '
                '${tc.target.name}, got $res';
          }
          if (tc.target != CaptureTargetType.intType &&
              res.isGuaranteed64BitInt) {
            return 'isGuaranteed64BitInt must be false for ${tc.target.name}';
          }

          final fullRe = RegExp(
            '^(?:${tc.grammar.pattern})'
            r'$(?![\s\S])',
            unicode: tc.unicode,
            caseSensitive: tc.grammar.caseSensitive,
          );
          final allProbes = <String>{
            ...tc.grammar.samples,
            ...tc.grammar.extremalSamples,
          };

          var anyExtremalOverflows64 = false;
          for (final s in allProbes) {
            if (!fullRe.hasMatch(s)) {
              return 'Generator bug: sample ${_escapeDebugString(s)} did '
                  'not match /${tc.grammar.pattern}/';
            }
            switch (tc.target) {
              case CaptureTargetType.intType:
                final big = BigInt.parse(s);
                final fits64 = big >= _minSigned64 && big <= _maxSigned64;
                if (!fits64) {
                  anyExtremalOverflows64 = true;
                }
                if (res.isGuaranteed64BitInt) {
                  try {
                    final parsed = int.parse(s);
                    if (BigInt.from(parsed) != big) {
                      return 'UNSOUND isGuaranteed64BitInt=true! '
                          'int.parse(${_escapeDebugString(s)}) wrapped to '
                          '$parsed != $big';
                    }
                  } on FormatException catch (e) {
                    return 'UNSOUND isGuaranteed64BitInt=true! '
                        'int.parse(${_escapeDebugString(s)}) threw $e';
                  }
                } else if (!fits64) {
                  // Outside signed 64-bit: `int.parse` must either throw
                  // `FormatException` (decimal / signed hex / >16 hex digits)
                  // or wrap unsigned 64-bit hex (`0x8000...`..`0xFFFF...`) so
                  // `BigInt.from(parsed) != big`!
                  var overflowedOrWrapped = false;
                  try {
                    final parsed = int.parse(s);
                    overflowedOrWrapped = BigInt.from(parsed) != big;
                  } on FormatException {
                    overflowedOrWrapped = true;
                  }
                  if (!overflowedOrWrapped) {
                    return 'Expected ${_escapeDebugString(s)} ($big) to exceed '
                        'signed 64-bit int';
                  }
                }
              case CaptureTargetType.bigIntType:
                try {
                  BigInt.parse(s);
                } on FormatException catch (e) {
                  return 'BigInt.parse(${_escapeDebugString(s)}) threw $e';
                }
              case CaptureTargetType.doubleType:
                try {
                  double.parse(s);
                } on FormatException catch (e) {
                  return 'double.parse(${_escapeDebugString(s)}) threw $e';
                }
            }
          }

          // Completeness check on bounded integer sub-grammars: if no
          // unbounded quantifier (`+` or `*` on non-zero digits) exists and
          // `extremalSamples` contain the true max/min strings of every
          // branch, `isGuaranteed64BitInt == false` must mean an extremal
          // string genuinely exceeded signed 64-bit!
          final hasUnboundedNonZeroLoop =
              tc.grammar.pattern.contains(']+') ||
              tc.grammar.pattern.contains(r'\d+');
          if (tc.target == CaptureTargetType.intType &&
              !res.isGuaranteed64BitInt &&
              !hasUnboundedNonZeroLoop &&
              !anyExtremalOverflows64) {
            return 'Incomplete 64-bit int proof: bounded sub-grammar '
                '/${tc.grammar.pattern}/ fits in signed 64-bit across all '
                'extremals ${tc.grammar.extremalSamples}, yet '
                'isGuaranteed64BitInt was false!';
          }
          return null;
        },
        shrink: (tc, _) => tc,
        describe: (tc) =>
            'target=${tc.target.name}, unicode=${tc.unicode}, '
            'caseSensitive=${tc.grammar.caseSensitive}\n'
            'pattern: /${tc.grammar.pattern}/\n'
            'extremals: ${tc.grammar.extremalSamples}',
      );
    });

    test('Property 6B (Negative / Mutated Generator): 240 mutated capture '
        'patterns obey witness soundness (counterexample matches capture AND '
        'fails int/BigInt/double.parse) & shortest-witness minimality', () {
      _runProperty<_MutatedSubsetCase>(
        name: 'Mutated Numeric Witness Soundness & Shortest Counterexample',
        baseSeed: 0x51A6_0002,
        trials: 240,
        generate: (rng, trial) {
          final target = CaptureTargetType.values[trial % 3];
          final unicode = trial % 5 != 0;
          final (pat, cs, probes) = _genMutatedNumericCandidate(rng, target);
          return (
            target: target,
            pattern: pat,
            unicode: unicode,
            caseSensitive: cs,
            probes: probes,
          );
        },
        check: (tc) {
          final ast = parseRegex(
            tc.pattern,
            unicode: tc.unicode,
            caseSensitive: tc.caseSensitive,
          );
          final res = checkCaptureSubset(
            ast,
            tc.target,
            unicode: tc.unicode,
            caseSensitive: tc.caseSensitive,
          );
          final fullRe = RegExp(
            '^(?:${tc.pattern})'
            r'$(?![\s\S])',
            unicode: tc.unicode,
            caseSensitive: tc.caseSensitive,
          );

          if (!res.isValid) {
            final ce = res.counterexample;
            if (ce == null) {
              return 'isValid == false must provide non-null counterexample';
            }
            if (res.isGuaranteed64BitInt) {
              return 'isGuaranteed64BitInt must be false when !isValid';
            }

            // 1. Witness MUST belong to L(capture)!
            if (!fullRe.hasMatch(ce)) {
              return 'Invalid counterexample ${_escapeDebugString(ce)}: '
                  'does NOT match capture regex /${tc.pattern}/!';
            }

            // 2. Witness MUST genuinely fail target syntax AND fail
            // `int.parse` / `BigInt.parse` / `double.parse`!
            if (_canParseForTarget(ce, tc.target)) {
              return 'Bogus counterexample ${_escapeDebugString(ce)} for '
                  '${tc.target.name}: actually parses as valid!';
            }
            if (ce.trim() == ce) {
              var parseThrew = false;
              try {
                switch (tc.target) {
                  case CaptureTargetType.intType:
                  case CaptureTargetType.bigIntType:
                    // Note: for non-overflow syntax errors, BOTH int.parse
                    // and BigInt.parse must throw FormatException!
                    BigInt.parse(ce);
                  case CaptureTargetType.doubleType:
                    double.parse(ce);
                }
              } on FormatException {
                parseThrew = true;
              }
              if (!parseThrew) {
                return 'Counterexample ${_escapeDebugString(ce)} did NOT '
                    'throw FormatException in ${tc.target.name} parser!';
              }
              if (tc.target == CaptureTargetType.intType) {
                var intThrew = false;
                try {
                  int.parse(ce);
                } on FormatException {
                  intThrew = true;
                }
                if (!intThrew) {
                  return 'Counterexample ${_escapeDebugString(ce)} did NOT '
                      'throw FormatException in int.parse!';
                }
              }
            }

            // 3. Shortest-witness minimality check: no strict prefix of `ce`
            // or shorter probe string can be a counterexample!
            for (var len = 0; len < ce.length; len++) {
              final prefix = ce.substring(0, len);
              if (fullRe.hasMatch(prefix) &&
                  !_canParseForTarget(prefix, tc.target)) {
                return 'Counterexample ${_escapeDebugString(ce)} '
                    '(len=${ce.length}) is not shortest: prefix '
                    '${_escapeDebugString(prefix)} (len=$len) also fails!';
              }
            }
            for (final p in tc.probes) {
              if (p.length < ce.length &&
                  fullRe.hasMatch(p) &&
                  !_canParseForTarget(p, tc.target)) {
                return 'Counterexample ${_escapeDebugString(ce)} '
                    '(len=${ce.length}) is not shortest: probe '
                    '${_escapeDebugString(p)} (len=${p.length}) also fails!';
              }
            }
          } else {
            // `isValid == true`: 100% of matching probes MUST succeed in
            // `BigInt.parse` / `double.parse` (and `int.parse` if 64-bit)!
            if (res.counterexample != null) {
              return 'isValid == true must have null counterexample';
            }
            for (final p in tc.probes) {
              if (!fullRe.hasMatch(p)) continue;
              if (!_canParseForTarget(p, tc.target)) {
                return 'UNSOUND checkCaptureSubset(isValid: true)! '
                    'Matching string ${_escapeDebugString(p)} for '
                    '/${tc.pattern}/ failed ${tc.target.name} parser!';
              }
              if (res.isGuaranteed64BitInt) {
                try {
                  int.parse(p);
                } on FormatException catch (e) {
                  return 'UNSOUND isGuaranteed64BitInt=true on '
                      '${_escapeDebugString(p)}: $e';
                }
              }
            }
          }
          return null;
        },
        shrink: (tc, _) => tc,
        describe: (tc) =>
            'target=${tc.target.name}, unicode=${tc.unicode}, '
            'caseSensitive=${tc.caseSensitive}\n'
            'pattern: /${tc.pattern}/\n'
            'probes: ${tc.probes.map(_escapeDebugString).toList()}',
      );
    });
  });

  // -------------------------------------------------------------------------
  // Pinned Shrunk Counterexamples Discovered by Property Fuzzer
  // -------------------------------------------------------------------------
  group('Pinned Property-Discovered Regressions', () {
    test(
      'mixed caseSensitive: true and caseSensitive: false \\b rules in unicode '
      'scanner preserve per-rule word boundaries after U+212A (K) & U+017F (ſ)',
      () {
        // Valid non-empty looping scanner (`allowEmptyMatch: false`!):
        // After U+212A ('K') or U+017F ('ſ') at `pos = 1`:
        // - `asciiWord` (`caseSensitive: true`) treats U+212A / U+017F as
        //   non-word and `'a'` as word, so `\b[a-z]+\b` MUST match `'abc'`
        //   (`1..4`, rule 0)!
        // - `iuDigits` (`caseSensitive: false`) uses `/iu` `\b`, which must
        //   NOT poison `asciiWord`'s lookbehind classification of U+212A / U+017F!
        final compiled = compileScanner(const <RuleSpec>[
          RuleSpec('asciiWord', RulePattern.regexp(r'\b[a-z]+\b')),
          RuleSpec(
            'iuDigits',
            RulePattern.regexp(r'\b[0-9]+\b', caseSensitive: false),
          ),
          RuleSpec('any', RulePattern.regexp(r'.')),
        ]);
        final ir = compiled.toIr();

        for (final foldChar in const <String>['\u212A', '\u017F']) {
          final input = '${foldChar}abc';
          final m = interpretScannerIr(
            ir,
            input,
            1,
            stickySurrogateStepBack: false,
          );
          expect(m, isNotNull, reason: 'input=${_escapeDebugString(input)}');
          expect(
            (m!.ruleId, m.start, m.end),
            equals((0, 1, 4)),
            reason:
                'Expected asciiWord (rule 0) 1..4 on ${_escapeDebugString(input)}',
          );
        }
      },
    );

    test(
      'CodeStrategy.classSwitch omits unused _re2AsciiEc / _re2UnicodeEc '
      'when character-reading states take full-domain or Kleene fast paths',
      () {
        // `/^./ms` (`unicode: false, multiLine: true, dotAll: true`) partitions
        // `[0, 65536)` into >2 classes (including non-ASCII `\u2028`), yet `.`
        // covers `(0, 0xFFFF)` (`fullDomainCovered == true`), bypassing
        // `_classifyCharExpr`!
        final compiled = compileScanner(
          const <RuleSpec>[
            RuleSpec(
              'lineStartAny',
              RulePattern.regexp(r'^.', multiLine: true, dotAll: true),
            ),
          ],
          unicode: false,
        );
        final code = compiled.toDartCode(strategy: CodeStrategy.classSwitch);
        if (!code.contains('_re2AsciiEc[')) {
          expect(code, isNot(contains('_re2AsciiEc')));
          expect(code, isNot(contains('_re2UnicodeEc')));
        }
      },
    );
  });
}

// ---------------------------------------------------------------------------
// Family 5 Rule Pattern Builders & 7-Mode Emitter Helper
// ---------------------------------------------------------------------------

RulePattern _patKwIf(Random rng) =>
    RulePattern.string('if', caseSensitive: rng.nextBool());

RulePattern _patKwInt(Random rng) =>
    RulePattern.string(rng.nextBool() ? 'int' : 'in', caseSensitive: true);

RulePattern _patIdent(Random _) =>
    const RulePattern.regexp(r'(?<id>[a-zA-Z_][a-zA-Z0-9_]*)');

RulePattern _patIntUnbounded(Random _) =>
    const RulePattern.regexp(r'(?<v>-?[0-9]+)(?<u>[a-z]+)?');

RulePattern _patIntBounded(Random _) =>
    const RulePattern.regexp(r'#(?<port>[0-9]{1,5})');

RulePattern _patFloat(Random _) =>
    const RulePattern.regexp(r'(?<d>[0-9]+\.[0-9]+(?:[eE][+-]?[0-9]+)?)');

RulePattern _patBigInt(Random _) =>
    const RulePattern.regexp(r'(?<b>0x[0-9a-fA-F]+)n');

RulePattern _patLookColon(Random _) =>
    const RulePattern.regexp(r':(?=(?<la>[a-z]+))');

RulePattern _patOpLadder(Random _) =>
    const RulePattern.regexp(r'===|==|=>|=|\+\+|\+=|\+');

RulePattern _patComment(Random _) => const RulePattern.regexp(r'//[^\r\n]*');

RulePattern _patWs(Random _) => const RulePattern.regexp(r'[ \t\r\n]+');

List<String> _emit7BoundVariants(
  CompiledScanner compiled,
  String baseGen,
  ScannerBindingSpec Function(String genName) makeBinding,
  List<(String key, String suffix)> modeSuffixes, {
  required int seed,
}) {
  final out = <String>[];
  for (final (key, suffix) in modeSuffixes) {
    final genName = '$baseGen$suffix';
    final binding = makeBinding(genName);
    final code = switch (key) {
      'loopSwitch' => compiled.toDartCode(
        strategy: CodeStrategy.loopSwitch,
        binding: binding,
      ),
      'nestedIfs' => compiled.toDartCode(
        strategy: CodeStrategy.nestedIfs,
        binding: binding,
      ),
      'classSwitch' => compiled.toDartCode(
        strategy: CodeStrategy.classSwitch,
        binding: binding,
      ),
      'stateFunctions' => compiled.toDartCode(
        strategy: CodeStrategy.stateFunctions,
        binding: binding,
      ),
      'tableEq' => compiled.toDartTable(
        layout: TableLayout.equivalenceStride,
        binding: binding,
      ),
      'tableRd' => compiled.toDartTable(
        layout: TableLayout.rowDisplacement,
        binding: binding,
      ),
      'regexp' => compiled.toDartRegExp(binding: binding),
      _ => throw StateError('Unknown mode $key'),
    };
    if (key == 'classSwitch' || key == 'tableEq' || key == 'tableRd') {
      _assert15BitSafeDartSource(code, label: '$genName (seed=$seed)');
    }
    out.add(code);
  }
  return out;
}
