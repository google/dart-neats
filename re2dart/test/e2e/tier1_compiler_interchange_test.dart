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

import 'package:path/path.dart' as p;
import 'package:re2dart/compiler.dart';
import 'package:test/test.dart';

import 'e2e_helpers.dart';

// ---------------------------------------------------------------------------
// Shared opaque-box helpers (Tier 1 — Features #14–#19)
// ---------------------------------------------------------------------------

RuleSpec _regexRule(
  String name,
  String pattern, {
  bool caseSensitive = true,
  bool multiLine = false,
  bool dotAll = false,
}) => RuleSpec(
  name,
  RulePattern.regexp(
    pattern,
    caseSensitive: caseSensitive,
    multiLine: multiLine,
    dotAll: dotAll,
  ),
);

RuleSpec _stringRule(
  String name,
  String value, {
  bool caseSensitive = true,
}) => RuleSpec(
  name,
  RulePattern.string(value, caseSensitive: caseSensitive),
);

bool? _iuWordBoundary({required bool unicode, required bool caseSensitive}) =>
    unicode && !caseSensitive ? true : null;

Map<String, Object?> _decodeIrJson(String jsonStr) =>
    jsonDecode(jsonStr) as Map<String, Object?>;

List<Map<String, Object?>> _irStates(Map<String, Object?> ir) =>
    <Map<String, Object?>>[
      for (final state in ir['states']! as List<Object?>)
        state! as Map<String, Object?>,
    ];

List<Map<String, Object?>> _irRules(Map<String, Object?> ir) =>
    <Map<String, Object?>>[
      for (final rule in ir['rules']! as List<Object?>)
        rule! as Map<String, Object?>,
    ];

final RegExp _strictIntRe = RegExp(r'^[+-]?(?:[0-9]+|0[xX][0-9a-fA-F]+)$');
final RegExp _strictDoubleRe = RegExp(
  r'^[+-]?(?:(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?|Infinity|NaN)$',
);

void _expectInvalidSubset(
  SubsetCheckResult result,
  String pattern,
  CaptureTargetType target, {
  required int expectedMinLength,
  String? exactWitness,
  bool unicode = true,
  bool caseSensitive = true,
  bool expectDartTryParseNull = true,
}) {
  expect(
    result.isValid,
    isFalse,
    reason: 'Expected /$pattern/ to fail subset check for $target',
  );
  expect(
    result.isGuaranteed64BitInt,
    isFalse,
    reason: 'Invalid pattern /$pattern/ must not claim isGuaranteed64BitInt',
  );
  final ce = result.counterexample;
  expect(ce, isNotNull, reason: 'Expected counterexample for /$pattern/');
  final witness = ce!;
  expect(
    witness.length,
    equals(expectedMinLength),
    reason:
        'Expected shortest counterexample length $expectedMinLength for '
        '/$pattern/, got ${jsonEncode(witness)} (len ${witness.length})',
  );
  if (exactWitness != null) {
    expect(witness, equals(exactWitness));
  }
  expect(
    RegExp(
      '^(?:$pattern)\$',
      unicode: unicode,
      caseSensitive: caseSensitive,
    ).hasMatch(witness),
    isTrue,
    reason: 'Counterexample ${jsonEncode(witness)} must match /$pattern/',
  );
  final strictTargetRe = target == CaptureTargetType.doubleType
      ? _strictDoubleRe
      : _strictIntRe;
  expect(
    strictTargetRe.hasMatch(witness),
    isFalse,
    reason:
        'Counterexample ${jsonEncode(witness)} must not match strict '
        '$target grammar',
  );
  if (expectDartTryParseNull) {
    switch (target) {
      case CaptureTargetType.intType:
        expect(
          int.tryParse(witness),
          isNull,
          reason: 'Expected int.tryParse(${jsonEncode(witness)}) == null',
        );
      case CaptureTargetType.doubleType:
        expect(
          double.tryParse(witness),
          isNull,
          reason: 'Expected double.tryParse(${jsonEncode(witness)}) == null',
        );
      case CaptureTargetType.bigIntType:
        expect(
          BigInt.tryParse(witness),
          isNull,
          reason: 'Expected BigInt.tryParse(${jsonEncode(witness)}) == null',
        );
    }
  }
}

void _expectMinimizationInvariant(
  List<RuleSpec> rules,
  List<String> inputs, {
  bool unicode = true,
  MatchPolicy matchPolicy = MatchPolicy.longestMatch,
  bool allowEmptyMatch = false,
  bool checkShadowing = true,
  bool allocateRegisters = true,
  bool expectStrictStateReduction = false,
  String? singleRuleOraclePattern,
  bool oracleCaseSensitive = true,
  bool oracleMultiLine = false,
  bool oracleDotAll = false,
}) {
  final minCompiled = compileScanner(
    rules,
    unicode: unicode,
    matchPolicy: matchPolicy,
    allowEmptyMatch: allowEmptyMatch,
    checkShadowing: checkShadowing,
    minimize: true,
    allocateRegisters: allocateRegisters,
  );
  final unminCompiled = compileScanner(
    rules,
    unicode: unicode,
    matchPolicy: matchPolicy,
    allowEmptyMatch: allowEmptyMatch,
    checkShadowing: checkShadowing,
    minimize: false,
    allocateRegisters: allocateRegisters,
  );

  final policyName = matchPolicy == MatchPolicy.longestMatch
      ? 'longestMatch'
      : 'leftmostFirst';
  final minJson = minCompiled.toJson();
  final unminJson = unminCompiled.toJson();

  expectValidScannerIrJson(
    minJson,
    expectedRuleCount: rules.length,
    expectedUnicode: unicode,
    expectedMatchPolicy: policyName,
  );
  expectValidScannerIrJson(
    unminJson,
    expectedRuleCount: rules.length,
    expectedUnicode: unicode,
    expectedMatchPolicy: policyName,
  );

  final minIr = _decodeIrJson(minJson);
  final unminIr = _decodeIrJson(unminJson);
  final minStates = _irStates(minIr).length;
  final unminStates = _irStates(unminIr).length;

  expect(
    minStates,
    lessThanOrEqualTo(unminStates),
    reason: 'Minimized states ($minStates) exceeded unminimized ($unminStates)',
  );
  if (expectStrictStateReduction) {
    expect(
      minStates,
      lessThan(unminStates),
      reason:
          'Expected strict state reduction, got min=$minStates vs '
          'unmin=$unminStates',
    );
  }

  final iuWb = _iuWordBoundary(
    unicode: unicode,
    caseSensitive: oracleCaseSensitive,
  );
  for (final input in inputs) {
    for (var pos = 0; pos <= input.length; pos++) {
      final minMatch = interpretJsonIr(
        minIr,
        input,
        pos,
        unicodeIgnoreCaseWordBoundary: iuWb,
      );
      final unminMatch = interpretJsonIr(
        unminIr,
        input,
        pos,
        unicodeIgnoreCaseWordBoundary: iuWb,
      );
      expect(
        minMatch,
        equals(unminMatch),
        reason:
            'Minimization divergence on ${jsonEncode(input)}@$pos: '
            'min=$minMatch vs unmin=$unminMatch',
      );
      if (singleRuleOraclePattern != null &&
          matchPolicy == MatchPolicy.leftmostFirst) {
        expectMatchesRegExpOracle(
          singleRuleOraclePattern,
          input,
          pos,
          minMatch,
          unicode: unicode,
          caseSensitive: oracleCaseSensitive,
          multiLine: oracleMultiLine,
          dotAll: oracleDotAll,
        );
      }
    }
  }
}

void _expectRegAllocInvariant(
  List<RuleSpec> rules,
  List<String> inputs, {
  bool unicode = true,
  MatchPolicy matchPolicy = MatchPolicy.longestMatch,
  bool allowEmptyMatch = false,
  bool checkShadowing = true,
  bool minimize = true,
  bool expectStrictRegReduction = false,
  String? singleRuleOraclePattern,
  bool oracleCaseSensitive = true,
  bool oracleMultiLine = false,
  bool oracleDotAll = false,
}) {
  final allocCompiled = compileScanner(
    rules,
    unicode: unicode,
    matchPolicy: matchPolicy,
    allowEmptyMatch: allowEmptyMatch,
    checkShadowing: checkShadowing,
    minimize: minimize,
    allocateRegisters: true,
  );
  final unallocCompiled = compileScanner(
    rules,
    unicode: unicode,
    matchPolicy: matchPolicy,
    allowEmptyMatch: allowEmptyMatch,
    checkShadowing: checkShadowing,
    minimize: minimize,
    allocateRegisters: false,
  );

  final policyName = matchPolicy == MatchPolicy.longestMatch
      ? 'longestMatch'
      : 'leftmostFirst';
  final allocJson = allocCompiled.toJson();
  final unallocJson = unallocCompiled.toJson();

  expectValidScannerIrJson(
    allocJson,
    expectedRuleCount: rules.length,
    expectedUnicode: unicode,
    expectedMatchPolicy: policyName,
  );
  expectValidScannerIrJson(
    unallocJson,
    expectedRuleCount: rules.length,
    expectedUnicode: unicode,
    expectedMatchPolicy: policyName,
  );

  final allocIr = _decodeIrJson(allocJson);
  final unallocIr = _decodeIrJson(unallocJson);
  final allocRegs = allocIr['registerCount']! as int;
  final unallocRegs = unallocIr['registerCount']! as int;

  expect(
    allocRegs,
    lessThanOrEqualTo(unallocRegs),
    reason:
        'Allocated registers ($allocRegs) exceeded unallocated ($unallocRegs)',
  );
  if (expectStrictRegReduction) {
    expect(
      allocRegs,
      lessThan(unallocRegs),
      reason:
          'Expected strict register reduction, got alloc=$allocRegs vs '
          'unalloc=$unallocRegs',
    );
  }

  final iuWb = _iuWordBoundary(
    unicode: unicode,
    caseSensitive: oracleCaseSensitive,
  );
  for (final input in inputs) {
    for (var pos = 0; pos <= input.length; pos++) {
      final allocMatch = interpretJsonIr(
        allocIr,
        input,
        pos,
        unicodeIgnoreCaseWordBoundary: iuWb,
      );
      final unallocMatch = interpretJsonIr(
        unallocIr,
        input,
        pos,
        unicodeIgnoreCaseWordBoundary: iuWb,
      );
      expect(
        allocMatch,
        equals(unallocMatch),
        reason:
            'Register allocation divergence on ${jsonEncode(input)}@$pos: '
            'alloc=$allocMatch vs unalloc=$unallocMatch',
      );
      if (singleRuleOraclePattern != null &&
          matchPolicy == MatchPolicy.leftmostFirst) {
        expectMatchesRegExpOracle(
          singleRuleOraclePattern,
          input,
          pos,
          allocMatch,
          unicode: unicode,
          caseSensitive: oracleCaseSensitive,
          multiLine: oracleMultiLine,
          dotAll: oracleDotAll,
        );
      }
    }
  }
}

