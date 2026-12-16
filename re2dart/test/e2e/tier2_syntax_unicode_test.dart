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

/// Opaque-box E2E Tier 2 (Boundary & Negative Robustness) test suite for
/// Features #6-#13: AST & `ScannerIr`, Unicode 17.0 tables, regular-subset
/// `RegExp` syntax, non-regular construct rejection, ECMA-262 case-folding &
/// UTF-16 surrogates, equivalence-class alphabet partitioning, nullable
/// `RepeatMatcher` semantics, and match policies / context-sensitive matching.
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
  bool checkShadowing = true,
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
    checkShadowing: checkShadowing,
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

bool _hostIsExactUnicode17() {
  // U+20C1 (Saudi Riyal) became Sc in Unicode 17.0; U+20C2 remains Cn until 18.0.
  final isU17Assigned = RegExp(r'\p{Sc}', unicode: true).hasMatch('\u20C1');
  final isU18Unassigned = RegExp(r'\p{Cn}', unicode: true).hasMatch('\u20C2');
  if (!isU17Assigned || !isU18Unassigned) return false;
  final beriaProbe = ['\\p{Script=', 'Beria_Erfe}'].join();
  try {
    RegExp(beriaProbe, unicode: true);
    return true;
  } on FormatException {
    return false;
  }
}

