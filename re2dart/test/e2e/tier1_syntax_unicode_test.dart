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

/// Opaque-box E2E Tier 1 test suite for Features #6-#13:
/// AST & `ScannerIr`, Unicode 17.0 tables, regular-subset `RegExp` syntax,
/// non-regular construct rejection, ECMA-262 case-folding & UTF-16 surrogates,
/// equivalence-class alphabet partitioning, nullable `RepeatMatcher` semantics,
/// and match policies / context-sensitive matching.
library;

import 'dart:convert';

import 'package:re2dart/compiler.dart';
import 'package:re2dart/re2dart.dart' as re2;
import 'package:source_span/source_span.dart';
import 'package:test/test.dart';

import 'e2e_helpers.dart';

Map<String, Object?> _decodeIr(String jsonStr) =>
    jsonDecode(jsonStr) as Map<String, Object?>;

int _alphabetClassCount(Map<String, Object?> irJson) =>
    (irJson['alphabet']! as Map<String, Object?>)['classCount']! as int;

int _classifyFromAlphabet(Map<String, Object?> irJson, int codeUnit) {
  final alphabet = irJson['alphabet']! as Map<String, Object?>;
  final ranges = alphabet['ranges']! as List<Object?>;
  for (final item in ranges) {
    final range = item! as Map<String, Object?>;
    final start = range['start']! as int;
    final end = range['end']! as int;
    if (codeUnit >= start && codeUnit < end) {
      return range['classId']! as int;
    }
  }
  throw StateError('Code unit 0x${codeUnit.toRadixString(16)} is uncovered');
}

String _compileSingleRegexpJson(
  String pattern, {
  bool unicode = true,
  bool caseSensitive = true,
  bool multiLine = false,
  bool dotAll = false,
  re2.MatchPolicy matchPolicy = re2.MatchPolicy.leftmostFirst,
  bool allowEmptyMatch = false,
}) {
  final compiled = compileScanner(
    [
      RuleSpec(
        'r',
        RulePattern.regexp(
          pattern,
          caseSensitive: caseSensitive,
          multiLine: multiLine,
          dotAll: dotAll,
        ),
      ),
    ],
    unicode: unicode,
    matchPolicy: matchPolicy,
    allowEmptyMatch: allowEmptyMatch,
  );
  final jsonStr = compiled.toJson(pretty: false);
  expectValidScannerIrJson(
    jsonStr,
    expectedRuleCount: 1,
    expectedUnicode: unicode,
    expectedMatchPolicy: matchPolicy.name,
  );
  return jsonStr;
}

E2eIrMatch? _matchWithOracle(
  String jsonStr,
  String pattern,
  String input, {
  int start = 0,
  bool unicode = true,
  bool caseSensitive = true,
  bool multiLine = false,
  bool dotAll = false,
}) {
  // Never pass unicodeIgnoreCaseWordBoundary manually so tests verify
  // self-contained JSON IR serialization.
  final actual = interpretJsonIrString(jsonStr, input, start);
  expectMatchesRegExpOracle(
    pattern,
    input,
    start,
    actual,
    unicode: unicode,
    caseSensitive: caseSensitive,
    multiLine: multiLine,
    dotAll: dotAll,
  );
  return actual;
}

/// Asserts that [action] throws a [SourceSpanFormatException] whose span start
/// offset falls in `[minOffset, maxOffset]` without calling `e.toString()` or
/// `e.span!.highlight()`.
void _expectSpanErrorInRange(
  void Function() action, {
  required int minOffset,
  required int maxOffset,
}) {
  try {
    action();
    fail(
      'Expected SourceSpanFormatException with offset in '
      '[$minOffset, $maxOffset], but no exception was thrown.',
    );
  } on SourceSpanFormatException catch (e) {
    expect(e.message, isNotEmpty);
    final span = e.span;
    expect(span, isNotNull, reason: 'Expected non-null error span');
    expect(
      span!.start.offset,
      inInclusiveRange(minOffset, maxOffset),
      reason:
          'Unexpected error span start offset ${span.start.offset} '
          '(expected in [$minOffset, $maxOffset]) for message: ${e.message}',
    );
  }
}

/// Asserts that [action] throws a [SourceSpanFormatException] whose span start
/// offset is in [allowedOffsets] without calling `e.toString()` or
/// `e.span!.highlight()`.
void _expectSpanErrorInOffsets(
  void Function() action,
  Set<int> allowedOffsets,
) {
  try {
    action();
    fail(
      'Expected SourceSpanFormatException with offset in $allowedOffsets, '
      'but no exception was thrown.',
    );
  } on SourceSpanFormatException catch (e) {
    expect(e.message, isNotEmpty);
    final span = e.span;
    expect(span, isNotNull, reason: 'Expected non-null error span');
    expect(
      allowedOffsets.contains(span!.start.offset),
      isTrue,
      reason:
          'Unexpected error span start offset ${span.start.offset} '
          '(expected one of $allowedOffsets) for message: ${e.message}',
    );
  }
}