enum _DartDirTokenKind {
  ident,
  stringLiteral,
  at,
  dot,
  comma,
  semicolon,
  lParen,
  rParen,
  lBrace,
  rBrace,
  lAngle,
  rAngle,
  eqEq,
  other,
  eof,
}

final class _DartDirToken {
  const _DartDirToken(
    this.kind,
    this.lexeme, {
    this.decodedString,
    this.hasInterpolation = false,
  });

  final _DartDirTokenKind kind;
  final String lexeme;
  final String? decodedString;
  final bool hasInterpolation;
}

const Set<String> _dartReservedWords = <String>{
  'assert',
  'break',
  'case',
  'catch',
  'class',
  'const',
  'continue',
  'default',
  'do',
  'else',
  'enum',
  'extends',
  'false',
  'final',
  'finally',
  'for',
  'if',
  'in',
  'is',
  'new',
  'null',
  'rethrow',
  'return',
  'super',
  'switch',
  'this',
  'throw',
  'true',
  'try',
  'var',
  'void',
  'while',
  'with',
};

final class _DartDirectiveLexer {
  _DartDirectiveLexer(this.source) : _len = source.length {
    // Skip optional UTF-8 BOM.
    if (_pos < _len && source.codeUnitAt(_pos) == 0xFEFF) {
      _pos++;
    }
    // Skip optional leading shebang line (`#!...`).
    if (_pos + 1 < _len &&
        source.codeUnitAt(_pos) == 0x23 &&
        source.codeUnitAt(_pos + 1) == 0x21) {
      _pos += 2;
      while (_pos < _len &&
          source.codeUnitAt(_pos) != 0x0A &&
          source.codeUnitAt(_pos) != 0x0D) {
        _pos++;
      }
    }
  }

  final String source;
  final int _len;
  int _pos = 0;

  _DartDirToken nextToken() {
    while (_pos < _len) {
      final cu = source.codeUnitAt(_pos);

      // Whitespace and line terminators.
      if (cu == 0x20 ||
          cu == 0x09 ||
          cu == 0x0A ||
          cu == 0x0D ||
          cu == 0x0B ||
          cu == 0x0C) {
        _pos++;
        continue;
      }

      // Comments: `//` (terminated by `\n` or bare `\r`) and nested `/*...*/`.
      if (cu == 0x2F && _pos + 1 < _len) {
        final next = source.codeUnitAt(_pos + 1);
        if (next == 0x2F) {
          _pos += 2;
          while (_pos < _len &&
              source.codeUnitAt(_pos) != 0x0A &&
              source.codeUnitAt(_pos) != 0x0D) {
            _pos++;
          }
          continue;
        }
        if (next == 0x2A) {
          _skipNestedBlockComment();
          continue;
        }
      }

      // Raw string literal: r'...', r"...", r'''...''', r"""...""".
      if (cu == 0x72 &&
          (_pos == 0 || !_isIdentPart(source.codeUnitAt(_pos - 1))) &&
          _pos + 1 < _len &&
          (source.codeUnitAt(_pos + 1) == 0x27 ||
              source.codeUnitAt(_pos + 1) == 0x22)) {
        return _lexString(isRaw: true);
      }

      // Non-raw string literal: '...', "...", '''...''', """...""".
      if (cu == 0x27 || cu == 0x22) {
        return _lexString(isRaw: false);
      }

      // Equality operator `==` (used in conditional directive configurations).
      if (cu == 0x3D &&
          _pos + 1 < _len &&
          source.codeUnitAt(_pos + 1) == 0x3D) {
        _pos += 2;
        return const _DartDirToken(_DartDirTokenKind.eqEq, '==');
      }

      // Numeric literals (keep digit prefixes distinct from raw `r'...'`).
      if (_isDigit(cu)) {
        final start = _pos;
        if (cu == 0x30 &&
            _pos + 1 < _len &&
            (source.codeUnitAt(_pos + 1) == 0x78 ||
                source.codeUnitAt(_pos + 1) == 0x58)) {
          _pos += 2;
          while (_pos < _len &&
              (_isHexDigit(source.codeUnitAt(_pos)) ||
                  source.codeUnitAt(_pos) == 0x5F)) {
            _pos++;
          }
        } else {
          while (_pos < _len &&
              (_isDigit(source.codeUnitAt(_pos)) ||
                  source.codeUnitAt(_pos) == 0x5F)) {
            _pos++;
          }
        }
        return _DartDirToken(
          _DartDirTokenKind.other,
          source.substring(start, _pos),
        );
      }

      // Identifiers and keywords.
      if (_isIdentStart(cu)) {
        final start = _pos;
        _pos++;
        while (_pos < _len && _isIdentPart(source.codeUnitAt(_pos))) {
          _pos++;
        }
        return _DartDirToken(
          _DartDirTokenKind.ident,
          source.substring(start, _pos),
        );
      }

      // Single-character punctuation.
      final lexeme = source[_pos];
      _pos++;
      final kind = switch (cu) {
        0x40 => _DartDirTokenKind.at, // @
        0x2E => _DartDirTokenKind.dot, // .
        0x2C => _DartDirTokenKind.comma, // ,
        0x3B => _DartDirTokenKind.semicolon, // ;
        0x28 => _DartDirTokenKind.lParen, // (
        0x29 => _DartDirTokenKind.rParen, // )
        0x7B => _DartDirTokenKind.lBrace, // {
        0x7D => _DartDirTokenKind.rBrace, // }
        0x3C => _DartDirTokenKind.lAngle, // <
        0x3E => _DartDirTokenKind.rAngle, // >
        _ => _DartDirTokenKind.other,
      };
      return _DartDirToken(kind, lexeme);
    }

    return const _DartDirToken(_DartDirTokenKind.eof, '');
  }

  void _skipNestedBlockComment() {
    _pos += 2;
    var depth = 1;
    while (_pos < _len && depth > 0) {
      final cu = source.codeUnitAt(_pos);
      if (cu == 0x2F &&
          _pos + 1 < _len &&
          source.codeUnitAt(_pos + 1) == 0x2A) {
        depth++;
        _pos += 2;
      } else if (cu == 0x2A &&
          _pos + 1 < _len &&
          source.codeUnitAt(_pos + 1) == 0x2F) {
        depth--;
        _pos += 2;
      } else {
        _pos++;
      }
    }
  }

  _DartDirToken _lexString({required bool isRaw}) {
    final start = _pos;
    if (isRaw) _pos++;

    final quote = source.codeUnitAt(_pos);
    final isTriple =
        _pos + 2 < _len &&
        source.codeUnitAt(_pos + 1) == quote &&
        source.codeUnitAt(_pos + 2) == quote;
    _pos += isTriple ? 3 : 1;

    // Strip optional `[ \t]*(\r\n|\r|\n)` immediately after opening triple
    // quotes (both raw and non-raw) per Dart Language Spec §17.7.
    if (isTriple) {
      var ws = _pos;
      while (ws < _len &&
          (source.codeUnitAt(ws) == 0x20 || source.codeUnitAt(ws) == 0x09)) {
        ws++;
      }
      if (ws < _len) {
        final nl = source.codeUnitAt(ws);
        if (nl == 0x0D) {
          _pos = (ws + 1 < _len && source.codeUnitAt(ws + 1) == 0x0A)
              ? ws + 2
              : ws + 1;
        } else if (nl == 0x0A) {
          _pos = ws + 1;
        }
      }
    }

    final codeUnits = <int>[];
    var hasInterpolation = false;

    while (_pos < _len) {
      final cu = source.codeUnitAt(_pos);

      if (cu == quote) {
        if (!isTriple) {
          _pos++;
          return _DartDirToken(
            _DartDirTokenKind.stringLiteral,
            source.substring(start, _pos),
            decodedString: String.fromCharCodes(codeUnits),
            hasInterpolation: hasInterpolation,
          );
        }
        if (_pos + 2 < _len &&
            source.codeUnitAt(_pos + 1) == quote &&
            source.codeUnitAt(_pos + 2) == quote) {
          _pos += 3;
          return _DartDirToken(
            _DartDirTokenKind.stringLiteral,
            source.substring(start, _pos),
            decodedString: String.fromCharCodes(codeUnits),
            hasInterpolation: hasInterpolation,
          );
        }
      }

      if (!isTriple && (cu == 0x0A || cu == 0x0D)) {
        break;
      }

      if (isRaw) {
        codeUnits.add(cu);
        _pos++;
        continue;
      }

      // Interpolation: `$ident` or `${...}` with nested brace/string/comment
      // tracking so `'${'/*'}'` never desynchronizes lexing.
      if (cu == 0x24) {
        hasInterpolation = true;
        _pos++;
        if (_pos >= _len) break;
        final next = source.codeUnitAt(_pos);
        if (next == 0x7B) {
          _pos++; // '{'
          _skipInterpolationBraces();
        } else if (_isIdentStart(next) && next != 0x24) {
          _pos++;
          while (_pos < _len && _isIdentPartNoDollar(source.codeUnitAt(_pos))) {
            _pos++;
          }
        }
        continue;
      }

      // Escape sequence `\...`.
      if (cu == 0x5C) {
        _pos++;
        if (_pos >= _len) break;
        final esc = source.codeUnitAt(_pos);
        switch (esc) {
          case 0x6E: // \n
            codeUnits.add(0x0A);
            _pos++;
          case 0x72: // \r
            codeUnits.add(0x0D);
            _pos++;
          case 0x66: // \f
            codeUnits.add(0x0C);
            _pos++;
          case 0x62: // \b
            codeUnits.add(0x08);
            _pos++;
          case 0x74: // \t
            codeUnits.add(0x09);
            _pos++;
          case 0x76: // \v
            codeUnits.add(0x0B);
            _pos++;
          case 0x78: // \xHH
            _pos++;
            if (_pos + 2 <= _len) {
              final value = int.tryParse(
                source.substring(_pos, _pos + 2),
                radix: 16,
              );
              if (value != null) {
                codeUnits.add(value);
                _pos += 2;
              }
            }
          case 0x75: // \uHHHH or \u{H...}
            _pos++;
            if (_pos < _len && source.codeUnitAt(_pos) == 0x7B) {
              _pos++; // '{'
              final hexStart = _pos;
              while (_pos < _len &&
                  source.codeUnitAt(_pos) != 0x7D &&
                  source.codeUnitAt(_pos) != 0x0A &&
                  source.codeUnitAt(_pos) != 0x0D) {
                _pos++;
              }
              final hex = source.substring(hexStart, _pos);
              if (_pos < _len && source.codeUnitAt(_pos) == 0x7D) {
                _pos++; // '}'
              }
              final cp = int.tryParse(hex, radix: 16);
              if (cp != null && cp >= 0 && cp <= 0x10FFFF) {
                if (cp <= 0xFFFF) {
                  codeUnits.add(cp);
                } else {
                  final adjusted = cp - 0x10000;
                  codeUnits.add(0xD800 + (adjusted >> 10));
                  codeUnits.add(0xDC00 + (adjusted & 0x3FF));
                }
              }
            } else if (_pos + 4 <= _len) {
              final value = int.tryParse(
                source.substring(_pos, _pos + 4),
                radix: 16,
              );
              if (value != null) {
                codeUnits.add(value);
                _pos += 4;
              }
            }
          default:
            codeUnits.add(esc);
            _pos++;
        }
        continue;
      }

      codeUnits.add(cu);
      _pos++;
    }

    return _DartDirToken(
      _DartDirTokenKind.stringLiteral,
      source.substring(start, _pos),
      hasInterpolation: hasInterpolation,
    );
  }