/// Asserts that [action] throws a [SourceSpanFormatException] whose span start
/// offset falls in `[minOffset, maxOffset]` without calling `e.toString()` or
/// `e.span!.highlight()` (safe against upstream `source_span 1.10.2` bare-`\r`
/// `Highlighter` `RangeError`).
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
    'Feature #6: AST & ScannerIr Public Data Models + Independent JSON IR Execution (Boundary & Negative)',
    () {
      test(
        'T2-F6-1: parseRegex exact spanStart/spanEnd bounds on nested ASTs, astral literals, and sourceUrl',
        () {
          const nestedPat = r'^(?:(?<k>[a-z]+)=([0-9]{1,3})|true)(?=\s|$)';
          final nestedUrl = Uri.parse('re2dart-test:nested');
          final nestedAst = parseRegex(nestedPat, sourceUrl: nestedUrl);
          expect(nestedAst.spanStart, equals(0));
          expect(nestedAst.spanEnd, equals(nestedPat.length));
          final nestedJson = nestedAst.toJson();
          expect(nestedJson, isNotEmpty);
          expect(jsonDecode(jsonEncode(nestedJson)), equals(nestedJson));

          final singleBmp = parseRegex('a');
          expect(singleBmp.spanStart, equals(0));
          expect(singleBmp.spanEnd, equals(1));

          final astralUnicode = parseRegex('😀', unicode: true);
          expect(astralUnicode.spanStart, equals(0));
          expect(astralUnicode.spanEnd, equals(2));

          final astralLegacy = parseRegex('😀', unicode: false);
          expect(astralLegacy.spanStart, equals(0));
          expect(astralLegacy.spanEnd, equals(2));

          const escapedAstral = r'\u{1F600}';
          final escapedAst = parseRegex(escapedAstral, unicode: true);
          expect(escapedAst.spanStart, equals(0));
          expect(escapedAst.spanEnd, equals(escapedAstral.length));

          final errUrl = Uri.parse('re2dart-test:err');
          try {
            parseRegex('(a', sourceUrl: errUrl);
            fail('Expected SourceSpanFormatException for unclosed group');
          } on SourceSpanFormatException catch (e) {
            expect(e.span, isNotNull);
            expect(e.span!.sourceUrl, equals(errUrl));
            expect(e.message, isNotEmpty);
          }
        },
      );

      test(
        'T2-F6-2: empty pattern AST, allowEmptyMatch rejection vs IR roundtrip and mid-surrogate execution',
        () {
          final emptyAst = parseRegex('');
          expect(emptyAst.spanStart, equals(0));
          expect(emptyAst.spanEnd, equals(0));
          expect(emptyAst.toJson(), isNotEmpty);

          expect(
            () => compileScanner(
              const [RuleSpec('empty', RulePattern.regexp(''))],
              allowEmptyMatch: false,
            ),
            throwsA(
              isA<ScannerCompileException>().having(
                (e) => e.message,
                'message',
                isNotEmpty,
              ),
            ),
          );

          final compiled = compileScanner(
            const [RuleSpec('empty', RulePattern.regexp(''))],
            unicode: true,
            matchPolicy: re2.MatchPolicy.leftmostFirst,
            allowEmptyMatch: true,
          );
          final jsonStr = compiled.toJson();
          expectValidScannerIrJson(
            jsonStr,
            expectedRuleCount: 1,
            expectedUnicode: true,
            expectedMatchPolicy: 'leftmostFirst',
          );
          final roundtripped = ScannerIr.fromJson(_decodeIr(jsonStr));
          expect(roundtripped.toJson(), equals(compiled.toIr().toJson()));

          expect(
            _matchWithOracle(jsonStr, '', ''),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
          );
          expect(
            _matchWithOracle(jsonStr, '', 'abc', start: 2),
            equals(const E2eIrMatch(ruleId: 0, start: 2, end: 2)),
          );
          // Mid-surrogate: sticky step-back yields [0..0], disabled step-back yields [1..1].
          expect(
            _matchWithOracle(jsonStr, '', '😀', start: 1),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
          );
          expect(
            interpretJsonIrString(
              jsonStr,
              '😀',
              1,
              stickySurrogateStepBack: false,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 1)),
          );
        },
      );

      test(
        'T2-F6-3: toJson(pretty: false) compact JSON is semantically equivalent to toJson(pretty: true)',
        () {
          final compiled = compileScanner(
            const [
              RuleSpec('num', RulePattern.regexp(r'\d+(?:\.\d+)?')),
              RuleSpec('la', RulePattern.regexp(r'fn(?=\()')),
              RuleSpec('id', RulePattern.regexp(r'(?<id>[a-z_]\w*)')),
            ],
            matchPolicy: re2.MatchPolicy.longestMatch,
          );

          final pretty = compiled.toJson(pretty: true);
          final compact = compiled.toJson(pretty: false);

          expect(pretty, contains('\n'));
          expect(pretty, contains('  '));
          expect(compact, isNot(contains('\n')));
          expect(compact.length, lessThan(pretty.length));

          expectValidScannerIrJson(pretty, expectedRuleCount: 3);
          expectValidScannerIrJson(compact, expectedRuleCount: 3);

          final prettyMap = _decodeIr(pretty);
          final compactMap = _decodeIr(compact);
          expect(compactMap, equals(prettyMap));
          expect(
            ScannerIr.fromJson(compactMap).toJson(),
            equals(ScannerIr.fromJson(prettyMap).toJson()),
          );

          for (final input in const ['123.45', '123.', 'fn(', 'fnx', 'fn ']) {
            expect(
              interpretJsonIrString(compact, input, 0),
              equals(interpretJsonIrString(pretty, input, 0)),
              reason: 'input=$input',
            );
          }
          expect(
            interpretJsonIrString(compact, '123.', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
          );
          expect(
            interpretJsonIrString(compact, 'fn(', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 2)),
          );
          expect(
            interpretJsonIrString(compact, 'fnx', 0),
            equals(
              const E2eIrMatch(
                ruleId: 2,
                start: 0,
                end: 3,
                captures: [(0, 3)],
                namedCaptures: {'id': (0, 3)},
              ),
            ),
          );
        },
      );

      test(
        'T2-F6-4: mixed numbered and named capture metadata ordering in IR and execution',
        () {
          const pattern = '((?<outer>a+)(b+)?)(?<tail>c+)(d)?';
          final jsonStr = _compileSingleRegexpJson(pattern);
          final ir = _decodeIr(jsonStr);

          final regCount = ir['registerCount']! as int;
          final rules = ir['rules']! as List<Object?>;
          final rule0 = rules[0]! as Map<String, Object?>;
          final rawCaptures = rule0['captures']! as List<Object?>;
          expect(rawCaptures, hasLength(5));

          final captures = [
            for (final c in rawCaptures) c! as Map<String, Object?>,
          ]..sort((a, b) => (a['group']! as int).compareTo(b['group']! as int));

          expect([
            for (final c in captures) c['group'],
          ], equals([1, 2, 3, 4, 5]));
          expect(
            [for (final c in captures) c['name']],
            equals([null, 'outer', null, 'tail', null]),
          );
          for (final c in captures) {
            expect(c['startReg']! as int, inInclusiveRange(0, regCount - 1));
            expect(c['endReg']! as int, inInclusiveRange(0, regCount - 1));
          }

          expect(
            _matchWithOracle(jsonStr, pattern, 'aac'),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 3,
                captures: [(0, 2), (0, 2), null, (2, 3), null],
                namedCaptures: {'outer': (0, 2), 'tail': (2, 3)},
              ),
            ),
          );
          expect(
            _matchWithOracle(jsonStr, pattern, 'aabcccd'),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 7,
                captures: [(0, 3), (0, 2), (2, 3), (3, 6), (6, 7)],
                namedCaptures: {'outer': (0, 2), 'tail': (3, 6)},
              ),
            ),
          );
          expect(_matchWithOracle(jsonStr, pattern, 'xyz'), isNull);
        },
      );

      test(
        'T2-F6-5: large 60-branch alternation IR roundtrip and execution parity',
        () {
          final branches = <String>[
            for (var i = 0; i < 50; i++) 'kw${i.toString().padLeft(2, '0')}',
            '(?<hex>0x[0-9a-f]+)',
            '(?<bin>0b[01]+)',
            '(?<oct>0o[0-7]+)',
            r'(?<flt>\d+\.\d+)',
            r'(?<num>\d+)',
            '(?<str>"[^"]*")',
            '(?<id>[a-z_][a-z0-9_]*)',
            '(?<eq>===|==)',
            '(?<arrow>=>|->)',
            '(?<ws>[ \t]+)',
          ];
          expect(branches, hasLength(60));
          final pattern = branches.join('|');

          const probeInputs = <String>[
            'kw00',
            'kw25',
            'kw49',
            'kw00extra',
            '0xdead',
            '0b1011',
            '0o755',
            '3.14',
            '98765',
            '"hello"',
            'foo_1',
            '===',
            '=>',
            '  \t',
            '!!!',
          ];

          for (final policy in const [
            re2.MatchPolicy.leftmostFirst,
            re2.MatchPolicy.longestMatch,
          ]) {
            final compiled = compileScanner(
              [RuleSpec('big', RulePattern.regexp(pattern))],
              matchPolicy: policy,
            );
            final origCompact = compiled.toJson(pretty: false);
            expectValidScannerIrJson(
              origCompact,
              expectedRuleCount: 1,
              expectedMatchPolicy: policy.name,
            );

            final roundtripped = ScannerIr.fromJson(_decodeIr(origCompact));
            final rtJson = jsonEncode(roundtripped.toJson());
            expect(rtJson, equals(jsonEncode(compiled.toIr().toJson())));

            for (final input in probeInputs) {
              final origMatch = interpretJsonIrString(origCompact, input, 0);
              final rtMatch = interpretJsonIrString(rtJson, input, 0);
              expect(
                rtMatch,
                equals(origMatch),
                reason: 'policy=$policy input=$input',
              );
              if (policy == re2.MatchPolicy.leftmostFirst) {
                expectMatchesRegExpOracle(pattern, input, 0, origMatch);
              }
            }
          }
        },
      );

      test(
        'T2-F6-6: malformed JSON, invalid IR schema, and out-of-bounds start index throw cleanly',
        () {
          final validJson = _compileSingleRegexpJson(r'\d+');

          expect(
            () => interpretJsonIrString('{bad', '1', 0),
            throwsFormatException,
          );
          expect(
            () => interpretJsonIr(
              const {'format': 'wrong', 'version': 1},
              '1',
              0,
            ),
            throwsFormatException,
          );
          expect(
            () => interpretJsonIr(
              const {'format': 're2dart-ir', 'version': 2},
              '1',
              0,
            ),
            throwsFormatException,
          );
          expect(
            () => ScannerIr.fromJson(const {'format': 'wrong', 'version': 1}),
            throwsA(
              anyOf(
                isA<FormatException>(),
                isA<ArgumentError>(),
                isA<TypeError>(),
              ),
            ),
          );
          expect(
            () => ScannerIr.fromJson(const <String, Object?>{}),
            throwsA(
              anyOf(
                isA<FormatException>(),
                isA<ArgumentError>(),
                isA<TypeError>(),
              ),
            ),
          );
          expect(
            () => interpretJsonIrString(validJson, '123', -1),
            throwsRangeError,
          );
          expect(
            () => interpretJsonIrString(validJson, '123', 4),
            throwsRangeError,
          );
        },
      );
    },
  );

  // =========================================================================
  // Feature #7: Unicode 17.0 Generator & Tables (Boundary & Negative)
  // =========================================================================
  group('Feature #7: Unicode 17.0 Generator & Tables (Boundary & Negative)', () {
    test(
      'T2-F7-1: Unicode 17.0-specific scripts (Beria_Erfe, Tolong_Siki, Tai_Yo, Sidetic) and bicameral folding',
      () {
        final checkLiveOracle = _hostIsExactUnicode17();

        const beriaCap = '\u{16EA0}'; // BERIA ERFE CAPITAL LETTER ARKAB (Lu)
        const beriaSmall = '\u{16EBB}'; // BERIA ERFE SMALL LETTER ARKAB (Ll)
        const tolongLetter = '\u{11DB0}'; // TOLONG SIKI LETTER I (Lo)
        const tolongZero = '\u{11DE0}'; // TOLONG SIKI DIGIT ZERO (Nd)
        const taiYo = '\u{1E6C0}'; // TAI YO LETTER LOW KO (Lo)
        const sidetic = '\u{10940}'; // SIDETIC LETTER N01 (Lo)

        const scriptChecks = <(String, List<String>, List<String>)>[
          (
            r'\p{Script=Beria_Erfe}',
            [beriaCap, beriaSmall],
            [tolongLetter, 'A'],
          ),
          (r'\p{sc=Berf}', [beriaCap, beriaSmall], [taiYo, 'A']),
          (
            r'\p{Script=Tolong_Siki}',
            [tolongLetter, tolongZero],
            [beriaCap, '0'],
          ),
          (r'\p{sc=Tols}', [tolongLetter, tolongZero], [sidetic, 'A']),
          (r'\p{Script=Tai_Yo}', [taiYo], [sidetic, 'A']),
          (r'\p{sc=Tayo}', [taiYo], [beriaCap, 'A']),
          (r'\p{Script=Sidetic}', [sidetic], [taiYo, 'A']),
          (r'\p{sc=Sidt}', [sidetic], [tolongLetter, 'A']),
        ];

        for (final (pattern, shouldMatch, shouldReject) in scriptChecks) {
          final jsonStr = _compileSingleRegexpJson(pattern);
          for (final input in shouldMatch) {
            final m = interpretJsonIrString(jsonStr, input, 0);
            expect(
              m,
              equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
              reason:
                  '$pattern should match U+${input.runes.first.toRadixString(16)}',
            );
            if (checkLiveOracle) {
              expectMatchesRegExpOracle(pattern, input, 0, m);
            }
          }
          for (final input in shouldReject) {
            final m = interpretJsonIrString(jsonStr, input, 0);
            expect(m, isNull, reason: '$pattern should reject $input');
            if (checkLiveOracle) {
              expectMatchesRegExpOracle(pattern, input, 0, m);
            }
          }
        }

        // Categories & bicameral case folding on Unicode 17.0 code points.
        final luJson = _compileSingleRegexpJson(r'\p{Lu}');
        final llJson = _compileSingleRegexpJson(r'\p{Ll}');
        final ndJson = _compileSingleRegexpJson(r'\p{Nd}');
        final dJson = _compileSingleRegexpJson(r'\d');
        final beriaCiJson = _compileSingleRegexpJson(
          r'\u{16EA0}',
          unicode: true,
          caseSensitive: false,
        );

        final luMatch = interpretJsonIrString(luJson, beriaCap, 0);
        final llMatch = interpretJsonIrString(llJson, beriaSmall, 0);
        final ndMatch = interpretJsonIrString(ndJson, tolongZero, 0);
        final dMatch = interpretJsonIrString(dJson, tolongZero, 0);
        final foldMatch = interpretJsonIrString(beriaCiJson, beriaSmall, 0);

        expect(luMatch, equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)));
        expect(llMatch, equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)));
        expect(ndMatch, equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)));
        expect(dMatch, isNull);
        expect(
          foldMatch,
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );

        if (checkLiveOracle) {
          expectMatchesRegExpOracle(r'\p{Lu}', beriaCap, 0, luMatch);
          expectMatchesRegExpOracle(r'\p{Ll}', beriaSmall, 0, llMatch);
          expectMatchesRegExpOracle(r'\p{Nd}', tolongZero, 0, ndMatch);
          expectMatchesRegExpOracle(r'\d', tolongZero, 0, dMatch);
          expectMatchesRegExpOracle(
            r'\u{16EA0}',
            beriaSmall,
            0,
            foldMatch,
            unicode: true,
            caseSensitive: false,
          );
        }
      },
    );

    test(
      'T2-F7-2: Unicode 17.0 code points (Saudi Riyal, CJK Ext J, Emoji 17.0) and Unicode 16/17/18 boundary',
      () {
        final checkLiveOracle = _hostIsExactUnicode17();

        final scJson = _compileSingleRegexpJson(r'\p{Sc}');
        final assignedJson = _compileSingleRegexpJson(r'\p{Assigned}');
        final cnJson = _compileSingleRegexpJson(r'\p{Cn}');
        final hanJson = _compileSingleRegexpJson(r'\p{sc=Han}');
        final loJson = _compileSingleRegexpJson(r'\p{Lo}');
        final emojiJson = _compileSingleRegexpJson(r'\p{Emoji}');
        final soJson = _compileSingleRegexpJson(r'\p{So}');
        final garayJson = _compileSingleRegexpJson(r'\p{Script=Garay}');
        final todhriJson = _compileSingleRegexpJson(r'\p{Script=Todhri}');

        void check(
          String jsonStr,
          String pattern,
          String input,
          E2eIrMatch? expected,
        ) {
          final actual = interpretJsonIrString(jsonStr, input, 0);
          expect(actual, equals(expected), reason: 'pattern=$pattern');
          if (checkLiveOracle) {
            expectMatchesRegExpOracle(pattern, input, 0, actual);
          }
        }

        // Unicode 17.0 additions: Saudi Riyal U+20C1, CJK Ext J, Emoji 17.0.
        const bmpHit = E2eIrMatch(ruleId: 0, start: 0, end: 1);
        const astralHit = E2eIrMatch(ruleId: 0, start: 0, end: 2);
        check(scJson, r'\p{Sc}', '\u20C1', bmpHit);
        check(assignedJson, r'\p{Assigned}', '\u20C1', bmpHit);
        check(cnJson, r'\p{Cn}', '\u20C1', null);

        for (final cjkExtJ in const ['\u{323B0}', '\u{33479}']) {
          check(hanJson, r'\p{sc=Han}', cjkExtJ, astralHit);
          check(loJson, r'\p{Lo}', cjkExtJ, astralHit);
          check(assignedJson, r'\p{Assigned}', cjkExtJ, astralHit);
        }
        for (final emoji17 in const [
          '\u{1FA8A}',
          '\u{1FA8E}',
          '\u{1FAEA}',
          '\u{1FAEF}',
          '\u{1FAC8}',
        ]) {
          check(emojiJson, r'\p{Emoji}', emoji17, astralHit);
          check(soJson, r'\p{So}', emoji17, astralHit);
          check(assignedJson, r'\p{Assigned}', emoji17, astralHit);
        }

        // Unicode 16.0 scripts included in 17.0.
        check(garayJson, r'\p{Script=Garay}', '\u{10D40}', astralHit);
        check(todhriJson, r'\p{Script=Todhri}', '\u{105C0}', astralHit);

        // Unicode 18.0 boundary: code points unassigned (Cn) in Unicode 17.0.
        check(cnJson, r'\p{Cn}', '\u20C2', bmpHit);
        check(assignedJson, r'\p{Assigned}', '\u20C2', null);
        for (final u18Astral in const ['\u{3347A}', '\u{3D000}', '\u{18E00}']) {
          check(cnJson, r'\p{Cn}', u18Astral, astralHit);
          check(assignedJson, r'\p{Assigned}', u18Astral, null);
        }

        // Unicode 18.0 script properties rejected by Unicode 17.0 table.
        _expectSpanErrorInRange(
          () => parseRegex(r'\p{Script=Seal}'),
          minOffset: 0,
          maxOffset: 10,
        );
        _expectSpanErrorInRange(
          () => parseRegex(r'a\p{Script=Seal}'),
          minOffset: 1,
          maxOffset: 11,
        );
        _expectSpanErrorInRange(
          () => parseRegex(r'\p{Script=Jurchen}'),
          minOffset: 0,
          maxOffset: 10,
        );
        _expectSpanErrorInRange(
          () => parseRegex(r'\p{Script=Proto_Cuneiform}'),
          minOffset: 0,
          maxOffset: 10,
        );
      },
    );

    test(
      'T2-F7-3: \\p{Any}, \\p{Assigned}, \\p{Cn}, \\p{Cs}, and \\P{Cn} across lone surrogates, valid pairs, and U+10FFFF',
      () {
        final anyJson = _compileSingleRegexpJson(r'\p{Any}');
        final assignedJson = _compileSingleRegexpJson(r'\p{Assigned}');
        final cnJson = _compileSingleRegexpJson(r'\p{Cn}');
        final csJson = _compileSingleRegexpJson(r'\p{Cs}');
        final notCnJson = _compileSingleRegexpJson(r'\P{Cn}');

        const matrix =
            <(String, int, E2eIrMatch?, E2eIrMatch?, E2eIrMatch?, E2eIrMatch?)>[
              // (input, start, Any, Assigned, Cn, Cs)
              (
                '\uD800',
                0,
                E2eIrMatch(ruleId: 0, start: 0, end: 1),
                E2eIrMatch(ruleId: 0, start: 0, end: 1),
                null,
                E2eIrMatch(ruleId: 0, start: 0, end: 1),
              ),
              (
                '\uDBFF',
                0,
                E2eIrMatch(ruleId: 0, start: 0, end: 1),
                E2eIrMatch(ruleId: 0, start: 0, end: 1),
                null,
                E2eIrMatch(ruleId: 0, start: 0, end: 1),
              ),
              (
                '\uDC00',
                0,
                E2eIrMatch(ruleId: 0, start: 0, end: 1),
                E2eIrMatch(ruleId: 0, start: 0, end: 1),
                null,
                E2eIrMatch(ruleId: 0, start: 0, end: 1),
              ),
              (
                '\uDFFF',
                0,
                E2eIrMatch(ruleId: 0, start: 0, end: 1),
                E2eIrMatch(ruleId: 0, start: 0, end: 1),
                null,
                E2eIrMatch(ruleId: 0, start: 0, end: 1),
              ),
              (
                '\uD800a',
                0,
                E2eIrMatch(ruleId: 0, start: 0, end: 1),
                E2eIrMatch(ruleId: 0, start: 0, end: 1),
                null,
                E2eIrMatch(ruleId: 0, start: 0, end: 1),
              ),
              (
                'a\uDC00',
                1,
                E2eIrMatch(ruleId: 0, start: 1, end: 2),
                E2eIrMatch(ruleId: 0, start: 1, end: 2),
                null,
                E2eIrMatch(ruleId: 0, start: 1, end: 2),
              ),
              (
                '\uD800\uDC00',
                0,
                E2eIrMatch(ruleId: 0, start: 0, end: 2),
                E2eIrMatch(ruleId: 0, start: 0, end: 2),
                null,
                null,
              ),
              (
                '\uD800\uDC00',
                1,
                E2eIrMatch(ruleId: 0, start: 0, end: 2),
                E2eIrMatch(ruleId: 0, start: 0, end: 2),
                null,
                null,
              ),
              (
                '😀',
                0,
                E2eIrMatch(ruleId: 0, start: 0, end: 2),
                E2eIrMatch(ruleId: 0, start: 0, end: 2),
                null,
                null,
              ),
              (
                '\uDBFF\uDFFF',
                0,
                E2eIrMatch(ruleId: 0, start: 0, end: 2),
                null,
                E2eIrMatch(ruleId: 0, start: 0, end: 2),
                null,
              ),
              (
                '\uDBFF\uDFFF',
                1,
                E2eIrMatch(ruleId: 0, start: 0, end: 2),
                null,
                E2eIrMatch(ruleId: 0, start: 0, end: 2),
                null,
              ),
              (
                '\u0378',
                0,
                E2eIrMatch(ruleId: 0, start: 0, end: 1),
                null,
                E2eIrMatch(ruleId: 0, start: 0, end: 1),
                null,
              ),
            ];

        for (final (input, start, expAny, expAssigned, expCn, expCs)
            in matrix) {
          expect(
            _matchWithOracle(anyJson, r'\p{Any}', input, start: start),
            equals(expAny),
          );
          final assignedActual = _matchWithOracle(
            assignedJson,
            r'\p{Assigned}',
            input,
            start: start,
          );
          final notCnActual = _matchWithOracle(
            notCnJson,
            r'\P{Cn}',
            input,
            start: start,
          );
          expect(assignedActual, equals(expAssigned));
          expect(notCnActual, equals(assignedActual));
          expect(
            _matchWithOracle(cnJson, r'\p{Cn}', input, start: start),
            equals(expCn),
          );
          expect(
            _matchWithOracle(csJson, r'\p{Cs}', input, start: start),
            equals(expCs),
          );
        }
      },
    );

    test(
      'T2-F7-4: unknown property, wrong case, whitespace, malformed syntax, and CWKCF throw SourceSpanFormatException',
      () {
        for (final pat in const [
          r'\p{NoSuchProp}',
          r'\p{CWKCF}',
          r'\p{Changes_When_NFKC_Casefolded}',
          r'\p{lu}',
          r'\p{ Lu }',
          r'\p{}',
        ]) {
          _expectSpanErrorInRange(
            () => parseRegex(pat),
            minOffset: 0,
            maxOffset: 3,
          );
        }

        _expectSpanErrorInOffsets(
          () => parseRegex(r'\p{Lu'),
          const {0, 2, 5},
        );

        _expectSpanErrorInOffsets(
          () => parseRegex(r'\p'),
          const {0, 1, 2},
        );

        // Prefixed forms verify non-zero offset tracking.
        _expectSpanErrorInRange(
          () => parseRegex(r'a\p{NoSuchProp}'),
          minOffset: 1,
          maxOffset: 4,
        );
        _expectSpanErrorInRange(
          () => parseRegex(r'a\p{CWKCF}'),
          minOffset: 1,
          maxOffset: 4,
        );
      },
    );

    test(
      'T2-F7-5: \\p{...} and \\P{...} inside [...] and [^...] including /iu complement order',
      () {
        const inputs = <String>['A', 'a', '5', 'é', '😀', '!'];

        for (final pat in const [
          r'[\p{Lu}\p{Nd}]',
          r'[^\p{ASCII}]',
          r'[\P{ASCII}]',
        ]) {
          final jsonStr = _compileSingleRegexpJson(
            pat,
            unicode: true,
            caseSensitive: true,
          );
          for (final input in inputs) {
            _matchWithOracle(
              jsonStr,
              pat,
              input,
              unicode: true,
              caseSensitive: true,
            );
          }
        }

        // Under /iu: \P{Lu} & [\P{Lu}] complement BEFORE case-folding (match BOTH 'a' and 'A'),
        // while [^\p{Lu}] complements AFTER case-folding (rejects BOTH 'a' and 'A').
        final pLu = _compileSingleRegexpJson(
          r'\p{Lu}',
          unicode: true,
          caseSensitive: false,
        );
        final capPLu = _compileSingleRegexpJson(
          r'\P{Lu}',
          unicode: true,
          caseSensitive: false,
        );
        final negBracketPLu = _compileSingleRegexpJson(
          r'[^\p{Lu}]',
          unicode: true,
          caseSensitive: false,
        );
        final bracketCapPLu = _compileSingleRegexpJson(
          r'[\P{Lu}]',
          unicode: true,
          caseSensitive: false,
        );

        for (final input in inputs) {
          _matchWithOracle(
            pLu,
            r'\p{Lu}',
            input,
            unicode: true,
            caseSensitive: false,
          );
          _matchWithOracle(
            capPLu,
            r'\P{Lu}',
            input,
            unicode: true,
            caseSensitive: false,
          );
          _matchWithOracle(
            negBracketPLu,
            r'[^\p{Lu}]',
            input,
            unicode: true,
            caseSensitive: false,
          );
          _matchWithOracle(
            bracketCapPLu,
            r'[\P{Lu}]',
            input,
            unicode: true,
            caseSensitive: false,
          );
        }

        expect(
          interpretJsonIrString(capPLu, 'a', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(capPLu, 'A', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(bracketCapPLu, 'a', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(bracketCapPLu, 'A', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(interpretJsonIrString(negBracketPLu, 'a', 0), isNull);
        expect(interpretJsonIrString(negBracketPLu, 'A', 0), isNull);
      },
    );

    test(
      'T2-F7-6: unicode: false treats \\p{...} and \\P{...} as literal identity escapes',
      () {
        const patterns = <String>[r'\p{Lu}', r'[\p{Lu}]', r'\P{Nd}'];
        const inputs = <String>['p{Lu}', 'A', 'p', '{', 'P{Nd}', '5'];

        final compiledByPattern = <String, String>{
          for (final p in patterns)
            p: _compileSingleRegexpJson(p, unicode: false),
        };

        for (final p in patterns) {
          final jsonStr = compiledByPattern[p]!;
          for (final input in inputs) {
            _matchWithOracle(jsonStr, p, input, unicode: false);
          }
        }

        expect(
          interpretJsonIrString(compiledByPattern[r'\p{Lu}']!, 'p{Lu}', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 5)),
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\p{Lu}']!, 'A', 0),
          isNull,
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\p{Lu}']!, 'p', 0),
          isNull,
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'[\p{Lu}]']!, 'p', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'[\p{Lu}]']!, 'A', 0),
          isNull,
        );
        expect(
          interpretJsonIrString(compiledByPattern[r'\P{Nd}']!, 'P{Nd}', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 5)),
        );
      },
    );

    test(
      'T2-F7-7: multi-codepoint v-mode string properties rejected with SourceSpanFormatException',
      () {
        for (final pat in const [
          r'\p{Basic_Emoji}',
          r'\P{Basic_Emoji}',
          r'\p{RGI_Emoji}',
          r'\p{Emoji_Keycap_Sequence}',
        ]) {
          _expectSpanErrorInRange(
            () => parseRegex(pat),
            minOffset: 0,
            maxOffset: 3,
          );
        }

        _expectSpanErrorInRange(
          () => parseRegex(r'x\p{Basic_Emoji}'),
          minOffset: 1,
          maxOffset: 4,
        );
      },
    );
  });

  // =========================================================================
  // Feature #8: Regular-Subset Dart RegExp Syntax (Boundary & Negative)
  // =========================================================================
  group('Feature #8: Regular-Subset Dart RegExp Syntax (Boundary & Negative)', () {
    test(
      'T2-F8-1: exact 25-entry ECMA-262 \\s set vs \\S and \\p{White_Space} (rejecting U+0085 NEL and U+180E MVS)',
      () {
        const ecmaWhitespaceCodePoints = <int>[
          0x0009,
          0x000A,
          0x000B,
          0x000C,
          0x000D,
          0x0020,
          0x00A0,
          0x1680,
          0x2000,
          0x2001,
          0x2002,
          0x2003,
          0x2004,
          0x2005,
          0x2006,
          0x2007,
          0x2008,
          0x2009,
          0x200A,
          0x2028,
          0x2029,
          0x202F,
          0x205F,
          0x3000,
          0xFEFF,
        ];
        expect(ecmaWhitespaceCodePoints, hasLength(25));

        const nonWhitespaceCodePoints = <int>[
          0x0085, // NEL (White_Space=Yes, NOT ECMA \s!)
          0x180E, // MONGOLIAN VOWEL SEPARATOR (neither)
          0x200B, // ZWSP
          0x200C, // ZWNJ
          0x2060, // WORD JOINER
          0x0008,
          0x000E,
          0x001F,
          0x0021,
        ];

        final sUnicode = _compileSingleRegexpJson(r'\s', unicode: true);
        final sLegacy = _compileSingleRegexpJson(r'\s', unicode: false);
        final capSUnicode = _compileSingleRegexpJson(r'\S', unicode: true);
        final whiteSpaceProp = _compileSingleRegexpJson(
          r'\p{White_Space}',
          unicode: true,
        );

        for (final cp in ecmaWhitespaceCodePoints) {
          final input = String.fromCharCode(cp);
          expect(
            _matchWithOracle(sUnicode, r'\s', input, unicode: true),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
            reason: 'U+${cp.toRadixString(16)} must match \\s (unicode: true)',
          );
          expect(
            _matchWithOracle(sLegacy, r'\s', input, unicode: false),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
            reason: 'U+${cp.toRadixString(16)} must match \\s (unicode: false)',
          );
          expect(
            _matchWithOracle(capSUnicode, r'\S', input, unicode: true),
            isNull,
            reason: 'U+${cp.toRadixString(16)} must reject \\S',
          );
        }

        for (final cp in nonWhitespaceCodePoints) {
          final input = String.fromCharCode(cp);
          expect(
            _matchWithOracle(sUnicode, r'\s', input, unicode: true),
            isNull,
            reason: 'U+${cp.toRadixString(16)} must reject \\s (unicode: true)',
          );
          expect(
            _matchWithOracle(sLegacy, r'\s', input, unicode: false),
            isNull,
            reason:
                'U+${cp.toRadixString(16)} must reject \\s (unicode: false)',
          );
          expect(
            _matchWithOracle(capSUnicode, r'\S', input, unicode: true),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
            reason: 'U+${cp.toRadixString(16)} must match \\S',
          );
        }

        // Symmetric difference against \p{White_Space}.
        expect(
          _matchWithOracle(whiteSpaceProp, r'\p{White_Space}', '\u0085'),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          _matchWithOracle(whiteSpaceProp, r'\p{White_Space}', '\uFEFF'),
          isNull,
        );
        expect(
          _matchWithOracle(whiteSpaceProp, r'\p{White_Space}', '\u180E'),
          isNull,
        );
      },
    );

    test(
      'T2-F8-2: \\d is strictly ASCII 0-9 under unicode: true and rejects non-ASCII decimal digits',
      () {
        final dJson = _compileSingleRegexpJson(r'\d', unicode: true);
        final capDJson = _compileSingleRegexpJson(r'\D', unicode: true);

        for (var code = 0x30; code <= 0x39; code++) {
          final digit = String.fromCharCode(code);
          expect(
            _matchWithOracle(dJson, r'\d', digit),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(_matchWithOracle(capDJson, r'\D', digit), isNull);
        }

        const nonAsciiDigitsAndNeighbors = <(String, int)>[
          ('/', 1),
          (':', 1),
          ('\u0660', 1), // Arabic-Indic 0
          ('\u0966', 1), // Devanagari 0
          ('\uFF10', 1), // Fullwidth 0
          ('\u{1D7CE}', 2), // Mathematical Bold Digit Zero
          ('\u{11DE0}', 2), // Unicode 17.0 Tolong Siki Digit Zero
        ];
        for (final (input, expectedLen) in nonAsciiDigitsAndNeighbors) {
          expect(_matchWithOracle(dJson, r'\d', input), isNull);
          expect(
            _matchWithOracle(capDJson, r'\D', input),
            equals(E2eIrMatch(ruleId: 0, start: 0, end: expectedLen)),
          );
        }
      },
    );

    test(
      'T2-F8-3: dot (.) rejects all 4 LineTerminators when dotAll: false and matches all 4 when dotAll: true',
      () {
        const inputs = <String>[
          '\n',
          '\r',
          '\u2028',
          '\u2029',
          '\u0085',
          'a',
          '😀',
        ];

        for (final unicode in const [true, false]) {
          for (final dotAll in const [false, true]) {
            final jsonStr = _compileSingleRegexpJson(
              '.',
              unicode: unicode,
              dotAll: dotAll,
            );
            for (final input in inputs) {
              final actual = _matchWithOracle(
                jsonStr,
                '.',
                input,
                unicode: unicode,
                dotAll: dotAll,
              );
              final isLineTerm =
                  input == '\n' ||
                  input == '\r' ||
                  input == '\u2028' ||
                  input == '\u2029';
              if (!dotAll && isLineTerm) {
                expect(actual, isNull);
              } else {
                final expectedEnd = (unicode && input == '😀') ? 2 : 1;
                expect(
                  actual,
                  equals(E2eIrMatch(ruleId: 0, start: 0, end: expectedEnd)),
                );
              }
            }
          }
        }
      },
    );

    test(
      'T2-F8-4: \\0 followed by non-digit, at end of pattern, and inside [...] matches NUL U+0000',
      () {
        const patterns = <String>[
          r'\0',
          r'\0a',
          r'\0_',
          r'a\0',
          r'[\0]',
          r'[\0a]',
        ];
        const inputs = <String>['\x00', '\x00a', '\x00_', 'a\x00', '0', '0a'];

        for (final unicode in const [true, false]) {
          for (final pattern in patterns) {
            final jsonStr = _compileSingleRegexpJson(pattern, unicode: unicode);
            for (final input in inputs) {
              _matchWithOracle(jsonStr, pattern, input, unicode: unicode);
            }
          }
        }

        final nulJson = _compileSingleRegexpJson(r'\0');
        expect(
          interpretJsonIrString(nulJson, '\x00', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(interpretJsonIrString(nulJson, '0', 0), isNull);
      },
    );

    test(
      r'T2-F8-5: multiLine: true ^ and $ across all 4 LineTerminators including CRLF ^\n',
      () {
        final mlStartA = _compileSingleRegexpJson('^a', multiLine: true);
        final slStartA = _compileSingleRegexpJson('^a', multiLine: false);
        final mlEndA = _compileSingleRegexpJson(r'a$', multiLine: true);
        final mlStartNl = _compileSingleRegexpJson(r'^\n', multiLine: true);

        for (final term in const ['\n', '\r', '\u2028', '\u2029']) {
          expect(
            _matchWithOracle(
              mlStartA,
              '^a',
              '${term}a',
              start: 1,
              multiLine: true,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 2)),
          );
          expect(
            _matchWithOracle(
              slStartA,
              '^a',
              '${term}a',
              start: 1,
              multiLine: false,
            ),
            isNull,
          );
          expect(
            _matchWithOracle(
              mlEndA,
              r'a$',
              'a$term',
              start: 0,
              multiLine: true,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
        }

        expect(
          _matchWithOracle(mlStartA, '^a', 'xa', start: 1, multiLine: true),
          isNull,
        );
        expect(
          _matchWithOracle(mlEndA, r'a$', 'ax', start: 0, multiLine: true),
          isNull,
        );
        expect(
          _matchWithOracle(mlEndA, r'a$', 'a\r\n', start: 0, multiLine: true),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );

        // ECMA-262 §22.2.2.6.1: NO CRLF suppression on ^ after \r before \n.
        expect(
          _matchWithOracle(
            mlStartNl,
            r'^\n',
            '\r\n',
            start: 1,
            multiLine: true,
          ),
          equals(const E2eIrMatch(ruleId: 0, start: 1, end: 2)),
        );
      },
    );

    test(
      'T2-F8-6: RulePattern.string with caseSensitive: false performs Unicode C+S case folding and rejects ß->SS',
      () {
        String compileStringCi(String literal, {bool unicode = true}) {
          final compiled = compileScanner(
            [
              RuleSpec(
                'lit',
                RulePattern.string(literal, caseSensitive: false),
              ),
            ],
            unicode: unicode,
            matchPolicy: re2.MatchPolicy.leftmostFirst,
          );
          final jsonStr = compiled.toJson(pretty: false);
          expectValidScannerIrJson(
            jsonStr,
            expectedRuleCount: 1,
            expectedUnicode: unicode,
          );
          return jsonStr;
        }

        expect(
          interpretJsonIrString(compileStringCi('s'), '\u017F', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(compileStringCi('k'), '\u212A', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        final sigmaJson = compileStringCi('\u03A3');
        expect(
          interpretJsonIrString(sigmaJson, '\u03C3', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(sigmaJson, '\u03C2', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIrString(compileStringCi('\u{10400}'), '\u{10428}', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
        expect(
          interpretJsonIrString(compileStringCi('\u{16EA0}'), '\u{16EBB}', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
        expect(
          interpretJsonIrString(compileStringCi('a.*+b'), 'A.*+B', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 5)),
        );

        // Simple C+S folding only: ß does NOT expand to "SS".
        expect(interpretJsonIrString(compileStringCi('\xDF'), 'SS', 0), isNull);
        // Under unicode: false, 's' does NOT fold to U+017F.
        expect(
          interpretJsonIrString(
            compileStringCi('s', unicode: false),
            '\u017F',
            0,
          ),
          isNull,
        );
      },
    );

    test(
      'T2-F8-7: corner syntax (empty [], negated [^], empty alternations, surrogate fusion, /iu \\b\\w+\\b)',
      () {
        // Empty class [] never matches (disable checkShadowing for empty-language rule).
        final emptyClassJson = _compileSingleRegexpJson(
          '[]',
          checkShadowing: false,
        );
        for (final input in const ['', 'a', '\n', '😀']) {
          expect(_matchWithOracle(emptyClassJson, '[]', input), isNull);
        }

        // Negated empty class [^] matches any code point including \n and astral emoji.
        final anyClassJson = _compileSingleRegexpJson('[^]');
        expect(
          _matchWithOracle(anyClassJson, '[^]', '\n'),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          _matchWithOracle(anyClassJson, '[^]', '😀'),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );

        // Empty alternation branches.
        final emptyFirst = _compileSingleRegexpJson(
          '|a',
          allowEmptyMatch: true,
        );
        final emptySecond = _compileSingleRegexpJson(
          'a|',
          allowEmptyMatch: true,
        );
        for (final input in const ['', 'a', 'b']) {
          _matchWithOracle(emptyFirst, '|a', input);
          _matchWithOracle(emptySecond, 'a|', input);
        }

        // Surrogate escape fusion vs non-fusion on trailing \uDE00.
        final fusedPlus = _compileSingleRegexpJson(
          r'\uD83D\uDE00+',
          unicode: true,
        );
        final legacyPlus = _compileSingleRegexpJson(
          r'\uD83D\uDE00+',
          unicode: false,
        );
        expect(
          _matchWithOracle(fusedPlus, r'\uD83D\uDE00+', '😀😀', unicode: true),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 4)),
        );
        expect(
          _matchWithOracle(
            fusedPlus,
            r'\uD83D\uDE00+',
            '\uD83D\uDE00\uDE00',
            unicode: true,
          ),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
        expect(
          _matchWithOracle(
            legacyPlus,
            r'\uD83D\uDE00+',
            '\uD83D\uDE00\uDE00',
            unicode: false,
          ),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
        );

        final fusedRange = _compileSingleRegexpJson(
          r'[\uD83D\uDE00-\uD83D\uDE05]',
          unicode: true,
        );
        expect(
          _matchWithOracle(
            fusedRange,
            r'[\uD83D\uDE00-\uD83D\uDE05]',
            '\u{1F603}',
            unicode: true,
          ),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );

        // /iu \b\w+\b and \B with U+017F / U+212A.
        final iuWord = _compileSingleRegexpJson(
          r'\b\w+\b',
          unicode: true,
          caseSensitive: false,
        );
        expect(
          _matchWithOracle(
            iuWord,
            r'\b\w+\b',
            '\u017F\u212A!',
            unicode: true,
            caseSensitive: false,
          ),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
        final iuNonWb = _compileSingleRegexpJson(
          r'\B',
          unicode: true,
          caseSensitive: false,
          allowEmptyMatch: true,
        );
        expect(
          _matchWithOracle(
            iuNonWb,
            r'\B',
            'a\u017F',
            start: 1,
            unicode: true,
            caseSensitive: false,
          ),
          equals(const E2eIrMatch(ruleId: 0, start: 1, end: 1)),
        );
      },
    );
  });

  // =========================================================================
  // Feature #9: Non-Regular Construct & Invalid Syntax Rejection (Boundary)
  // =========================================================================
  group(
    'Feature #9: Non-Regular Construct & Invalid Syntax Rejection (Boundary & Negative)',
    () {
      test(
        'T2-F9-1: octal escapes (\\1-\\7, \\07, \\00) rejected under both unicode: true and false',
        () {
          for (var d = 1; d <= 7; d++) {
            final pat = '\\$d';
            expectSourceSpanFormatException(
              () => parseRegex(pat, unicode: true),
              expectedOffset: 0,
            );
            expectSourceSpanFormatException(
              () => parseRegex(pat, unicode: false),
              expectedOffset: 0,
            );
          }

          expectSourceSpanFormatException(
            () => parseRegex(r'a\07', unicode: true),
            expectedOffset: 1,
          );
          expectSourceSpanFormatException(
            () => parseRegex(r'a\07', unicode: false),
            expectedOffset: 1,
          );
          expectSourceSpanFormatException(
            () => parseRegex(r'\00', unicode: true),
            expectedOffset: 0,
          );
        },
      );

      test(
        'T2-F9-2: duplicate capture names (sequential and ES2025 branch-scoped) rejected',
        () {
          _expectSpanErrorInRange(
            () => parseRegex('(?<x>a)(?<x>b)'),
            minOffset: 7,
            maxOffset: 10,
          );
          _expectSpanErrorInRange(
            () => parseRegex('(?<x>a)|(?<x>b)'),
            minOffset: 8,
            maxOffset: 11,
          );
          _expectSpanErrorInRange(
            () => parseRegex('(?<foo>a)(?<bar>b)(?<foo>c)'),
            minOffset: 18,
            maxOffset: 21,
          );
        },
      );

      test(
        'T2-F9-3: v-flag nested character class set operations rejected',
        () {
          _expectSpanErrorInOffsets(
            () => parseRegex('[[a-z]--[aeiou]]'),
            const {1, 6, 15},
          );
          _expectSpanErrorInOffsets(
            () => parseRegex('[[a-z]&&[a-f]]'),
            const {1, 6, 13},
          );
          _expectSpanErrorInOffsets(
            () => parseRegex('x[[a-z]--[aeiou]]'),
            const {2, 7, 16},
          );
        },
      );

      test(
        'T2-F9-4: quantifier min > max and > maxRepeat boundary (default 1000 and custom 10)',
        () {
          _expectSpanErrorInRange(
            () => parseRegex('a{5,2}'),
            minOffset: 0,
            maxOffset: 5,
          );
          _expectSpanErrorInRange(
            () => parseRegex('xy{10,3}'),
            minOffset: 1,
            maxOffset: 7,
          );
          _expectSpanErrorInRange(
            () => parseRegex('ab{1001}'),
            minOffset: 1,
            maxOffset: 7,
          );
          _expectSpanErrorInRange(
            () => parseRegex('ab{0,1001}'),
            minOffset: 1,
            maxOffset: 9,
          );
          _expectSpanErrorInRange(
            () => parseRegex('ab{1001,}'),
            minOffset: 1,
            maxOffset: 8,
          );
          _expectSpanErrorInRange(
            () => parseRegex('ab{11}', maxRepeat: 10),
            minOffset: 1,
            maxOffset: 5,
          );

          // Exact inclusive boundary controls must succeed.
          expect(parseRegex('a{1000}').spanEnd, equals(7));
          expect(parseRegex('a{1000,}').spanEnd, equals(8));
          expect(parseRegex('a{10}', maxRepeat: 10).spanEnd, equals(5));
        },
      );

      test(
        'T2-F9-5: unclosed group (, unclosed char class [, and unmatched ) rejected',
        () {
          _expectSpanErrorInOffsets(() => parseRegex('(abc'), const {0, 4});
          _expectSpanErrorInOffsets(() => parseRegex('x(abc'), const {1, 5});
          _expectSpanErrorInOffsets(() => parseRegex('[abc'), const {0, 4});
          _expectSpanErrorInOffsets(() => parseRegex('x[abc'), const {1, 5});
          expectSourceSpanFormatException(
            () => parseRegex('abc)'),
            expectedOffset: 3,
          );
        },
      );

      test(
        'T2-F9-6: reversed character class range and shorthand range endpoints rejected',
        () {
          _expectSpanErrorInRange(
            () => parseRegex('[z-a]'),
            minOffset: 0,
            maxOffset: 3,
          );
          _expectSpanErrorInRange(
            () => parseRegex('x[z-a]'),
            minOffset: 1,
            maxOffset: 4,
          );
          _expectSpanErrorInRange(
            () => parseRegex(r'[\d-a]', unicode: true),
            minOffset: 0,
            maxOffset: 5,
          );
          _expectSpanErrorInRange(
            () => parseRegex(r'[a-\d]', unicode: true),
            minOffset: 0,
            maxOffset: 5,
          );
        },
      );

      test(
        'T2-F9-7: nothing to repeat, invalid escapes, and invalid group names rejected',
        () {
          for (final pat in const ['*a', '+a', '?a', '{2}a']) {
            expectSourceSpanFormatException(
              () => parseRegex(pat),
              expectedOffset: 0,
            );
          }
          _expectSpanErrorInOffsets(() => parseRegex(r'\'), const {0, 1});
          expectSourceSpanFormatException(
            () => parseRegex('a**'),
            expectedOffset: 2,
          );
          expectSourceSpanFormatException(
            () => parseRegex('a+?+'),
            expectedOffset: 3,
          );
          expectSourceSpanFormatException(
            () => parseRegex('a|*b'),
            expectedOffset: 2,
          );

          _expectSpanErrorInRange(
            () => parseRegex('^*'),
            minOffset: 0,
            maxOffset: 1,
          );
          _expectSpanErrorInRange(
            () => parseRegex(r'a\-', unicode: true),
            minOffset: 1,
            maxOffset: 2,
          );
          _expectSpanErrorInRange(
            () => parseRegex(r'a\xZZ', unicode: true),
            minOffset: 1,
            maxOffset: 4,
          );
          _expectSpanErrorInRange(
            () => parseRegex(r'a\u{110000}', unicode: true),
            minOffset: 1,
            maxOffset: 10,
          );
          _expectSpanErrorInRange(
            () => parseRegex('(?<>a)'),
            minOffset: 0,
            maxOffset: 3,
          );
          _expectSpanErrorInRange(
            () => parseRegex('x(?<1a>a)'),
            minOffset: 1,
            maxOffset: 5,
          );
        },
      );

      test(
        'T2-F9-8: bare-\\r error patterns throw SourceSpanFormatException with valid span fields',
        () {
          // NOTE: Do NOT call e.toString() or e.span!.highlight() on bare-\r error
          // spans; upstream package:source_span 1.10.2 throws RangeError inside
          // Highlighter when a span ends directly after bare \r (0x0D) at col > 0.
          _expectSpanErrorInRange(
            () => parseRegex('\\\r', unicode: true),
            minOffset: 0,
            maxOffset: 1,
          );
          _expectSpanErrorInRange(
            () => parseRegex('a\\\r', unicode: true),
            minOffset: 1,
            maxOffset: 2,
          );
          _expectSpanErrorInRange(
            () => parseRegex('a\r(?!b)'),
            minOffset: 2,
            maxOffset: 4,
          );
          _expectSpanErrorInOffsets(
            () => parseRegex('a\r\\'),
            const {2, 3},
          );
        },
      );
    },
  );

  // =========================================================================
  // Feature #10: Exact ECMA-262 Case-Folding Algebra & UTF-16 Surrogates
  // =========================================================================
  group(
    'Feature #10: Exact ECMA-262 Case-Folding Algebra & UTF-16 Surrogates (Boundary & Negative)',
    () {
      test(
        'T2-F10-1: lone lead and trail surrogates never split paired surrogates under unicode: true',
        () {
          final dot = _compileSingleRegexpJson('.', unicode: true);
          final twoDots = _compileSingleRegexpJson('..', unicode: true);
          final leadLit = _compileSingleRegexpJson(r'\uD83D', unicode: true);
          final trailLit = _compileSingleRegexpJson(r'\uDE00', unicode: true);
          final notLead = _compileSingleRegexpJson(r'[^\uD83D]', unicode: true);
          final notTrail = _compileSingleRegexpJson(
            r'[^\uDE00]',
            unicode: true,
          );

          // .. rejects paired emoji but matches lone-surrogate pairs/sequences.
          expect(_matchWithOracle(twoDots, '..', '😀'), isNull);
          for (final input in const ['\uD83Da', '\uDE00a', '\uDE00\uD83D']) {
            expect(
              _matchWithOracle(twoDots, '..', input),
              equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
            );
          }

          // Single . matches lone lead and lone trail as 1 code unit.
          expect(
            _matchWithOracle(dot, '.', '\uD83D'),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(
            _matchWithOracle(dot, '.', '\uDE00'),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );

          // Lone lead guard (?![\uDC00-\uDFFF]).
          expect(_matchWithOracle(leadLit, r'\uD83D', '😀'), isNull);
          expect(
            _matchWithOracle(leadLit, r'\uD83D', '\uD83Da'),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(
            _matchWithOracle(leadLit, r'\uD83D', '\uD83D\uD83D'),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );

          // Lone trail guard (?<![\uD800-\uDBFF]).
          expect(_matchWithOracle(trailLit, r'\uDE00', '😀', start: 1), isNull);
          expect(
            _matchWithOracle(trailLit, r'\uDE00', '\uDE00a', start: 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(
            _matchWithOracle(trailLit, r'\uDE00', 'a\uDE00', start: 1),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 2)),
          );
          expect(
            _matchWithOracle(trailLit, r'\uDE00', '\uDE00\uDE00', start: 1),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 2)),
          );
          expect(
            _matchWithOracle(trailLit, r'\uDE00', '😀\uDE00', start: 2),
            equals(const E2eIrMatch(ruleId: 0, start: 2, end: 3)),
          );

          // Negated surrogate classes match full surrogate pair as [0..2] while rejecting lone surrogate.
          expect(
            _matchWithOracle(notLead, r'[^\uD83D]', '😀'),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(_matchWithOracle(notLead, r'[^\uD83D]', '\uD83D'), isNull);
          expect(_matchWithOracle(notLead, r'[^\uD83D]', '\uD83Da'), isNull);

          expect(
            _matchWithOracle(notTrail, r'[^\uDE00]', '😀', start: 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(
            _matchWithOracle(notTrail, r'[^\uDE00]', '😀', start: 1),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(_matchWithOracle(notTrail, r'[^\uDE00]', '\uDE00'), isNull);
          expect(_matchWithOracle(notTrail, r'[^\uDE00]', '\uDE00a'), isNull);
        },
      );

      test(
        'T2-F10-2: reluctant .+? on astral pairs and lone surrogates (unicode: true vs false)',
        () {
          final uJson = _compileSingleRegexpJson('.+?', unicode: true);
          final legacyJson = _compileSingleRegexpJson('.+?', unicode: false);

          expect(
            _matchWithOracle(uJson, '.+?', '😀', unicode: true),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(
            _matchWithOracle(uJson, '.+?', '😀a', unicode: true),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(
            _matchWithOracle(uJson, '.+?', '\uD83Da', unicode: true),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(
            _matchWithOracle(uJson, '.+?', '\uDE00a', unicode: true),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(
            _matchWithOracle(legacyJson, '.+?', '😀', unicode: false),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
        },
      );

      test(
        'T2-F10-3: ECMA-262 complement-vs-fold algebra under /iu (\\P{...} vs [^\\p{...}] vs \\W vs [^s]/[^k])',
        () {
          const probes = <String>[
            's',
            'S',
            '\u017F', // ſ
            'k',
            'K',
            '\u212A', // K
            'a',
            'A',
            '\u00DF', // ß
            '\u1E9E', // ẞ
            '\u00AA', // ª (caseless Lowercase)
            '\u00BA', // º (caseless Lowercase)
            '\uFB00', // ﬀ (caseless Lowercase)
            '0',
            '!',
            '\u00E9', // é
            '\u00C9', // É
            '\u{10400}', // 𐐀
            '\u{10428}', // 𐐨
            '😀',
            '\uD83D',
            '\uDE00',
          ];

          // Expected rejected subset for each pattern under /iu:
          const rejectedByPattern = <String, Set<String>>{
            // Complement-then-fold: Fold(complement(Lowercase)) rejects ONLY caseless lowercase.
            r'\P{Lowercase}': {'\u00AA', '\u00BA', '\uFB00'},
            // Fold-then-complement: complement(Fold(Lowercase)) rejects all 17 letters.
            r'[^\p{Lowercase}]': {
              's',
              'S',
              '\u017F',
              'k',
              'K',
              '\u212A',
              'a',
              'A',
              '\u00DF',
              '\u1E9E',
              '\u00AA',
              '\u00BA',
              '\uFB00',
              '\u00E9',
              '\u00C9',
              '\u{10400}',
              '\u{10428}',
            },
            // complement(Fold(complement(Lowercase))) matches ONLY caseless lowercase.
            r'[^\P{Lowercase}]': {
              's',
              'S',
              '\u017F',
              'k',
              'K',
              '\u212A',
              'a',
              'A',
              '\u00DF',
              '\u1E9E',
              '0',
              '!',
              '\u00E9',
              '\u00C9',
              '\u{10400}',
              '\u{10428}',
              '😀',
              '\uD83D',
              '\uDE00',
            },
            // Complement-then-fold: Fold(complement(ASCII)) includes s/S/ſ and k/K/K!
            r'\P{ASCII}': {'a', 'A', '0', '!'},
            // Fold-then-complement: complement(Fold(ASCII)) rejects s/S/ſ, k/K/K, a/A, 0, !.
            r'[^\p{ASCII}]': {
              's',
              'S',
              '\u017F',
              'k',
              'K',
              '\u212A',
              'a',
              'A',
              '0',
              '!',
            },
            // Fold-then-complement: \W rejects all word chars including ſ and K.
            r'\W': {'s', 'S', '\u017F', 'k', 'K', '\u212A', 'a', 'A', '0'},
            // Fold-then-complement: [^s] rejects s, S, ſ; [^k] rejects k, K, K.
            '[^s]': {'s', 'S', '\u017F'},
            '[^k]': {'k', 'K', '\u212A'},
          };

          for (final entry in rejectedByPattern.entries) {
            final pattern = entry.key;
            final expectedRejected = entry.value;
            final jsonStr = _compileSingleRegexpJson(
              pattern,
              unicode: true,
              caseSensitive: false,
            );

            for (final probe in probes) {
              final actual = _matchWithOracle(
                jsonStr,
                pattern,
                probe,
                unicode: true,
                caseSensitive: false,
              );
              if (expectedRejected.contains(probe)) {
                expect(
                  actual,
                  isNull,
                  reason: '$pattern /iu should reject $probe',
                );
              } else {
                expect(
                  actual,
                  equals(E2eIrMatch(ruleId: 0, start: 0, end: probe.length)),
                  reason: '$pattern /iu should match $probe',
                );
              }
            }
          }
        },
      );

      test(
        'T2-F10-4: astral range [\\u{1F600}-\\u{1F64F}] and negated [^\\u{1F600}-\\u{1F64F}] boundaries',
        () {
          const posPat = r'[\u{1F600}-\u{1F64F}]';
          const negPat = r'[^\u{1F600}-\u{1F64F}]';
          final posJson = _compileSingleRegexpJson(posPat, unicode: true);
          final negJson = _compileSingleRegexpJson(negPat, unicode: true);

          const cases = <(String, bool)>[
            ('\u{1F5FF}', false),
            ('😀', true),
            ('🙏', true),
            ('\u{1F650}', false),
            ('🚀', false),
            ('a', false),
            ('\uD83D', false),
            ('\uDE00', false),
          ];

          for (final (input, inRange) in cases) {
            final posActual = _matchWithOracle(
              posJson,
              posPat,
              input,
              unicode: true,
            );
            final negActual = _matchWithOracle(
              negJson,
              negPat,
              input,
              unicode: true,
            );
            if (inRange) {
              expect(
                posActual,
                equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
              );
              expect(negActual, isNull);
            } else {
              expect(posActual, isNull);
              expect(
                negActual,
                equals(E2eIrMatch(ruleId: 0, start: 0, end: input.length)),
              );
            }
          }
        },
      );

      test(
        'T2-F10-5: non-BMP Deseret case folding (U+10400 <-> U+10428) under /iu vs /u vs /i',
        () {
          const probes = <String>[
            '\u{10400}',
            '\u{10427}',
            '\u{10428}',
            '\u{1044F}',
            '\u{10450}',
            'a',
          ];

          final litIu = _compileSingleRegexpJson(
            r'\u{10400}',
            unicode: true,
            caseSensitive: false,
          );
          final litU = _compileSingleRegexpJson(
            r'\u{10400}',
            unicode: true,
            caseSensitive: true,
          );
          // In unicode: false, pass the literal UTF-16 character rather than \u{...}.
          final litLegacyI = _compileSingleRegexpJson(
            '\u{10400}',
            unicode: false,
            caseSensitive: false,
          );

          expect(
            _matchWithOracle(
              litIu,
              r'\u{10400}',
              '\u{10428}',
              unicode: true,
              caseSensitive: false,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(
            _matchWithOracle(
              litU,
              r'\u{10400}',
              '\u{10428}',
              unicode: true,
              caseSensitive: true,
            ),
            isNull,
          );
          expect(
            _matchWithOracle(
              litLegacyI,
              '\u{10400}',
              '\u{10428}',
              unicode: false,
              caseSensitive: false,
            ),
            isNull,
          );

          const posRange = r'[\u{10400}-\u{10427}]';
          const negRange = r'[^\u{10400}-\u{10427}]';
          final posRangeIu = _compileSingleRegexpJson(
            posRange,
            unicode: true,
            caseSensitive: false,
          );
          final negRangeIu = _compileSingleRegexpJson(
            negRange,
            unicode: true,
            caseSensitive: false,
          );

          for (final probe in probes) {
            _matchWithOracle(
              posRangeIu,
              posRange,
              probe,
              unicode: true,
              caseSensitive: false,
            );
            _matchWithOracle(
              negRangeIu,
              negRange,
              probe,
              unicode: true,
              caseSensitive: false,
            );
          }

          expect(
            interpretJsonIrString(posRangeIu, '\u{1044F}', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(interpretJsonIrString(posRangeIu, '\u{10450}', 0), isNull);
          expect(interpretJsonIrString(negRangeIu, '\u{10428}', 0), isNull);
          expect(
            interpretJsonIrString(negRangeIu, '\u{10450}', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
        },
      );

      test(
        'T2-F10-6: \\d/\\D/\\s/\\S stability and non-folding Turkish İ/ı under /iu and /i',
        () {
          for (final pat in const [r'\d', r'\D', r'\s', r'\S']) {
            final iuJson = _compileSingleRegexpJson(
              pat,
              unicode: true,
              caseSensitive: false,
            );
            for (final probe in const ['\u017F', '\u212A', '0', ' ', 'a']) {
              _matchWithOracle(
                iuJson,
                pat,
                probe,
                unicode: true,
                caseSensitive: false,
              );
            }
          }

          for (final unicode in const [true, false]) {
            final iJson = _compileSingleRegexpJson(
              'i',
              unicode: unicode,
              caseSensitive: false,
            );
            final capIJson = _compileSingleRegexpJson(
              'I',
              unicode: unicode,
              caseSensitive: false,
            );
            expect(
              _matchWithOracle(
                iJson,
                'i',
                '\u0130',
                unicode: unicode,
                caseSensitive: false,
              ),
              isNull,
            );
            expect(
              _matchWithOracle(
                iJson,
                'i',
                '\u0131',
                unicode: unicode,
                caseSensitive: false,
              ),
              isNull,
            );
            expect(
              _matchWithOracle(
                capIJson,
                'I',
                '\u0130',
                unicode: unicode,
                caseSensitive: false,
              ),
              isNull,
            );
            expect(
              _matchWithOracle(
                capIJson,
                'I',
                '\u0131',
                unicode: unicode,
                caseSensitive: false,
              ),
              isNull,
            );
          }
        },
      );
    },
  );

  // =========================================================================
  // Feature #11: Equivalence-Class Alphabet Partitioning (Boundary & Negative)
  // =========================================================================
  group('Feature #11: Equivalence-Class Alphabet Partitioning (Boundary & Negative)', () {
    test(
      'T2-F11-1: minimal catch-all and single-char alphabets vs compressed multi-script Unicode alphabet',
      () {
        // Lower bound: catch-all dotAll with unicode: false -> classCount == 2, 1 range.
        final catchAllJson = _compileSingleRegexpJson(
          '.',
          unicode: false,
          dotAll: true,
          matchPolicy: re2.MatchPolicy.longestMatch,
        );
        final catchAllIr = _decodeIr(catchAllJson);
        expect(_alphabetClassCount(catchAllIr), equals(2));
        expect(
          (catchAllIr['alphabet']! as Map<String, Object?>)['ranges']!
              as List<Object?>,
          hasLength(1),
        );

        // Single ASCII char -> classCount == 3, 3 ranges.
        final singleCharCompiled = compileScanner(
          const [RuleSpec('a', RulePattern.string('a'))],
          unicode: false,
        );
        final singleCharJson = singleCharCompiled.toJson();
        expectValidScannerIrJson(
          singleCharJson,
          expectedRuleCount: 1,
          expectedUnicode: false,
        );
        final singleCharIr = _decodeIr(singleCharJson);
        expect(_alphabetClassCount(singleCharIr), equals(3));
        expect(
          (singleCharIr['alphabet']! as Map<String, Object?>)['ranges']!
              as List<Object?>,
          hasLength(3),
        );

        // 5 disjoint Unicode scripts -> highly compressed classCount (< 512 vs 65,536 units).
        final multiScriptCompiled = compileScanner(
          const [
            RuleSpec('latin', RulePattern.regexp(r'\p{Script=Latin}+')),
            RuleSpec('greek', RulePattern.regexp(r'\p{Script=Greek}+')),
            RuleSpec('han', RulePattern.regexp(r'\p{Script=Han}+')),
            RuleSpec('hiragana', RulePattern.regexp(r'\p{Script=Hiragana}+')),
            RuleSpec('arabic', RulePattern.regexp(r'\p{Script=Arabic}+')),
          ],
          unicode: true,
        );
        final multiScriptJson = multiScriptCompiled.toJson();
        expectValidScannerIrJson(
          multiScriptJson,
          expectedRuleCount: 5,
          expectedUnicode: true,
        );
        final multiClassCount = _alphabetClassCount(_decodeIr(multiScriptJson));
        expect(multiClassCount, greaterThanOrEqualTo(6));
        expect(multiClassCount, lessThan(512));

        expect(
          interpretJsonIrString(multiScriptJson, 'Hello', 0)?.ruleId,
          equals(0),
        );
        expect(
          interpretJsonIrString(multiScriptJson, 'Αθήνα', 0)?.ruleId,
          equals(1),
        );
        expect(
          interpretJsonIrString(multiScriptJson, '漢字', 0)?.ruleId,
          equals(2),
        );
        expect(
          interpretJsonIrString(multiScriptJson, 'ひらがな', 0)?.ruleId,
          equals(3),
        );
        expect(
          interpretJsonIrString(multiScriptJson, 'مرحبا', 0)?.ruleId,
          equals(4),
        );
      },
    );

    test(
      'T2-F11-2: /iu \\b groups U+017F (ſ) and U+212A (K) into word-char class (contrasted with /u and /i)',
      () {
        final iuIr = _decodeIr(
          _compileSingleRegexpJson(
            r'\bx\b',
            unicode: true,
            caseSensitive: false,
          ),
        );
        final uIr = _decodeIr(
          _compileSingleRegexpJson(
            r'\bx\b',
            unicode: true,
            caseSensitive: true,
          ),
        );
        final iIr = _decodeIr(
          _compileSingleRegexpJson(
            r'\bx\b',
            unicode: false,
            caseSensitive: false,
          ),
        );

        // Under /iu ONLY: 0x017F and 0x212A join the word class ('0') and split from neighbors.
        final iuWord = _classifyFromAlphabet(iuIr, 0x0030);
        expect(_classifyFromAlphabet(iuIr, 0x017F), equals(iuWord));
        expect(
          _classifyFromAlphabet(iuIr, 0x017F),
          isNot(equals(_classifyFromAlphabet(iuIr, 0x017E))),
        );
        expect(
          _classifyFromAlphabet(iuIr, 0x017F),
          isNot(equals(_classifyFromAlphabet(iuIr, 0x0180))),
        );
        expect(_classifyFromAlphabet(iuIr, 0x212A), equals(iuWord));
        expect(
          _classifyFromAlphabet(iuIr, 0x212A),
          isNot(equals(_classifyFromAlphabet(iuIr, 0x2129))),
        );
        expect(
          _classifyFromAlphabet(iuIr, 0x212A),
          isNot(equals(_classifyFromAlphabet(iuIr, 0x212B))),
        );

        // Under /u and /i: 0x017F and 0x212A stay in the non-word class with their neighbors.
        for (final ir in [uIr, iIr]) {
          final word = _classifyFromAlphabet(ir, 0x0030);
          expect(_classifyFromAlphabet(ir, 0x017F), isNot(equals(word)));
          expect(
            _classifyFromAlphabet(ir, 0x017F),
            equals(_classifyFromAlphabet(ir, 0x017E)),
          );
          expect(
            _classifyFromAlphabet(ir, 0x017F),
            equals(_classifyFromAlphabet(ir, 0x0180)),
          );
          expect(_classifyFromAlphabet(ir, 0x212A), isNot(equals(word)));
          expect(
            _classifyFromAlphabet(ir, 0x212A),
            equals(_classifyFromAlphabet(ir, 0x2129)),
          );
          expect(
            _classifyFromAlphabet(ir, 0x212A),
            equals(_classifyFromAlphabet(ir, 0x212B)),
          );
        }
      },
    );

    test(
      'T2-F11-3: exhaustive 65,536-unit [0, 65536) coverage with zero overlaps and zero gaps',
      () {
        const pattern = r'[\x00-\x08\x7F\u0080\uD7FF\uE000\uFFFF]+|😀';

        for (final unicode in const [false, true]) {
          final jsonStr = _compileSingleRegexpJson(pattern, unicode: unicode);
          final ir = _decodeIr(jsonStr);
          final alphabet = ir['alphabet']! as Map<String, Object?>;
          final classCount = alphabet['classCount']! as int;
          final ranges = alphabet['ranges']! as List<Object?>;
          expect(alphabet['eofClass'], equals(0));

          final coverage = List<int>.filled(65536, 0);
          final seenClasses = <int>{0};
          for (final item in ranges) {
            final r = item! as Map<String, Object?>;
            final start = r['start']! as int;
            final end = r['end']! as int;
            final classId = r['classId']! as int;
            expect(classId, inInclusiveRange(1, classCount - 1));
            seenClasses.add(classId);
            for (var cu = start; cu < end; cu++) {
              coverage[cu]++;
            }
          }

          for (var cu = 0; cu < 65536; cu++) {
            expect(
              coverage[cu],
              equals(1),
              reason: 'unicode=$unicode codeUnit=0x${cu.toRadixString(16)}',
            );
          }
          expect(seenClasses, hasLength(classCount));

          for (final edgeCu in const [
            0x0000,
            0x0008,
            0x0009,
            0x007F,
            0x0080,
            0xD7FF,
            0xD800,
            0xD83D,
            0xDC00,
            0xDE00,
            0xDFFF,
            0xE000,
            0xFFFF,
          ]) {
            expect(
              _classifyFromAlphabet(ir, edgeCu),
              inInclusiveRange(1, classCount - 1),
            );
          }
        }
      },
    );

    test(
      'T2-F11-4: dotAll: false vs dotAll: true line-terminator boundary splits under unicode: false and true',
      () {
        final fT = _decodeIr(
          _compileSingleRegexpJson('.', unicode: false, dotAll: true),
        );
        final fF = _decodeIr(
          _compileSingleRegexpJson('.', unicode: false, dotAll: false),
        );
        final tT = _decodeIr(
          _compileSingleRegexpJson('.', unicode: true, dotAll: true),
        );
        final tF = _decodeIr(
          _compileSingleRegexpJson('.', unicode: true, dotAll: false),
        );

        // (unicode: false, dotAll: true) -> 2 classes.
        expect(_alphabetClassCount(fT), equals(2));
        for (final cu in const [0x0A, 0x0D, 0x2028, 0x2029, 0x41]) {
          expect(_classifyFromAlphabet(fT, cu), equals(1));
        }

        // (unicode: false, dotAll: false) -> 3 classes (eof, lineTerm, nonLineTerm).
        expect(_alphabetClassCount(fF), equals(3));
        final fFLt = _classifyFromAlphabet(fF, 0x0A);
        final fFOther = _classifyFromAlphabet(fF, 0x41);
        expect(fFLt, isNot(equals(fFOther)));
        for (final cu in const [0x0A, 0x0D, 0x2028, 0x2029]) {
          expect(_classifyFromAlphabet(fF, cu), equals(fFLt));
        }
        for (final cu in const [0x09, 0x0B, 0x0C, 0x0E, 0x2027, 0x202A]) {
          expect(_classifyFromAlphabet(fF, cu), equals(fFOther));
        }

        // (unicode: true, dotAll: true) -> 4 classes (eof, bmp, lead, trail).
        expect(_alphabetClassCount(tT), equals(4));
        final tTBmp = _classifyFromAlphabet(tT, 0x41);
        for (final cu in const [0x0A, 0x0D, 0x2028, 0x2029]) {
          expect(_classifyFromAlphabet(tT, cu), equals(tTBmp));
        }

        // (unicode: true, dotAll: false) -> 5 classes (eof, bmpNonTerm, lineTerm, lead, trail).
        expect(_alphabetClassCount(tF), equals(5));
        final tFBmp = _classifyFromAlphabet(tF, 0x41);
        final tFLt = _classifyFromAlphabet(tF, 0x0A);
        final tFLead = _classifyFromAlphabet(tF, 0xD800);
        final tFTrail = _classifyFromAlphabet(tF, 0xDC00);
        expect({tFBmp, tFLt, tFLead, tFTrail}, hasLength(4));
        for (final cu in const [0x0A, 0x0D, 0x2028, 0x2029]) {
          expect(_classifyFromAlphabet(tF, cu), equals(tFLt));
        }
      },
    );

    test(
      'T2-F11-5: multi-rule overlapping and nested character classes produce exact 7-partition alphabet',
      () {
        final compiled = compileScanner(
          const [
            RuleSpec('r0', RulePattern.regexp('[a-f]+')),
            RuleSpec('r1', RulePattern.regexp('[d-m]+')),
            RuleSpec('r2', RulePattern.regexp('[j-z]+')),
            RuleSpec('r3', RulePattern.regexp('[0-9a-z_]+')),
          ],
          unicode: false,
          matchPolicy: re2.MatchPolicy.longestMatch,
        );
        final jsonStr = compiled.toJson();
        expectValidScannerIrJson(
          jsonStr,
          expectedRuleCount: 4,
          expectedUnicode: false,
        );
        final ir = _decodeIr(jsonStr);

        expect(_alphabetClassCount(ir), equals(8));

        final pAC = _classifyFromAlphabet(ir, 0x61); // [a-c]
        final pDF = _classifyFromAlphabet(ir, 0x64); // [d-f]
        final pGI = _classifyFromAlphabet(ir, 0x67); // [g-i]
        final pJM = _classifyFromAlphabet(ir, 0x6A); // [j-m]
        final pNZ = _classifyFromAlphabet(ir, 0x6E); // [n-z]
        final pNum = _classifyFromAlphabet(ir, 0x30); // [0-9_]
        final pOther = _classifyFromAlphabet(ir, 0x21); // other

        expect({pAC, pDF, pGI, pJM, pNZ, pNum, pOther}, hasLength(7));
        expect(_classifyFromAlphabet(ir, 0x63), equals(pAC));
        expect(_classifyFromAlphabet(ir, 0x66), equals(pDF));
        expect(_classifyFromAlphabet(ir, 0x69), equals(pGI));
        expect(_classifyFromAlphabet(ir, 0x6D), equals(pJM));
        expect(_classifyFromAlphabet(ir, 0x7A), equals(pNZ));
        expect(_classifyFromAlphabet(ir, 0x39), equals(pNum));
        expect(_classifyFromAlphabet(ir, 0x5F), equals(pNum));

        expect(interpretJsonIrString(jsonStr, 'abc', 0)?.ruleId, equals(0));
        expect(interpretJsonIrString(jsonStr, 'def', 0)?.ruleId, equals(0));
        expect(interpretJsonIrString(jsonStr, 'ghi', 0)?.ruleId, equals(1));
        expect(interpretJsonIrString(jsonStr, 'jkl', 0)?.ruleId, equals(1));
        expect(interpretJsonIrString(jsonStr, 'xyz', 0)?.ruleId, equals(2));
        expect(interpretJsonIrString(jsonStr, '123', 0)?.ruleId, equals(3));
        expect(interpretJsonIrString(jsonStr, 'a_z', 0)?.ruleId, equals(3));
      },
    );

    test(
      'T2-F11-6: astral Unicode range continuity splitting reflected in alphabet ([\\u{1F600}-\\u{1F64F}])',
      () {
        const pattern = r'[\u{1F600}-\u{1F64F}]';
        final jsonStr = _compileSingleRegexpJson(pattern, unicode: true);
        final ir = _decodeIr(jsonStr);

        final lead = _classifyFromAlphabet(ir, 0xD83D);
        expect(lead, isNot(equals(_classifyFromAlphabet(ir, 0xD83C))));
        expect(lead, isNot(equals(_classifyFromAlphabet(ir, 0xD83E))));

        final trail = _classifyFromAlphabet(ir, 0xDE00);
        expect(_classifyFromAlphabet(ir, 0xDE4F), equals(trail));
        expect(trail, isNot(equals(_classifyFromAlphabet(ir, 0xDDFF))));
        expect(trail, isNot(equals(_classifyFromAlphabet(ir, 0xDE50))));

        expect(
          interpretJsonIrString(jsonStr, '😀', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
        expect(
          interpretJsonIrString(jsonStr, '🙏', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
        expect(interpretJsonIrString(jsonStr, '🚀', 0), isNull);
        expect(interpretJsonIrString(jsonStr, '\uD83D', 0), isNull);
      },
    );
  });

  // =========================================================================
  // Feature #12: Nullable Quantifier Bodies & ECMA-262 RepeatMatcher Semantics
  // =========================================================================
  group(
    'Feature #12: Nullable Quantifier Bodies & ECMA-262 RepeatMatcher Semantics (Boundary & Negative)',
    () {
      test(
        'T2-F12-1: inner-capture reset on optional zero-length and mandatory iterations',
        () {
          // ((a)?)* vs ((a)?)+
          final starJson = _compileSingleRegexpJson(
            '((a)?)*',
            allowEmptyMatch: true,
          );
          final plusJson = _compileSingleRegexpJson(
            '((a)?)+',
            allowEmptyMatch: true,
          );

          expect(
            _matchWithOracle(starJson, '((a)?)*', '')!.captures,
            equals(const <(int, int)?>[null, null]),
          );
          expect(
            _matchWithOracle(plusJson, '((a)?)+', '')!.captures,
            equals(const <(int, int)?>[(0, 0), null]),
          );
          expect(
            _matchWithOracle(plusJson, '((a)?)+', 'b')!.captures,
            equals(const <(int, int)?>[(0, 0), null]),
          );
          expect(
            _matchWithOracle(plusJson, '((a)?)+', 'a')!.captures,
            equals(const [(0, 1), (0, 1)]),
          );
          expect(
            _matchWithOracle(plusJson, '((a)?)+', 'aa')!.captures,
            equals(const [(1, 2), (1, 2)]),
          );

          // (?:(a)|b?)* clears group 1 whenever b-branch runs in a later iteration.
          const altPat = '(?:(a)|b?)*';
          final altJson = _compileSingleRegexpJson(
            altPat,
            allowEmptyMatch: true,
          );
          const altCases = <(String, int, List<(int, int)?>)>[
            ('', 0, [null]),
            ('c', 0, [null]),
            ('a', 1, [(0, 1)]),
            ('b', 1, [null]),
            ('ab', 2, [null]),
            ('aab', 3, [null]),
            ('ba', 2, [(1, 2)]),
            ('aba', 3, [(2, 3)]),
          ];
          for (final (input, end, caps) in altCases) {
            expect(
              _matchWithOracle(altJson, altPat, input),
              equals(E2eIrMatch(ruleId: 0, start: 0, end: end, captures: caps)),
            );
          }

          // ((a?)(b?))+ exact 3-group capture tuples.
          const pairPat = '((a?)(b?))+';
          final pairJson = _compileSingleRegexpJson(
            pairPat,
            allowEmptyMatch: true,
          );
          const pairCases = <(String, int, List<(int, int)?>)>[
            ('', 0, [(0, 0), (0, 0), (0, 0)]),
            ('c', 0, [(0, 0), (0, 0), (0, 0)]),
            ('a', 1, [(0, 1), (0, 1), (1, 1)]),
            ('b', 1, [(0, 1), (0, 0), (0, 1)]),
            ('ab', 2, [(0, 2), (0, 1), (1, 2)]),
            ('ba', 2, [(1, 2), (1, 2), (2, 2)]),
            ('aab', 3, [(1, 3), (1, 2), (2, 3)]),
            ('aba', 3, [(2, 3), (2, 3), (3, 3)]),
            ('abb', 3, [(2, 3), (2, 2), (2, 3)]),
          ];
          for (final (input, end, caps) in pairCases) {
            expect(
              _matchWithOracle(pairJson, pairPat, input),
              equals(E2eIrMatch(ruleId: 0, start: 0, end: end, captures: caps)),
            );
          }
        },
      );

      test('T2-F12-2: reluctant nullable loops standalone and with suffix', () {
        const standaloneInputs = <String>['', 'a', 'aa', 'b'];

        for (final pat in const ['(?:a?)*?', '(?:a|)*?']) {
          final jsonStr = _compileSingleRegexpJson(pat, allowEmptyMatch: true);
          for (final input in standaloneInputs) {
            expect(
              _matchWithOracle(jsonStr, pat, input),
              equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
            );
          }
        }

        for (final pat in const ['(a?)*?', '(a|)*?']) {
          final jsonStr = _compileSingleRegexpJson(pat, allowEmptyMatch: true);
          for (final input in standaloneInputs) {
            expect(
              _matchWithOracle(jsonStr, pat, input),
              equals(
                const E2eIrMatch(ruleId: 0, start: 0, end: 0, captures: [null]),
              ),
            );
          }
        }

        final lazyPlusJson = _compileSingleRegexpJson(
          '(a?)+?',
          allowEmptyMatch: true,
        );
        expect(
          _matchWithOracle(lazyPlusJson, '(a?)+?', ''),
          equals(
            const E2eIrMatch(ruleId: 0, start: 0, end: 0, captures: [(0, 0)]),
          ),
        );
        expect(
          _matchWithOracle(lazyPlusJson, '(a?)+?', 'b'),
          equals(
            const E2eIrMatch(ruleId: 0, start: 0, end: 0, captures: [(0, 0)]),
          ),
        );
        expect(
          _matchWithOracle(lazyPlusJson, '(a?)+?', 'a'),
          equals(
            const E2eIrMatch(ruleId: 0, start: 0, end: 1, captures: [(0, 1)]),
          ),
        );
        expect(
          _matchWithOracle(lazyPlusJson, '(a?)+?', 'aa'),
          equals(
            const E2eIrMatch(ruleId: 0, start: 0, end: 1, captures: [(0, 1)]),
          ),
        );

        // Suffix-driven reluctant nullable loops.
        final suffixA = _compileSingleRegexpJson('((a)?)*?a');
        for (final input in const ['a', 'aa', 'aaa']) {
          expect(
            _matchWithOracle(suffixA, '((a)?)*?a', input),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 1,
                captures: [null, null],
              ),
            ),
          );
        }
        expect(_matchWithOracle(suffixA, '((a)?)*?a', 'b'), isNull);

        final suffixB = _compileSingleRegexpJson('((a)?)*?b');
        expect(
          _matchWithOracle(suffixB, '((a)?)*?b', 'b'),
          equals(
            const E2eIrMatch(
              ruleId: 0,
              start: 0,
              end: 1,
              captures: [null, null],
            ),
          ),
        );
        expect(
          _matchWithOracle(suffixB, '((a)?)*?b', 'ab'),
          equals(
            const E2eIrMatch(
              ruleId: 0,
              start: 0,
              end: 2,
              captures: [(0, 1), (0, 1)],
            ),
          ),
        );
        expect(
          _matchWithOracle(suffixB, '((a)?)*?b', 'aab'),
          equals(
            const E2eIrMatch(
              ruleId: 0,
              start: 0,
              end: 3,
              captures: [(1, 2), (1, 2)],
            ),
          ),
        );
        expect(_matchWithOracle(suffixB, '((a)?)*?b', 'aa'), isNull);
      });

      test(
        'T2-F12-3: bounded {0,3} and {2,4} greedy and reluctant nullable loops with mandatory-iteration capture resets',
        () {
          const p03 = '(?:(a)?){0,3}';
          final j03 = _compileSingleRegexpJson(p03, allowEmptyMatch: true);
          for (final (input, end, caps) in const [
            ('', 0, <(int, int)?>[null]),
            ('b', 0, <(int, int)?>[null]),
            ('a', 1, <(int, int)?>[(0, 1)]),
            ('aaa', 3, <(int, int)?>[(2, 3)]),
            ('aaaa', 3, <(int, int)?>[(2, 3)]),
          ]) {
            expect(
              _matchWithOracle(j03, p03, input),
              equals(E2eIrMatch(ruleId: 0, start: 0, end: end, captures: caps)),
            );
          }

          // Mandatory 2nd iteration resets inner capture to null on 'a'!
          const p24 = '(?:(a)?){2,4}';
          final j24 = _compileSingleRegexpJson(p24, allowEmptyMatch: true);
          for (final (input, end, caps) in const [
            ('', 0, <(int, int)?>[null]),
            ('a', 1, <(int, int)?>[null]),
            ('aa', 2, <(int, int)?>[(1, 2)]),
            ('aaaa', 4, <(int, int)?>[(3, 4)]),
            ('aaaaa', 4, <(int, int)?>[(3, 4)]),
          ]) {
            expect(
              _matchWithOracle(j24, p24, input),
              equals(E2eIrMatch(ruleId: 0, start: 0, end: end, captures: caps)),
            );
          }

          // Outer group records empty span (1, 1) on 2nd mandatory iteration for 'a'!
          const pNested24 = '((a)?){2,4}';
          final jNested24 = _compileSingleRegexpJson(
            pNested24,
            allowEmptyMatch: true,
          );
          for (final (input, end, caps) in const [
            ('', 0, <(int, int)?>[(0, 0), null]),
            ('a', 1, <(int, int)?>[(1, 1), null]),
            ('aa', 2, <(int, int)?>[(1, 2), (1, 2)]),
          ]) {
            expect(
              _matchWithOracle(jNested24, pNested24, input),
              equals(E2eIrMatch(ruleId: 0, start: 0, end: end, captures: caps)),
            );
          }

          // ((a?)(b?)){2,3} on 'ab': 1st iter eats 'ab', 2nd mandatory iter resets all 3 to (2, 2)!
          const pPair23 = '((a?)(b?)){2,3}';
          final jPair23 = _compileSingleRegexpJson(
            pPair23,
            allowEmptyMatch: true,
          );
          for (final (input, end, caps) in const [
            ('', 0, <(int, int)?>[(0, 0), (0, 0), (0, 0)]),
            ('a', 1, <(int, int)?>[(1, 1), (1, 1), (1, 1)]),
            ('b', 1, <(int, int)?>[(1, 1), (1, 1), (1, 1)]),
            ('ab', 2, <(int, int)?>[(2, 2), (2, 2), (2, 2)]),
            ('ba', 2, <(int, int)?>[(1, 2), (1, 2), (2, 2)]),
            ('aab', 3, <(int, int)?>[(1, 3), (1, 2), (2, 3)]),
          ]) {
            expect(
              _matchWithOracle(jPair23, pPair23, input),
              equals(E2eIrMatch(ruleId: 0, start: 0, end: end, captures: caps)),
            );
          }

          // Reluctant bounded {2,4}? and {2,4}?b.
          const pLazy24 = '(a?){2,4}?';
          final jLazy24 = _compileSingleRegexpJson(
            pLazy24,
            allowEmptyMatch: true,
          );
          for (final (input, end, caps) in const [
            ('', 0, <(int, int)?>[(0, 0)]),
            ('a', 1, <(int, int)?>[(1, 1)]),
            ('aa', 2, <(int, int)?>[(1, 2)]),
            ('aaa', 2, <(int, int)?>[(1, 2)]),
          ]) {
            expect(
              _matchWithOracle(jLazy24, pLazy24, input),
              equals(E2eIrMatch(ruleId: 0, start: 0, end: end, captures: caps)),
            );
          }

          const pLazy24b = '(a?){2,4}?b';
          final jLazy24b = _compileSingleRegexpJson(pLazy24b);
          for (final (input, end, caps) in const [
            ('b', 1, <(int, int)?>[(0, 0)]),
            ('ab', 2, <(int, int)?>[(1, 1)]),
            ('aab', 3, <(int, int)?>[(1, 2)]),
            ('aaaab', 5, <(int, int)?>[(3, 4)]),
          ]) {
            expect(
              _matchWithOracle(jLazy24b, pLazy24b, input),
              equals(E2eIrMatch(ruleId: 0, start: 0, end: end, captures: caps)),
            );
          }
          expect(_matchWithOracle(jLazy24b, pLazy24b, 'aaaaab'), isNull);
        },
      );

      test(
        'T2-F12-4: trailing lookahead r1(?=r2) records matchEndReg on variable-length r1 and preserves lookahead captures',
        () {
          void expectHasMatchEndReg(String jsonStr, String pattern) {
            final ir = _decodeIr(jsonStr);
            final regCount = ir['registerCount']! as int;
            final rule0 =
                (ir['rules']! as List<Object?>)[0]! as Map<String, Object?>;
            final matchEndReg = rule0['matchEndReg'];
            expect(
              matchEndReg,
              isA<int>(),
              reason: '$pattern must record matchEndReg for variable-length r1',
            );
            expect(matchEndReg! as int, inInclusiveRange(0, regCount - 1));
          }

          final j1 = _compileSingleRegexpJson('(?:a|ab)(?=c)');
          expectHasMatchEndReg(j1, '(?:a|ab)(?=c)');
          expect(
            _matchWithOracle(j1, '(?:a|ab)(?=c)', 'ac'),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(
            _matchWithOracle(j1, '(?:a|ab)(?=c)', 'abc'),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(_matchWithOracle(j1, '(?:a|ab)(?=c)', 'ab'), isNull);

          final j2 = _compileSingleRegexpJson('(a|ab)(?=c)');
          expectHasMatchEndReg(j2, '(a|ab)(?=c)');
          expect(
            _matchWithOracle(j2, '(a|ab)(?=c)', 'abc'),
            equals(
              const E2eIrMatch(ruleId: 0, start: 0, end: 2, captures: [(0, 2)]),
            ),
          );

          final j3 = _compileSingleRegexpJson('a+(?=b+)');
          expectHasMatchEndReg(j3, 'a+(?=b+)');
          expect(
            _matchWithOracle(j3, 'a+(?=b+)', 'aabbb'),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(_matchWithOracle(j3, 'a+(?=b+)', 'a'), isNull);

          // Lookahead capture extends past match.end: match [0..2], group 2 at (2, 5).
          final j4 = _compileSingleRegexpJson('(a+)(?=(b+))');
          expectHasMatchEndReg(j4, '(a+)(?=(b+))');
          expect(
            _matchWithOracle(j4, '(a+)(?=(b+))', 'aabbb'),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 2,
                captures: [(0, 2), (2, 5)],
              ),
            ),
          );
          expect(_matchWithOracle(j4, '(a+)(?=(b+))', 'a'), isNull);

          // Overlapping r1/r2 alphabets: (a+)(?=a+) and (a+)(?=ab).
          final j5 = _compileSingleRegexpJson('(a+)(?=a+)');
          expectHasMatchEndReg(j5, '(a+)(?=a+)');
          expect(_matchWithOracle(j5, '(a+)(?=a+)', 'a'), isNull);
          expect(
            _matchWithOracle(j5, '(a+)(?=a+)', 'aaaa'),
            equals(
              const E2eIrMatch(ruleId: 0, start: 0, end: 3, captures: [(0, 3)]),
            ),
          );

          final j6 = _compileSingleRegexpJson('(a+)(?=ab)');
          expectHasMatchEndReg(j6, '(a+)(?=ab)');
          expect(_matchWithOracle(j6, '(a+)(?=ab)', 'ab'), isNull);
          expect(
            _matchWithOracle(j6, '(a+)(?=ab)', 'aaab'),
            equals(
              const E2eIrMatch(ruleId: 0, start: 0, end: 2, captures: [(0, 2)]),
            ),
          );

          final j7 = _compileSingleRegexpJson(
            '((?:a|ab)*)(?=c)',
            allowEmptyMatch: true,
          );
          expectHasMatchEndReg(j7, '((?:a|ab)*)(?=c)');
          expect(
            _matchWithOracle(j7, '((?:a|ab)*)(?=c)', 'c'),
            equals(
              const E2eIrMatch(ruleId: 0, start: 0, end: 0, captures: [(0, 0)]),
            ),
          );
          expect(
            _matchWithOracle(j7, '((?:a|ab)*)(?=c)', 'abac'),
            equals(
              const E2eIrMatch(ruleId: 0, start: 0, end: 3, captures: [(0, 3)]),
            ),
          );
        },
      );

      test(
        'T2-F12-5: nested quantifiers with alternation and empty branches',
        () {
          for (final pat in const [
            '(?:|a|ab)*c',
            '(?:a|ab|)*c',
            '(?:|a|ab)+c',
          ]) {
            final jsonStr = _compileSingleRegexpJson(pat);
            for (final (input, expectedEnd) in const [
              ('c', 1),
              ('ac', 2),
              ('abc', 3),
              ('abac', 4),
              ('aababc', 6),
            ]) {
              expect(
                _matchWithOracle(jsonStr, pat, input),
                equals(E2eIrMatch(ruleId: 0, start: 0, end: expectedEnd)),
              );
            }
            expect(_matchWithOracle(jsonStr, pat, 'ab'), isNull);
          }

          for (final pat in const ['(|a|ab)*c', '(a|ab|)*c']) {
            final jsonStr = _compileSingleRegexpJson(pat);
            for (final (input, expectedEnd, expectedCaps) in const [
              ('c', 1, <(int, int)?>[null]),
              ('ac', 2, <(int, int)?>[(0, 1)]),
              ('abc', 3, <(int, int)?>[(0, 2)]),
              ('abac', 4, <(int, int)?>[(2, 3)]),
              ('aababc', 6, <(int, int)?>[(3, 5)]),
            ]) {
              expect(
                _matchWithOracle(jsonStr, pat, input),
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
            expect(_matchWithOracle(jsonStr, pat, 'ab'), isNull);
          }
        },
      );

      test(
        'T2-F12-6: leftmostFirst vs longestMatch divergence on fixed-length lookahead (?:a|aa)(?=a) and nullable reluctant a*?(?=a)',
        () {
          // Part A: Fixed-length trailing lookahead where competing branches
          // finish at distinct total scanned lengths (2 vs 3), so
          // closureLeftmostDfs diverges cleanly between leftmostFirst
          // (stack.clear() at pos 2 -> [0..1]) and longestMatch (branch 2
          // advances to pos 3 -> [0..2]).
          const laPattern = '(?:a|aa)(?=a)';
          final laLfJson = _compileSingleRegexpJson(
            laPattern,
            matchPolicy: re2.MatchPolicy.leftmostFirst,
          );
          final laLmJson = _compileSingleRegexpJson(
            laPattern,
            matchPolicy: re2.MatchPolicy.longestMatch,
          );

          expect(_matchWithOracle(laLfJson, laPattern, 'a'), isNull);
          expect(interpretJsonIrString(laLmJson, 'a', 0), isNull);

          expect(
            _matchWithOracle(laLfJson, laPattern, 'aa'),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(
            interpretJsonIrString(laLmJson, 'aa', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );

          expect(
            _matchWithOracle(laLfJson, laPattern, 'aaa'),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(
            interpretJsonIrString(laLmJson, 'aaa', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );

          expect(
            _matchWithOracle(laLfJson, laPattern, 'aaaa'),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(
            interpretJsonIrString(laLmJson, 'aaaa', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );

          // Part B: Nullable reluctant body + trailing lookahead where each
          // extra iteration scans a strictly greater length: leftmostFirst
          // stops at the first accepting skip ([0..0]), while longestMatch
          // continues scanning to maximize the match end ([0..k-1]).
          const nullableLaPattern = 'a*?(?=a)';
          final nullableLfJson = _compileSingleRegexpJson(
            nullableLaPattern,
            matchPolicy: re2.MatchPolicy.leftmostFirst,
            allowEmptyMatch: true,
          );
          final nullableLmJson = _compileSingleRegexpJson(
            nullableLaPattern,
            matchPolicy: re2.MatchPolicy.longestMatch,
            allowEmptyMatch: true,
          );

          expect(
            _matchWithOracle(nullableLfJson, nullableLaPattern, ''),
            isNull,
          );
          expect(interpretJsonIrString(nullableLmJson, '', 0), isNull);

          expect(
            _matchWithOracle(nullableLfJson, nullableLaPattern, 'a'),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
          );
          expect(
            interpretJsonIrString(nullableLmJson, 'a', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
          );

          expect(
            _matchWithOracle(nullableLfJson, nullableLaPattern, 'aa'),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
          );
          expect(
            interpretJsonIrString(nullableLmJson, 'aa', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );

          expect(
            _matchWithOracle(nullableLfJson, nullableLaPattern, 'aaa'),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
          );
          expect(
            interpretJsonIrString(nullableLmJson, 'aaa', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );

          expect(
            _matchWithOracle(nullableLfJson, nullableLaPattern, 'aaaa'),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
          );
          expect(
            interpretJsonIrString(nullableLmJson, 'aaaa', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
          );
        },
      );
    },
  );

  // =========================================================================
  // Feature #13: Match Policies & Context-Sensitive Matching (Boundary)
  // =========================================================================
  group(
    'Feature #13: Match Policies & Context-Sensitive Matching (Boundary & Negative)',
    () {
      test(
        'T2-F13-1: sticky OptionallyStepBackToLeadSurrogate (step-back, fallback, both-fail, and /iu combined)',
        () {
          final dot = _compileSingleRegexpJson(
            '.',
            unicode: true,
            dotAll: false,
          );
          final dotAll = _compileSingleRegexpJson(
            '.',
            unicode: true,
            dotAll: true,
          );
          final soi = _compileSingleRegexpJson(
            '^',
            unicode: true,
            allowEmptyMatch: true,
          );
          final bol = _compileSingleRegexpJson(
            '^',
            unicode: true,
            multiLine: true,
            allowEmptyMatch: true,
          );
          final wb = _compileSingleRegexpJson(
            r'\b',
            unicode: true,
            allowEmptyMatch: true,
          );
          final nwb = _compileSingleRegexpJson(
            r'\B',
            unicode: true,
            allowEmptyMatch: true,
          );
          final trail = _compileSingleRegexpJson(r'\uDE00', unicode: true);
          final deseretIu = _compileSingleRegexpJson(
            r'\u{10400}',
            unicode: true,
            caseSensitive: false,
          );
          final wbIu = _compileSingleRegexpJson(
            r'\b',
            unicode: true,
            caseSensitive: false,
            allowEmptyMatch: true,
          );
          final nwbIu = _compileSingleRegexpJson(
            r'\B',
            unicode: true,
            caseSensitive: false,
            allowEmptyMatch: true,
          );

          // Step-back succeeds.
          expect(
            _matchWithOracle(dot, '.', '😀', start: 1),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(
            _matchWithOracle(dotAll, '.', '😀', start: 1, dotAll: true),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(
            _matchWithOracle(dot, '.', 'a😀', start: 2),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 3)),
          );
          expect(
            _matchWithOracle(dot, '.', '\uD83D😀', start: 2),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 3)),
          );
          expect(
            _matchWithOracle(soi, '^', '😀', start: 1),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
          );
          expect(
            _matchWithOracle(bol, '^', '\n😀', start: 2, multiLine: true),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 1)),
          );
          expect(
            _matchWithOracle(wb, r'\b', 'a😀', start: 2),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 1)),
          );
          expect(
            _matchWithOracle(
              deseretIu,
              r'\u{10400}',
              '\u{10428}',
              start: 1,
              caseSensitive: false,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );

          // Step-back fails, falls back to start via afterLeadSurrogate.
          expect(
            _matchWithOracle(nwb, r'\B', 'a😀', start: 2),
            equals(const E2eIrMatch(ruleId: 0, start: 2, end: 2)),
          );

          // Both fail for lone trail inside pair (contrast with real lone trail).
          expect(_matchWithOracle(trail, r'\uDE00', '😀', start: 1), isNull);
          expect(
            _matchWithOracle(trail, r'\uDE00', 'a\uDE00', start: 1),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 2)),
          );

          // Combined /iu word-boundary + sticky surrogate step-back & fallback.
          for (final prefix in const ['\u017F', '\u212A']) {
            final input = '$prefix😀';
            expect(
              _matchWithOracle(
                wbIu,
                r'\b',
                input,
                start: 2,
                caseSensitive: false,
              ),
              equals(const E2eIrMatch(ruleId: 0, start: 1, end: 1)),
            );
            expect(
              _matchWithOracle(
                nwbIu,
                r'\B',
                input,
                start: 2,
                caseSensitive: false,
              ),
              equals(const E2eIrMatch(ruleId: 0, start: 2, end: 2)),
            );
          }
        },
      );

      test(
        'T2-F13-2: stickySurrogateStepBack: false vs true behavioral contrast (unicode: true vs false)',
        () {
          final dotU = _compileSingleRegexpJson(
            '.',
            unicode: true,
            dotAll: true,
          );
          final soiU = _compileSingleRegexpJson(
            '^',
            unicode: true,
            allowEmptyMatch: true,
          );
          final emptyU = _compileSingleRegexpJson(
            '',
            unicode: true,
            allowEmptyMatch: true,
          );
          final wbU = _compileSingleRegexpJson(
            r'\b',
            unicode: true,
            allowEmptyMatch: true,
          );
          final dotLegacy = _compileSingleRegexpJson('.', unicode: false);
          final trailLegacy = _compileSingleRegexpJson(
            r'\uDE00',
            unicode: false,
          );

          expect(
            interpretJsonIrString(dotU, '😀', 1, stickySurrogateStepBack: true),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(
            interpretJsonIrString(
              dotU,
              '😀',
              1,
              stickySurrogateStepBack: false,
            ),
            isNull,
          );

          expect(
            interpretJsonIrString(soiU, '😀', 1, stickySurrogateStepBack: true),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
          );
          expect(
            interpretJsonIrString(
              soiU,
              '😀',
              1,
              stickySurrogateStepBack: false,
            ),
            isNull,
          );

          expect(
            interpretJsonIrString(
              emptyU,
              '😀',
              1,
              stickySurrogateStepBack: true,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
          );
          expect(
            interpretJsonIrString(
              emptyU,
              '😀',
              1,
              stickySurrogateStepBack: false,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 1)),
          );

          expect(
            interpretJsonIrString(wbU, 'a😀', 2, stickySurrogateStepBack: true),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 1)),
          );
          expect(
            interpretJsonIrString(
              wbU,
              'a😀',
              2,
              stickySurrogateStepBack: false,
            ),
            isNull,
          );

          // Under unicode: false, step-back never triggers regardless of flag.
          expect(
            interpretJsonIrString(
              dotLegacy,
              '😀',
              1,
              stickySurrogateStepBack: true,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 2)),
          );
          expect(
            interpretJsonIrString(
              dotLegacy,
              '😀',
              1,
              stickySurrogateStepBack: false,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 2)),
          );
          expect(
            interpretJsonIrString(
              trailLegacy,
              '😀',
              1,
              stickySurrogateStepBack: true,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 2)),
          );
          expect(
            interpretJsonIrString(
              trailLegacy,
              '😀',
              1,
              stickySurrogateStepBack: false,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 2)),
          );
        },
      );

      test(
        'T2-F13-3: longestMatch competing trailing lookahead rules effective-end resolution and candRule <= bestRule tie-breaking',
        () {
          // Case A1: plain rule with longer effective end beats lookahead scanning further, in BOTH orders.
          final a1Fwd = compileScanner(
            const [
              RuleSpec('la', RulePattern.regexp('a(?=b[cd]e)')),
              RuleSpec('plain', RulePattern.regexp('abc')),
            ],
            matchPolicy: re2.MatchPolicy.longestMatch,
          ).toJson();
          final a1Rev = compileScanner(
            const [
              RuleSpec('plain', RulePattern.regexp('abc')),
              RuleSpec('la', RulePattern.regexp('a(?=b[cd]e)')),
            ],
            matchPolicy: re2.MatchPolicy.longestMatch,
          ).toJson();
          expectValidScannerIrJson(
            a1Fwd,
            expectedRuleCount: 2,
            expectedMatchPolicy: 'longestMatch',
          );
          expectValidScannerIrJson(
            a1Rev,
            expectedRuleCount: 2,
            expectedMatchPolicy: 'longestMatch',
          );

          expect(
            interpretJsonIrString(a1Fwd, 'abce', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 3)),
          );
          expect(
            interpretJsonIrString(a1Fwd, 'abde', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(
            interpretJsonIrString(a1Rev, 'abce', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
          );
          expect(
            interpretJsonIrString(a1Rev, 'abde', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 1)),
          );

          // Case A2: two competing lookahead rules where longer effective end (2) beats longer lookahead scan (pos 4), in BOTH orders.
          final a2Fwd = compileScanner(
            const [
              RuleSpec('la2', RulePattern.regexp('ab(?=c)')),
              RuleSpec('la1', RulePattern.regexp('a(?=b[cd]d)')),
            ],
            matchPolicy: re2.MatchPolicy.longestMatch,
          ).toJson();
          final a2Rev = compileScanner(
            const [
              RuleSpec('la1', RulePattern.regexp('a(?=b[cd]d)')),
              RuleSpec('la2', RulePattern.regexp('ab(?=c)')),
            ],
            matchPolicy: re2.MatchPolicy.longestMatch,
          ).toJson();
          expectValidScannerIrJson(
            a2Fwd,
            expectedRuleCount: 2,
            expectedMatchPolicy: 'longestMatch',
          );
          expectValidScannerIrJson(
            a2Rev,
            expectedRuleCount: 2,
            expectedMatchPolicy: 'longestMatch',
          );

          expect(
            interpretJsonIrString(a2Fwd, 'abcd', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(
            interpretJsonIrString(a2Fwd, 'abdd', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 1)),
          );
          expect(
            interpretJsonIrString(a2Rev, 'abcd', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 2)),
          );
          expect(
            interpretJsonIrString(a2Rev, 'abdd', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );

          // Case B: equal effective end tie-breaking across BOTH declaration orders (unshadowed).
          final b1 = compileScanner(
            const [
              RuleSpec('la', RulePattern.regexp('ab(?=cd)')),
              RuleSpec('plain', RulePattern.regexp('ab')),
            ],
            matchPolicy: re2.MatchPolicy.longestMatch,
          ).toJson();
          expect(
            interpretJsonIrString(b1, 'abcd', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(
            interpretJsonIrString(b1, 'abx', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 2)),
          );

          final b2 = compileScanner(
            const [
              RuleSpec('plain', RulePattern.regexp('ab')),
              RuleSpec('la', RulePattern.regexp('a[bc](?=cd)')),
            ],
            matchPolicy: re2.MatchPolicy.longestMatch,
          ).toJson();
          expect(
            interpretJsonIrString(b2, 'abcd', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(
            interpretJsonIrString(b2, 'accd', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 2)),
          );
          expect(
            interpretJsonIrString(b2, 'abx', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );

          final b3Fwd = compileScanner(
            const [
              RuleSpec('cd', RulePattern.regexp('a(?=b[cd])')),
              RuleSpec('de', RulePattern.regexp('a(?=b[de])')),
            ],
            matchPolicy: re2.MatchPolicy.longestMatch,
          ).toJson();
          final b3Rev = compileScanner(
            const [
              RuleSpec('de', RulePattern.regexp('a(?=b[de])')),
              RuleSpec('cd', RulePattern.regexp('a(?=b[cd])')),
            ],
            matchPolicy: re2.MatchPolicy.longestMatch,
          ).toJson();
          expect(
            interpretJsonIrString(b3Fwd, 'abd', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(
            interpretJsonIrString(b3Rev, 'abd', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );

          // Case C: same-rule greedy trailing-lookahead requires candRule <= bestRule (not <).
          final sameRuleSingle = _compileSingleRegexpJson(
            '(a+)(?=(b+))',
            matchPolicy: re2.MatchPolicy.longestMatch,
          );
          final sameRuleMulti = compileScanner(
            const [
              RuleSpec('laCap', RulePattern.regexp('(a+)(?=(b+))')),
              RuleSpec('other', RulePattern.string('x')),
            ],
            matchPolicy: re2.MatchPolicy.longestMatch,
          ).toJson();
          expectValidScannerIrJson(
            sameRuleMulti,
            expectedRuleCount: 2,
            expectedMatchPolicy: 'longestMatch',
          );

          const expectedGreedyLa = E2eIrMatch(
            ruleId: 0,
            start: 0,
            end: 2,
            captures: [(0, 2), (2, 5)],
          );
          expect(
            interpretJsonIrString(sameRuleSingle, 'aabbb', 0),
            equals(expectedGreedyLa),
          );
          expect(
            interpretJsonIrString(sameRuleMulti, 'aabbb', 0),
            equals(expectedGreedyLa),
          );
        },
      );

      test(
        r'T2-F13-4: multiLine: true ^ and $ at start > 0 across all 4 line terminators, mid-CRLF, and EOF-after-terminator',
        () {
          final mlCaret = _compileSingleRegexpJson(
            '^',
            multiLine: true,
            allowEmptyMatch: true,
          );
          final slCaret = _compileSingleRegexpJson(
            '^',
            multiLine: false,
            allowEmptyMatch: true,
          );
          final mlCaretA = _compileSingleRegexpJson('^a', multiLine: true);
          final mlCaretNl = _compileSingleRegexpJson(r'^\n', multiLine: true);
          final mlDollar = _compileSingleRegexpJson(
            r'$',
            multiLine: true,
            allowEmptyMatch: true,
          );
          final slDollar = _compileSingleRegexpJson(
            r'$',
            multiLine: false,
            allowEmptyMatch: true,
          );
          final mlADollar = _compileSingleRegexpJson(r'a$', multiLine: true);

          for (final term in const ['\n', '\r', '\u2028', '\u2029']) {
            // After line terminator in middle of string.
            expect(
              _matchWithOracle(
                mlCaretA,
                '^a',
                '${term}a',
                start: 1,
                multiLine: true,
              ),
              equals(const E2eIrMatch(ruleId: 0, start: 1, end: 2)),
            );
            // At EOF immediately after line terminator.
            expect(
              _matchWithOracle(
                mlCaret,
                '^',
                'a$term',
                start: 2,
                multiLine: true,
              ),
              equals(const E2eIrMatch(ruleId: 0, start: 2, end: 2)),
            );
            expect(
              _matchWithOracle(
                slCaret,
                '^',
                'a$term',
                start: 2,
                multiLine: false,
              ),
              isNull,
            );

            // Before line terminator.
            expect(
              _matchWithOracle(
                mlDollar,
                r'$',
                'a${term}b',
                start: 1,
                multiLine: true,
              ),
              equals(const E2eIrMatch(ruleId: 0, start: 1, end: 1)),
            );
            expect(
              _matchWithOracle(
                slDollar,
                r'$',
                'a${term}b',
                start: 1,
                multiLine: false,
              ),
              isNull,
            );
            expect(
              _matchWithOracle(
                mlADollar,
                r'a$',
                'a$term',
                start: 0,
                multiLine: true,
              ),
              equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
            );
          }

          // Mid-CRLF: 'a\r\nb' at offset 2 sits directly after \r before \n -> ^ matches!
          expect(
            _matchWithOracle(mlCaret, '^', 'a\r\nb', start: 2, multiLine: true),
            equals(const E2eIrMatch(ruleId: 0, start: 2, end: 2)),
          );
          expect(
            _matchWithOracle(
              mlCaretNl,
              r'^\n',
              '\r\n',
              start: 1,
              multiLine: true,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 2)),
          );
          expect(
            _matchWithOracle(mlCaretA, '^a', ' a', start: 1, multiLine: true),
            isNull,
          );
          expect(
            _matchWithOracle(mlCaretA, '^a', '\ta', start: 1, multiLine: true),
            isNull,
          );
          expect(
            _matchWithOracle(mlADollar, r'a$', 'a', start: 0, multiLine: true),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(
            _matchWithOracle(mlADollar, r'a$', 'ab', start: 0, multiLine: true),
            isNull,
          );
        },
      );

      test(
        'T2-F13-5: /iu \\b and \\B after U+017F (ſ) and U+212A (K) at start > 0 via self-contained JSON IR',
        () {
          final iuWbA = _compileSingleRegexpJson(
            r'\ba',
            unicode: true,
            caseSensitive: false,
          );
          final iuNwbA = _compileSingleRegexpJson(
            r'\Ba',
            unicode: true,
            caseSensitive: false,
          );
          final iuWbBang = _compileSingleRegexpJson(
            r'\b!',
            unicode: true,
            caseSensitive: false,
          );
          final iuWb = _compileSingleRegexpJson(
            r'\b',
            unicode: true,
            caseSensitive: false,
            allowEmptyMatch: true,
          );
          final iuNwb = _compileSingleRegexpJson(
            r'\B',
            unicode: true,
            caseSensitive: false,
            allowEmptyMatch: true,
          );

          // Verify /iu at start > 0 WITHOUT overriding unicodeIgnoreCaseWordBoundary.
          expect(
            _matchWithOracle(
              iuWbA,
              r'\ba',
              '\u017Fa',
              start: 1,
              caseSensitive: false,
            ),
            isNull,
          );
          expect(
            _matchWithOracle(
              iuWbA,
              r'\ba',
              '\u212Aa',
              start: 1,
              caseSensitive: false,
            ),
            isNull,
          );
          expect(
            _matchWithOracle(
              iuNwbA,
              r'\Ba',
              '\u017Fa',
              start: 1,
              caseSensitive: false,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 2)),
          );
          expect(
            _matchWithOracle(
              iuNwbA,
              r'\Ba',
              '\u212Aa',
              start: 1,
              caseSensitive: false,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 2)),
          );
          expect(
            _matchWithOracle(
              iuWbBang,
              r'\b!',
              '\u017F!',
              start: 1,
              caseSensitive: false,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 2)),
          );
          expect(
            _matchWithOracle(
              iuWbBang,
              r'\b!',
              '\u212A!',
              start: 1,
              caseSensitive: false,
            ),
            equals(const E2eIrMatch(ruleId: 0, start: 1, end: 2)),
          );

          for (final (input, start) in const [
            ('\u017F', 0),
            ('\u017F', 1),
            ('\u212A', 1),
            ('a\u017F', 1),
            ('!\u017F', 1),
            ('\u017F\u212A', 1),
            ('\u017F\u017F', 1),
            ('\u212A\u212A', 1),
          ]) {
            _matchWithOracle(
              iuWb,
              r'\b',
              input,
              start: start,
              caseSensitive: false,
            );
            _matchWithOracle(
              iuNwb,
              r'\B',
              input,
              start: start,
              caseSensitive: false,
            );
          }

          // Contrast with /u (caseSensitive: true) and /i (unicode: false): ſ and K are NOT word chars.
          for (final (unicode, caseSensitive) in const [
            (true, true),
            (false, false),
          ]) {
            final wbA = _compileSingleRegexpJson(
              r'\ba',
              unicode: unicode,
              caseSensitive: caseSensitive,
            );
            final nwbA = _compileSingleRegexpJson(
              r'\Ba',
              unicode: unicode,
              caseSensitive: caseSensitive,
            );
            for (final input in const ['\u017Fa', '\u212Aa']) {
              expect(
                _matchWithOracle(
                  wbA,
                  r'\ba',
                  input,
                  start: 1,
                  unicode: unicode,
                  caseSensitive: caseSensitive,
                ),
                equals(const E2eIrMatch(ruleId: 0, start: 1, end: 2)),
              );
              expect(
                _matchWithOracle(
                  nwbA,
                  r'\Ba',
                  input,
                  start: 1,
                  unicode: unicode,
                  caseSensitive: caseSensitive,
                ),
                isNull,
              );
            }
          }
        },
      );

      test(
        'T2-F13-6: longestMatch vs leftmostFirst policy divergence and mixed-flag multi-rule scanner',
        () {
          // Part A: Identical patterns diverge predictably across MatchPolicy.
          final altLf = _compileSingleRegexpJson(
            'a|ab|abc',
            matchPolicy: re2.MatchPolicy.leftmostFirst,
          );
          final altLm = _compileSingleRegexpJson(
            'a|ab|abc',
            matchPolicy: re2.MatchPolicy.longestMatch,
          );
          expect(
            _matchWithOracle(altLf, 'a|ab|abc', 'abc'),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(
            interpretJsonIrString(altLm, 'abc', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
          );

          final relLf = _compileSingleRegexpJson(
            'a+?',
            matchPolicy: re2.MatchPolicy.leftmostFirst,
          );
          final relLm = _compileSingleRegexpJson(
            'a+?',
            matchPolicy: re2.MatchPolicy.longestMatch,
          );
          expect(
            _matchWithOracle(relLf, 'a+?', 'aaa'),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(
            interpretJsonIrString(relLm, 'aaa', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
          );

          // Part B: Mixed-flag multi-rule longestMatch scanner (multiLine + caseSensitive + dotAll).
          final mixedCompiled = compileScanner(
            const [
              RuleSpec(
                'lineComment',
                RulePattern.regexp(r'^#[^\n\r\u2028\u2029]*', multiLine: true),
              ),
              RuleSpec(
                'kw',
                RulePattern.regexp('select', caseSensitive: false),
              ),
              RuleSpec(
                'strLit',
                RulePattern.regexp(r'"(?:\\.|[^"\\])*"', dotAll: true),
              ),
              RuleSpec('ident', RulePattern.regexp(r'[a-zA-Z_]\w*')),
              RuleSpec('ws', RulePattern.regexp(r'\s+')),
            ],
            matchPolicy: re2.MatchPolicy.longestMatch,
          );
          final mixedJson = mixedCompiled.toJson();
          expectValidScannerIrJson(
            mixedJson,
            expectedRuleCount: 5,
            expectedMatchPolicy: 'longestMatch',
          );

          const source = '\n# hdr\nSeLeCt "a\\\nb" selectMore';
          final tokens = <(int, String)>[];
          var pos = 0;
          while (pos < source.length) {
            final m = interpretJsonIrString(mixedJson, source, pos);
            expect(m, isNotNull, reason: 'Expected token at offset $pos');
            tokens.add((m!.ruleId, m.text(source)));
            pos = m.end;
          }

          expect(
            tokens,
            equals(const [
              (4, '\n'),
              (0, '# hdr'),
              (4, '\n'),
              (1, 'SeLeCt'),
              (4, ' '),
              (2, '"a\\\nb"'),
              (4, ' '),
              (3, 'selectMore'),
            ]),
          );
        },
      );
    },
  );
}