void main() {
  // =========================================================================
  // Feature #6: AST & ScannerIr Public Data Models + Independent JSON IR
  // =========================================================================
  group(
    'Feature #6: AST & ScannerIr Public Data Models + Independent JSON IR Execution',
    () {
      test(
        'T1-F6-1: parseRegex produces valid AST with spans and JSON across core regular-subset constructs',
        () {
          const patterns = <String>[
            'abc',
            '[a-z0-9_]',
            '[^x]',
            r'\d\w\s',
            'a*b+?c{2,4}',
            r'(a)(?<id>\w+)',
            'foo|bar|baz',
            r'^\bfoo\B$',
            'foo(?=bar)',
          ];

          for (final pattern in patterns) {
            final ast = parseRegex(pattern);
            expect(ast.spanStart, equals(0), reason: 'pattern: $pattern');
            expect(
              ast.spanEnd,
              equals(pattern.length),
              reason: 'pattern: $pattern',
            );
            final astJson = ast.toJson();
            expect(astJson, isNotEmpty, reason: 'pattern: $pattern');
            expect(
              jsonDecode(jsonEncode(astJson)),
              equals(astJson),
              reason:
                  'AST toJson must be strictly JSON-serializable for $pattern',
            );
          }

          // Semantically distinct patterns must produce distinct AST JSON trees.
          expect(
            parseRegex('a+').toJson(),
            isNot(equals(parseRegex('a+?').toJson())),
          );
          expect(
            parseRegex('[a]').toJson(),
            isNot(equals(parseRegex('[^a]').toJson())),
          );
          expect(
            parseRegex('a|b').toJson(),
            isNot(equals(parseRegex('ab').toJson())),
          );
        },
      );

      test(
        'T1-F6-2: parseStringLiteral and RulePattern.string match unescaped literals and astral characters',
        () {
          const literal = r'a+b*?(c)[0-9]^$.\|';

          final litAst = parseStringLiteral(literal);
          expect(litAst.spanStart, equals(0));
          expect(litAst.spanEnd, equals(literal.length));
          final litAstJson = litAst.toJson();
          expect(litAstJson, isNotEmpty);
          expect(jsonDecode(jsonEncode(litAstJson)), equals(litAstJson));

          final emojiAst = parseStringLiteral('😀', unicode: true);
          expect(emojiAst.spanStart, equals(0));
          expect(emojiAst.spanEnd, equals(2));

          final legacyAst = parseStringLiteral('hello', unicode: false);
          expect(legacyAst.spanStart, equals(0));
          expect(legacyAst.spanEnd, equals(5));

          final compiled = compileScanner([
            const RuleSpec('lit', RulePattern.string(literal)),
          ]);
          final jsonStr = compiled.toJson();
          expectValidScannerIrJson(
            jsonStr,
            expectedRuleCount: 1,
            expectedUnicode: true,
            expectedMatchPolicy: 'longestMatch',
          );

          final hit = interpretJsonIrString(jsonStr, literal, 0);
          expect(hit, equals(const E2eIrMatch(ruleId: 0, start: 0, end: 18)));
          expect(hit!.text(literal), equals(literal));
          expect(interpretJsonIrString(jsonStr, 'aaab(c)0', 0), isNull);
        },
      );

      test(
        'T1-F6-3: CompiledScanner.toIr() and toJson() satisfy re2dart-ir v1 schema invariants',
        () {
          final compiled = compileScanner(
            const [
              RuleSpec('number', RulePattern.regexp(r'(?<digits>\d+)')),
              RuleSpec('ws', RulePattern.regexp(r'[ \t\r\n]+')),
            ],
            unicode: true,
            matchPolicy: re2.MatchPolicy.longestMatch,
          );

          final jsonStr = compiled.toJson();
          expectValidScannerIrJson(
            jsonStr,
            expectedRuleCount: 2,
            expectedUnicode: true,
            expectedMatchPolicy: 'longestMatch',
          );

          final decoded = _decodeIr(jsonStr);
          expect(decoded, equals(compiled.toIr().toJson()));

          final rules = decoded['rules']! as List<Object?>;
          final rule0 = rules[0]! as Map<String, Object?>;
          final rule1 = rules[1]! as Map<String, Object?>;
          expect(rule0['name'], equals('number'));
          expect(rule1['name'], equals('ws'));

          final captures0 = rule0['captures']! as List<Object?>;
          expect(captures0, hasLength(1));
          final cap0 = captures0[0]! as Map<String, Object?>;
          expect(cap0['group'], equals(1));
          expect(cap0['name'], equals('digits'));
        },
      );

      test(
        'T1-F6-4: ScannerIr.fromJson performs lossless roundtrip across captures, anchors, and lookahead',
        () {
          final compiled = compileScanner(
            const [
              RuleSpec('kw', RulePattern.regexp(r'if(?=\s)')),
              RuleSpec(
                'hdr',
                RulePattern.regexp(r'^#(?<title>[^\n]+)', multiLine: true),
              ),
              RuleSpec('id', RulePattern.regexp(r'\b(?<name>[a-z_]\w*)\b')),
            ],
            unicode: true,
            matchPolicy: re2.MatchPolicy.longestMatch,
          );

          final origIr = compiled.toIr();
          final origJsonStr = compiled.toJson();
          final decoded = _decodeIr(origJsonStr);
          final roundtripped = ScannerIr.fromJson(decoded);
          final roundtrippedMap = roundtripped.toJson();

          expect(roundtrippedMap, equals(origIr.toJson()));
          expect(
            jsonEncode(roundtrippedMap),
            equals(jsonEncode(origIr.toJson())),
          );

          final roundtrippedJsonStr = jsonEncode(roundtrippedMap);
          expectValidScannerIrJson(
            roundtrippedJsonStr,
            expectedRuleCount: 3,
            expectedUnicode: true,
            expectedMatchPolicy: 'longestMatch',
          );

          expect(
            interpretJsonIrString(roundtrippedJsonStr, 'if x', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(
            interpretJsonIrString(roundtrippedJsonStr, '# Title\n', 0),
            equals(
              const E2eIrMatch(
                ruleId: 1,
                start: 0,
                end: 7,
                captures: [(1, 7)],
                namedCaptures: {'title': (1, 7)},
              ),
            ),
          );
          expect(
            interpretJsonIrString(roundtrippedJsonStr, 'foo', 0),
            equals(
              const E2eIrMatch(
                ruleId: 2,
                start: 0,
                end: 3,
                captures: [(0, 3)],
                namedCaptures: {'name': (0, 3)},
              ),
            ),
          );
        },
      );

      test(
        'T1-F6-5: independent interpretJsonIrString executes single-rule numbered and named captures',
        () {
          const pattern = r'(?<scheme>[a-z]+)://(?<host>[a-z0-9.]+)(?::(\d+))?';
          final jsonStr = _compileSingleRegexpJson(pattern);

          const urlWithPort = 'https://dart.dev:443/docs';
          final m1 = _matchWithOracle(jsonStr, pattern, urlWithPort);
          expect(
            m1,
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 20,
                captures: [(0, 5), (8, 16), (17, 20)],
                namedCaptures: {'scheme': (0, 5), 'host': (8, 16)},
              ),
            ),
          );
          expect(m1!.text(urlWithPort), equals('https://dart.dev:443'));
          expect(m1.captureText(urlWithPort, 3), equals('443'));
          expect(m1.namedCaptureText(urlWithPort, 'host'), equals('dart.dev'));

          const urlNoPort = 'http://example.com/a';
          final m2 = _matchWithOracle(jsonStr, pattern, urlNoPort);
          expect(
            m2,
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 18,
                captures: [(0, 4), (7, 18), null],
                namedCaptures: {'scheme': (0, 4), 'host': (7, 18)},
              ),
            ),
          );
          expect(m2!.captureText(urlNoPort, 3), isNull);

          expect(_matchWithOracle(jsonStr, pattern, '123://bad'), isNull);
        },
      );

      test(
        'T1-F6-6: independent interpretJsonIrString drives multi-rule longestMatch tokenization loop',
        () {
          final compiled = compileScanner(
            const [
              RuleSpec('kw', RulePattern.string('let')),
              RuleSpec('ident', RulePattern.regexp(r'[a-zA-Z_]\w*')),
              RuleSpec('num', RulePattern.regexp(r'\d+')),
              RuleSpec('ws', RulePattern.regexp(r'\s+')),
            ],
            matchPolicy: re2.MatchPolicy.longestMatch,
          );
          final jsonStr = compiled.toJson();
          expectValidScannerIrJson(
            jsonStr,
            expectedRuleCount: 4,
            expectedMatchPolicy: 'longestMatch',
          );

          const input = 'let x1 42 letter';
          final tokens = <(int, String, int, int)>[];
          var pos = 0;
          while (pos < input.length) {
            final m = interpretJsonIrString(jsonStr, input, pos);
            expect(m, isNotNull, reason: 'Expected token at offset $pos');
            expect(m!.start, equals(pos));
            expect(m.end, greaterThan(pos));
            tokens.add((m.ruleId, m.text(input), m.start, m.end));
            pos = m.end;
          }

          expect(
            tokens,
            equals(const [
              (0, 'let', 0, 3),
              (3, ' ', 3, 4),
              (1, 'x1', 4, 6),
              (3, ' ', 6, 7),
              (2, '42', 7, 9),
              (3, ' ', 9, 10),
              (1, 'letter', 10, 16),
            ]),
          );
          expect(interpretJsonIrString(jsonStr, input, input.length), isNull);
        },
      );
    },
  );

  // =========================================================================
  // Feature #7: Unicode 17.0 Generator & Tables
  // =========================================================================
  group('Feature #7: Unicode 17.0 Generator & Tables', () {
    test(
      'T1-F7-1: tool/generate_unicode_tables.dart --check exits 0',
      () async {
        final result = await E2eWorkspacePaths.runUnicodeGeneratorCheck();
        expect(result.exitCode, equals(0), reason: result.toString());
      },
    );

    test(
      'T1-F7-2: General_Category properties match Dart RegExp across BMP and astral characters',
      () {
        const patterns = <String>[
          r'\p{Lu}',
          r'\p{Ll}',
          r'\p{Nd}',
          r'\p{L}',
          r'\p{General_Category=Uppercase_Letter}',
          r'\p{gc=Decimal_Number}',
          r'\p{LC}',
        ];
        const inputs = <String>[
          'A',
          'a',
          'Ω',
          'ω',
          '5',
          '\u0660',
          '漢',
          '_',
          '!',
          '😀',
          '\u{1D400}',
        ];

        final compiledByPattern = <String, String>{
          for (final p in patterns) p: _compileSingleRegexpJson(p),
        };

        for (final p in patterns) {
          final jsonStr = compiledByPattern[p]!;
          for (final input in inputs) {
            _matchWithOracle(jsonStr, p, input);
          }
        }

        // Explicit positive/negative spot checks.
        expect(
          interpretJsonIrString(compiledByPattern[r'\p{Lu}']!, '\u{1D400}', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\p{Lu}']!, 'a', 0),
          isNull,
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\p{Lu}']!, '漢', 0),
          isNull,
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\p{Nd}']!, '\u0660', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\p{Nd}']!, 'A', 0),
          isNull,
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\p{L}']!, '漢', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\p{L}']!, '5', 0),
          isNull,
        );
      },
    );

    test(
      'T1-F7-3: Script properties (Greek, Grek, Han, Hiragana) match BMP and astral planes',
      () {
        const patterns = <String>[
          r'\p{Script=Greek}',
          r'\p{sc=Grek}',
          r'\p{sc=Han}',
          r'\p{Script=Hiragana}',
        ];
        const inputs = <String>['α', 'Ω', 'A', '漢', '\u{20000}', 'あ', 'ア', '5'];

        final compiledByPattern = <String, String>{
          for (final p in patterns) p: _compileSingleRegexpJson(p),
        };

        for (final p in patterns) {
          final jsonStr = compiledByPattern[p]!;
          for (final input in inputs) {
            _matchWithOracle(jsonStr, p, input);
          }
        }

        expect(
          interpretJsonIrString(
            compiledByPattern[r'\p{Script=Greek}']!,
            'α',
            0,
          ),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\p{sc=Grek}']!, 'A', 0),
          isNull,
        );
        expect(
          interpretJsonIrString(
            compiledByPattern[r'\p{sc=Han}']!,
            '\u{20000}',
            0,
          ),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
        expect(
          interpretJsonIrString(
            compiledByPattern[r'\p{Script=Hiragana}']!,
            'あ',
            0,
          ),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(
            compiledByPattern[r'\p{Script=Hiragana}']!,
            'ア',
            0,
          ),
          isNull,
        );
      },
    );

    test(
      'T1-F7-4: Script_Extensions differentiates shared characters from Script',
      () {
        const pairs = <(String, String, String)>[
          (r'\p{Script=Hiragana}', r'\p{Script_Extensions=Hiragana}', '\u30FC'),
          (r'\p{sc=Greek}', r'\p{scx=Greek}', '\u0342'),
          (r'\p{sc=Han}', r'\p{scx=Han}', '\u3001'),
        ];
        const inputs = <String>['\u30FC', '\u0342', '\u3001', 'あ', 'α', '漢'];

        for (final (scPat, scxPat, sharedChar) in pairs) {
          final scJson = _compileSingleRegexpJson(scPat);
          final scxJson = _compileSingleRegexpJson(scxPat);

          for (final input in inputs) {
            _matchWithOracle(scJson, scPat, input);
            _matchWithOracle(scxJson, scxPat, input);
          }

          expect(
            interpretJsonIrString(scJson, sharedChar, 0),
            isNull,
            reason: '$scPat should reject shared character $sharedChar',
          );
          expect(
            interpretJsonIrString(scxJson, sharedChar, 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
            reason: '$scxPat should match shared character $sharedChar',
          );
        }
      },
    );

    test(
      'T1-F7-5: Binary properties (ASCII, White_Space, WSpace, Hex_Digit, ASCII_Hex_Digit, Emoji)',
      () {
        const patterns = <String>[
          r'\p{ASCII}',
          r'\p{White_Space}',
          r'\p{WSpace}',
          r'\p{Hex_Digit}',
          r'\p{ASCII_Hex_Digit}',
          r'\p{Emoji}',
        ];
        const inputs = <String>[
          '\x00',
          '~',
          '\x7F',
          '\x80',
          ' ',
          '\u0085',
          '\uFEFF',
          'F',
          '\uFF26',
          'g',
          '😀',
          '#',
          'A',
        ];

        final compiledByPattern = <String, String>{
          for (final p in patterns) p: _compileSingleRegexpJson(p),
        };

        for (final p in patterns) {
          final jsonStr = compiledByPattern[p]!;
          for (final input in inputs) {
            _matchWithOracle(jsonStr, p, input);
          }
        }

        expect(
          interpretJsonIrString(compiledByPattern[r'\p{ASCII}']!, '\x7F', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\p{ASCII}']!, '\x80', 0),
          isNull,
        );
        expect(
          interpretJsonIrString(
            compiledByPattern[r'\p{White_Space}']!,
            '\u0085',
            0,
          ),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(
            compiledByPattern[r'\p{White_Space}']!,
            '\uFEFF',
            0,
          ),
          isNull,
        );
        expect(
          interpretJsonIrString(
            compiledByPattern[r'\p{Hex_Digit}']!,
            '\uFF26',
            0,
          ),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(
            compiledByPattern[r'\p{ASCII_Hex_Digit}']!,
            '\uFF26',
            0,
          ),
          isNull,
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\p{Emoji}']!, '😀', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\p{Emoji}']!, 'A', 0),
          isNull,
        );
      },
    );

    test(
      'T1-F7-6: Negated \\P{...} complements (\\P{Nd}, \\P{ASCII}, \\P{L})',
      () {
        const patterns = <String>[r'\P{Nd}', r'\P{ASCII}', r'\P{L}'];
        const inputs = <String>[
          '0',
          '\u0660',
          'A',
          'é',
          '漢',
          '!',
          '😀',
          '\x00',
          '\x7F',
          '\x80',
        ];

        final compiledByPattern = <String, String>{
          for (final p in patterns) p: _compileSingleRegexpJson(p),
        };

        for (final p in patterns) {
          final jsonStr = compiledByPattern[p]!;
          for (final input in inputs) {
            _matchWithOracle(jsonStr, p, input);
          }
        }

        expect(
          interpretJsonIrString(compiledByPattern[r'\P{Nd}']!, '0', 0),
          isNull,
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\P{Nd}']!, '\u0660', 0),
          isNull,
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\P{Nd}']!, '😀', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\P{ASCII}']!, '\x7F', 0),
          isNull,
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\P{ASCII}']!, '\x80', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\P{L}']!, '漢', 0),
          isNull,
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\P{L}']!, '!', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
      },
    );
  });

  // =========================================================================
  // Feature #8: Regular-Subset Dart RegExp Syntax
  // =========================================================================
  group('Feature #8: Regular-Subset Dart RegExp Syntax', () {
    test(
      'T1-F8-1: literals and standard escapes (control, hex, unicode, identity)',
      () {
        const unicodeCases = <(String, List<String>)>[
          (r'\t\n\v\f\r', ['\t\n\v\f\r', 'tnvfr']),
          (r'\0x', ['\x00x', '0x']),
          (r'\x41\x7a', ['Az', 'AZ']),
          (r'\u0041\u03A9', ['AΩ', 'Aω']),
          (r'\u{1F600}', ['😀', '\uD83D']),
          (r'\u{00000041}', ['A', 'B']),
          (r'\cA\cZ\ca\cz', ['\x01\x1A\x01\x1A', 'AZaz']),
          (
            r'\^\$\\\.\*\+\?\(\)\[\]\{\}\|\/',
            [r'^$\.*+?()[]{}|/', 'aaaaaaaaaaaaaaa'],
          ),
          (r'[\-]', ['-', 'a']),
        ];

        for (final (pattern, inputs) in unicodeCases) {
          final jsonStr = _compileSingleRegexpJson(pattern, unicode: true);
          for (final input in inputs) {
            _matchWithOracle(jsonStr, pattern, input, unicode: true);
          }
        }

        // Under unicode: false (Annex B), \a and \- are permissive identity escapes.
        const legacyPattern = r'\a\-';
        final legacyJson = _compileSingleRegexpJson(
          legacyPattern,
          unicode: false,
        );
        for (final input in const ['a-', 'b-', r'\a\-']) {
          _matchWithOracle(legacyJson, legacyPattern, input, unicode: false);
        }
      },
    );

    test(
      'T1-F8-2: RulePattern.string matches all regex metacharacters literally without escaping',
      () {
        const meta = r'.*+?()[]{}|^$\';
        final ast = parseStringLiteral(meta);
        expect(ast.spanStart, equals(0));
        expect(ast.spanEnd, equals(meta.length));

        final compiled = compileScanner([
          const RuleSpec('meta', RulePattern.string(meta)),
        ]);
        final jsonStr = compiled.toJson(pretty: false);
        expectValidScannerIrJson(jsonStr, expectedRuleCount: 1);

        expect(
          interpretJsonIrString(jsonStr, meta, 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 14)),
        );
        expect(
          interpretJsonIrString(jsonStr, '${meta}extra', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 14)),
        );
        expect(interpretJsonIrString(jsonStr, 'aaaaaaaaaaaaaa', 0), isNull);
        expect(interpretJsonIrString(jsonStr, r'.*+?()[]{}|^$', 0), isNull);
      },
    );

    test(
      'T1-F8-3: bracket classes and character class shorthands (\\d, \\D, \\s, \\S, \\w, \\W, .)',
      () {
        const patterns = <String>[
          '[a-z0-9_]+',
          '[^abc]+',
          '[-a]+',
          '[a-]+',
          r'[\b]',
          r'\d+',
          r'\D+',
          r'\s+',
          r'\S+',
          r'\w+',
          r'\W+',
          '.+',
        ];
        const inputs = <String>[
          'abc_09!',
          'xyzab',
          '-a-',
          '\x08',
          'b',
          '123abc',
          ' \t\nx',
          'hello world',
          'a\nb',
        ];

        final compiledByPattern = <String, String>{
          for (final p in patterns) p: _compileSingleRegexpJson(p),
        };

        for (final p in patterns) {
          final jsonStr = compiledByPattern[p]!;
          for (final input in inputs) {
            _matchWithOracle(jsonStr, p, input);
          }
        }

        // [\b] inside [...] is backspace U+0008, never word boundary or 'b'.
        expect(
          interpretJsonIrString(compiledByPattern[r'[\b]']!, '\x08', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'[\b]']!, 'b', 0),
          isNull,
        );
      },
    );

    test(
      'T1-F8-4: greedy and reluctant quantifiers match RegExpOracle across bounds',
      () {
        const nullablePatterns = <String>[
          'a*',
          'a?',
          'a*?',
          'a??',
          'a{0}',
        ];
        const nonNullablePatterns = <String>[
          'a+',
          'a{3}',
          'a{2,}',
          'a{2,4}',
          'a+?',
          'a{3}?',
          'a{2,}?',
          'a{2,4}?',
          'a+?b',
          'a{2,4}?b',
        ];
        const inputs = <String>['', 'a', 'aa', 'aaa', 'aaaa', 'aaaab'];

        final compiledByPattern = <String, String>{
          for (final p in nullablePatterns)
            p: _compileSingleRegexpJson(p, allowEmptyMatch: true),
          for (final p in nonNullablePatterns) p: _compileSingleRegexpJson(p),
        };

        for (final entry in compiledByPattern.entries) {
          for (final input in inputs) {
            _matchWithOracle(entry.value, entry.key, input);
          }
        }

        expect(
          interpretJsonIrString(compiledByPattern['a{2,4}']!, 'aaaa', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 4)),
        );
        expect(
          interpretJsonIrString(compiledByPattern['a{2,4}?']!, 'aaaa', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
        expect(
          interpretJsonIrString(compiledByPattern['a*?']!, 'aaa', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
        );
        expect(
          interpretJsonIrString(compiledByPattern['a+?']!, 'aaa', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(compiledByPattern['a+?b']!, 'aaab', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 4)),
        );
      },
    );

    test(
      'T1-F8-5: groups, alternation, assertions, and trailing positive lookahead',
      () {
        const cases = <(String, List<(String, int)>)>[
          (r'(?:ab)(c)(?<tail>d+)', [('abcddd', 0), ('abc', 0)]),
          ('cat|car|c', [('car', 0), ('cat', 0), ('cup', 0), ('dog', 0)]),
          (r'^abc$', [('abc', 0), ('abcd', 0), ('xabc', 1)]),
          (r'\bfoo\b', [('foo ', 0), ('foobar', 0), ('xfoo', 1)]),
          (r'\Bfoo\B', [('afoob', 1), ('foo', 0), ('afoo ', 1)]),
          ('foo(?=bar)', [('foobar', 0), ('foobaz', 0), ('foo', 0)]),
          ('(foo)(?=(bar))', [('foobar', 0), ('foobaz', 0)]),
        ];

        for (final (pattern, probes) in cases) {
          final jsonStr = _compileSingleRegexpJson(pattern);
          for (final (input, start) in probes) {
            _matchWithOracle(jsonStr, pattern, input, start: start);
          }
        }

        // Explicitly verify capture inside trailing lookahead extends beyond match.end.
        final laJson = _compileSingleRegexpJson('(foo)(?=(bar))');
        final m = interpretJsonIrString(laJson, 'foobar', 0);
        expect(
          m,
          equals(
            const E2eIrMatch(
              ruleId: 0,
              start: 0,
              end: 3,
              captures: [(0, 3), (3, 6)],
            ),
          ),
        );
      },
    );

    test(
      'T1-F8-6: rule flags (caseSensitive, multiLine, dotAll) toggle behavior cleanly under unicode: true and false',
      () {
        for (final unicode in const [true, false]) {
          // caseSensitive
          final ciJson = _compileSingleRegexpJson(
            'hello',
            unicode: unicode,
            caseSensitive: false,
          );
          final csJson = _compileSingleRegexpJson(
            'hello',
            unicode: unicode,
            caseSensitive: true,
          );
          expect(
            _matchWithOracle(
              ciJson,
              'hello',
              'HeLLo',
              unicode: unicode,
              caseSensitive: false,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 5)),
          );
          expect(
            _matchWithOracle(
              csJson,
              'hello',
              'HeLLo',
              unicode: unicode,
              caseSensitive: true,
            ),
            isNull,
          );

          // multiLine
          final mlStart = _compileSingleRegexpJson(
            '^line',
            unicode: unicode,
            multiLine: true,
          );
          final slStart = _compileSingleRegexpJson(
            '^line',
            unicode: unicode,
            multiLine: false,
          );
          expect(
            _matchWithOracle(
              mlStart,
              '^line',
              'first\nline',
              start: 6,
              unicode: unicode,
              multiLine: true,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 6, end: 10)),
          );
          expect(
            _matchWithOracle(
              slStart,
              '^line',
              'first\nline',
              start: 6,
              unicode: unicode,
              multiLine: false,
            ),
            isNull,
          );

          final mlEnd = _compileSingleRegexpJson(
            r'end$',
            unicode: unicode,
            multiLine: true,
          );
          final slEnd = _compileSingleRegexpJson(
            r'end$',
            unicode: unicode,
            multiLine: false,
          );
          expect(
            _matchWithOracle(
              mlEnd,
              r'end$',
              'end\nnext',
              unicode: unicode,
              multiLine: true,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
          );
          expect(
            _matchWithOracle(
              slEnd,
              r'end$',
              'end\nnext',
              unicode: unicode,
              multiLine: false,
            ),
            isNull,
          );

          // dotAll
          final daJson = _compileSingleRegexpJson(
            'a.b',
            unicode: unicode,
            dotAll: true,
          );
          final ndaJson = _compileSingleRegexpJson(
            'a.b',
            unicode: unicode,
            dotAll: false,
          );
          expect(
            _matchWithOracle(
              daJson,
              'a.b',
              'a\nb',
              unicode: unicode,
              dotAll: true,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
          );
          expect(
            _matchWithOracle(
              ndaJson,
              'a.b',
              'a\nb',
              unicode: unicode,
              dotAll: false,
            ),
            isNull,
          );
        }
      },
    );
  });

  // =========================================================================
  // Feature #9: Non-Regular Construct & Invalid Syntax Rejection
  // =========================================================================
  group('Feature #9: Non-Regular Construct & Invalid Syntax Rejection', () {
    test(
      'T1-F9-1: numeric backreferences rejected with SourceSpanFormatException at exact offset',
      () {
        expectSourceSpanFormatException(
          () => parseRegex(r'(a)\1'),
          expectedOffset: 3,
        );
        expectSourceSpanFormatException(
          () => parseRegex(r'(a)(b)\2'),
          expectedOffset: 6,
        );
        expectSourceSpanFormatException(
          () => compileScanner(const [
            RuleSpec('r', RulePattern.regexp(r'(a)\1')),
          ]),
          expectedOffset: 3,
        );
      },
    );

    test(
      'T1-F9-2: named backreferences rejected with SourceSpanFormatException at exact offset',
      () {
        expectSourceSpanFormatException(
          () => parseRegex(r'(?<x>a)\k<x>'),
          expectedOffset: 7,
        );
        expectSourceSpanFormatException(
          () => parseRegex(r'ab(?<id>\w+)\k<id>'),
          expectedOffset: 12,
        );
      },
    );

    test(
      'T1-F9-3: positive and negative lookbehind rejected with SourceSpanFormatException',
      () {
        _expectSpanErrorInRange(
          () => parseRegex('(?<=a)b'),
          minOffset: 0,
          maxOffset: 3,
        );
        _expectSpanErrorInRange(
          () => parseRegex('x(?<=a)b'),
          minOffset: 1,
          maxOffset: 4,
        );
        _expectSpanErrorInRange(
          () => parseRegex('(?<!a)b'),
          minOffset: 0,
          maxOffset: 3,
        );
        _expectSpanErrorInRange(
          () => parseRegex('x(?<!a)b'),
          minOffset: 1,
          maxOffset: 4,
        );
      },
    );

    test(
      'T1-F9-4: negative lookahead rejected with SourceSpanFormatException',
      () {
        _expectSpanErrorInRange(
          () => parseRegex('a(?!b)'),
          minOffset: 1,
          maxOffset: 3,
        );
        _expectSpanErrorInRange(
          () => parseRegex('abc(?!def)'),
          minOffset: 3,
          maxOffset: 5,
        );
        _expectSpanErrorInRange(
          () => parseRegex('(?!a)b'),
          minOffset: 0,
          maxOffset: 2,
        );
      },
    );

    test(
      'T1-F9-5: mid-pattern positive lookahead rejected with SourceSpanFormatException',
      () {
        _expectSpanErrorInOffsets(() => parseRegex('a(?=b)c'), const {1, 6});
        _expectSpanErrorInOffsets(() => parseRegex('xy(?=z)w'), const {2, 7});
        _expectSpanErrorInOffsets(
          () => compileScanner(const [
            RuleSpec('r', RulePattern.regexp('a(?=b)c')),
          ]),
          const {1, 6},
        );
      },
    );

    test(
      'T1-F9-6: nested and quantified non-trailing positive lookahead rejected with SourceSpanFormatException',
      () {
        _expectSpanErrorInOffsets(
          () => parseRegex('(a(?=b))c'),
          const {0, 2, 8},
        );
        _expectSpanErrorInOffsets(() => parseRegex('a(?=b)+'), const {1, 6});
        _expectSpanErrorInOffsets(
          () => parseRegex('(?:a(?=b))+'),
          const {0, 4, 10},
        );
        _expectSpanErrorInOffsets(
          () => parseRegex('a(?=b)*', unicode: false),
          const {1, 6},
        );
      },
    );
  });

  // =========================================================================
  // Feature #10: Exact ECMA-262 Case-Folding Algebra & UTF-16 Surrogates
  // =========================================================================
  group('Feature #10: Exact ECMA-262 Case-Folding Algebra & UTF-16 Surrogates', () {
    test(
      'T1-F10-1: /iu literal and RulePattern.string case-folding of U+017F (ſ) and U+212A (K)',
      () {
        const patterns = <String>['s', '\u017F', 'k', '\u212A'];
        const probes = <String>['s', 'S', '\u017F', 'k', 'K', '\u212A', 'a'];

        for (final pattern in patterns) {
          final reJson = _compileSingleRegexpJson(
            pattern,
            unicode: true,
            caseSensitive: false,
          );
          final strCompiled = compileScanner(
            [
              RuleSpec(
                'lit',
                RulePattern.string(pattern, caseSensitive: false),
              ),
            ],
            unicode: true,
            matchPolicy: re2.MatchPolicy.leftmostFirst,
          );
          final strJson = strCompiled.toJson(pretty: false);
          expectValidScannerIrJson(
            strJson,
            expectedRuleCount: 1,
            expectedUnicode: true,
          );

          for (final probe in probes) {
            final reMatch = _matchWithOracle(
              reJson,
              pattern,
              probe,
              unicode: true,
              caseSensitive: false,
            );
            final strMatch = interpretJsonIrString(strJson, probe, 0);
            expect(
              strMatch,
              equals(reMatch),
              reason: 'pattern=$pattern probe=$probe',
            );
          }
        }
      },
    );

    test(
      'T1-F10-2: /iu \\w, \\b, and \\B include U+017F (ſ) and U+212A (K)',
      () {
        final wJson = _compileSingleRegexpJson(
          r'\w',
          unicode: true,
          caseSensitive: false,
        );
        final bJson = _compileSingleRegexpJson(
          r'\b',
          unicode: true,
          caseSensitive: false,
          allowEmptyMatch: true,
        );
        final nbJson = _compileSingleRegexpJson(
          r'\B',
          unicode: true,
          caseSensitive: false,
          allowEmptyMatch: true,
        );

        for (final c in const ['s', 'S', '\u017F', 'k', 'K', '\u212A']) {
          expect(
            _matchWithOracle(
              wJson,
              r'\w',
              c,
              unicode: true,
              caseSensitive: false,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
        }
        expect(
          _matchWithOracle(
            wJson,
            r'\w',
            '!',
            unicode: true,
            caseSensitive: false,
          ),
          isNull,
        );

        const boundaryInputs = <String>[
          '\u017F',
          '\u212A',
          '\u017Fa',
          '\u017F!',
          '!\u017F',
          'a\u017F',
          '\u212Aa',
          '\u212A!',
          '!\u212A',
          'a\u212A',
        ];
        for (final input in boundaryInputs) {
          for (var start = 0; start <= input.length; start++) {
            _matchWithOracle(
              bJson,
              r'\b',
              input,
              start: start,
              unicode: true,
              caseSensitive: false,
            );
            _matchWithOracle(
              nbJson,
              r'\B',
              input,
              start: start,
              unicode: true,
              caseSensitive: false,
            );
          }
        }
      },
    );

    test(
      'T1-F10-3: legacy /i isolates U+017F/U+212A from ASCII while preserving BMP non-ASCII folds',
      () {
        const pairs = <(String, List<String>)>[
          ('s', ['s', 'S', '\u017F']),
          ('k', ['k', 'K', '\u212A']),
          ('\u017F', ['\u017F', 's', 'S']),
          ('\u212A', ['\u212A', 'k', 'K']),
          (r'\w', ['s', 'S', '\u017F', 'k', 'K', '\u212A']),
          ('é', ['é', 'É', 'e']),
          ('ω', ['ω', 'Ω']),
          ('\u00B5', ['\u00B5', '\u039C', '\u03BC']),
          ('ς', ['ς', 'σ', 'Σ']),
        ];

        for (final (pattern, inputs) in pairs) {
          final jsonStr = _compileSingleRegexpJson(
            pattern,
            unicode: false,
            caseSensitive: false,
          );
          for (final input in inputs) {
            _matchWithOracle(
              jsonStr,
              pattern,
              input,
              unicode: false,
              caseSensitive: false,
            );
          }
        }

        // Explicit isolation checks under legacy /i.
        final legacyS = _compileSingleRegexpJson(
          's',
          unicode: false,
          caseSensitive: false,
        );
        final legacyK = _compileSingleRegexpJson(
          'k',
          unicode: false,
          caseSensitive: false,
        );
        final legacyW = _compileSingleRegexpJson(
          r'\w',
          unicode: false,
          caseSensitive: false,
        );
        expect(interpretJsonIrString(legacyS, '\u017F', 0), isNull);
        expect(interpretJsonIrString(legacyK, '\u212A', 0), isNull);
        expect(interpretJsonIrString(legacyW, '\u017F', 0), isNull);
        expect(interpretJsonIrString(legacyW, '\u212A', 0), isNull);
      },
    );

    test(
      'T1-F10-4: unicode: true treats astral emoji as a single code point',
      () {
        final dotJson = _compileSingleRegexpJson('.', unicode: true);
        final twoDotsJson = _compileSingleRegexpJson('..', unicode: true);
        final notAJson = _compileSingleRegexpJson('[^a]', unicode: true);

        expect(
          _matchWithOracle(dotJson, '.', '😀', unicode: true),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
        expect(
          _matchWithOracle(notAJson, '[^a]', '😀', unicode: true),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
        expect(
          _matchWithOracle(twoDotsJson, '..', '😀', unicode: true),
          isNull,
        );
      },
    );

    test(
      'T1-F10-5: unicode: false treats astral emoji as two UTF-16 code units',
      () {
        final dotJson = _compileSingleRegexpJson('.', unicode: false);
        final twoDotsJson = _compileSingleRegexpJson('..', unicode: false);
        final notAJson = _compileSingleRegexpJson('[^a]', unicode: false);

        expect(
          _matchWithOracle(dotJson, '.', '😀', unicode: false),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          _matchWithOracle(notAJson, '[^a]', '😀', unicode: false),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          _matchWithOracle(twoDotsJson, '..', '😀', unicode: false),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
      },
    );

    test(
      'T1-F10-6: surrogate escape pair fusion (\\uD83D\\uDE00) under unicode: true vs false',
      () {
        final fused = _compileSingleRegexpJson(r'\uD83D\uDE00', unicode: true);
        final fusedPlus = _compileSingleRegexpJson(
          r'\uD83D\uDE00+',
          unicode: true,
        );
        final legacyPlus = _compileSingleRegexpJson(
          r'\uD83D\uDE00+',
          unicode: false,
        );
        final fusedClass = _compileSingleRegexpJson(
          r'[\uD83D\uDE00]',
          unicode: true,
        );
        final fusedRange = _compileSingleRegexpJson(
          r'[\uD83D\uDE00-\uD83D\uDE4F]',
          unicode: true,
        );

        expect(
          _matchWithOracle(fused, r'\uD83D\uDE00', '😀', unicode: true),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
        expect(
          _matchWithOracle(fusedPlus, r'\uD83D\uDE00+', '😀😀', unicode: true),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 4)),
        );
        expect(
          _matchWithOracle(
            legacyPlus,
            r'\uD83D\uDE00+',
            '😀😀',
            unicode: false,
          ),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );

        expect(
          _matchWithOracle(fusedClass, r'[\uD83D\uDE00]', '😀', unicode: true),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
        expect(
          _matchWithOracle(
            fusedClass,
            r'[\uD83D\uDE00]',
            '\uD83D',
            unicode: true,
          ),
          isNull,
        );
        expect(
          _matchWithOracle(
            fusedClass,
            r'[\uD83D\uDE00]',
            '\uDE00',
            unicode: true,
          ),
          isNull,
        );

        for (final probe in const ['😀', '🙏', '🚀', '\uD83D']) {
          _matchWithOracle(
            fusedRange,
            r'[\uD83D\uDE00-\uD83D\uDE4F]',
            probe,
            unicode: true,
          );
        }
      },
    );
  });

  // =========================================================================
  // Feature #11: Equivalence-Class Alphabet Partitioning
  // =========================================================================
  group('Feature #11: Equivalence-Class Alphabet Partitioning', () {
    test(
      'T1-F11-1: simple ASCII literal rule produces minimal 5-class alphabet partition',
      () {
        final compiled = compileScanner(
          const [RuleSpec('lit', RulePattern.string('abc'))],
          unicode: false,
        );
        final jsonStr = compiled.toJson();
        expectValidScannerIrJson(
          jsonStr,
          expectedRuleCount: 1,
          expectedUnicode: false,
        );
        final ir = _decodeIr(jsonStr);

        final alphabet = ir['alphabet']! as Map<String, Object?>;
        expect(alphabet['eofClass'], equals(0));
        expect(_alphabetClassCount(ir), equals(5));

        final clsA = _classifyFromAlphabet(ir, 0x61);
        final clsB = _classifyFromAlphabet(ir, 0x62);
        final clsC = _classifyFromAlphabet(ir, 0x63);
        final clsOther = _classifyFromAlphabet(ir, 0x78);

        expect({clsA, clsB, clsC, clsOther}, hasLength(4));
        for (final cu in const [0x0000, 0x0060, 0x0064, 0xD800, 0xFFFF]) {
          expect(_classifyFromAlphabet(ir, cu), equals(clsOther));
        }
      },
    );

    test(
      'T1-F11-2: disjoint character classes ([0-9]+ vs [a-z]+) produce exact 4-class partition',
      () {
        final compiled = compileScanner(
          const [
            RuleSpec('digits', RulePattern.regexp('[0-9]+')),
            RuleSpec('lower', RulePattern.regexp('[a-z]+')),
          ],
          unicode: false,
        );
        final jsonStr = compiled.toJson();
        expectValidScannerIrJson(
          jsonStr,
          expectedRuleCount: 2,
          expectedUnicode: false,
        );
        final ir = _decodeIr(jsonStr);

        expect(_alphabetClassCount(ir), equals(4));

        final digitsClass = _classifyFromAlphabet(ir, 0x30);
        final lowerClass = _classifyFromAlphabet(ir, 0x61);
        final otherClass = _classifyFromAlphabet(ir, 0x2F);
        expect({digitsClass, lowerClass, otherClass}, hasLength(3));

        for (var cu = 0x30; cu <= 0x39; cu++) {
          expect(_classifyFromAlphabet(ir, cu), equals(digitsClass));
        }
        for (var cu = 0x61; cu <= 0x7A; cu++) {
          expect(_classifyFromAlphabet(ir, cu), equals(lowerClass));
        }
        for (final cu in const [
          0x0000,
          0x002F,
          0x003A,
          0x0060,
          0x007B,
          0xFFFF,
        ]) {
          expect(_classifyFromAlphabet(ir, cu), equals(otherClass));
        }
      },
    );

    test(
      'T1-F11-3: multiLine: true rule separates all 4 ECMA-262 line terminators',
      () {
        final compiled = compileScanner(
          const [
            RuleSpec('line', RulePattern.regexp(r'^a+$', multiLine: true)),
          ],
          unicode: false,
        );
        final jsonStr = compiled.toJson();
        expectValidScannerIrJson(
          jsonStr,
          expectedRuleCount: 1,
          expectedUnicode: false,
        );
        final ir = _decodeIr(jsonStr);

        final other = _classifyFromAlphabet(ir, 0x20);
        final aClass = _classifyFromAlphabet(ir, 0x61);
        expect(aClass, isNot(equals(other)));

        for (final lt in const [0x000A, 0x000D, 0x2028, 0x2029]) {
          final ltClass = _classifyFromAlphabet(ir, lt);
          expect(ltClass, isNot(equals(other)));
          expect(ltClass, isNot(equals(aClass)));
        }
        for (final neighbor in const [
          0x0009,
          0x000B,
          0x000C,
          0x000E,
          0x2027,
          0x202A,
        ]) {
          expect(_classifyFromAlphabet(ir, neighbor), equals(other));
        }
      },
    );

    test(
      'T1-F11-4: \\b/\\B word-boundary rule separates ASCII \\w from \\W',
      () {
        final compiled = compileScanner(
          const [RuleSpec('wb', RulePattern.regexp(r'\bfoo\b'))],
          unicode: false,
        );
        final jsonStr = compiled.toJson();
        expectValidScannerIrJson(
          jsonStr,
          expectedRuleCount: 1,
          expectedUnicode: false,
        );
        final ir = _decodeIr(jsonStr);

        final nonWord = _classifyFromAlphabet(ir, 0x20);
        final wordOther = _classifyFromAlphabet(ir, 0x30); // '0'
        final fClass = _classifyFromAlphabet(ir, 0x66); // 'f'
        final oClass = _classifyFromAlphabet(ir, 0x6F); // 'o'

        expect({nonWord, wordOther, fClass, oClass}, hasLength(4));

        for (final cu in const [0x30, 0x39, 0x41, 0x5A, 0x5F, 0x61, 0x7A]) {
          expect(_classifyFromAlphabet(ir, cu), equals(wordOther));
        }
        for (final cu in const [0x2F, 0x3A, 0x40, 0x5B, 0x5E, 0x60, 0x7B]) {
          expect(_classifyFromAlphabet(ir, cu), equals(nonWord));
        }
      },
    );

    test(
      'T1-F11-5: unicode: true dotAll rule respects UTF-16 surrogate boundaries (0xD800, 0xDC00, 0xE000)',
      () {
        final compiled = compileScanner(
          const [RuleSpec('any', RulePattern.regexp('.', dotAll: true))],
          unicode: true,
        );
        final jsonStr = compiled.toJson();
        expectValidScannerIrJson(
          jsonStr,
          expectedRuleCount: 1,
          expectedUnicode: true,
        );
        final ir = _decodeIr(jsonStr);

        expect(_alphabetClassCount(ir), equals(4));

        final bmpClass = _classifyFromAlphabet(ir, 0x0000);
        final leadClass = _classifyFromAlphabet(ir, 0xD800);
        final trailClass = _classifyFromAlphabet(ir, 0xDC00);
        expect({bmpClass, leadClass, trailClass}, hasLength(3));

        expect(_classifyFromAlphabet(ir, 0xD7FF), equals(bmpClass));
        expect(_classifyFromAlphabet(ir, 0xE000), equals(bmpClass));
        expect(_classifyFromAlphabet(ir, 0xFFFF), equals(bmpClass));
        expect(_classifyFromAlphabet(ir, 0xDBFF), equals(leadClass));
        expect(_classifyFromAlphabet(ir, 0xDFFF), equals(trailClass));
      },
    );
  });

  // =========================================================================
  // Feature #12: Nullable Quantifier Bodies & ECMA-262 RepeatMatcher Semantics
  // =========================================================================
  group('Feature #12: Nullable Quantifier Bodies & ECMA-262 RepeatMatcher Semantics', () {
    test(
      'T1-F12-1: (?:a?)* matches nullable optional body without epsilon cycles',
      () {
        const pattern = '(?:a?)*';
        final jsonStr = _compileSingleRegexpJson(
          pattern,
          allowEmptyMatch: true,
        );

        const expected = <(String, int)>[
          ('', 0),
          ('a', 1),
          ('aa', 2),
          ('b', 0),
          ('ab', 1),
        ];
        for (final (input, expectedEnd) in expected) {
          final actual = _matchWithOracle(jsonStr, pattern, input);
          expect(
            actual,
            equals(E2eIrMatch(ruleId: 0, start: 0, end: expectedEnd)),
          );
        }
      },
    );

    test(
      'T1-F12-2: (?:a*)+, (a*)+, and (a*)* preserve empty-vs-null capture distinction',
      () {
        final ncJson = _compileSingleRegexpJson(
          '(?:a*)+',
          allowEmptyMatch: true,
        );
        final plusJson = _compileSingleRegexpJson(
          '(a*)+',
          allowEmptyMatch: true,
        );
        final starJson = _compileSingleRegexpJson(
          '(a*)*',
          allowEmptyMatch: true,
        );

        const inputs = <String>['', 'a', 'aa', 'b'];
        for (final input in inputs) {
          _matchWithOracle(ncJson, '(?:a*)+', input);
        }

        // (a*)+ executes at least 1 mandatory iteration -> empty capture (0, 0) on "" and "b".
        expect(
          _matchWithOracle(plusJson, '(a*)+', '')!.captures,
          equals(const [(0, 0)]),
        );
        expect(
          _matchWithOracle(plusJson, '(a*)+', 'b')!.captures,
          equals(const [(0, 0)]),
        );
        expect(
          _matchWithOracle(plusJson, '(a*)+', 'a')!.captures,
          equals(const [(0, 1)]),
        );
        expect(
          _matchWithOracle(plusJson, '(a*)+', 'aa')!.captures,
          equals(const [(0, 2)]),
        );

        // (a*)* skips zero-length optional iteration -> null capture on "" and "b".
        expect(
          _matchWithOracle(starJson, '(a*)*', '')!.captures,
          equals(const <(int, int)?>[null]),
        );
        expect(
          _matchWithOracle(starJson, '(a*)*', 'b')!.captures,
          equals(const <(int, int)?>[null]),
        );
        expect(
          _matchWithOracle(starJson, '(a*)*', 'a')!.captures,
          equals(const [(0, 1)]),
        );
        expect(
          _matchWithOracle(starJson, '(a*)*', 'aa')!.captures,
          equals(const [(0, 2)]),
        );
      },
    );

    test(
      'T1-F12-3: (a|)* captures last non-empty iteration or null when zero-length',
      () {
        const pattern = '(a|)*';
        final jsonStr = _compileSingleRegexpJson(
          pattern,
          allowEmptyMatch: true,
        );

        const expected = <(String, int, List<(int, int)?>)>[
          ('', 0, [null]),
          ('b', 0, [null]),
          ('a', 1, [(0, 1)]),
          ('ab', 1, [(0, 1)]),
          ('aa', 2, [(1, 2)]),
        ];
        for (final (input, expectedEnd, expectedCaps) in expected) {
          final actual = _matchWithOracle(jsonStr, pattern, input);
          expect(
            actual,
            equals(
              E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: expectedEnd,
                captures: expectedCaps,
              ),
            ),
          );
        }
      },
    );

    test(
      'T1-F12-4: ((a)?)* and distinguishable (([ac])?)* track last-iteration nested captures',
      () {
        const p1 = '((a)?)*';
        final j1 = _compileSingleRegexpJson(p1, allowEmptyMatch: true);
        const cases1 = <(String, int, List<(int, int)?>)>[
          ('', 0, [null, null]),
          ('b', 0, [null, null]),
          ('a', 1, [(0, 1), (0, 1)]),
          ('aa', 2, [(1, 2), (1, 2)]),
        ];
        for (final (input, expectedEnd, expectedCaps) in cases1) {
          final actual = _matchWithOracle(j1, p1, input);
          expect(
            actual,
            equals(
              E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: expectedEnd,
                captures: expectedCaps,
              ),
            ),
          );
        }

        const p2 = '(([ac])?)*';
        final j2 = _compileSingleRegexpJson(p2, allowEmptyMatch: true);
        const cases2 = <(String, int, List<(int, int)?>)>[
          ('', 0, [null, null]),
          ('a', 1, [(0, 1), (0, 1)]),
          ('ac', 2, [(1, 2), (1, 2)]),
          ('ca', 2, [(1, 2), (1, 2)]),
        ];
        for (final (input, expectedEnd, expectedCaps) in cases2) {
          final actual = _matchWithOracle(j2, p2, input);
          expect(
            actual,
            equals(
              E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: expectedEnd,
                captures: expectedCaps,
              ),
            ),
          );
        }
      },
    );

    test(
      'T1-F12-5: (?:a?){2,5} enforces upper bound while permitting nullable mandatory iterations',
      () {
        const pattern = '(?:a?){2,5}';
        final jsonStr = _compileSingleRegexpJson(
          pattern,
          allowEmptyMatch: true,
        );

        const expected = <(String, int)>[
          ('', 0),
          ('b', 0),
          ('a', 1),
          ('aa', 2),
          ('aaa', 3),
          ('aaaaaa', 5),
        ];
        for (final (input, expectedEnd) in expected) {
          final actual = _matchWithOracle(jsonStr, pattern, input);
          expect(
            actual,
            equals(E2eIrMatch(ruleId: 0, start: 0, end: expectedEnd)),
          );
        }
      },
    );
  });

  // =========================================================================
  // Feature #13: Match Policies & Context-Sensitive Matching
  // =========================================================================
  group('Feature #13: Match Policies & Context-Sensitive Matching', () {
    test(
      'T1-F13-1: MatchPolicy.longestMatch longer-match dominance and declaration-order tie-breaking',
      () {
        final compiled = compileScanner(
          const [
            RuleSpec('kw', RulePattern.string('return')),
            RuleSpec('ident', RulePattern.regexp(r'[a-zA-Z_]\w*')),
            RuleSpec('inc', RulePattern.string('++')),
            RuleSpec('plus', RulePattern.string('+')),
          ],
          matchPolicy: re2.MatchPolicy.longestMatch,
        );
        final jsonStr = compiled.toJson();
        expectValidScannerIrJson(
          jsonStr,
          expectedRuleCount: 4,
          expectedMatchPolicy: 'longestMatch',
        );

        expect(
          interpretJsonIrString(jsonStr, 'returnValue', 0),
          equals(const E2eIrMatch(ruleId: 1, start: 0, end: 11)),
        );
        expect(
          interpretJsonIrString(jsonStr, 'return', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 6)),
        );
        expect(
          interpretJsonIrString(jsonStr, 'return ', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 6)),
        );
        expect(
          interpretJsonIrString(jsonStr, '+++', 0),
          equals(const E2eIrMatch(ruleId: 2, start: 0, end: 2)),
        );
        expect(
          interpretJsonIrString(jsonStr, '+1', 0),
          equals(const E2eIrMatch(ruleId: 3, start: 0, end: 1)),
        );
      },
    );

    test(
      'T1-F13-2: MatchPolicy.leftmostFirst alternation and reluctant quantifier parity with RegExpOracle',
      () {
        const cases = <(String, String, E2eIrMatch)>[
          ('a|ab', 'ab', E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          ('a|ab', 'a', E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          ('ab|a', 'ab', E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          ('a+?', 'aaa', E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          (
            '(a|ab)(b|bc)',
            'abc',
            E2eIrMatch(ruleId: 0, start: 0, end: 2, captures: [(0, 1), (1, 2)]),
          ),
          (
            '(a|ab)(c|bc)',
            'abc',
            E2eIrMatch(ruleId: 0, start: 0, end: 3, captures: [(0, 1), (1, 3)]),
          ),
        ];

        for (final (pattern, input, expected) in cases) {
          final jsonStr = _compileSingleRegexpJson(pattern);
          final actual = _matchWithOracle(jsonStr, pattern, input);
          expect(
            actual,
            equals(expected),
            reason: 'pattern=$pattern input=$input',
          );
        }
      },
    );

    test(
      'T1-F13-3: all 5 startStates lookbehind contexts exercised at start == 0 and start > 0',
      () {
        // Assertion-free non-unicode scanner collapses all 5 startStates to one state.
        final plainCompiled = compileScanner(
          const [RuleSpec('plain', RulePattern.string('abc'))],
          unicode: false,
        );
        final plainJson = plainCompiled.toJson();
        expectValidScannerIrJson(
          plainJson,
          expectedRuleCount: 1,
          expectedUnicode: false,
        );
        final plainStartStates =
            (_decodeIr(plainJson)['startStates']! as Map<String, Object?>)
                .values
                .toSet();
        expect(plainStartStates, hasLength(1));

        // Context-rich unicode: true scanner distinguishes all 5 StartContexts.
        final ctxCompiled = compileScanner(
          const [
            RuleSpec('soi', RulePattern.regexp('^a')),
            RuleSpec('bol', RulePattern.regexp('^b', multiLine: true)),
            RuleSpec('wb', RulePattern.regexp(r'\bc')),
            RuleSpec('nwb', RulePattern.regexp(r'\Bc')),
            RuleSpec('trail', RulePattern.regexp(r'\uDE00')),
          ],
          unicode: true,
          matchPolicy: re2.MatchPolicy.longestMatch,
        );
        final ctxJson = ctxCompiled.toJson();
        expectValidScannerIrJson(
          ctxJson,
          expectedRuleCount: 5,
          expectedUnicode: true,
        );

        // 1. startOfInput (start == 0)
        expect(
          interpretJsonIrString(
            ctxJson,
            'a',
            0,
            stickySurrogateStepBack: false,
          ),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(
            ctxJson,
            'b',
            0,
            stickySurrogateStepBack: false,
          ),
          equals(const E2eIrMatch(ruleId: 1, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(
            ctxJson,
            'c',
            0,
            stickySurrogateStepBack: false,
          ),
          equals(const E2eIrMatch(ruleId: 2, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(
            ctxJson,
            '\uDE00',
            0,
            stickySurrogateStepBack: false,
          ),
          equals(const E2eIrMatch(ruleId: 4, start: 0, end: 1)),
        );

        // 2. afterLineTerminator (after '\n')
        expect(
          interpretJsonIrString(
            ctxJson,
            '\na',
            1,
            stickySurrogateStepBack: false,
          ),
          isNull,
        );
        expect(
          interpretJsonIrString(
            ctxJson,
            '\nb',
            1,
            stickySurrogateStepBack: false,
          ),
          equals(const E2eIrMatch(ruleId: 1, start: 1, end: 2)),
        );
        expect(
          interpretJsonIrString(
            ctxJson,
            '\nc',
            1,
            stickySurrogateStepBack: false,
          ),
          equals(const E2eIrMatch(ruleId: 2, start: 1, end: 2)),
        );
        expect(
          interpretJsonIrString(
            ctxJson,
            '\n\uDE00',
            1,
            stickySurrogateStepBack: false,
          ),
          equals(const E2eIrMatch(ruleId: 4, start: 1, end: 2)),
        );

        // 3. afterWord (after 'x')
        expect(
          interpretJsonIrString(
            ctxJson,
            'xb',
            1,
            stickySurrogateStepBack: false,
          ),
          isNull,
        );
        expect(
          interpretJsonIrString(
            ctxJson,
            'xc',
            1,
            stickySurrogateStepBack: false,
          ),
          equals(const E2eIrMatch(ruleId: 3, start: 1, end: 2)),
        );
        expect(
          interpretJsonIrString(
            ctxJson,
            'x\uDE00',
            1,
            stickySurrogateStepBack: false,
          ),
          equals(const E2eIrMatch(ruleId: 4, start: 1, end: 2)),
        );

        // 4. afterLeadSurrogate (after '\uD83D'): blocks lone trail \uDE00!
        expect(
          interpretJsonIrString(
            ctxJson,
            '\uD83D\uDE00',
            1,
            stickySurrogateStepBack: false,
          ),
          isNull,
        );
        expect(
          interpretJsonIrString(
            ctxJson,
            '\uD83Dc',
            1,
            stickySurrogateStepBack: false,
          ),
          equals(const E2eIrMatch(ruleId: 2, start: 1, end: 2)),
        );
        expect(
          interpretJsonIrString(
            ctxJson,
            '\uD83Db',
            1,
            stickySurrogateStepBack: false,
          ),
          isNull,
        );

        // 5. afterNonWord (after '!')
        expect(
          interpretJsonIrString(
            ctxJson,
            '!b',
            1,
            stickySurrogateStepBack: false,
          ),
          isNull,
        );
        expect(
          interpretJsonIrString(
            ctxJson,
            '!c',
            1,
            stickySurrogateStepBack: false,
          ),
          equals(const E2eIrMatch(ruleId: 2, start: 1, end: 2)),
        );
        expect(
          interpretJsonIrString(
            ctxJson,
            '!\uDE00',
            1,
            stickySurrogateStepBack: false,
          ),
          equals(const E2eIrMatch(ruleId: 4, start: 1, end: 2)),
        );
      },
    );

    test(
      'T1-F13-4: mid-string ^ anchor (multiLine: false vs multiLine: true) at start > 0',
      () {
        const pattern = '^foo';
        final slJson = _compileSingleRegexpJson(pattern, multiLine: false);
        final mlJson = _compileSingleRegexpJson(pattern, multiLine: true);

        expect(
          _matchWithOracle(slJson, pattern, 'foo', start: 0, multiLine: false),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
        );
        expect(
          _matchWithOracle(mlJson, pattern, 'foo', start: 0, multiLine: true),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
        );
        expect(
          _matchWithOracle(slJson, pattern, 'xfoo', start: 1, multiLine: false),
          isNull,
        );
        expect(
          _matchWithOracle(mlJson, pattern, 'xfoo', start: 1, multiLine: true),
          isNull,
        );
        expect(
          _matchWithOracle(
            slJson,
            pattern,
            '\nfoo',
            start: 1,
            multiLine: false,
          ),
          isNull,
        );
        expect(
          _matchWithOracle(mlJson, pattern, '\nfoo', start: 1, multiLine: true),
          equals(const E2eIrMatch(ruleId: 0, start: 1, end: 4)),
        );
      },
    );

    test(
      'T1-F13-5: mid-string \\b and \\B assertions at start > 0 and at EOF',
      () {
        final wbFoo = _compileSingleRegexpJson(r'\bfoo');
        final nwbFoo = _compileSingleRegexpJson(r'\Bfoo');
        final wbOnly = _compileSingleRegexpJson(r'\b', allowEmptyMatch: true);
        final nwbOnly = _compileSingleRegexpJson(r'\B', allowEmptyMatch: true);

        expect(
          _matchWithOracle(wbFoo, r'\bfoo', 'foo', start: 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
        );
        expect(_matchWithOracle(wbFoo, r'\bfoo', 'afoo', start: 1), isNull);
        expect(
          _matchWithOracle(wbFoo, r'\bfoo', '!foo', start: 1),
          equals(const E2eIrMatch(ruleId: 0, start: 1, end: 4)),
        );

        expect(_matchWithOracle(nwbFoo, r'\Bfoo', 'foo', start: 0), isNull);
        expect(
          _matchWithOracle(nwbFoo, r'\Bfoo', 'afoo', start: 1),
          equals(const E2eIrMatch(ruleId: 0, start: 1, end: 4)),
        );
        expect(_matchWithOracle(nwbFoo, r'\Bfoo', '!foo', start: 1), isNull);

        expect(
          _matchWithOracle(wbOnly, r'\b', 'foo', start: 3),
          equals(const E2eIrMatch(ruleId: 0, start: 3, end: 3)),
        );
        expect(_matchWithOracle(wbOnly, r'\b', 'foo!', start: 4), isNull);
        expect(_matchWithOracle(wbOnly, r'\b', '', start: 0), isNull);

        expect(_matchWithOracle(nwbOnly, r'\B', 'foo', start: 3), isNull);
        expect(
          _matchWithOracle(nwbOnly, r'\B', 'foo!', start: 4),
          equals(const E2eIrMatch(ruleId: 0, start: 4, end: 4)),
        );
        expect(
          _matchWithOracle(nwbOnly, r'\B', '', start: 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
        );
      },
    );
  });
}