  void _skipInterpolationBraces() {
    var depth = 1;
    while (depth > 0) {
      final tok = nextToken();
      if (tok.kind == _DartDirTokenKind.eof) return;
      if (tok.kind == _DartDirTokenKind.lBrace) {
        depth++;
      } else if (tok.kind == _DartDirTokenKind.rBrace) {
        depth--;
      }
    }
  }

  static bool _isDigit(int cu) => cu >= 0x30 && cu <= 0x39;

  static bool _isHexDigit(int cu) =>
      (cu >= 0x30 && cu <= 0x39) ||
      (cu >= 0x41 && cu <= 0x46) ||
      (cu >= 0x61 && cu <= 0x66);

  static bool _isIdentStart(int cu) =>
      (cu >= 0x41 && cu <= 0x5A) ||
      (cu >= 0x61 && cu <= 0x7A) ||
      cu == 0x5F ||
      cu == 0x24;

  static bool _isIdentPart(int cu) => _isIdentStart(cu) || _isDigit(cu);

  static bool _isIdentPartNoDollar(int cu) => cu != 0x24 && _isIdentPart(cu);
}

final class _DartTokenCursor {
  _DartTokenCursor(this._lexer);

  final _DartDirectiveLexer _lexer;
  final List<_DartDirToken> _buffer = <_DartDirToken>[];
  int _index = 0;

  _DartDirToken peek([int offset = 0]) {
    final target = _index + offset;
    while (_buffer.length <= target) {
      final tok = _lexer.nextToken();
      _buffer.add(tok);
      if (tok.kind == _DartDirTokenKind.eof) {
        return tok;
      }
    }
    return _buffer[target];
  }

  _DartDirToken advance() {
    final tok = peek();
    if (tok.kind != _DartDirTokenKind.eof) {
      _index++;
    }
    return tok;
  }
}

bool _isNonReservedIdent(_DartDirToken tok) =>
    tok.kind == _DartDirTokenKind.ident &&
    !_dartReservedWords.contains(tok.lexeme);

bool _skipNonReservedIdent(_DartTokenCursor cursor) {
  if (!_isNonReservedIdent(cursor.peek())) return false;
  cursor.advance();
  return true;
}

bool _skipDottedName(_DartTokenCursor cursor) {
  if (!_skipNonReservedIdent(cursor)) return false;
  while (cursor.peek().kind == _DartDirTokenKind.dot &&
      _isNonReservedIdent(cursor.peek(1))) {
    cursor.advance(); // '.'
    cursor.advance(); // ident
  }
  return true;
}

bool _skipBalancedAngles(_DartTokenCursor cursor) {
  if (cursor.peek().kind != _DartDirTokenKind.lAngle) return false;
  cursor.advance();
  var depth = 1;
  var parenDepth = 0;
  while (depth > 0) {
    final tok = cursor.peek();
    if (tok.kind == _DartDirTokenKind.eof ||
        tok.kind == _DartDirTokenKind.semicolon ||
        (parenDepth == 0 &&
            (tok.kind == _DartDirTokenKind.lBrace ||
                tok.kind == _DartDirTokenKind.rBrace))) {
      return false;
    }
    cursor.advance();
    if (tok.kind == _DartDirTokenKind.lParen) {
      parenDepth++;
    } else if (tok.kind == _DartDirTokenKind.rParen && parenDepth > 0) {
      parenDepth--;
    } else if (tok.kind == _DartDirTokenKind.lAngle) {
      depth++;
    } else if (tok.kind == _DartDirTokenKind.rAngle) {
      depth--;
    }
  }
  return true;
}

bool _skipBalancedParens(_DartTokenCursor cursor) {
  if (cursor.peek().kind != _DartDirTokenKind.lParen) return false;
  cursor.advance();
  var depth = 1;
  while (depth > 0) {
    final tok = cursor.peek();
    if (tok.kind == _DartDirTokenKind.eof ||
        tok.kind == _DartDirTokenKind.semicolon) {
      return false;
    }
    cursor.advance();
    if (tok.kind == _DartDirTokenKind.lParen) {
      depth++;
    } else if (tok.kind == _DartDirTokenKind.rParen) {
      depth--;
    }
  }
  return true;
}

bool _skipMetadataAnnotation(_DartTokenCursor cursor) {
  if (cursor.peek().kind != _DartDirTokenKind.at) return false;
  cursor.advance(); // '@'
  if (!_skipNonReservedIdent(cursor)) return false;
  while (cursor.peek().kind == _DartDirTokenKind.dot &&
      _isNonReservedIdent(cursor.peek(1))) {
    cursor.advance(); // '.'
    cursor.advance(); // ident
  }
  if (cursor.peek().kind == _DartDirTokenKind.lAngle) {
    if (!_skipBalancedAngles(cursor)) return false;
    if (cursor.peek().kind == _DartDirTokenKind.dot &&
        _isNonReservedIdent(cursor.peek(1))) {
      cursor.advance(); // '.'
      cursor.advance(); // named constructor
    }
  }
  if (cursor.peek().kind == _DartDirTokenKind.lParen) {
    if (!_skipBalancedParens(cursor)) return false;
  }
  return true;
}

String? _readDirectiveUri(_DartTokenCursor cursor) {
  if (cursor.peek().kind != _DartDirTokenKind.stringLiteral) return null;
  final buf = StringBuffer();
  while (cursor.peek().kind == _DartDirTokenKind.stringLiteral) {
    final tok = cursor.advance();
    if (tok.hasInterpolation || tok.decodedString == null) return null;
    buf.write(tok.decodedString);
  }
  return buf.toString();
}

/// Parses the top-of-file Dart directive prologue (`library`, `import`,
/// `export`, `part`, with optional `@metadata` annotations, comments, shebang,
/// and all 8 Dart string literal forms + adjacent string concatenation) and
/// returns every primary AND conditional (`if (...)`) URI from `import` and
/// `export` directives. Stops immediately at the first non-directive top-level
/// declaration so multiline string literals in declarations never false-match.
List<String> _extractDartDirectiveUris(String source) {
  final cursor = _DartTokenCursor(_DartDirectiveLexer(source));
  final uris = <String>[];

  while (true) {
    while (cursor.peek().kind == _DartDirTokenKind.at) {
      if (!_skipMetadataAnnotation(cursor)) {
        return uris;
      }
    }

    final tok = cursor.peek();
    if (tok.kind != _DartDirTokenKind.ident) {
      break;
    }

    final kw = tok.lexeme;
    if (kw == 'library') {
      cursor.advance();
      if (cursor.peek().kind != _DartDirTokenKind.semicolon) {
        if (!_skipDottedName(cursor)) break;
      }
      if (cursor.peek().kind != _DartDirTokenKind.semicolon) break;
      cursor.advance();
      continue;
    }

    if (kw == 'part') {
      cursor.advance();
      if (cursor.peek().kind == _DartDirTokenKind.ident &&
          cursor.peek().lexeme == 'of') {
        cursor.advance();
        if (_readDirectiveUri(cursor) == null && !_skipDottedName(cursor)) {
          break;
        }
      } else {
        if (_readDirectiveUri(cursor) == null) break;
      }
      if (cursor.peek().kind != _DartDirTokenKind.semicolon) break;
      cursor.advance();
      continue;
    }

    if (kw == 'import' || kw == 'export') {
      final isImport = kw == 'import';
      cursor.advance();
      final primaryUri = _readDirectiveUri(cursor);
      if (primaryUri == null) break;
      final directiveUris = <String>[primaryUri];

      // Extract every conditional `if (dottedName (== 'val')?) 'uri'` clause.
      var valid = true;
      while (cursor.peek().kind == _DartDirTokenKind.ident &&
          cursor.peek().lexeme == 'if') {
        cursor.advance();
        if (cursor.peek().kind != _DartDirTokenKind.lParen) {
          valid = false;
          break;
        }
        cursor.advance();
        if (!_skipDottedName(cursor)) {
          valid = false;
          break;
        }
        if (cursor.peek().kind == _DartDirTokenKind.eqEq) {
          cursor.advance();
          if (_readDirectiveUri(cursor) == null) {
            valid = false;
            break;
          }
        }
        if (cursor.peek().kind != _DartDirTokenKind.rParen) {
          valid = false;
          break;
        }
        cursor.advance();
        final condUri = _readDirectiveUri(cursor);
        if (condUri == null) {
          valid = false;
          break;
        }
        directiveUris.add(condUri);
      }
      if (!valid) break;

      if (isImport && cursor.peek().kind == _DartDirTokenKind.ident) {
        if (cursor.peek().lexeme == 'deferred') {
          cursor.advance();
          if (cursor.peek().kind != _DartDirTokenKind.ident ||
              cursor.peek().lexeme != 'as') {
            break;
          }
          cursor.advance();
          if (!_skipNonReservedIdent(cursor)) break;
        } else if (cursor.peek().lexeme == 'as') {
          cursor.advance();
          if (!_skipNonReservedIdent(cursor)) break;
        }
      }

      while (cursor.peek().kind == _DartDirTokenKind.ident &&
          (cursor.peek().lexeme == 'show' || cursor.peek().lexeme == 'hide')) {
        cursor.advance();
        if (!_skipNonReservedIdent(cursor)) {
          valid = false;
          break;
        }
        while (cursor.peek().kind == _DartDirTokenKind.comma) {
          cursor.advance();
          if (!_skipNonReservedIdent(cursor)) {
            valid = false;
            break;
          }
        }
        if (!valid) break;
      }
      if (!valid) break;

      if (cursor.peek().kind != _DartDirTokenKind.semicolon) break;
      cursor.advance();
      uris.addAll(directiveUris);
      continue;
    }

    // Reached the first non-directive top-level declaration token.
    break;
  }

  return uris;
}

void _verifySingleRuleOracleCorpus(
  String name,
  String pattern,
  List<(String, int)> probes, {
  List<bool> unicodeModes = const <bool>[true, false],
  bool caseSensitive = true,
  bool multiLine = false,
  bool dotAll = false,
}) {
  for (final unicode in unicodeModes) {
    final compiled = compileScanner(
      <RuleSpec>[
        _regexRule(
          name,
          pattern,
          caseSensitive: caseSensitive,
          multiLine: multiLine,
          dotAll: dotAll,
        ),
      ],
      unicode: unicode,
      matchPolicy: MatchPolicy.leftmostFirst,
      allowEmptyMatch: true,
    );
    final jsonStr = compiled.toJson();
    expectValidScannerIrJson(
      jsonStr,
      expectedRuleCount: 1,
      expectedUnicode: unicode,
      expectedMatchPolicy: 'leftmostFirst',
    );
    final ir = _decodeIrJson(jsonStr);
    final iuWb = _iuWordBoundary(
      unicode: unicode,
      caseSensitive: caseSensitive,
    );
    for (final (input, offset) in probes) {
      final actual = interpretJsonIr(
        ir,
        input,
        offset,
        unicodeIgnoreCaseWordBoundary: iuWb,
      );
      expectMatchesRegExpOracle(
        pattern,
        input,
        offset,
        actual,
        unicode: unicode,
        caseSensitive: caseSensitive,
        multiLine: multiLine,
        dotAll: dotAll,
      );
    }
  }
}

void main() {
  // =========================================================================
  // Feature #14 — 3-Site Fallback, Shadowing, Empty-Rule & Nullability (7)
  // =========================================================================
  group(
    'Feature #14: 3-Site Fallback, Shadowing, Empty-Rule & Nullability',
    () {
      test(
        'F14-T1-1: multi-rule fallback sets needsMarker and rewinds to shorter rule on dead exit',
        () {
          final compiled = compileScanner(<RuleSpec>[
            _regexRule('a', r'a'),
            _regexRule('abbc', r'ab+c'),
          ]);
          final jsonStr = compiled.toJson();
          expectValidScannerIrJson(
            jsonStr,
            expectedRuleCount: 2,
            expectedUnicode: true,
            expectedMatchPolicy: 'longestMatch',
          );

          final ir = _decodeIrJson(jsonStr);
          expect(ir['needsMarker'], isTrue);
          expect(
            _irStates(ir).any((s) => s['saveMarker'] == true),
            isTrue,
            reason: 'Fallback scanner must mark at least one saveMarker state',
          );

          expect(
            interpretJsonIr(ir, 'abbbx', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(
            interpretJsonIr(ir, 'abbbc', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 5)),
          );
          expect(
            interpretJsonIr(ir, 'a', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(interpretJsonIr(ir, 'x', 0), isNull);
        },
      );

      test(
        'F14-T1-2: non-fallback disjoint scanner omits marker (needsMarker == false)',
        () {
          final scannerA = compileScanner(<RuleSpec>[
            _regexRule('num', r'[0-9]+'),
            _regexRule('ws', r'[ \t]+'),
          ]);
          final jsonA = scannerA.toJson();
          expectValidScannerIrJson(
            jsonA,
            expectedRuleCount: 2,
            expectedUnicode: true,
            expectedMatchPolicy: 'longestMatch',
          );
          final irA = _decodeIrJson(jsonA);
          expect(irA['needsMarker'], isFalse);
          expect(
            _irStates(irA).every((s) => s['saveMarker'] == false),
            isTrue,
          );
          expect(
            interpretJsonIr(irA, '123 ', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
          );
          expect(
            interpretJsonIr(irA, '  9', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 2)),
          );

          final scannerB = compileScanner(<RuleSpec>[
            _stringRule('kw', 'if'),
            _regexRule('id', r'[a-z]+'),
          ]);
          final jsonB = scannerB.toJson();
          expectValidScannerIrJson(
            jsonB,
            expectedRuleCount: 2,
            expectedUnicode: true,
            expectedMatchPolicy: 'longestMatch',
          );
          final irB = _decodeIrJson(jsonB);
          expect(irB['needsMarker'], isFalse);
          expect(
            _irStates(irB).every((s) => s['saveMarker'] == false),
            isTrue,
          );
          expect(
            interpretJsonIr(irB, 'if', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(
            interpretJsonIr(irB, 'iff', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 3)),
          );
          expect(
            interpretJsonIr(irB, 'i', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 1)),
          );
        },
      );

      test(
        'F14-T1-3: pre-step lookahead acceptance preserves captures before consuming step',
        () {
          const pattern = r'(a|\s\s)+\b';
          final compiled = compileScanner(
            <RuleSpec>[_regexRule('la', pattern)],
            matchPolicy: MatchPolicy.leftmostFirst,
          );
          final jsonStr = compiled.toJson();
          expectValidScannerIrJson(
            jsonStr,
            expectedRuleCount: 1,
            expectedUnicode: true,
            expectedMatchPolicy: 'leftmostFirst',
          );
          final ir = _decodeIrJson(jsonStr);
          expect(ir['needsMarker'], isTrue);

          const inputs = <String>[
            'a ',
            'a  ',
            'a   ',
            'a  a',
            'a  a ',
            '  a',
            'a',
            'aa',
            'a\t',
            '  ',
          ];
          for (final inp in inputs) {
            final actual = interpretJsonIr(ir, inp, 0);
            expectMatchesRegExpOracle(pattern, inp, 0, actual);
          }

          expect(
            interpretJsonIr(ir, 'a ', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 1,
                captures: [(0, 1)],
              ),
            ),
          );
          expect(
            interpretJsonIr(ir, 'a  ', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 1,
                captures: [(0, 1)],
              ),
            ),
          );
          expect(
            interpretJsonIr(ir, 'a  a', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 4,
                captures: [(3, 4)],
              ),
            ),
          );
        },
      );

      test(
        'F14-T1-4: shadowed rule is rejected by default and permitted when checkShadowing is false',
        () {
          final shadowedRules = <RuleSpec>[
            _regexRule('ident', r'[a-zA-Z_]\w*'),
            _stringRule('kwReturn', 'return'),
          ];
          expect(
            () => compileScanner(shadowedRules),
            throwsA(
              isA<ScannerCompileException>()
                  .having((e) => e.ruleName, 'ruleName', equals('kwReturn'))
                  .having((e) => e.message, 'message', isNotEmpty),
            ),
          );

          final allowed = compileScanner(shadowedRules, checkShadowing: false);
          final allowedJson = allowed.toJson();
          expectValidScannerIrJson(allowedJson, expectedRuleCount: 2);
          expect(
            interpretJsonIrString(allowedJson, 'return', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 6)),
          );

          final ordered = compileScanner(<RuleSpec>[
            _stringRule('kwReturn', 'return'),
            _regexRule('ident', r'[a-zA-Z_]\w*'),
          ]);
          final orderedJson = ordered.toJson();
          expectValidScannerIrJson(orderedJson, expectedRuleCount: 2);
          expect(
            interpretJsonIrString(orderedJson, 'return', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 6)),
          );
          expect(
            interpretJsonIrString(orderedJson, 'returnValue', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 11)),
          );
        },
      );

      test(
        'F14-T1-5: empty-string-matching rule is rejected by default and permitted when allowEmptyMatch is true',
        () {
          final emptyRules = <RuleSpec>[_regexRule('digitsOpt', r'[0-9]*')];
          expect(
            () => compileScanner(emptyRules),
            throwsA(
              isA<ScannerCompileException>()
                  .having((e) => e.ruleName, 'ruleName', equals('digitsOpt'))
                  .having((e) => e.message, 'message', isNotEmpty),
            ),
          );

          final allowed = compileScanner(emptyRules, allowEmptyMatch: true);
          final jsonStr = allowed.toJson();
          expectValidScannerIrJson(jsonStr, expectedRuleCount: 1);
          expect(
            interpretJsonIrString(jsonStr, '', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
          );
          expect(
            interpretJsonIrString(jsonStr, 'abc', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
          );
          expect(
            interpretJsonIrString(jsonStr, '42x', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
        },
      );

      test(
        'F14-T1-6: multi-rule fallback preserves earlier rule captures when longer rule fails mid-match',
        () {
          final compiled = compileScanner(<RuleSpec>[
            _regexRule('assign', r'(?<head>[a-z]+)(?<sep>=)'),
            _regexRule('stmt', r'(?<head>[a-z]+)=(?<val>[a-z]+)(?<semi>;)'),
          ]);
          final jsonStr = compiled.toJson();
          expectValidScannerIrJson(jsonStr, expectedRuleCount: 2);
          final ir = _decodeIrJson(jsonStr);
          expect(ir['needsMarker'], isTrue);

          // Dead-exit fallback
          expect(
            interpretJsonIr(ir, 'abc=def!', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 4,
                captures: [(0, 3), (3, 4)],
                namedCaptures: {'head': (0, 3), 'sep': (3, 4)},
              ),
            ),
          );
          // EOF fallback
          expect(
            interpretJsonIr(ir, 'abc=def', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 4,
                captures: [(0, 3), (3, 4)],
                namedCaptures: {'head': (0, 3), 'sep': (3, 4)},
              ),
            ),
          );
          // Full match of longer rule
          expect(
            interpretJsonIr(ir, 'abc=def;', 0),
            equals(
              const E2eIrMatch(
                ruleId: 1,
                start: 0,
                end: 8,
                captures: [(0, 3), (4, 7), (7, 8)],
                namedCaptures: {'head': (0, 3), 'val': (4, 7), 'semi': (7, 8)},
              ),
            ),
          );
        },
      );

      test(
        'F14-T1-7: optional vs required capture nullability yields null on omitted branch and span when matched',
        () {
          const pattern = r'(?<a>[a-z]+)(?:-(?<b>[0-9]+))?';
          final compiled = compileScanner(
            <RuleSpec>[_regexRule('pair', pattern)],
            matchPolicy: MatchPolicy.leftmostFirst,
          );
          final jsonStr = compiled.toJson();
          expectValidScannerIrJson(
            jsonStr,
            expectedRuleCount: 1,
            expectedMatchPolicy: 'leftmostFirst',
          );
          final ir = _decodeIrJson(jsonStr);

          for (final input in const <String>['abc', 'abc-', 'abc-def']) {
            final actual = interpretJsonIr(ir, input, 0);
            expectMatchesRegExpOracle(pattern, input, 0, actual);
            expect(
              actual,
              equals(
                const E2eIrMatch(
                  ruleId: 0,
                  start: 0,
                  end: 3,
                  captures: [(0, 3), null],
                  namedCaptures: {'a': (0, 3), 'b': null},
                ),
              ),
            );
          }

          final matched = interpretJsonIr(ir, 'abc-123', 0);
          expectMatchesRegExpOracle(pattern, 'abc-123', 0, matched);
          expect(
            matched,
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 7,
                captures: [(0, 3), (4, 7)],
                namedCaptures: {'a': (0, 3), 'b': (4, 7)},
              ),
            ),
          );

          // Check optional `nullable` metadata if emitted on capture entries.
          final rules = _irRules(ir);
          final captures = <Map<String, Object?>>[
            for (final cap in rules[0]['captures']! as List<Object?>)
              cap! as Map<String, Object?>,
          ];
          expect(captures.length, equals(2));
          if (captures[0].containsKey('nullable')) {
            expect(captures[0]['nullable'], isFalse);
          }
          if (captures[1].containsKey('nullable')) {
            expect(captures[1]['nullable'], isTrue);
          }
        },
      );
    },
  );

  // =========================================================================
  // Feature #15 — DFA Subset Checker (checkCaptureSubset) (7)
  // =========================================================================
  group('Feature #15: DFA Subset Checker (checkCaptureSubset)', () {
    test('F15-T1-1: accepts valid unsigned, signed, and hex int patterns', () {
      const unboundedValid = <String>[
        r'[0-9]+',
        r'[+-]?[0-9]+',
        r'0x[0-9a-fA-F]+',
        r'[+-]?0[xX][0-9a-fA-F]+',
        r'\d+',
      ];
      for (final pat in unboundedValid) {
        final res = checkCaptureSubset(
          parseRegex(pat, unicode: true),
          CaptureTargetType.intType,
          unicode: true,
        );
        expect(res.isValid, isTrue, reason: 'Expected /$pat/ valid for int');
        expect(res.counterexample, isNull);
        expect(res.isGuaranteed64BitInt, isFalse);
      }

      final zeroRes = checkCaptureSubset(
        parseRegex('0', unicode: true),
        CaptureTargetType.intType,
        unicode: true,
      );
      expect(zeroRes.isValid, isTrue);
      expect(zeroRes.counterexample, isNull);
      expect(zeroRes.isGuaranteed64BitInt, isTrue);
    });

    test(
      'F15-T1-2: accepts valid double patterns covering int, trailing-dot, leading-dot, exponent, Infinity, and NaN',
      () {
        const validDoubles = <String>[
          r'[0-9]+\.[0-9]+(?:[eE][+-]?[0-9]+)?',
          r'[+-]?[0-9]+\.',
          r'[+-]?\.[0-9]+',
          r'[+-]?[0-9]+(?:[eE][+-]?[0-9]+)?',
          r'[+-]?(?:[0-9]+\.?|\.[0-9]+)[eE][+-]?[0-9]+',
          r'[+-]?(?:Infinity|NaN)',
        ];
        for (final pat in validDoubles) {
          final res = checkCaptureSubset(
            parseRegex(pat, unicode: true),
            CaptureTargetType.doubleType,
            unicode: true,
          );
          expect(
            res.isValid,
            isTrue,
            reason: 'Expected /$pat/ valid for double',
          );
          expect(res.counterexample, isNull);
        }
      },
    );

    test(
      'F15-T1-3: accepts valid arbitrary-precision BigInt patterns (decimal and signed hex)',
      () {
        const validBigInts = <String>[
          r'[0-9]+',
          r'[+-]?[0-9]+',
          r'[+-]?0[xX][0-9a-fA-F]+',
          r'[0-9]{20,50}',
          r'9223372036854775808',
        ];
        for (final pat in validBigInts) {
          final res = checkCaptureSubset(
            parseRegex(pat, unicode: true),
            CaptureTargetType.bigIntType,
            unicode: true,
          );
          expect(
            res.isValid,
            isTrue,
            reason: 'Expected /$pat/ valid for BigInt',
          );
          expect(res.counterexample, isNull);
        }
      },
    );

    test(
      'F15-T1-4: rejects invalid int patterns with shortest counterexample witnesses',
      () {
        final cases = <(String, int, String?)>[
          (r'[0-9]*', 0, ''),
          (r'[0-9a-fA-F]+', 1, null),
          (r'0x[0-9a-fA-F]*', 2, '0x'),
          (r'[+-]?[0-9]*', 0, ''),
          (r'[0-9]+\.[0-9]+', 3, null),
        ];
        for (final (pat, minLen, exact) in cases) {
          final res = checkCaptureSubset(
            parseRegex(pat, unicode: true),
            CaptureTargetType.intType,
            unicode: true,
          );
          _expectInvalidSubset(
            res,
            pat,
            CaptureTargetType.intType,
            expectedMinLength: minLen,
            exactWitness: exact,
          );
        }
      },
    );

    test(
      'F15-T1-5: rejects invalid double patterns with shortest counterexample witnesses',
      () {
        final cases = <(String, int, String?)>[
          (r'[0-9]*\.[0-9]*', 1, '.'),
          (r'[0-9]+(?:e[+-]?[0-9]*)?', 2, null),
          (r'[0-9]+(?:\.[0-9]+){2}', 5, null),
          (r'0x[0-9a-fA-F]+', 3, null),
        ];
        for (final (pat, minLen, exact) in cases) {
          final res = checkCaptureSubset(
            parseRegex(pat, unicode: true),
            CaptureTargetType.doubleType,
            unicode: true,
          );
          _expectInvalidSubset(
            res,
            pat,
            CaptureTargetType.doubleType,
            expectedMinLength: minLen,
            exactWitness: exact,
          );
        }
      },
    );

    test(
      'F15-T1-6: rejects invalid BigInt patterns with shortest counterexample witnesses',
      () {
        final cases = <(String, int, String?)>[
          (r'[0-9]*', 0, ''),
          (r'[+-]', 1, null),
          (r'[0-9]+\.[0-9]+', 3, null),
          (r'[0-9a-fA-F]+', 1, null),
          (r'[0-9]+e[0-9]+', 3, null),
        ];
        for (final (pat, minLen, exact) in cases) {
          final res = checkCaptureSubset(
            parseRegex(pat, unicode: true),
            CaptureTargetType.bigIntType,
            unicode: true,
          );
          _expectInvalidSubset(
            res,
            pat,
            CaptureTargetType.bigIntType,
            expectedMinLength: minLen,
            exactWitness: exact,
          );
        }
      },
    );

    test(
      'F15-T1-7: distinguishes statically 64-bit-safe int captures from potentially overflowing int captures',
      () {
        const guaranteedSafe = <String>[
          r'[0-9]{1,9}',
          r'[0-9]{1,18}',
          r'[+-]?[0-9]{1,18}',
          r'0x[0-9a-fA-F]{1,8}',
          r'[+-]?0[xX][0-9a-fA-F]{1,15}',
          r'-42',
        ];
        for (final pat in guaranteedSafe) {
          final res = checkCaptureSubset(
            parseRegex(pat, unicode: true),
            CaptureTargetType.intType,
            unicode: true,
          );
          expect(res.isValid, isTrue, reason: 'Expected /$pat/ valid');
          expect(res.counterexample, isNull);
          expect(
            res.isGuaranteed64BitInt,
            isTrue,
            reason: 'Expected /$pat/ to be statically 64-bit safe',
          );
        }

        const potentiallyOverflowing = <String>[
          r'[0-9]+',
          r'[+-]?[0-9]+',
          r'0x[0-9a-fA-F]+',
          r'[0-9]{1,19}',
          r'[+-]?0[xX][0-9a-fA-F]{1,16}',
          r'0x[0-9a-fA-F]{1,17}',
          r'9223372036854775808',
        ];
        for (final pat in potentiallyOverflowing) {
          final res = checkCaptureSubset(
            parseRegex(pat, unicode: true),
            CaptureTargetType.intType,
            unicode: true,
          );
          expect(res.isValid, isTrue, reason: 'Expected /$pat/ valid');
          expect(res.counterexample, isNull);
          expect(
            res.isGuaranteed64BitInt,
            isFalse,
            reason: 'Expected /$pat/ to require 64-bit overflow check',
          );
        }
      },
    );
  });

  // =========================================================================
  // Feature #16 — Minimization Semantic Invariance (minimize: true vs false) (7)
  // =========================================================================
  group(
    'Feature #16: Minimization Semantic Invariance (minimize: true vs false)',
    () {
      test(
        'F16-T1-1: shared-suffix alternation achieves strict state reduction with identical matches',
        () {
          const pattern = r'alpha_suffix|beta_suffix|gamma_suffix|delta_suffix';
          _expectMinimizationInvariant(
            <RuleSpec>[_regexRule('shared', pattern)],
            const <String>[
              'alpha_suffix',
              'beta_suffix',
              'gamma_suffix',
              'delta_suffix',
              'alpha_suffi',
              'omega_suffix',
              '',
            ],
            matchPolicy: MatchPolicy.leftmostFirst,
            expectStrictStateReduction: true,
            singleRuleOraclePattern: pattern,
          );
        },
      );

      test(
        'F16-T1-2: keyword + identifier lexer with shared-rule suffixes achieves strict state reduction and identical tokens',
        () {
          _expectMinimizationInvariant(
            <RuleSpec>[
              _regexRule('kwPrint', r'print|sprint|fprint|reprint'),
              _regexRule('hex', r'0x[0-9a-fA-F]+|0X[0-9a-fA-F]+'),
              _regexRule('id', r'[a-zA-Z_]\w*'),
              _regexRule('ws', r'\s+'),
            ],
            const <String>[
              'print sprint fprint reprint printer 0xdead 0Xbeef 0XBEEF _id1',
            ],
            expectStrictStateReduction: true,
          );
        },
      );

      test(
        'F16-T1-3: alternating capture groups a(c)|bc do not falsely merge differently tagged states',
        () {
          const pattern = r'a(c)|bc';
          final rules = <RuleSpec>[_regexRule('tagAlt', pattern)];
          _expectMinimizationInvariant(
            rules,
            const <String>['ac', 'bc', 'ab', 'c', 'acbc'],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: pattern,
          );

          final minJson = compileScanner(
            rules,
            matchPolicy: MatchPolicy.leftmostFirst,
            minimize: true,
          ).toJson();
          expect(
            interpretJsonIrString(minJson, 'ac', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 2,
                captures: [(1, 2)],
              ),
            ),
          );
          expect(
            interpretJsonIrString(minJson, 'bc', 0),
            equals(
              const E2eIrMatch(ruleId: 0, start: 0, end: 2, captures: [null]),
            ),
          );
        },
      );

      test(
        r'F16-T1-4: quantifiers with word boundary \b preserve exact match and capture semantics',
        () {
          const pattern = r'(?<w>[a-z]+)\b';
          _expectMinimizationInvariant(
            <RuleSpec>[_regexRule('wb', pattern)],
            const <String>['hello', 'hello world', 'hello!', '123abc ', ''],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: pattern,
          );
        },
      );

      test(
        'F16-T1-5: trailing lookahead competing with plain rule preserves longestMatch and matchEndReg',
        () {
          final rules = <RuleSpec>[
            _regexRule('aBeforeBB', r'a+(?=bb)'),
            _regexRule('aPlain', r'a+'),
          ];
          _expectMinimizationInvariant(rules, const <String>[
            'aaabb',
            'aaabx',
            'aaab',
            'aaa',
            'abb',
            'ab',
            'b',
            '',
          ], matchPolicy: MatchPolicy.longestMatch);

          final minJson = compileScanner(
            rules,
            matchPolicy: MatchPolicy.longestMatch,
            minimize: true,
          ).toJson();
          expect(
            interpretJsonIrString(minJson, 'aaabb', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
          );
          expect(
            interpretJsonIrString(minJson, 'aaabx', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 3)),
          );
        },
      );

      test(
        'F16-T1-6: redundant alternation (?:a|a|a)(?:b|b) maintains non-increasing state count and exact matches',
        () {
          const pattern = r'(?:a|a|a)(?:b|b)';
          _expectMinimizationInvariant(
            <RuleSpec>[_regexRule('red', pattern)],
            const <String>['ab', 'a', 'b', 'aab', 'abab', ''],
            matchPolicy: MatchPolicy.leftmostFirst,
            expectStrictStateReduction: false,
            singleRuleOraclePattern: pattern,
          );
        },
      );

      test(
        'F16-T1-7: multi-rule scanner with captures and fallbacks is invariant across all input offsets',
        () {
          _expectMinimizationInvariant(
            <RuleSpec>[
              _regexRule('float', r'(?<int>[0-9]+)\.(?<frac>[0-9]+)'),
              _regexRule('int', r'(?<n>[0-9]+)'),
              _regexRule('op', r'\+\+|[+-]'),
              _regexRule('id', r'[a-z]+'),
            ],
            const <String>['123.45+67++89.x-abc 0.'],
          );
        },
      );
    },
  );

  // =========================================================================
  // Feature #17 — Tag Register Allocation Invariance (7)
  // =========================================================================
  group(
    'Feature #17: Tag Register Allocation Invariance (allocateRegisters: true vs false)',
    () {
      test(
        'F17-T1-1: sequential captures (?<a>[a-z]+)-(?<b>[0-9]+) preserve exact spans and non-increasing register count',
        () {
          const pattern = r'(?<a>[a-z]+)-(?<b>[0-9]+)';
          _expectRegAllocInvariant(
            <RuleSpec>[_regexRule('seq', pattern)],
            const <String>['abc-123', 'a-0', 'abc-', '-123', 'xyz-999!'],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: pattern,
          );
        },
      );

      test(
        'F17-T1-2: branching captures (?<a>foo)|(?<b>bar) preserve exact null vs matched spans',
        () {
          const pattern = r'(?<a>foo)|(?<b>bar)';
          final rules = <RuleSpec>[_regexRule('branch', pattern)];
          _expectRegAllocInvariant(
            rules,
            const <String>['foo', 'bar', 'foobar', 'baz', ''],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: pattern,
          );

          final allocJson = compileScanner(
            rules,
            matchPolicy: MatchPolicy.leftmostFirst,
            allocateRegisters: true,
          ).toJson();
          expect(
            interpretJsonIrString(allocJson, 'foo', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 3,
                captures: [(0, 3), null],
                namedCaptures: {'a': (0, 3), 'b': null},
              ),
            ),
          );
          expect(
            interpretJsonIrString(allocJson, 'bar', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 3,
                captures: [null, (0, 3)],
                namedCaptures: {'a': null, 'b': (0, 3)},
              ),
            ),
          );
        },
      );

      test(
        'F17-T1-3: quantified captures (?:(?<x>[a-z])(?<y>[0-9]))+ preserve last-iteration spans and fallback',
        () {
          const pattern = r'(?:(?<x>[a-z])(?<y>[0-9]))+';
          final rules = <RuleSpec>[_regexRule('quant', pattern)];
          _expectRegAllocInvariant(
            rules,
            const <String>['a1', 'a1b2c3', 'a1b', '1a', ''],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: pattern,
          );

          final allocJson = compileScanner(
            rules,
            matchPolicy: MatchPolicy.leftmostFirst,
            allocateRegisters: true,
          ).toJson();
          expect(
            interpretJsonIrString(allocJson, 'a1b2c3', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 6,
                captures: [(4, 5), (5, 6)],
                namedCaptures: {'x': (4, 5), 'y': (5, 6)},
              ),
            ),
          );
          expect(
            interpretJsonIrString(allocJson, 'a1b', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 2,
                captures: [(0, 1), (1, 2)],
                namedCaptures: {'x': (0, 1), 'y': (1, 2)},
              ),
            ),
          );
        },
      );

      test(
        'F17-T1-4: fallback with live captures (?<a>a+)b|(?<c>a+) preserves fallback capture on dead/EOF exit',
        () {
          const pattern = r'(?<a>a+)b|(?<c>a+)';
          final rules = <RuleSpec>[_regexRule('fbCap', pattern)];
          _expectRegAllocInvariant(
            rules,
            const <String>['aaab', 'aaax', 'aaa', 'ab', 'a', 'b'],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: pattern,
          );

          final allocJson = compileScanner(
            rules,
            matchPolicy: MatchPolicy.leftmostFirst,
            allocateRegisters: true,
          ).toJson();
          expect(
            interpretJsonIrString(allocJson, 'aaab', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 4,
                captures: [(0, 3), null],
                namedCaptures: {'a': (0, 3), 'c': null},
              ),
            ),
          );
          expect(
            interpretJsonIrString(allocJson, 'aaax', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 3,
                captures: [null, (0, 3)],
                namedCaptures: {'a': null, 'c': (0, 3)},
              ),
            ),
          );
        },
      );

      test(
        'F17-T1-5: disjoint multi-rule captures achieve strict register reduction by sharing physical registers',
        () {
          _expectRegAllocInvariant(
            <RuleSpec>[
              _regexRule('r1', r'(?<a>[a-z]+)-(?<b>[0-9]+)'),
              _regexRule('r2', r'(?<c>[0-9]+):(?<d>[a-z]+)'),
              _regexRule('r3', r'=(?<e>[a-z]+)/(?<f>[0-9]+)'),
            ],
            const <String>['abc-123 456:def =ghi/789'],
            expectStrictRegReduction: true,
          );
        },
      );

      test(
        'F17-T1-6: 3-site CFG liveness preserves captures when acceptRule is null (eofBB and lookaheadBB only)',
        () {
          const linePattern = r'^(?<a>\w+)$';
          _expectRegAllocInvariant(
            <RuleSpec>[_regexRule('line', linePattern, multiLine: true)],
            const <String>['hello', 'hello\nworld', 'hello world'],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: linePattern,
            oracleMultiLine: true,
          );

          const wordPattern = r'(?<w>\w+)\b';
          _expectRegAllocInvariant(
            <RuleSpec>[_regexRule('word', wordPattern)],
            const <String>['hello', 'hello world', 'hello!', '!'],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: wordPattern,
          );
        },
      );

      test(
        'F17-T1-7: zero-capture scanner retains registerCount == 0 with and without register allocation',
        () {
          final rules = <RuleSpec>[
            _regexRule('num', r'[0-9]+'),
            _regexRule('id', r'[a-z]+'),
          ];
          _expectRegAllocInvariant(rules, const <String>['123abc456!']);

          final allocIr = _decodeIrJson(
            compileScanner(rules, allocateRegisters: true).toJson(),
          );
          final unallocIr = _decodeIrJson(
            compileScanner(rules, allocateRegisters: false).toJson(),
          );
          expect(allocIr['registerCount'], equals(0));
          expect(unallocIr['registerCount'], equals(0));
        },
      );
    },
  );

  // =========================================================================
  // Feature #18 — Pure-Dart Compiler API & Interchange/Viz Emitters (7)
  // =========================================================================
  group(
    'Feature #18: Pure-Dart Compiler API & Interchange/Viz Emitters (json, dot, mermaid)',
    () {
      test(
        'T1-18.1: toIr(), toJson(pretty: true) vs toJson(pretty: false) canonical re2dart-ir v1 schema & roundtrip',
        () {
          final compiled = compileScanner(<RuleSpec>[
            _stringRule('keyword', 'return'),
            _regexRule('ident', r'(?<id>[a-zA-Z_]\w*)'),
            _regexRule('number', r'(\d+)'),
            _regexRule('ws', r'[ \t\r\n]+'),
          ]);

          final prettyJson = compiled.toJson(pretty: true);
          final compactJson = compiled.toJson(pretty: false);

          expectValidScannerIrJson(
            prettyJson,
            expectedRuleCount: 4,
            expectedUnicode: true,
            expectedMatchPolicy: 'longestMatch',
          );
          expectValidScannerIrJson(
            compactJson,
            expectedRuleCount: 4,
            expectedUnicode: true,
            expectedMatchPolicy: 'longestMatch',
          );

          expect(prettyJson, contains('\n'));
          expect(compactJson.contains('\n'), isFalse);
          expect(compactJson.length, lessThan(prettyJson.length));

          final decodedPretty = _decodeIrJson(prettyJson);
          final decodedCompact = _decodeIrJson(compactJson);
          expect(decodedCompact, equals(decodedPretty));

          final ir = compiled.toIr();
          expect(ir, isNotNull);
          expect(ir.toJson(), equals(decodedPretty));

          final rules = _irRules(decodedPretty);
          expect(rules.length, equals(4));
          expect(rules[0]['id'], equals(0));
          expect(rules[0]['name'], equals('keyword'));
          expect(rules[0]['matchEndReg'], isNull);
          expect(rules[0]['captures'], isEmpty);

          expect(rules[1]['id'], equals(1));
          expect(rules[1]['name'], equals('ident'));
          expect(rules[1]['matchEndReg'], isNull);
          final identCaps = rules[1]['captures']! as List<Object?>;
          expect(identCaps.length, equals(1));
          final identCap0 = identCaps[0]! as Map<String, Object?>;
          expect(identCap0['group'], equals(1));
          expect(identCap0['name'], equals('id'));

          expect(rules[2]['id'], equals(2));
          expect(rules[2]['name'], equals('number'));
          expect(rules[2]['matchEndReg'], isNull);
          final numCaps = rules[2]['captures']! as List<Object?>;
          expect(numCaps.length, equals(1));
          final numCap0 = numCaps[0]! as Map<String, Object?>;
          expect(numCap0['group'], equals(1));
          expect(numCap0['name'], isNull);

          expect(rules[3]['id'], equals(3));
          expect(rules[3]['name'], equals('ws'));
          expect(rules[3]['matchEndReg'], isNull);
          expect(rules[3]['captures'], isEmpty);

          expect(
            interpretJsonIrString(prettyJson, 'return', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 6)),
          );
          expect(
            interpretJsonIrString(prettyJson, 'returnValue', 0),
            equals(
              const E2eIrMatch(
                ruleId: 1,
                start: 0,
                end: 11,
                captures: [(0, 11)],
                namedCaptures: {'id': (0, 11)},
              ),
            ),
          );
          expect(
            interpretJsonIrString(prettyJson, '42', 0),
            equals(
              const E2eIrMatch(
                ruleId: 2,
                start: 0,
                end: 2,
                captures: [(0, 2)],
              ),
            ),
          );
          expect(
            interpretJsonIrString(prettyJson, ' \t\n', 0),
            equals(const E2eIrMatch(ruleId: 3, start: 0, end: 3)),
          );
        },
      );

      test(
        'T1-18.2: matchPolicy (longestMatch vs leftmostFirst) & unicode (true vs false) JSON encoding & emission determinism',
        () {
          final rules = <RuleSpec>[_regexRule('alt', r'a|ab')];
          final configs = <(MatchPolicy, String, bool, int)>[
            (MatchPolicy.longestMatch, 'longestMatch', true, 2),
            (MatchPolicy.leftmostFirst, 'leftmostFirst', true, 1),
            (MatchPolicy.longestMatch, 'longestMatch', false, 2),
            (MatchPolicy.leftmostFirst, 'leftmostFirst', false, 1),
          ];

          for (final (policy, policyName, unicode, expectedEnd) in configs) {
            final first = compileScanner(
              rules,
              unicode: unicode,
              matchPolicy: policy,
            );
            final second = compileScanner(
              rules,
              unicode: unicode,
              matchPolicy: policy,
            );

            final json1 = first.toJson();
            expectValidScannerIrJson(
              json1,
              expectedRuleCount: 1,
              expectedUnicode: unicode,
              expectedMatchPolicy: policyName,
            );

            expect(
              interpretJsonIrString(json1, 'ab', 0),
              equals(E2eIrMatch(ruleId: 0, start: 0, end: expectedEnd)),
            );

            // Deterministic emission across repeated compilations.
            expect(second.toJson(), equals(json1));
            expect(second.toDot(), equals(first.toDot()));
            expect(second.toMermaid(), equals(first.toMermaid()));
          }
        },
      );

      test(
        'T1-18.3: toDot() default (graphName = re2dart) & custom graphName + accepting states',
        () {
          final compiled = compileScanner(<RuleSpec>[
            _regexRule('number', r'\d+'),
            _regexRule('ident', r'[a-zA-Z_]\w*'),
            _regexRule('ws', r'[ \t\r\n]+'),
          ]);

          final defaultDot = compiled.toDot();
          expectValidDotGraph(defaultDot, expectedGraphName: 're2dart');
          expect(defaultDot, contains('->'));
          expect(
            defaultDot,
            matches(RegExp(r'shape\s*=\s*"?doublecircle"?')),
          );
          expect(defaultDot, contains('number'));
          expect(defaultDot, contains('ident'));
          expect(defaultDot, contains('ws'));

          final customDot = compiled.toDot(graphName: 'CalcScanner');
          expectValidDotGraph(customDot, expectedGraphName: 'CalcScanner');
        },
      );

      test(
        'T1-18.4: toDot() rich LA-TDFA annotations (fallback saveMarker dashed states, EOF-only acceptance, lookahead, register ops)',
        () {
          final compiled = compileScanner(<RuleSpec>[
            _regexRule('num', r'\d+(?:\.\d+)?'),
            _regexRule('end_tag', r'END$'),
            _regexRule('fn_la', r'fn(?=\s*\()'),
            _regexRule('word', r'(?<w>[a-z]+)\b'),
          ]);
          final jsonStr = compiled.toJson();
          expectValidScannerIrJson(jsonStr, expectedRuleCount: 4);

          final ir = _decodeIrJson(jsonStr);
          expect(ir['needsMarker'], isTrue);
          final states = _irStates(ir);
          expect(states.any((s) => s['saveMarker'] == true), isTrue);
          expect(
            states.any(
              (s) => s['eofAcceptRule'] != null && s['acceptRule'] == null,
            ),
            isTrue,
          );
          expect(_irRules(ir)[2]['matchEndReg'], isNotNull);

          final dot = compiled.toDot();
          expectValidDotGraph(dot);
          expect(dot, contains('->'));
          expect(dot, matches(RegExp(r'shape\s*=\s*"?doublecircle"?')));
          expect(dot, matches(RegExp(r'dashed', caseSensitive: false)));
          expect(dot, matches(RegExp(r'eof', caseSensitive: false)));
          expect(dot, contains('num'));
          expect(dot, contains('end_tag'));
          expect(dot, contains('fn_la'));
          expect(dot, contains('word'));
        },
      );

      test(
        'T1-18.5: toMermaid() stateDiagram-v2 multi-rule diagram with named rules & captures',
        () {
          final compiled = compileScanner(<RuleSpec>[
            _regexRule('number', r'(\d+)'),
            _regexRule('ident', r'(?<id>[a-zA-Z_]\w*)'),
            _regexRule('string', r'"[^"]*"'),
            _regexRule('ws', r'\s+'),
          ]);

          final mermaid = compiled.toMermaid();
          expectValidMermaidDiagram(mermaid);
          expect(mermaid.trimLeft(), startsWith('stateDiagram-v2'));
          expect(mermaid, contains('[*] -->'));
          expect(mermaid, contains('number'));
          expect(mermaid, contains('ident'));
          expect(mermaid, contains('string'));
          expect(mermaid, contains('ws'));
        },
      );

      test(
        'T1-18.6: toMermaid() & toDot() with non-ASCII BMP, CJK, and astral emoji transitions (unicode: true)',
        () {
          final compiled = compileScanner(<RuleSpec>[
            _stringRule('emoji', '😀'),
            _stringRule('zwj', '👨‍👩‍👧‍👦'),
            _stringRule('clef', '𝄞'),
            _regexRule('bmp', r'[éΩ中]+'),
          ], unicode: true);

          final jsonStr = compiled.toJson();
          expectValidScannerIrJson(
            jsonStr,
            expectedRuleCount: 4,
            expectedUnicode: true,
          );
          expectValidDotGraph(compiled.toDot());
          expectValidMermaidDiagram(compiled.toMermaid());

          final ir = _decodeIrJson(jsonStr);
          expect(
            interpretJsonIr(ir, '😀', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(
            interpretJsonIr(ir, '👨‍👩‍👧‍👦', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 11)),
          );
          expect(
            interpretJsonIr(ir, '𝄞', 0),
            equals(const E2eIrMatch(ruleId: 2, start: 0, end: 2)),
          );
          expect(
            interpretJsonIr(ir, 'éΩ中', 0),
            equals(const E2eIrMatch(ruleId: 3, start: 0, end: 3)),
          );
        },
      );

      test(
        'T1-18.7: pure-Dart portability of re2dart/lib/compiler.dart (direct entry-point directive audit)',
        () {
          final compilerFile = File(
            p.join(E2eWorkspacePaths.re2dartPackageDir, 'lib', 'compiler.dart'),
          );
          expect(
            compilerFile.existsSync(),
            isTrue,
            reason: 'Expected public entrypoint ${compilerFile.path} to exist',
          );

          final source = compilerFile.readAsStringSync();
          final uris = _extractDartDirectiveUris(source);
          expect(
            uris,
            isNotEmpty,
            reason: 'Expected import/export directives in lib/compiler.dart',
          );

          const forbiddenExact = <String>{
            'dart:io',
            'dart:ffi',
            'dart:mirrors',
            'dart:isolate',
          };
          const forbiddenPrefixes = <String>[
            'package:analyzer/',
            'package:build/',
            'package:build_runner/',
            'package:source_gen/',
            'package:dart_style/',
            'package:cli_util/',
            'package:args/',
          ];

          for (final uri in uris) {
            expect(
              forbiddenExact.contains(uri),
              isFalse,
              reason: 'Forbidden directive URI $uri in lib/compiler.dart',
            );
            for (final prefix in forbiddenPrefixes) {
              expect(
                uri.startsWith(prefix),
                isFalse,
                reason: 'Forbidden directive URI $uri in lib/compiler.dart',
              );
            }
          }
        },
      );
    },
  );

  // =========================================================================
  // Feature #19 — Differential Oracle Parity & State Bounds (Tier 1: 6)
  // =========================================================================
  group(
    'Feature #19: Differential Oracle Parity across Real-World Corpora',
    () {
      test(
        'T1-19.1: JSON strings & numbers differential parity (unicode: true & false)',
        () {
          _verifySingleRuleOracleCorpus(
            'json_string',
            r'"(?<content>(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*)"',
            const <(String, int)>[
              (r'"hello\n\t\"world\"\u0041"', 0),
              ('"emoji: 😀 👨‍👩‍👧‍👦 𝄞"', 0),
              ('"lone:\uD800-\uDC00"', 0),
              ('""', 0),
              ('"ctrl:\x01"', 0),
              (r'"bad:\q"', 0),
              ('prefix "ok" suffix', 7),
              ('prefix "ok" suffix', 0),
            ],
          );

          _verifySingleRuleOracleCorpus(
            'json_number',
            r'(?<neg>-)?(?<int>0|[1-9][0-9]*)(?:\.(?<frac>[0-9]+))?(?:[eE](?<exp>[+-]?[0-9]+))?',
            const <(String, int)>[
              ('-42.5e+10', 0),
              ('123e+abc', 0),
              ('007', 0),
              ('😀123', 1),
              ('😀123', 2),
              ('\uD80099\uDC00', 1),
              ('-0.0E-0', 0),
            ],
          );

          _verifySingleRuleOracleCorpus(
            'json_char_u_diff',
            r'(?<ch>[^"\\\x00-\x1f])',
            const <(String, int)>[
              ('😀', 0),
              ('😀', 1),
              ('\uD800', 0),
              ('\uDC00', 0),
              ('"', 0),
              ('\x00', 0),
            ],
          );
        },
      );

      test(
        'T1-19.2: RFC 3986 URI & SemVer 2.0.0 differential parity (unicode: true & false)',
        () {
          _verifySingleRuleOracleCorpus(
            'uri',
            r'(?<scheme>[A-Za-z][A-Za-z0-9+.-]*)://(?<host>[A-Za-z0-9._~%-]+)(?::(?<port>[0-9]+))?(?<path>/[A-Za-z0-9._~/%:@!$&()*+,;=-]*)?(?:\?(?<query>[A-Za-z0-9._~/%:@!$&()*+,;=/?-]*))?(?:#(?<frag>[A-Za-z0-9._~/%:@!$&()*+,;=/?-]*))?',
            const <(String, int)>[
              ('https://example.com:8080/a/b%20c?k=1&v=2#sec', 0),
              ('http://localhost/index.html', 0),
              ('://missing', 0),
              ('😀https://a.b/c', 1),
              ('😀https://a.b/c', 2),
              ('\uD800https://a.b\uDC00', 1),
            ],
          );

          _verifySingleRuleOracleCorpus(
            'semver',
            r'(?<major>0|[1-9]\d*)\.(?<minor>0|[1-9]\d*)\.(?<patch>0|[1-9]\d*)(?:-(?<prerelease>(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)(?:\.(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*))?(?:\+(?<build>[0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*))?',
            const <(String, int)>[
              ('1.2.3', 0),
              ('0.0.4-alpha.1+build.2026', 0),
              ('01.2.3', 0),
              ('01.2.3', 1),
              ('1.2.3-01', 0),
              ('😀2.0.0-rc.1', 1),
              ('😀2.0.0-rc.1', 2),
              ('\uDC001.0.0\uD800', 1),
            ],
          );
        },
      );

      test(
        'T1-19.3: Markdown 6-construct differential parity (unicode: true & false)',
        () {
          _verifySingleRuleOracleCorpus(
            'md_atx_heading',
            r'^[ \t]{0,3}(?<hashes>#{1,6})(?:[ \t]+(?<title>[^\r\n]+?))?[ \t]*#*$',
            const <(String, int)>[
              ('## Hello World ##', 0),
              ('intro\n  ### Heading 😀 𝄞  \nnext', 6),
              ('####### too many', 0),
              ('    # indented', 0),
              ('#', 0),
              ('a\r\n# Title \uD800\r\n', 3),
            ],
            multiLine: true,
          );

          _verifySingleRuleOracleCorpus(
            'md_emphasis',
            r'\*\*(?<bold>[^*\r\n]+?)\*\*|\*(?<italic>[^*\r\n]+?)\*',
            const <(String, int)>[
              ('**bold text**', 0),
              ('*italic 😀 text*', 0),
              ('**👨‍👩‍👧‍👦**', 0),
              ('*\uD800a\uDC00*', 0),
              ('**unclosed', 0),
              ('*line1\nline2*', 0),
            ],
          );

          _verifySingleRuleOracleCorpus(
            'md_fenced_code',
            r'^[ \t]{0,3}(?<fence>`{3,}|~{3,})[ \t]*(?<info>[^`\r\n]*)$',
            const <(String, int)>[
              ('```dart\nvoid main() {}\n```', 0),
              ('```dart\nvoid main() {}\n```', 23),
              ('  ~~~~  python 3  ', 0),
              ('``not-a-fence', 0),
              ('```bad`info', 0),
              ('pre\n```😀\n', 4),
            ],
            multiLine: true,
          );

          _verifySingleRuleOracleCorpus(
            'md_link',
            r'\[(?<label>[^\]\r\n]+)\]\((?<dest>[^\s()]+)(?:[ \t]+"(?<title>[^"\r\n]*)")?\)',
            const <(String, int)>[
              ('[Dart](https://dart.dev "SDK")', 0),
              ('[😀 𝄞](https://example.com)', 0),
              ('[a\uD800](http://x)', 0),
              ('[empty]()', 0),
            ],
          );

          _verifySingleRuleOracleCorpus(
            'md_blockquote',
            r'^[ \t]{0,3}>[ \t]?(?<quote>[^\r\n]*)',
            const <(String, int)>[
              ('> quoted line', 0),
              ('line1\n  > 👨‍👩‍👧‍👦 quote\nline3', 6),
              ('>', 0),
              ('a\u2028> unicode sep\uD800', 2),
            ],
            multiLine: true,
          );

          _verifySingleRuleOracleCorpus(
            'md_emphasis_la',
            r'(?<marker>\*\*|\*)(?=\S)',
            const <(String, int)>[
              ('**bold', 0),
              ('* 😀', 0),
              ('*😀', 0),
              ('*\uD800', 0),
              ('** ', 0),
            ],
          );
        },
      );

      test(
        'T1-19.4: HTML 4-construct differential parity (unicode: true & false)',
        () {
          _verifySingleRuleOracleCorpus(
            'html_open_tag',
            r'''<(?<tag>[A-Za-z][A-Za-z0-9:-]*)(?<attrs>(?:\s+[A-Za-z_:][A-Za-z0-9_.:-]*(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s"'=<>`]+))?)*)\s*(?<self>/)?>''',
            const <(String, int)>[
              ('<div class="a b" data-x=1/>', 0),
              ('''<img src='😀.png' alt="𝄞" >''', 0),
              ('<br>', 0),
              ('<a title="\uD800">', 0),
              ('<123bad>', 0),
            ],
          );

          _verifySingleRuleOracleCorpus(
            'html_close_tag',
            r'</(?<tag>[A-Za-z][A-Za-z0-9:-]*)\s*>',
            const <(String, int)>[
              ('</div>', 0),
              ('</svg:path  >', 0),
              ('</> ', 0),
              ('😀</p>', 1),
              ('😀</p>', 2),
            ],
          );

          _verifySingleRuleOracleCorpus(
            'html_comment',
            r'<!--(?<comment>.*?)-->',
            const <(String, int)>[
              ('<!-- hello\nworld --> tail', 0),
              ('<!-- 😀 👨‍👩‍👧‍👦 \uD800 \uDC00 -->', 0),
              ('<!---->', 0),
              ('<!-- unclosed', 0),
            ],
            dotAll: true,
          );

          _verifySingleRuleOracleCorpus(
            'html_entity',
            r'&(?:#[xX](?<hex>[0-9a-fA-F]+)|#(?<dec>[0-9]+)|(?<named>[A-Za-z][A-Za-z0-9]+));',
            const <(String, int)>[
              ('&amp;', 0),
              ('&#128512;', 0),
              ('&#x1F600;', 0),
              ('&#X00A0;', 0),
              ('&unknown', 0),
              ('😀&lt;\uD800', 2),
            ],
          );
        },
      );

      test(
        'T1-19.5: Dart tokenizer 6-construct differential parity (unicode: true & false + Unicode ID_Start/ID_Continue)',
        () {
          _verifySingleRuleOracleCorpus(
            'dart_ident',
            r'\b(?<ident>[A-Za-z_$][A-Za-z0-9_$]*)\b',
            const <(String, int)>[
              (r'_fooBar$123 + 1', 0),
              (r'_fooBar$123 + 1', 1),
              ('hello😀world', 0),
              ('hello😀world', 7),
              ('\uD800abc\uDC00', 1),
              ('123abc', 0),
              ('123abc', 3),
            ],
          );

          _verifySingleRuleOracleCorpus(
            'dart_line_comment',
            r'//(?<doc>/)?(?<body_text>[^\r\n]*)',
            const <(String, int)>[
              ('// comment 😀 𝄞\nnext', 0),
              ('/// doc comment \uD800\r\n', 0),
              ('//', 0),
              ('/ not', 0),
            ],
          );

          _verifySingleRuleOracleCorpus(
            'dart_block_dotall',
            r'/\*(?<block>.*?)\*/',
            const <(String, int)>[
              ('/* line1\n * line2 😀 */ rest', 0),
              ('/** doc \uD800\uDC00 */', 0),
              ('/**/', 0),
              ('/* unclosed', 0),
            ],
            dotAll: true,
          );

          _verifySingleRuleOracleCorpus(
            'dart_block_regular',
            r'/\*(?<block>(?:[^*]|\*+[^*/])*)\*+/',
            const <(String, int)>[
              ('/* a * b ** c\n d 😀 */ tail', 0),
              ('/***/', 0),
              ('/*\uD800a\uDC00*/', 0),
              ('/* unclosed *', 0),
            ],
          );

          _verifySingleRuleOracleCorpus(
            'dart_strings',
            r'r"(?<raw>[^"\r\n]*)"|"(?<esc>(?:[^"\\\r\n]|\\.)*)"',
            const <(String, int)>[
              (r'r"raw \n string 😀"', 0),
              (r'"escaped \"quote\" \\ \n 😀"', 0),
              ('"lone \uD800 and \uDC00"', 0),
              ('r""', 0),
              ('""', 0),
              ('"unterminated\n"', 0),
            ],
          );

          _verifySingleRuleOracleCorpus(
            'dart_unicode_ident',
            r'(?<id>\p{ID_Start}\p{ID_Continue}*)',
            const <(String, int)>[
              ('foo_1', 0),
              ('Ωmega', 0),
              ('日本語123', 0),
              ('\u{10400}\u{10428}', 0),
              ('123', 0),
              ('😀', 0),
            ],
            unicodeModes: const <bool>[true],
          );
        },
      );

      test(
        'T1-19.6: empty-matching single-rule (allowEmptyMatch: true) & sticky mid-surrogate step-back differential parity',
        () {
          const emptyInputs = <String>['', 'a', 'aa', 'foo', 'bar', 'a😀'];
          final emptyProbes = <(String, int)>[
            for (final s in emptyInputs)
              for (var pos = 0; pos <= s.length; pos++) (s, pos),
          ];

          for (final (name, pat) in const <(String, String)>[
            ('nullStar', r'(?:(?<a>a)?)*'),
            ('optWord', r'(?<opt>foo)?'),
            ('nonWordB', r'\B'),
            ('emptyAnchor', r'^$'),
          ]) {
            _verifySingleRuleOracleCorpus(name, pat, emptyProbes);
          }

          _verifySingleRuleOracleCorpus(
            'anyDotAll',
            r'(?<c>.)',
            const <(String, int)>[
              ('😀', 0),
              ('😀', 1),
              ('😀', 2),
              ('a😀b', 1),
              ('a😀b', 2),
              ('a😀b', 3),
            ],
            dotAll: true,
          );
        },
      );
    },
  );
}
