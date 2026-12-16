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

/// Tier 3 opaque-box E2E test suite: 42 cross-feature pairwise combination
/// tests across 8 interaction groups covering 100% of Features #1–#24.
@Timeout(Duration(minutes: 4))
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:re2dart/compiler.dart';
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';
import 'package:test/test.dart';

import 'e2e_helpers.dart';

const _jsonMarker = '__RE2DART_T3_JSON__';

void main() {
  // =========================================================================
  // Group 1 — Flags × Captures × Quantifiers (5 tests)
  // =========================================================================
  group('Group 1 — Flags x Captures x Quantifiers', () {
    test(
      'T3.1.1: caseSensitive: false + optional named captures + reluctant quantifiers (/iu)',
      () {
        const pattern =
            r'(?<open><[a-z]+>)(?<opt>\[[a-z]+\])?(?<body>.*?)(?<close></[a-z]+>)';
        final json = _compileSingleJson(
          pattern,
          unicode: true,
          caseSensitive: false,
        );

        final cases = <(String, (int, int)?, Map<String, String?>?)>[
          (
            '<DIV>[Attr]Hello</div></DIV>',
            (0, 22),
            <String, String?>{
              'open': '<DIV>',
              'opt': '[Attr]',
              'body': 'Hello',
              'close': '</div>',
            },
          ),
          (
            '<Span>a<b>c</SPAN></span>',
            (0, 18),
            <String, String?>{
              'open': '<Span>',
              'opt': null,
              'body': 'a<b>c',
              'close': '</SPAN>',
            },
          ),
          (
            '<P></p>',
            (0, 7),
            <String, String?>{
              'open': '<P>',
              'opt': null,
              'body': '',
              'close': '</p>',
            },
          ),
          ('<B>[X]unclosed', null, null),
          (
            '<\u017Fpan>[\u212Aey]ok</SPAN>',
            (0, 20),
            <String, String?>{
              'open': '<\u017Fpan>',
              'opt': '[\u212Aey]',
              'body': 'ok',
              'close': '</SPAN>',
            },
          ),
        ];

        for (final c in cases) {
          final actual = interpretJsonIrString(json, c.$1, 0);
          expectMatchesRegExpOracle(
            pattern,
            c.$1,
            0,
            actual,
            unicode: true,
            caseSensitive: false,
          );
          if (c.$2 == null) {
            expect(actual, isNull, reason: 'Expected no match for ${c.$1}');
          } else {
            expect(actual, isNotNull, reason: 'Expected match for ${c.$1}');
            expect((actual!.start, actual.end), equals(c.$2));
            for (final entry in c.$3!.entries) {
              expect(
                actual.namedCaptureText(c.$1, entry.key),
                equals(entry.value),
                reason: 'Capture ${entry.key} mismatch on ${c.$1}',
              );
            }
          }
        }
      },
    );

    test(
      'T3.1.2: dotAll: true vs dotAll: false + multi-line comments + named captures across all line terminators',
      () {
        const pattern = r'/\*(?<body>.*?)\*/';
        final jsonDotAll = _compileSingleJson(
          pattern,
          unicode: true,
          dotAll: true,
        );
        final jsonNoDotAll = _compileSingleJson(
          pattern,
          unicode: true,
          dotAll: false,
        );

        const multi =
            '/*line1\nline2\r\nline3\u2028line4\u2029end*/trailing/*second*/';
        final mDotAll = interpretJsonIrString(jsonDotAll, multi, 0);
        expectMatchesRegExpOracle(
          pattern,
          multi,
          0,
          mDotAll,
          unicode: true,
          dotAll: true,
        );
        expect(mDotAll, isNotNull);
        expect((mDotAll!.start, mDotAll.end), equals((0, 32)));
        expect(
          mDotAll.namedCaptureText(multi, 'body'),
          equals('line1\nline2\r\nline3\u2028line4\u2029end'),
        );

        final mNoDotAll = interpretJsonIrString(jsonNoDotAll, multi, 0);
        expectMatchesRegExpOracle(
          pattern,
          multi,
          0,
          mNoDotAll,
          unicode: true,
          dotAll: false,
        );
        expect(mNoDotAll, isNull);

        for (final singleTerm in <String>[
          '/*a\u2028b*/',
          '/*a\u2029b*/',
          '/*a\rb*/',
        ]) {
          final yes = interpretJsonIrString(jsonDotAll, singleTerm, 0);
          expectMatchesRegExpOracle(
            pattern,
            singleTerm,
            0,
            yes,
            unicode: true,
            dotAll: true,
          );
          expect(yes, isNotNull);
          expect((yes!.start, yes.end), equals((0, 7)));

          final no = interpretJsonIrString(jsonNoDotAll, singleTerm, 0);
          expectMatchesRegExpOracle(
            pattern,
            singleTerm,
            0,
            no,
            unicode: true,
            dotAll: false,
          );
          expect(no, isNull);
        }

        const twoLines = '/*ok*/\n/*next*/';
        for (final pair in <(int, int, int, String)>[
          (0, 0, 6, 'ok'),
          (7, 7, 15, 'next'),
        ]) {
          final yes = interpretJsonIrString(jsonDotAll, twoLines, pair.$1);
          final no = interpretJsonIrString(jsonNoDotAll, twoLines, pair.$1);
          expectMatchesRegExpOracle(
            pattern,
            twoLines,
            pair.$1,
            yes,
            unicode: true,
            dotAll: true,
          );
          expectMatchesRegExpOracle(
            pattern,
            twoLines,
            pair.$1,
            no,
            unicode: true,
            dotAll: false,
          );
          expect(yes, equals(no));
          expect((yes!.start, yes.end), equals((pair.$2, pair.$3)));
          expect(yes.namedCaptureText(twoLines, 'body'), equals(pair.$4));
        }
      },
    );

    test(
      'T3.1.3: multiLine: true vs multiLine: false + ^/\$ + named captures across all line terminators',
      () {
        const pattern = r'^(?<key>[a-z]+)=(?<val>[^\r\n\u2028\u2029]*)$';
        final jsonMl = _compileSingleJson(
          pattern,
          unicode: true,
          multiLine: true,
        );
        final jsonSl = _compileSingleJson(
          pattern,
          unicode: true,
          multiLine: false,
        );

        const input = 'a=1\nb=2\rc=3\r\nd=4\u2028e=5\u2029f=';
        final expectedMl = <int, (int, int, String, String)?>{
          0: (0, 3, 'a', '1'),
          1: null,
          4: (4, 7, 'b', '2'),
          8: (8, 11, 'c', '3'),
          12: null,
          13: (13, 16, 'd', '4'),
          17: (17, 20, 'e', '5'),
          21: (21, 23, 'f', ''),
        };

        for (final entry in expectedMl.entries) {
          final off = entry.key;
          final exp = entry.value;

          final mMl = interpretJsonIrString(jsonMl, input, off);
          expectMatchesRegExpOracle(
            pattern,
            input,
            off,
            mMl,
            unicode: true,
            multiLine: true,
          );
          if (exp == null) {
            expect(mMl, isNull, reason: 'multiLine @ $off');
          } else {
            expect(mMl, isNotNull, reason: 'multiLine @ $off');
            expect((mMl!.start, mMl.end), equals((exp.$1, exp.$2)));
            expect(mMl.namedCaptureText(input, 'key'), equals(exp.$3));
            expect(mMl.namedCaptureText(input, 'val'), equals(exp.$4));
          }

          final mSl = interpretJsonIrString(jsonSl, input, off);
          expectMatchesRegExpOracle(
            pattern,
            input,
            off,
            mSl,
            unicode: true,
            multiLine: false,
          );
          expect(
            mSl,
            isNull,
            reason: 'single-line should reject multiline input @ $off',
          );
        }

        const singleLine = 'k=v';
        final mlSingle = interpretJsonIrString(jsonMl, singleLine, 0);
        final slSingle = interpretJsonIrString(jsonSl, singleLine, 0);
        expectMatchesRegExpOracle(
          pattern,
          singleLine,
          0,
          mlSingle,
          unicode: true,
          multiLine: true,
        );
        expectMatchesRegExpOracle(
          pattern,
          singleLine,
          0,
          slSingle,
          unicode: true,
          multiLine: false,
        );
        expect((mlSingle!.start, mlSingle.end), equals((0, 3)));
        expect((slSingle!.start, slSingle.end), equals((0, 3)));
      },
    );

    test(
      'T3.1.4: unicode: true vs unicode: false + astral emoji & lone surrogate captures + sticky step-back',
      () {
        const patternA = r'(?<first>.)(?<rest>.+?)';
        final jsonAU = _compileSingleJson(
          patternA,
          unicode: true,
          dotAll: true,
        );
        final jsonAL = _compileSingleJson(
          patternA,
          unicode: false,
          dotAll: true,
        );

        const emojiX = '\u{1F600}x';
        final mAU1 = interpretJsonIrString(jsonAU, emojiX, 0);
        expectMatchesRegExpOracle(
          patternA,
          emojiX,
          0,
          mAU1,
          unicode: true,
          dotAll: true,
        );
        expect((mAU1!.start, mAU1.end), equals((0, 3)));
        expect(mAU1.namedCaptures['first'], equals((0, 2)));
        expect(mAU1.namedCaptures['rest'], equals((2, 3)));

        final mAL1 = interpretJsonIrString(jsonAL, emojiX, 0);
        expectMatchesRegExpOracle(
          patternA,
          emojiX,
          0,
          mAL1,
          unicode: false,
          dotAll: true,
        );
        expect((mAL1!.start, mAL1.end), equals((0, 2)));
        expect(mAL1.namedCaptures['first'], equals((0, 1)));
        expect(mAL1.namedCaptures['rest'], equals((1, 2)));

        const emojiOnly = '\u{1F600}';
        final mAU2 = interpretJsonIrString(jsonAU, emojiOnly, 0);
        expectMatchesRegExpOracle(
          patternA,
          emojiOnly,
          0,
          mAU2,
          unicode: true,
          dotAll: true,
        );
        expect(mAU2, isNull);

        final mAL2 = interpretJsonIrString(jsonAL, emojiOnly, 0);
        expectMatchesRegExpOracle(
          patternA,
          emojiOnly,
          0,
          mAL2,
          unicode: false,
          dotAll: true,
        );
        expect((mAL2!.start, mAL2.end), equals((0, 2)));
        expect(mAL2.namedCaptures['first'], equals((0, 1)));
        expect(mAL2.namedCaptures['rest'], equals((1, 2)));

        for (final lone in <String>['\uD83Da', '\uDE00a']) {
          final u = interpretJsonIrString(jsonAU, lone, 0);
          final l = interpretJsonIrString(jsonAL, lone, 0);
          expectMatchesRegExpOracle(
            patternA,
            lone,
            0,
            u,
            unicode: true,
            dotAll: true,
          );
          expectMatchesRegExpOracle(
            patternA,
            lone,
            0,
            l,
            unicode: false,
            dotAll: true,
          );
          expect((u!.start, u.end), equals((0, 2)));
          expect((l!.start, l.end), equals((0, 2)));
        }

        const patternB = r'(?<ch>.)';
        final jsonBU = _compileSingleJson(
          patternB,
          unicode: true,
          dotAll: true,
        );
        final jsonBL = _compileSingleJson(
          patternB,
          unicode: false,
          dotAll: true,
        );

        final stepBackU = interpretJsonIrString(jsonBU, emojiOnly, 1);
        expectMatchesRegExpOracle(
          patternB,
          emojiOnly,
          1,
          stepBackU,
          unicode: true,
          dotAll: true,
        );
        expect((stepBackU!.start, stepBackU.end), equals((0, 2)));
        expect(stepBackU.namedCaptures['ch'], equals((0, 2)));

        final noStepL = interpretJsonIrString(jsonBL, emojiOnly, 1);
        expectMatchesRegExpOracle(
          patternB,
          emojiOnly,
          1,
          noStepL,
          unicode: false,
          dotAll: true,
        );
        expect((noStepL!.start, noStepL.end), equals((1, 2)));
        expect(noStepL.namedCaptures['ch'], equals((1, 2)));
      },
    );

    test(
      'T3.1.5: nullable quantifier bodies x caseSensitive: false x leftmostFirst',
      () {
        void verifyCase(
          String pattern,
          List<(String, (int, int)?, Map<String, String?>?)> inputs, {
          bool unicode = true,
        }) {
          final json = _compileSingleJson(
            pattern,
            unicode: unicode,
            caseSensitive: false,
            matchPolicy: MatchPolicy.leftmostFirst,
            allowEmptyMatch: true,
          );
          for (final c in inputs) {
            final actual = interpretJsonIrString(json, c.$1, 0);
            expectMatchesRegExpOracle(
              pattern,
              c.$1,
              0,
              actual,
              unicode: unicode,
              caseSensitive: false,
            );
            if (c.$2 == null) {
              expect(actual, isNull, reason: '$pattern on ${c.$1}');
            } else {
              expect(actual, isNotNull, reason: '$pattern on ${c.$1}');
              expect((actual!.start, actual.end), equals(c.$2));
              for (final entry in c.$3!.entries) {
                expect(
                  actual.namedCaptureText(c.$1, entry.key),
                  equals(entry.value),
                  reason: '$pattern capture ${entry.key} on ${c.$1}',
                );
              }
            }
          }
        }

        verifyCase(
          r'(?:(?<opt>a)?)*',
          <(String, (int, int)?, Map<String, String?>?)>[
            ('', (0, 0), <String, String?>{'opt': null}),
            ('A', (0, 1), <String, String?>{'opt': 'A'}),
            ('aA', (0, 2), <String, String?>{'opt': 'A'}),
            ('aAb', (0, 2), <String, String?>{'opt': 'A'}),
            ('b', (0, 0), <String, String?>{'opt': null}),
          ],
        );

        verifyCase(
          r'(?:(?<x>a)?)+',
          <(String, (int, int)?, Map<String, String?>?)>[
            ('', (0, 0), <String, String?>{'x': null}),
            ('A', (0, 1), <String, String?>{'x': 'A'}),
            ('aA', (0, 2), <String, String?>{'x': 'A'}),
            ('b', (0, 0), <String, String?>{'x': null}),
          ],
        );

        const altCases = <(String, (int, int)?, Map<String, String?>?)>[
          ('c', (0, 1), <String, String?>{'a': null, 'b': ''}),
          ('Ac', (0, 2), <String, String?>{'a': 'A', 'b': null}),
          ('ABc', (0, 3), <String, String?>{'a': null, 'b': 'B'}),
          ('aBc', (0, 3), <String, String?>{'a': null, 'b': 'B'}),
          ('aaC', (0, 3), <String, String?>{'a': 'a', 'b': null}),
        ];
        verifyCase(r'(?:(?<a>a)|(?<b>b?))+c', altCases, unicode: true);
        verifyCase(r'(?:(?<a>a)|(?<b>b?))+c', altCases, unicode: false);

        verifyCase(
          r'(?:(?<p>a)|(?<q>))+(?<tail>z)',
          <(String, (int, int)?, Map<String, String?>?)>[
            ('z', (0, 1), <String, String?>{'p': null, 'q': '', 'tail': 'z'}),
            ('Az', (0, 2), <String, String?>{'p': 'A', 'q': null, 'tail': 'z'}),
            (
              'aAZ',
              (0, 3),
              <String, String?>{'p': 'A', 'q': null, 'tail': 'Z'},
            ),
            ('aA', null, null),
          ],
        );
      },
    );
  });

  // =========================================================================
  // Group 2 — Unicode 17.0 × Case-Folding × Assertions (5 tests)
  // =========================================================================
  group('Group 2 — Unicode 17.0 x Case-Folding x Assertions', () {
    test(
      'T3.2.1: \\p{L} + /iu on U+017F (ſ) and U+212A (K) + \\b/\\B word boundary transitions',
      () {
        const p1 = r'\b(?<word>\p{L}+)\b';
        final j1 = _compileSingleJson(p1, unicode: true, caseSensitive: false);
        final p1Cases = <(String, int, (int, int)?, String?)>[
          ('\u017F', 0, (0, 1), '\u017F'),
          ('\u212A', 0, (0, 1), '\u212A'),
          ('a\u017Fb', 0, (0, 3), 'a\u017Fb'),
          ('\u017F1', 0, null, null),
          ('\u212A_', 0, null, null),
          ('\u03B1\u017F\u03A9', 0, null, null),
          ('\u03B1\u017F\u03A9', 1, (1, 2), '\u017F'),
        ];
        for (final c in p1Cases) {
          final actual = interpretJsonIrString(j1, c.$1, c.$2);
          expectMatchesRegExpOracle(
            p1,
            c.$1,
            c.$2,
            actual,
            unicode: true,
            caseSensitive: false,
          );
          if (c.$3 == null) {
            expect(actual, isNull, reason: '$p1 on ${c.$1}@${c.$2}');
          } else {
            expect((actual!.start, actual.end), equals(c.$3));
            expect(actual.namedCaptureText(c.$1, 'word'), equals(c.$4));
          }
        }

        const p2 = r'\B(?<mid>s|k)\B';
        final j2 = _compileSingleJson(p2, unicode: true, caseSensitive: false);
        final p2Cases = <(String, int, (int, int)?)>[
          ('a\u017Fb', 1, (1, 2)),
          ('a\u212Ab', 1, (1, 2)),
          ('\u017Fk', 0, null),
          ('\u017Fk', 1, null),
          ('\u212As', 1, null),
          ('\u03B1\u017F\u03B1', 1, null),
          ('\u017F', 0, null),
        ];
        for (final c in p2Cases) {
          final actual = interpretJsonIrString(j2, c.$1, c.$2);
          expectMatchesRegExpOracle(
            p2,
            c.$1,
            c.$2,
            actual,
            unicode: true,
            caseSensitive: false,
          );
          expect(
            actual == null ? null : (actual.start, actual.end),
            equals(c.$3),
          );
        }

        for (final tc in <(String, String, int, (int, int)?)>[
          (r'\Ba', '\u017Fa', 1, (1, 2)),
          (r'\Bb', '\u212Ab', 1, (1, 2)),
          (r'\ba', '\u017Fa', 1, null),
        ]) {
          final j = _compileSingleJson(
            tc.$1,
            unicode: true,
            caseSensitive: false,
          );
          final actual = interpretJsonIrString(j, tc.$2, tc.$3);
          expectMatchesRegExpOracle(
            tc.$1,
            tc.$2,
            tc.$3,
            actual,
            unicode: true,
            caseSensitive: false,
          );
          expect(
            actual == null ? null : (actual.start, actual.end),
            equals(tc.$4),
          );
        }
      },
    );

    test(
      'T3.2.2: \\p{Script=Han} / \\p{Emoji} / Unicode 17.0 \\p{Script=Beria_Erfe} + astral surrogate pairs + sticky step-back',
      () {
        const pHan = r'(?<han>\p{Script=Han}+)';
        final jHan = _compileSingleJson(pHan, unicode: true);
        const hanInput = '\u4E2D\u{20000}\u6587';
        final hanExp = <int, (int, int)>{
          0: (0, 4),
          1: (1, 4),
          2: (1, 4),
          3: (3, 4),
        };
        for (final entry in hanExp.entries) {
          final actual = interpretJsonIrString(jHan, hanInput, entry.key);
          expectMatchesRegExpOracle(
            pHan,
            hanInput,
            entry.key,
            actual,
            unicode: true,
          );
          expect((actual!.start, actual.end), equals(entry.value));
        }

        const pEmj = r'(?<emj>\p{Emoji}+)';
        final jEmj = _compileSingleJson(pEmj, unicode: true);
        const emjInput = 'a\u{1F600}\u{1F680}b';
        final emjExp = <int, (int, int)?>{
          0: null,
          1: (1, 5),
          2: (1, 5),
          3: (3, 5),
          4: (3, 5),
          5: null,
        };
        for (final entry in emjExp.entries) {
          final actual = interpretJsonIrString(jEmj, emjInput, entry.key);
          expectMatchesRegExpOracle(
            pEmj,
            emjInput,
            entry.key,
            actual,
            unicode: true,
          );
          expect(
            actual == null ? null : (actual.start, actual.end),
            equals(entry.value),
          );
        }
        expect(
          interpretJsonIrString(
            jEmj,
            emjInput,
            2,
            stickySurrogateStepBack: false,
          ),
          isNull,
        );

        const pBeria = r'(?<beria>\p{Script=Beria_Erfe}+)';
        final jBeria = _compileSingleJson(pBeria, unicode: true);
        const beriaInput = '\u{16EA0}\u{16EBB}';
        for (final off in <int>[0, 1]) {
          final actual = interpretJsonIrString(jBeria, beriaInput, off);
          expectMatchesRegExpOracle(
            pBeria,
            beriaInput,
            off,
            actual,
            unicode: true,
          );
          expect((actual!.start, actual.end), equals((0, 4)));
        }

        const pNonWord = r'\B';
        final jNonWord = _compileSingleJson(
          pNonWord,
          unicode: true,
          allowEmptyMatch: true,
        );
        const stepFallback = 'a\u{1F600}';
        final mB = interpretJsonIrString(jNonWord, stepFallback, 2);
        expectMatchesRegExpOracle(pNonWord, stepFallback, 2, mB, unicode: true);
        expect((mB!.start, mB.end), equals((2, 2)));
      },
    );

    test(
      'T3.2.3: \\P{...} vs [^\\p{...}] vs [^...] + caseSensitive: false (unicode: true vs false complement algebra)',
      () {
        const unicodePatterns = <String>[
          r'\P{Ll}',
          r'[^\p{Ll}]',
          r'\P{Lowercase}',
          r'[^\p{Lowercase}]',
          r'[^s]',
          r'[^k]',
        ];
        const chars = <String>[
          'a',
          'A',
          's',
          'S',
          '\u017F',
          'k',
          'K',
          '\u212A',
          '\u03C3',
          '\u03C2',
          '\u03A3',
          '\u00DF',
          '\u0221',
          '1',
        ];
        final compiledU = <String, String>{
          for (final pat in unicodePatterns)
            pat: _compileSingleJson(pat, unicode: true, caseSensitive: false),
        };
        for (final pat in unicodePatterns) {
          final j = compiledU[pat]!;
          for (final ch in chars) {
            final actual = interpretJsonIrString(j, ch, 0);
            expectMatchesRegExpOracle(
              pat,
              ch,
              0,
              actual,
              unicode: true,
              caseSensitive: false,
            );
          }
        }

        // Spot-check key complement-algebra asymmetries directly.
        for (final ch in <String>[
          'a',
          'A',
          '\u017F',
          '\u212A',
          '\u00DF',
          '1',
        ]) {
          expect(
            interpretJsonIrString(compiledU[r'\P{Ll}']!, ch, 0),
            isNotNull,
          );
        }
        expect(
          interpretJsonIrString(compiledU[r'\P{Ll}']!, '\u0221', 0),
          isNull,
        );
        for (final ch in <String>[
          'a',
          'A',
          '\u017F',
          '\u212A',
          '\u00DF',
          '\u0221',
        ]) {
          expect(
            interpretJsonIrString(compiledU[r'[^\p{Ll}]']!, ch, 0),
            isNull,
          );
        }
        expect(
          interpretJsonIrString(compiledU[r'[^\p{Ll}]']!, '1', 0),
          isNotNull,
        );
        for (final ch in <String>['s', 'S', '\u017F']) {
          expect(interpretJsonIrString(compiledU[r'[^s]']!, ch, 0), isNull);
        }
        for (final ch in <String>['k', 'K', '\u212A']) {
          expect(interpretJsonIrString(compiledU[r'[^k]']!, ch, 0), isNull);
        }

        // Legacy /i (unicode: false): non-ASCII never folds to ASCII.
        const legacyPatterns = <String>[r'[^s]', r'[^k]', r'[^a-z]'];
        const legacyChars = <String>['s', 'S', '\u017F', 'k', 'K', '\u212A'];
        for (final pat in legacyPatterns) {
          final j = _compileSingleJson(
            pat,
            unicode: false,
            caseSensitive: false,
          );
          for (final ch in legacyChars) {
            final actual = interpretJsonIrString(j, ch, 0);
            expectMatchesRegExpOracle(
              pat,
              ch,
              0,
              actual,
              unicode: false,
              caseSensitive: false,
            );
          }
          if (pat == r'[^s]' || pat == r'[^a-z]') {
            expect(interpretJsonIrString(j, '\u017F', 0), isNotNull);
          }
          if (pat == r'[^k]' || pat == r'[^a-z]') {
            expect(interpretJsonIrString(j, '\u212A', 0), isNotNull);
          }
        }
      },
    );

    test(
      'T3.2.4: \\p{Script=Greek} & \\p{General_Category=Uppercase_Letter} + caseSensitive: false + multiLine: true + ^/\$',
      () {
        const patA = r'^(?<grk>\p{Script=Greek}+)$';
        final jsonA = _compileSingleJson(
          patA,
          unicode: true,
          caseSensitive: false,
          multiLine: true,
        );
        const inputA =
            '\u0391\u03B2\u0393\n\u03B4\u0395\u03B6\r\n\u03C3\u03C2\u03A3\u2028\u03A9\u2029123';
        final expA = <int, (int, int)?>{
          0: (0, 3),
          4: (4, 7),
          8: null,
          9: (9, 12),
          13: (13, 14),
          15: null,
        };
        for (final entry in expA.entries) {
          final actual = interpretJsonIrString(jsonA, inputA, entry.key);
          expectMatchesRegExpOracle(
            patA,
            inputA,
            entry.key,
            actual,
            unicode: true,
            caseSensitive: false,
            multiLine: true,
          );
          expect(
            actual == null ? null : (actual.start, actual.end),
            equals(entry.value),
          );
        }

        const patB = r'^(?<up>\p{General_Category=Uppercase_Letter}+)$';
        final jsonB = _compileSingleJson(
          patB,
          unicode: true,
          caseSensitive: false,
          multiLine: true,
        );
        const inputB =
            'abc\nABC\r\n\u03C3\u03C2\u03A3\n\u017F\u212A\n\u{16EA0}\u{16EBB}\n\u4E2D\n123';
        final expB = <int, (int, int)?>{
          0: (0, 3),
          4: (4, 7),
          9: (9, 12),
          13: (13, 15),
          16: (16, 20),
          21: null,
          23: null,
        };
        for (final entry in expB.entries) {
          final actual = interpretJsonIrString(jsonB, inputB, entry.key);
          expectMatchesRegExpOracle(
            patB,
            inputB,
            entry.key,
            actual,
            unicode: true,
            caseSensitive: false,
            multiLine: true,
          );
          expect(
            actual == null ? null : (actual.start, actual.end),
            equals(entry.value),
          );
        }
      },
    );

    test(
      'T3.2.5: \\w/\\W + caseSensitive: false + unicode: true vs false + \\b/\\B on U+017F and U+212A',
      () {
        void checkBoth(
          String pattern,
          List<(String, int, (int, int)?, (int, int)?)> cases,
        ) {
          final jU = _compileSingleJson(
            pattern,
            unicode: true,
            caseSensitive: false,
          );
          final jL = _compileSingleJson(
            pattern,
            unicode: false,
            caseSensitive: false,
          );
          for (final c in cases) {
            final actualU = interpretJsonIrString(jU, c.$1, c.$2);
            final actualL = interpretJsonIrString(jL, c.$1, c.$2);
            expectMatchesRegExpOracle(
              pattern,
              c.$1,
              c.$2,
              actualU,
              unicode: true,
              caseSensitive: false,
            );
            expectMatchesRegExpOracle(
              pattern,
              c.$1,
              c.$2,
              actualL,
              unicode: false,
              caseSensitive: false,
            );
            expect(
              actualU == null ? null : (actualU.start, actualU.end),
              equals(c.$3),
            );
            expect(
              actualL == null ? null : (actualL.start, actualL.end),
              equals(c.$4),
            );
          }
        }

        checkBoth(r'(?<word>\w+)', <(String, int, (int, int)?, (int, int)?)>[
          ('\u017F', 0, (0, 1), null),
          ('\u212A', 0, (0, 1), null),
          ('a\u017F\u212Az', 0, (0, 4), (0, 1)),
        ]);
        checkBoth(r'(?<nonword>\W+)', <(String, int, (int, int)?, (int, int)?)>[
          ('\u017F', 0, null, (0, 1)),
          ('\u212A', 0, null, (0, 1)),
          ('!\u017F!', 0, (0, 1), (0, 3)),
        ]);
        checkBoth(r'\b(?<id>\w+)\b', <(String, int, (int, int)?, (int, int)?)>[
          ('\u017F', 0, (0, 1), null),
          ('\u212A', 0, (0, 1), null),
          ('a\u017F', 0, (0, 2), (0, 1)),
          ('\u212Ab', 0, (0, 2), null),
          ('\u03B1\u017F\u03B1', 0, null, null),
        ]);
        checkBoth(r'\B\w', <(String, int, (int, int)?, (int, int)?)>[
          ('\u017Fa', 1, (1, 2), null),
          ('\u212Ab', 1, (1, 2), null),
          ('a\u017F', 1, (1, 2), null),
          ('a\u212A', 1, (1, 2), null),
        ]);
      },
    );
  });

  // =========================================================================
  // Group 3 — Trailing Lookahead r1(?=r2) × Policies × Fallback × Captures (5 tests)
  // =========================================================================
  group('Group 3 — Trailing Lookahead x Policies x Fallback x Captures', () {
    test(
      'T3.3.1: r1(?=r2) + MatchPolicy.longestMatch competing with plain rules (effective-end, tie-break & policy contrast)',
      () {
        // (a) Plain rule beats lookahead rule on effective end (6 > 3 despite r1+r2 reaching 9).
        final jA = compileScanner(
          const <RuleSpec>[
            RuleSpec('la', RulePattern.regexp(r'foo(?=b(?:ar123|az))')),
            RuleSpec('plain', RulePattern.regexp(r'foobar')),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        ).toJson();
        expectValidScannerIrJson(
          jA,
          expectedRuleCount: 2,
          expectedMatchPolicy: 'longestMatch',
        );

        final mA1 = interpretJsonIrString(jA, 'foobaz', 0)!;
        expect((mA1.ruleId, mA1.start, mA1.end), equals((0, 0, 3)));
        final mA2 = interpretJsonIrString(jA, 'foobar123', 0)!;
        expect((mA2.ruleId, mA2.start, mA2.end), equals((1, 0, 6)));
        final mA3 = interpretJsonIrString(jA, 'foobar', 0)!;
        expect((mA3.ruleId, mA3.start, mA3.end), equals((1, 0, 6)));

        // (b) Equal effective-end tie-breaking (candRule <= bestRule).
        final jB1 = compileScanner(
          const <RuleSpec>[
            RuleSpec('laFirst', RulePattern.regexp(r'foo(?=bar)')),
            RuleSpec('plainSecond', RulePattern.regexp(r'foo')),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        ).toJson();
        expectValidScannerIrJson(
          jB1,
          expectedRuleCount: 2,
          expectedMatchPolicy: 'longestMatch',
        );
        final mB1a = interpretJsonIrString(jB1, 'foobar', 0)!;
        expect((mB1a.ruleId, mB1a.start, mB1a.end), equals((0, 0, 3)));
        final mB1b = interpretJsonIrString(jB1, 'foox', 0)!;
        expect((mB1b.ruleId, mB1b.start, mB1b.end), equals((1, 0, 3)));

        final jB2 = compileScanner(
          const <RuleSpec>[
            RuleSpec('plainFirst', RulePattern.regexp(r'foo')),
            RuleSpec('laSecond', RulePattern.regexp(r'foo[a-z]*(?=bar)')),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        ).toJson();
        expectValidScannerIrJson(
          jB2,
          expectedRuleCount: 2,
          expectedMatchPolicy: 'longestMatch',
        );
        final mB2a = interpretJsonIrString(jB2, 'foobar', 0)!;
        expect((mB2a.ruleId, mB2a.start, mB2a.end), equals((0, 0, 3)));
        final mB2b = interpretJsonIrString(jB2, 'fooxbar', 0)!;
        expect((mB2b.ruleId, mB2b.start, mB2b.end), equals((1, 0, 4)));

        // (c) Same-rule greedy r1(?=r2) capture preservation & policy contrast.
        final jGreedy = _compileSingleJson(
          r'(?<prefix>a+)(?=a)',
          matchPolicy: MatchPolicy.longestMatch,
          allowEmptyMatch: false,
        );
        final mGreedy = interpretJsonIrString(jGreedy, 'aaaa', 0)!;
        expect((mGreedy.start, mGreedy.end), equals((0, 3)));
        expect(mGreedy.namedCaptures['prefix'], equals((0, 3)));

        const altPat = r'(?<p>a|ab)(?=b+)';
        final jAltLm = _compileSingleJson(
          altPat,
          matchPolicy: MatchPolicy.longestMatch,
          allowEmptyMatch: false,
        );
        final jAltLf = _compileSingleJson(
          altPat,
          matchPolicy: MatchPolicy.leftmostFirst,
          allowEmptyMatch: false,
        );
        final mAltLm = interpretJsonIrString(jAltLm, 'abbb', 0)!;
        expect((mAltLm.start, mAltLm.end), equals((0, 2)));
        expect(mAltLm.namedCaptureText('abbb', 'p'), equals('ab'));

        final mAltLf = interpretJsonIrString(jAltLf, 'abbb', 0)!;
        expectMatchesRegExpOracle(altPat, 'abbb', 0, mAltLf);
        expect((mAltLf.start, mAltLf.end), equals((0, 1)));
        expect(mAltLf.namedCaptureText('abbb', 'p'), equals('a'));
      },
    );

    test(
      'T3.3.2: r1(?=r2) + named captures inside r1 + sequential scanning resuming strictly at r2',
      () {
        final json = compileScanner(
          const <RuleSpec>[
            RuleSpec(
              'keyBeforeColon',
              RulePattern.regexp(r'(?<key>[a-zA-Z_][a-zA-Z0-9_]*)(?=\s*:)'),
            ),
            RuleSpec('colon', RulePattern.string(':')),
            RuleSpec(
              'ident',
              RulePattern.regexp(r'(?<id>[a-zA-Z_][a-zA-Z0-9_]*)'),
            ),
            RuleSpec('ws', RulePattern.regexp(r'\s+')),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        ).toJson();
        expectValidScannerIrJson(
          json,
          expectedRuleCount: 4,
          expectedMatchPolicy: 'longestMatch',
        );

        final r1 = _scanAllIr(json, 'foo:bar');
        expect(r1, hasLength(3));
        expect((r1[0].ruleId, r1[0].start, r1[0].end), equals((0, 0, 3)));
        expect(r1[0].namedCaptures['key'], equals((0, 3)));
        expect((r1[1].ruleId, r1[1].start, r1[1].end), equals((1, 3, 4)));
        expect((r1[2].ruleId, r1[2].start, r1[2].end), equals((2, 4, 7)));
        expect(r1[2].namedCaptures['id'], equals((4, 7)));

        final r2 = _scanAllIr(json, 'host  :  api');
        expect(
          r2.map((m) => (m.ruleId, m.start, m.end)).toList(),
          equals(<(int, int, int)>[
            (0, 0, 4),
            (3, 4, 6),
            (1, 6, 7),
            (3, 7, 9),
            (2, 9, 12),
          ]),
        );
        expect(r2[0].namedCaptureText('host  :  api', 'key'), equals('host'));
        expect(r2[4].namedCaptureText('host  :  api', 'id'), equals('api'));
      },
    );

    test(
      'T3.3.3: r1(?=r2) + multi-character fallback when r2 fails mid-match or at EOF (saveMarker/needsMarker)',
      () {
        final json = compileScanner(
          const <RuleSpec>[
            RuleSpec(
              'tagOpen',
              RulePattern.regexp(r'(?<tag>[a-z]+)(?=::[0-9]+)'),
            ),
            RuleSpec('shortTag', RulePattern.regexp(r'(?<head>[a-z]{1,2})')),
            RuleSpec('sep', RulePattern.string('::')),
            RuleSpec('num', RulePattern.regexp(r'[0-9]+')),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        ).toJson();
        expectValidScannerIrJson(
          json,
          expectedRuleCount: 4,
          expectedMatchPolicy: 'longestMatch',
        );

        final irMap = jsonDecode(json) as Map<String, Object?>;
        expect(irMap['needsMarker'], isTrue);
        final rules = irMap['rules'] as List<Object?>;
        expect((rules[0] as Map<String, Object?>)['matchEndReg'], isNotNull);

        final ok = interpretJsonIrString(json, 'abcdef::42', 0)!;
        expect((ok.ruleId, ok.start, ok.end), equals((0, 0, 6)));
        expect(ok.namedCaptures['tag'], equals((0, 6)));
        expect(
          _scanAllIr(
            json,
            'abcdef::42',
          ).map((m) => (m.ruleId, m.start, m.end)).toList(),
          equals(<(int, int, int)>[(0, 0, 6), (2, 6, 8), (3, 8, 10)]),
        );

        // Lookahead matches `::` then fails on `x` -> falls back cleanly to rule 1 [0..2].
        final midFail = interpretJsonIrString(json, 'abcdef::xyz', 0)!;
        expect((midFail.ruleId, midFail.start, midFail.end), equals((1, 0, 2)));
        expect(midFail.namedCaptures['head'], equals((0, 2)));
        expect(midFail.namedCaptureText('abcdef::xyz', 'head'), equals('ab'));

        // EOF mid-lookahead -> falls back cleanly to rule 1 [0..2].
        final eofFail = interpretJsonIrString(json, 'abcdef::', 0)!;
        expect((eofFail.ruleId, eofFail.start, eofFail.end), equals((1, 0, 2)));
        expect(eofFail.namedCaptures['head'], equals((0, 2)));

        final shortOk = interpretJsonIrString(json, 'a::42', 0)!;
        expect((shortOk.ruleId, shortOk.start, shortOk.end), equals((0, 0, 1)));
        expect(shortOk.namedCaptures['tag'], equals((0, 1)));

        final shortFail = interpretJsonIrString(json, 'a::x', 0)!;
        expect((
          shortFail.ruleId,
          shortFail.start,
          shortFail.end,
        ), equals((1, 0, 1)));
        expect(shortFail.namedCaptures['head'], equals((0, 1)));
      },
    );

    test(
      'T3.3.4: r1(?=r2) + leftmostFirst vs RegExpOracle + non-regular mid-pattern lookahead & backref rejection (F#9)',
      () {
        final oracleCases = <(String, List<String>)>[
          (
            r'(?<w>[a-z]+)(?=[0-9]+)',
            <String>['abc123', 'abc', '123', 'a0', ''],
          ),
          (r'(?<p>a|ab)(?=b+)', <String>['abbb', 'ab', 'a', 'abb']),
          (
            r'(?<head>.*?)(?=END)',
            <String>['helloENDworldEND', 'END', 'helloEN', 'hello'],
          ),
          (r'(?<num>\d+)(?=\.\d+)', <String>['42.99', '42.', '42', '0.0']),
        ];
        for (final c in oracleCases) {
          final json = _compileSingleJson(
            c.$1,
            matchPolicy: MatchPolicy.leftmostFirst,
            allowEmptyMatch: true,
          );
          for (final input in c.$2) {
            final actual = interpretJsonIrString(json, input, 0);
            expectMatchesRegExpOracle(c.$1, input, 0, actual);
          }
        }

        // F#9 cross-feature rejection under combined flags.
        const badMidLookahead = r'(?<k>[a-z]+)(?=:)[0-9]+';
        const badNamedBackref = r'(?<x>[a-z]+)=\k<x>';

        expectSourceSpanFormatException(
          () => parseRegex(
            badMidLookahead,
            caseSensitive: false,
            multiLine: true,
          ),
          expectedOffset: 12,
        );
        expectSourceSpanFormatException(
          () => parseRegex(
            badNamedBackref,
            caseSensitive: false,
            multiLine: true,
          ),
          expectedOffset: 13,
        );

        for (final (ruleName, pat, expectedOffset) in <(String, String, int)>[
          ('badLookahead', badMidLookahead, 12),
          ('badBackref', badNamedBackref, 13),
        ]) {
          Object? caught;
          try {
            compileScanner(<RuleSpec>[
              RuleSpec(
                ruleName,
                RulePattern.regexp(
                  pat,
                  caseSensitive: false,
                  multiLine: true,
                ),
              ),
            ]);
          } on Object catch (e) {
            caught = e;
          }
          expect(
            caught,
            anyOf(
              isA<SourceSpanFormatException>(),
              isA<ScannerCompileException>(),
            ),
            reason: 'Expected $ruleName ($pat) to fail compilation',
          );
          if (caught is SourceSpanFormatException) {
            expect(caught.span, isNotNull);
            expect(caught.span!.start.offset, equals(expectedOffset));
          } else if (caught is ScannerCompileException && caught.span != null) {
            expect(caught.span!.start.offset, equals(expectedOffset));
          }
        }
      },
    );

    test(
      'T3.3.5: r1(?=r2) + multiLine: true (?=\\r?\\n|\$) + caseSensitive: false + captures across multiple lines',
      () {
        // Part A: single-rule leftmostFirst vs RegExpOracle.
        const patA = r'^(?<hdr>section\s+[a-z]+)(?=\r?\n|$)';
        final jsonA = _compileSingleJson(
          patA,
          unicode: true,
          caseSensitive: false,
          multiLine: true,
        );
        const inputA = 'SECTION Alpha\nsection beta\r\nSection Gamma';
        final expA = <int, (int, int)?>{
          0: (0, 13),
          8: null,
          14: (14, 26),
          28: (28, 41),
        };
        for (final entry in expA.entries) {
          final actual = interpretJsonIrString(jsonA, inputA, entry.key);
          expectMatchesRegExpOracle(
            patA,
            inputA,
            entry.key,
            actual,
            unicode: true,
            caseSensitive: false,
            multiLine: true,
          );
          expect(
            actual == null ? null : (actual.start, actual.end),
            equals(entry.value),
          );
        }

        // Part B: multi-rule longestMatch full scan.
        final jsonB = compileScanner(
          const <RuleSpec>[
            RuleSpec(
              'lineTag',
              RulePattern.regexp(
                r'^(?<tag>@[a-z]+)(?=\r?\n|$)',
                multiLine: true,
                caseSensitive: false,
              ),
            ),
            RuleSpec(
              'inlineTag',
              RulePattern.regexp(r'(?<tag>@[a-z]+)', caseSensitive: false),
            ),
            RuleSpec(
              'word',
              RulePattern.regexp(r'[a-z]+', caseSensitive: false),
            ),
            RuleSpec('space', RulePattern.regexp(r'[ \t]+')),
            RuleSpec('nl', RulePattern.regexp(r'\r?\n')),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        ).toJson();
        expectValidScannerIrJson(
          jsonB,
          expectedRuleCount: 5,
          expectedMatchPolicy: 'longestMatch',
        );

        const inputB = '@HEAD\n@Inline word\r\n@END';
        final matches = _scanAllIr(jsonB, inputB);
        expect(
          matches
              .map((m) => (m.ruleId, m.start, m.end, m.text(inputB)))
              .toList(),
          equals(<(int, int, int, String)>[
            (0, 0, 5, '@HEAD'),
            (4, 5, 6, '\n'),
            (1, 6, 13, '@Inline'),
            (3, 13, 14, ' '),
            (2, 14, 18, 'word'),
            (4, 18, 20, '\r\n'),
            (0, 20, 24, '@END'),
          ]),
        );
        expect(matches[0].namedCaptureText(inputB, 'tag'), equals('@HEAD'));
        expect(matches[2].namedCaptureText(inputB, 'tag'), equals('@Inline'));
        expect(matches[6].namedCaptureText(inputB, 'tag'), equals('@END'));
      },
    );
  });

  // =========================================================================
  // Group 4 — Minimization × Register Allocation × All Interchange Formats (5 tests)
  // =========================================================================
  group('Group 4 — Minimization x Register Allocation x Interchange Formats', () {
    test(
      'T3.4.1: 4-way (minimize x allocateRegisters) invariance on complex multi-rule longestMatch scanner',
      () {
        const rules = <RuleSpec>[
          RuleSpec(
            'hdr',
            RulePattern.regexp(
              r'^(?<h>#[a-z]+)(?=\s|$)',
              multiLine: true,
              caseSensitive: false,
            ),
          ),
          RuleSpec('key', RulePattern.regexp(r'(?<k>[a-z]+)(?=::[0-9]+)')),
          RuleSpec('kw', RulePattern.string('let')),
          RuleSpec('word', RulePattern.regexp(r'(?<w>[a-z_][a-z0-9_]*)\b')),
          RuleSpec('sep', RulePattern.string('::')),
          RuleSpec('num', RulePattern.regexp(r'(?<n>[0-9]+)')),
          RuleSpec('ws', RulePattern.regexp(r'[ \t\r\n]+')),
          RuleSpec('other', RulePattern.regexp(r'[#:!]')),
        ];

        final jsons = <(bool, bool), String>{};
        final statesCount = <(bool, bool), int>{};
        final regsCount = <(bool, bool), int>{};

        for (final minFlag in <bool>[false, true]) {
          for (final regFlag in <bool>[false, true]) {
            final j = compileScanner(
              rules,
              matchPolicy: MatchPolicy.longestMatch,
              minimize: minFlag,
              allocateRegisters: regFlag,
            ).toJson();
            expectValidScannerIrJson(
              j,
              expectedRuleCount: rules.length,
              expectedUnicode: true,
              expectedMatchPolicy: 'longestMatch',
            );
            final m = jsonDecode(j) as Map<String, Object?>;
            jsons[(minFlag, regFlag)] = j;
            statesCount[(minFlag, regFlag)] =
                (m['states'] as List<Object?>).length;
            regsCount[(minFlag, regFlag)] = m['registerCount'] as int;
          }
        }

        expect(
          statesCount[(true, false)]!,
          lessThanOrEqualTo(statesCount[(false, false)]!),
        );
        expect(
          statesCount[(true, true)]!,
          lessThanOrEqualTo(statesCount[(false, true)]!),
        );
        expect(
          regsCount[(true, true)]!,
          lessThanOrEqualTo(regsCount[(true, false)]!),
        );
        expect(
          regsCount[(false, true)]!,
          lessThanOrEqualTo(regsCount[(false, false)]!),
        );

        for (final input in <String>[
          '#Top\nlet x::42\nletter::bad\n#End',
          'let::10 #sub\nfoo_1::99!',
        ]) {
          final baseline = _scanAllIr(jsons[(false, false)]!, input);
          expect(baseline, isNotEmpty);
          for (final key in <(bool, bool)>[
            (true, false),
            (false, true),
            (true, true),
          ]) {
            expect(_scanAllIr(jsons[key]!, input), equals(baseline));
          }
        }
      },
    );

    test(
      'T3.4.2: 4-way (minimize x allocateRegisters) invariance under leftmostFirst with nullable quantifiers vs RegExpOracle',
      () {
        final cases = <(String, List<String>)>[
          (
            r'(?:(?<a>a)|(?<b>b?))+(?<tail>c)',
            <String>['c', 'ac', 'bc', 'abc', 'aac', 'abbc', 'd'],
          ),
          (
            r'(?:(?<x>[a-z])?(?<y>[0-9]))+',
            <String>['1', 'a1', 'a12', 'a1b23', 'ab'],
          ),
          (
            r'(?<outer>(?<inner>ab|a)+?)(?<end>b+)',
            <String>['abb', 'abbb', 'aabb', 'aab'],
          ),
        ];

        for (final c in cases) {
          final jsons = <(bool, bool), String>{};
          final statesCount = <(bool, bool), int>{};
          final regsCount = <(bool, bool), int>{};

          for (final minFlag in <bool>[false, true]) {
            for (final regFlag in <bool>[false, true]) {
              final j = _compileSingleJson(
                c.$1,
                matchPolicy: MatchPolicy.leftmostFirst,
                allowEmptyMatch: true,
                minimize: minFlag,
                allocateRegisters: regFlag,
              );
              final m = jsonDecode(j) as Map<String, Object?>;
              jsons[(minFlag, regFlag)] = j;
              statesCount[(minFlag, regFlag)] =
                  (m['states'] as List<Object?>).length;
              regsCount[(minFlag, regFlag)] = m['registerCount'] as int;
            }
          }

          expect(
            statesCount[(true, false)]!,
            lessThanOrEqualTo(statesCount[(false, false)]!),
          );
          expect(
            statesCount[(true, true)]!,
            lessThanOrEqualTo(statesCount[(false, true)]!),
          );
          expect(
            regsCount[(true, true)]!,
            lessThanOrEqualTo(regsCount[(true, false)]!),
          );
          expect(
            regsCount[(false, true)]!,
            lessThanOrEqualTo(regsCount[(false, false)]!),
          );

          for (final input in c.$2) {
            final baseline = interpretJsonIrString(
              jsons[(false, false)]!,
              input,
              0,
            );
            expectMatchesRegExpOracle(c.$1, input, 0, baseline);
            for (final key in <(bool, bool)>[
              (true, false),
              (false, true),
              (true, true),
            ]) {
              expect(
                interpretJsonIrString(jsons[key]!, input, 0),
                equals(baseline),
              );
            }
          }
        }
      },
    );

    test(
      'T3.4.3: single CompiledScanner emitting json + dot + mermaid simultaneously with punctuation/escaping stress characters',
      () {
        final compiled = compileScanner(
          const <RuleSpec>[
            RuleSpec('quote', RulePattern.string('"')),
            RuleSpec('backslash', RulePattern.string(r'\')),
            RuleSpec('arrow', RulePattern.string('->')),
            RuleSpec('colonPair', RulePattern.string('::')),
            RuleSpec('brackets', RulePattern.regexp(r'[\[\](){}<>;|:]')),
            RuleSpec('ctrl', RulePattern.regexp(r'[\t\r\n ]+')),
            RuleSpec(
              'strBody',
              RulePattern.regexp(r'(?<val>"(?:[^"\\]|\\.)*")'),
            ),
            RuleSpec(
              'ident',
              RulePattern.regexp(r'(?<id>[a-zA-Z_][a-zA-Z0-9_]*)'),
            ),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        );

        final json = compiled.toJson();
        final dot = compiled.toDot(graphName: 'escape_stress');
        final mermaid = compiled.toMermaid();

        expectValidScannerIrJson(
          json,
          expectedRuleCount: 8,
          expectedUnicode: true,
          expectedMatchPolicy: 'longestMatch',
        );
        expectValidDotGraph(dot, expectedGraphName: 'escape_stress');
        expectValidMermaidDiagram(mermaid);

        const input = 'foo -> "a\\"b\\n" :: [x](y){z}<w>;\t\n\\"';
        final matches = _scanAllIr(json, input);
        expect(
          matches.map((m) => m.ruleId).toList(),
          equals(<int>[
            7,
            5,
            2,
            5,
            6,
            5,
            3,
            5,
            4,
            7,
            4,
            4,
            7,
            4,
            4,
            7,
            4,
            4,
            7,
            4,
            4,
            5,
            1,
            0,
          ]),
        );
        expect(matches[4].namedCaptureText(input, 'val'), equals('"a\\"b\\n"'));
        expect(matches[22].text(input), equals(r'\'));
        expect(matches[23].text(input), equals('"'));
      },
    );

    test(
      'T3.4.4: ScannerIr JSON roundtrip (toJson -> ScannerIr.fromJson -> toJson) + state/register invariance across unicode: true & false',
      () {
        final unicodeCompiled = compileScanner(
          const <RuleSpec>[
            RuleSpec('grk', RulePattern.regexp(r'(?<grk>\p{Script=Greek}+)')),
            RuleSpec(
              'astral',
              RulePattern.regexp(
                r'(?<astral>[\u{1F600}-\u{1F64F}\u{20000}-\u{20010}]+)',
              ),
            ),
            RuleSpec('ascii', RulePattern.regexp(r'(?<ascii>[a-zA-Z0-9]+)')),
            RuleSpec('ws', RulePattern.regexp(r'\s+')),
          ],
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
        );

        final legacyCompiled = compileScanner(
          const <RuleSpec>[
            RuleSpec('word', RulePattern.regexp(r'(?<word>[a-zA-Z_]\w*)')),
            RuleSpec('num', RulePattern.regexp(r'(?<num>[0-9]+)')),
            RuleSpec('sur', RulePattern.regexp(r'(?<sur>[\uD800-\uDFFF]+)')),
            RuleSpec('ws', RulePattern.regexp(r'\s+')),
          ],
          unicode: false,
          matchPolicy: MatchPolicy.longestMatch,
        );

        void verifyRoundtrip(
          CompiledScanner compiled, {
          required bool expectedUnicode,
          required String sampleInput,
          required List<(int, int, int)> expectedMatches,
        }) {
          final ir1 = compiled.toIr();
          final json1 = compiled.toJson();
          final json1Map = jsonDecode(json1) as Map<String, Object?>;
          final ir2 = ScannerIr.fromJson(json1Map);
          final json2Map = ir2.toJson();
          final json2 = jsonEncode(json2Map);

          expectValidScannerIrJson(
            json1,
            expectedRuleCount: 4,
            expectedUnicode: expectedUnicode,
            expectedMatchPolicy: 'longestMatch',
          );
          expectValidScannerIrJson(
            json2,
            expectedRuleCount: 4,
            expectedUnicode: expectedUnicode,
            expectedMatchPolicy: 'longestMatch',
          );
          expectValidDotGraph(compiled.toDot());
          expectValidMermaidDiagram(compiled.toMermaid());

          expect(ir1.toJson(), equals(json1Map));
          expect(json2Map, equals(json1Map));
          expect(
            (json2Map['states'] as List<Object?>).length,
            equals((json1Map['states'] as List<Object?>).length),
          );
          expect(json2Map['registerCount'], equals(json1Map['registerCount']));
          expect(
            (json2Map['alphabet'] as Map<String, Object?>)['classCount'],
            equals(
              (json1Map['alphabet'] as Map<String, Object?>)['classCount'],
            ),
          );

          final m1 = _scanAllIr(json1, sampleInput);
          final m2 = _scanAllIr(json2, sampleInput);
          expect(m2, equals(m1));
          expect(
            m1.map((m) => (m.ruleId, m.start, m.end)).toList(),
            equals(expectedMatches),
          );
        }

        verifyRoundtrip(
          unicodeCompiled,
          expectedUnicode: true,
          sampleInput: '\u0391\u03B2\u0393 \u{1F600}\u{20000} abc123',
          expectedMatches: const <(int, int, int)>[
            (0, 0, 3),
            (3, 3, 4),
            (1, 4, 8),
            (3, 8, 9),
            (2, 9, 15),
          ],
        );
        verifyRoundtrip(
          legacyCompiled,
          expectedUnicode: false,
          sampleInput: 'abc 42 \u{1F600}',
          expectedMatches: const <(int, int, int)>[
            (0, 0, 3),
            (3, 3, 4),
            (1, 4, 6),
            (3, 6, 7),
            (2, 7, 9),
          ],
        );
      },
    );

    test(
      'T3.4.5: toJson(pretty: true) vs toJson(pretty: false) structural identity + alphabet equivalence-class boundaries',
      () {
        final compiled = compileScanner(
          const <RuleSpec>[
            RuleSpec(
              'lineWord',
              RulePattern.regexp(
                r'^(?<w>\p{L}+)\b',
                multiLine: true,
                caseSensitive: false,
              ),
            ),
            RuleSpec('other', RulePattern.regexp(r'[^\r\n\u2028\u2029]+')),
            RuleSpec('eol', RulePattern.regexp(r'[\r\n\u2028\u2029]+')),
          ],
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
        );

        final pretty = compiled.toJson(pretty: true);
        final compact = compiled.toJson(pretty: false);
        expect(pretty, contains('\n'));
        expect(compact, isNot(contains('\n')));
        expectValidScannerIrJson(
          pretty,
          expectedRuleCount: 3,
          expectedUnicode: true,
        );
        expectValidScannerIrJson(
          compact,
          expectedRuleCount: 3,
          expectedUnicode: true,
        );

        final prettyMap = jsonDecode(pretty) as Map<String, Object?>;
        final compactMap = jsonDecode(compact) as Map<String, Object?>;
        expect(compactMap, equals(prettyMap));

        final alphabet = prettyMap['alphabet'] as Map<String, Object?>;
        expect(alphabet['eofClass'], equals(0));
        final ranges = <Map<String, Object?>>[
          for (final r in alphabet['ranges'] as List<Object?>)
            r as Map<String, Object?>,
        ];
        expect(ranges.first['start'], equals(0));
        expect(ranges.last['end'], equals(65536));
        for (var i = 1; i < ranges.length; i++) {
          expect(ranges[i]['start'], equals(ranges[i - 1]['end']));
        }

        int classOf(int cu) {
          for (final r in ranges) {
            final start = r['start'] as int;
            final end = r['end'] as int;
            if (cu >= start && cu < end) return r['classId'] as int;
          }
          fail(
            'Code unit 0x${cu.toRadixString(16)} not covered by alphabet ranges',
          );
        }

        // Line terminators are separated from letters/digits.
        for (final eolCu in <int>[0x0A, 0x0D, 0x2028, 0x2029]) {
          expect(classOf(eolCu), isNot(equals(classOf(0x61))));
          expect(classOf(eolCu), isNot(equals(classOf(0x31))));
        }
        // Surrogate blocks are separated from BMP ASCII letters.
        expect(classOf(0xD800), isNot(equals(classOf(0x61))));
        expect(classOf(0xDC00), isNot(equals(classOf(0x61))));
        // Under /iu + \b, ſ (0x017F) and K (0x212A) are \w & \p{L}, distinct from
        // non-word \p{L} (α 0x03B1) and digits ('1' 0x31).
        expect(classOf(0x017F), isNot(equals(classOf(0x31))));
        expect(classOf(0x212A), isNot(equals(classOf(0x31))));
        expect(classOf(0x017F), isNot(equals(classOf(0x03B1))));
        expect(classOf(0x212A), isNot(equals(classOf(0x03B1))));

        const sample = '\u017Fa\n\u212Ab\u2028123\u2029';
        final scanned = _scanAllIr(pretty, sample);
        expect(
          scanned.map((m) => (m.ruleId, m.start, m.end)).toList(),
          equals(<(int, int, int)>[
            (0, 0, 2),
            (2, 2, 3),
            (0, 3, 5),
            (2, 5, 6),
            (1, 6, 9),
            (2, 9, 10),
          ]),
        );
        expect(scanned[0].namedCaptureText(sample, 'w'), equals('\u017Fa'));
        expect(scanned[2].namedCaptureText(sample, 'w'), equals('\u212Ab'));
      },
    );
  });

  // =========================================================================
  // Group 5 — Cross-Mode 7-Way (+ JSON IR) Equivalence (6 tests, Batch B1)
  // =========================================================================
  group('Group 5 — Cross-Mode 7-Way (+ JSON IR) Equivalence', () {
    late E2eTempPackageResult b1;
    late Map<String, Object?> b1Report;

    setUpAll(() async {
      b1 = await E2eWorkspacePaths.runTempBuildAndExecute(
        libFiles: _buildBatchB1LibFiles(),
        entryMainDart: _batchB1EntryMainDart,
      );
      expect(
        b1.pubGetResult.succeeded,
        isTrue,
        reason: 'Batch B1 pub get failed:\n${b1.pubGetResult}',
      );
      expect(
        b1.buildResult.succeeded,
        isTrue,
        reason: 'Batch B1 build_runner failed:\n${b1.buildResult}',
      );
      expect(b1.runResult, isNotNull);
      expect(
        b1.runResult!.succeeded,
        isTrue,
        reason: 'Batch B1 main failed:\n${b1.runResult}',
      );
      b1Report = _decodeMarkedJsonMap(b1.runResult!);
    });

    test(
      'T3.5.1: all 4 code strategies produce identical tokens, FileSpans & parsed values',
      () {
        const strategies = <String>[
          'code:loopSwitch',
          'code:nestedIfs',
          'code:classSwitch',
          'code:stateFunctions',
        ];
        final base = _asMap(b1Report[strategies[0]]);
        for (final key in strategies.skip(1)) {
          expect(
            _asMap(b1Report[key]),
            equals(base),
            reason: '$key diverged from ${strategies[0]}',
          );
        }

        final noPragma = _asMapList(base['noPragma']);
        final withPragma = _asMapList(base['withPragma']);
        expect(noPragma, hasLength(24));
        expect(withPragma, hasLength(25));

        // Verify key tokens, spans, sourceUrl, and typed captures.
        expect(withPragma[0]['kind'], equals('label'));
        expect(withPragma[0]['value'], equals('host'));
        expect(withPragma[0]['url'], equals('package:demo/master.src'));
        expect(withPragma[2]['kind'], equals('wrappedInt'));
        expect(withPragma[2]['value'], equals('42'));
        expect(withPragma[3]['kind'], equals('kwReturn'));
        expect(withPragma[4]['kind'], equals('ident'));
        expect(withPragma[4]['value'], equals('returnValue'));
        expect(withPragma[8]['kind'], equals('double'));
        expect(withPragma[8]['value'], equals('0.0314'));
        expect(withPragma[12]['kind'], equals('bigInt'));
        expect(
          withPragma[12]['value'],
          equals('123456789012345678901234567890'),
        );
        expect(withPragma[13]['kind'], equals('pragma'));
        expect(withPragma[13]['value'], equals('#debug'));
        expect(withPragma[14]['kind'], equals('label'));
        expect(withPragma[14]['value'], equals('return'));
        expect(withPragma[16]['kind'], equals('string'));
        expect(withPragma[16]['value'], equals('hello'));
        expect(withPragma[24]['kind'], equals('ident'));
        expect(withPragma[24]['value'], equals('x_1'));
      },
    );

    test(
      'T3.5.2: both table layouts match code:loopSwitch identically & pass 15-bit surrogate-safe table validation',
      () {
        final base = _asMap(b1Report['code:loopSwitch']);
        expect(_asMap(b1Report['table:equivalenceStride']), equals(base));
        expect(_asMap(b1Report['table:rowDisplacement']), equals(base));

        final equivGen = b1.generatedFiles['lib/master_table_equiv.g.dart'];
        final rowGen = b1.generatedFiles['lib/master_table_row.g.dart'];
        expect(equivGen, isNotNull);
        expect(rowGen, isNotNull);
        expectSurrogateSafe15BitDartTables(equivGen!);
        expectSurrogateSafe15BitDartTables(rowGen!);
      },
    );

    test(
      'T3.5.3: regexp mode matches code:loopSwitch and both table layouts identically',
      () {
        final base = _asMap(b1Report['code:loopSwitch']);
        expect(_asMap(b1Report['regexp']), equals(base));
        expect(
          _asMap(b1Report['regexp']),
          equals(_asMap(b1Report['table:equivalenceStride'])),
        );
        expect(
          _asMap(b1Report['regexp']),
          equals(_asMap(b1Report['table:rowDisplacement'])),
        );

        final reGen = b1.generatedFiles['lib/master_regexp.g.dart'];
        expect(reGen, isNotNull);
        expect(reGen, contains('RegExp('));
      },
    );

    test(
      'T3.5.4: 8-way parity with JSON IR interpreter on all 22 Master rules',
      () {
        final compiled = compileScanner(
          _masterRuleSpecs,
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
        );
        final json = compiled.toJson();
        expectValidScannerIrJson(
          json,
          expectedRuleCount: 22,
          expectedUnicode: true,
          expectedMatchPolicy: 'longestMatch',
        );

        final irAll = _scanAllIr(json, _masterCorpus);
        expect(irAll, hasLength(50));

        final irEmitted = irAll.where((m) => m.ruleId != 21).toList();
        expect(irEmitted, hasLength(25));

        final baseWithPragma = _asMapList(
          _asMap(b1Report['code:loopSwitch'])['withPragma'],
        );
        expect(baseWithPragma, hasLength(25));

        for (var i = 0; i < 25; i++) {
          final irMatch = irEmitted[i];
          final dartTok = baseWithPragma[i];
          final ruleName = _masterRuleSpecs[irMatch.ruleId].name;
          expect(
            dartTok['kind'],
            equals(ruleName),
            reason: 'Token #$i rule mismatch',
          );
          expect(
            dartTok['start'],
            equals(irMatch.start),
            reason: 'Token #$i start mismatch',
          );
          expect(
            dartTok['end'],
            equals(irMatch.end),
            reason: 'Token #$i end mismatch',
          );
          if (irMatch.namedCaptures.isNotEmpty) {
            final capName = irMatch.namedCaptures.keys.single;
            final capText = irMatch.namedCaptureText(_masterCorpus, capName);
            if (ruleName == 'double') {
              expect(
                double.parse(dartTok['value'] as String),
                equals(double.parse(capText!)),
              );
            } else {
              expect(
                dartTok['value'],
                equals(capText),
                reason: 'Token #$i capture $capName mismatch',
              );
            }
          }
        }
      },
    );

    test(
      'T3.5.5: all 7 Dart modes throw identical SourceSpanFormatExceptions for overflow & unmatched chars',
      () {
        const allModes = <String>[
          'code:loopSwitch',
          'code:nestedIfs',
          'code:classSwitch',
          'code:stateFunctions',
          'table:equivalenceStride',
          'table:rowDisplacement',
          'regexp',
        ];
        final base = _asMap(b1Report[allModes[0]]);
        for (final mode in allModes.skip(1)) {
          final cur = _asMap(b1Report[mode]);
          expect(
            cur['overflowPlain'],
            equals(base['overflowPlain']),
            reason: '$mode overflowPlain',
          );
          expect(
            cur['overflowWrapped'],
            equals(base['overflowWrapped']),
            reason: '$mode overflowWrapped',
          );
          expect(
            cur['unmatched'],
            equals(base['unmatched']),
            reason: '$mode unmatched',
          );
        }

        final ovPlain = _asMap(base['overflowPlain']);
        expect(ovPlain['start'], equals(4));
        expect(ovPlain['end'], equals(33));
        expect(ovPlain['line'], equals(0));
        expect(ovPlain['column'], equals(4));
        expect(ovPlain['text'], equals('99999999999999999999999999999'));
        expect(ovPlain['url'], equals('package:demo/master.src'));

        // Strictly the capture span [4..33] inside `num(...)`, NOT whole match [0..34].
        final ovWrapped = _asMap(base['overflowWrapped']);
        expect(ovWrapped['start'], equals(4));
        expect(ovWrapped['end'], equals(33));
        expect(ovWrapped['line'], equals(0));
        expect(ovWrapped['column'], equals(4));
        expect(ovWrapped['text'], equals('99999999999999999999999999999'));
        expect(ovWrapped['url'], equals('package:demo/master.src'));

        final unm = _asMap(base['unmatched']);
        expect(unm['message'], equals('Unexpected character'));
        expect(unm['start'], equals(7));
        expect(unm['end'], equals(8));
        expect(unm['line'], equals(1));
        expect(unm['column'], equals(2));
        expect(unm['text'], equals('@'));
        expect(unm['url'], equals('package:demo/master.src'));
      },
    );

    test(
      'T3.5.6: programmatic standalone CompiledScanner Dart emitters (code x 4, table x 3 + 15-bit check, regexp)',
      () {
        final compiled = compileScanner(
          _masterRuleSpecs,
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
        );

        for (final strategy in CodeStrategy.values) {
          final codeOut = compiled.toDartCode(strategy: strategy);
          expect(
            codeOut.trim(),
            isNotEmpty,
            reason: 'Empty output for $strategy',
          );
        }

        for (final layout in TableLayout.values) {
          final tableOut = compiled.toDartTable(layout: layout);
          expect(
            tableOut.trim(),
            isNotEmpty,
            reason: 'Empty output for $layout',
          );
          expectSurrogateSafe15BitDartTables(tableOut);
        }

        final regexpOut = compiled.toDartRegExp();
        expect(regexpOut.trim(), isNotEmpty);
        expect(regexpOut, contains('RegExp('));
      },
    );
  });

  // =========================================================================
  // Group 6 — Scanner<void> × Lazy SourceSpan × onUnmatched × sourceUrl (5 tests)
  // =========================================================================
  group('Group 6 — Scanner<void> x Lazy SourceSpan x onUnmatched x sourceUrl', () {
    late E2eTempPackageResult b2;
    late Map<String, Object?> b2Report;

    setUpAll(() async {
      b2 = await E2eWorkspacePaths.runTempBuildAndExecute(
        libFiles: _buildBatchB2LibFiles(),
        entryMainDart: _batchB2EntryMainDart,
      );
      expect(
        b2.pubGetResult.succeeded,
        isTrue,
        reason: 'Batch B2 pub get failed:\n${b2.pubGetResult}',
      );
      expect(
        b2.buildResult.succeeded,
        isTrue,
        reason: 'Batch B2 build_runner failed:\n${b2.buildResult}',
      );
      expect(b2.runResult, isNotNull);
      expect(
        b2.runResult!.succeeded,
        isTrue,
        reason: 'Batch B2 main failed:\n${b2.runResult}',
      );
      b2Report = _decodeMarkedJsonMap(b2.runResult!);
    });

    test(
      'T3.6.1: push/sink Scanner<void> across code, table, regexp + 15-bit table check',
      () {
        final sinkTableGen = b2.generatedFiles['lib/sink_table.g.dart'];
        final customSinkTableGen =
            b2.generatedFiles['lib/custom_sink_table.g.dart'];
        expect(sinkTableGen, isNotNull);
        expect(customSinkTableGen, isNotNull);
        expectSurrogateSafe15BitDartTables(sinkTableGen!);
        expectSurrogateSafe15BitDartTables(customSinkTableGen!);

        final ok = _asMap(b2Report['sinkOk']);
        final code = _asMap(ok['code']);
        expect(_asMap(ok['table']), equals(code));
        expect(_asMap(ok['regexp']), equals(code));

        expect(code['position'], equals(12));
        expect(code['sourceLength'], equals(12));
        final events = _asMapList(code['events']);
        expect(events, hasLength(3));
        expect(
          events[0],
          equals(<String, Object?>{
            'key': 'a',
            'val': 1,
            'start': 0,
            'end': 1,
            'length': 1,
            'line': 0,
            'column': 0,
            'url': 'package:demo/events.log',
          }),
        );
        expect(
          events[1],
          equals(<String, Object?>{
            'key': 'b',
            'val': 2,
            'start': 4,
            'end': 5,
            'length': 1,
            'line': 1,
            'column': 0,
            'url': 'package:demo/events.log',
          }),
        );
        expect(
          events[2],
          equals(<String, Object?>{
            'key': 'c',
            'val': 3,
            'start': 9,
            'end': 10,
            'length': 1,
            'line': 2,
            'column': 0,
            'url': 'package:demo/events.log',
          }),
        );
      },
    );

    test(
      'T3.6.2: Scanner<void> default onUnmatched preserves prior side effects & reports exact span/sourceUrl across all 3 modes',
      () {
        final defUnm = _asMap(b2Report['sinkDefaultUnmatched']);
        final code = _asMap(defUnm['code']);
        expect(_asMap(defUnm['table']), equals(code));
        expect(_asMap(defUnm['regexp']), equals(code));

        final events = _asMapList(code['events']);
        expect(events, hasLength(2));
        expect(events[0]['key'], equals('a'));
        expect(events[1]['key'], equals('b'));

        final err = _asMap(code['error']);
        expect(err['message'], equals('Unexpected character'));
        expect(err['offset'], equals(11));
        expect(err['length'], equals(1));
        expect(err['text'], equals('?'));
        expect(err['line'], equals(2));
        expect(err['column'], equals(2));
        expect(err['url'], equals('package:demo/events.log'));
      },
    );

    test(
      'T3.6.3: Scanner<void> custom @override Never onUnmatched with catch + position++ recovery across all 3 modes',
      () {
        final custom = _asMap(b2Report['sinkCustomRecovery']);
        final code = _asMap(custom['code']);
        expect(_asMap(custom['table']), equals(code));
        expect(_asMap(custom['regexp']), equals(code));

        final events = _asMapList(code['events']);
        expect(
          events.map((e) => '${e['key']}=${e['val']}').toList(),
          equals(<String>['a=1', 'b=2', 'c=3']),
        );

        final badChars = _asMapList(code['badChars']);
        expect(badChars, hasLength(2));
        expect(badChars[0]['offset'], equals(4));
        expect(badChars[0]['text'], equals('?'));
        expect(badChars[0]['url'], equals('package:demo/events.log'));
        expect(badChars[1]['offset'], equals(10));
        expect(badChars[1]['text'], equals('!'));
        expect(badChars[1]['url'], equals('package:demo/events.log'));
      },
    );

    test(
      'T3.6.4: Scanner<FileSpan> + scanner.file + match.expand / union / subspan on mixed \\n / \\r\\n / \\r EOLs',
      () {
        final spanRes = _asMap(b2Report['spanOps']);
        final words = _asMapList(spanRes['words']);
        expect(
          words,
          equals(<Map<String, Object?>>[
            <String, Object?>{
              'text': 'aa',
              'start': 0,
              'end': 2,
              'line': 0,
              'col': 0,
              'url': 'package:demo/mixed.txt',
            },
            <String, Object?>{
              'text': 'bb',
              'start': 3,
              'end': 5,
              'line': 1,
              'col': 0,
              'url': 'package:demo/mixed.txt',
            },
            <String, Object?>{
              'text': 'cc',
              'start': 7,
              'end': 9,
              'line': 2,
              'col': 0,
              'url': 'package:demo/mixed.txt',
            },
            <String, Object?>{
              'text': 'dd',
              'start': 10,
              'end': 12,
              'line': 3,
              'col': 0,
              'url': 'package:demo/mixed.txt',
            },
          ]),
        );

        expect(
          _asMap(spanRes['expandAb']),
          equals(<String, Object?>{
            'start': 0,
            'end': 5,
            'text': 'aa\nbb',
            'startLine': 0,
            'startCol': 0,
            'endLine': 1,
            'endCol': 2,
          }),
        );
        expect(
          _asMap(spanRes['expandCd']),
          equals(<String, Object?>{
            'start': 7,
            'end': 12,
            'text': 'cc\rdd',
            'startLine': 2,
            'startCol': 0,
            'endLine': 3,
            'endCol': 2,
          }),
        );
        expect(
          _asMap(spanRes['subspanAb']),
          equals(<String, Object?>{
            'start': 1,
            'end': 4,
            'text': 'a\nb',
            'startLine': 0,
            'startCol': 1,
            'endLine': 1,
            'endCol': 1,
          }),
        );
        expect(
          _asMap(spanRes['unionCd']),
          equals(<String, Object?>{
            'start': 7,
            'end': 12,
            'text': 'cc\rdd',
            'startLine': 2,
            'startCol': 0,
            'endLine': 3,
            'endCol': 2,
          }),
        );
      },
    );

    test(
      'T3.6.5: direct createLazySourceFile vs eager SourceFile.fromString parity on mixed EOLs & cross-sourceUrl expand guard',
      () {
        const content = 'a\nb\r\nc\rd\n';
        final url = Uri.parse('package:demo/lazy.txt');
        final otherUrl = Uri.parse('package:demo/other.txt');
        final lazy = createLazySourceFile(content, url: url);
        final eager = SourceFile.fromString(content, url: url);

        expect(lazy.length, equals(eager.length));
        expect(lazy.length, equals(9));
        expect(lazy.lines, equals(eager.lines));
        expect(lazy.lines, equals(5));
        expect(lazy.url, equals(url));

        for (var off = 0; off <= content.length; off++) {
          final lLine = lazy.getLine(off);
          final lCol = lazy.getColumn(off);
          expect(lLine, equals(eager.getLine(off)), reason: 'getLine($off)');
          expect(lCol, equals(eager.getColumn(off)), reason: 'getColumn($off)');
          expect(
            lazy.getOffset(lLine, lCol),
            equals(eager.getOffset(lLine, lCol)),
          );
        }

        for (final pair in <(int, int)>[
          (0, 1),
          (0, 3),
          (2, 5),
          (5, 8),
          (6, 9),
        ]) {
          final ls = lazy.span(pair.$1, pair.$2);
          final es = eager.span(pair.$1, pair.$2);
          expect(ls.start.offset, equals(es.start.offset));
          expect(ls.end.offset, equals(es.end.offset));
          expect(ls.start.line, equals(es.start.line));
          expect(ls.start.column, equals(es.start.column));
          expect(ls.end.line, equals(es.end.line));
          expect(ls.end.column, equals(es.end.column));
          expect(ls.text, equals(es.text));
          expect(ls.sourceUrl, equals(url));
        }

        final expLazy = lazy.span(0, 1).expand(lazy.span(2, 3));
        expect((
          expLazy.start.offset,
          expLazy.end.offset,
          expLazy.text,
        ), equals((0, 3, 'a\nb')));

        final subLazy = lazy.span(0, 5).subspan(1, 3);
        expect((
          subLazy.start.offset,
          subLazy.end.offset,
          subLazy.text,
        ), equals((1, 3, '\nb')));

        final uniLazy = lazy.span(5, 6).union(lazy.span(6, 8));
        expect((
          uniLazy.start.offset,
          uniLazy.end.offset,
          uniLazy.text,
        ), equals((5, 8, 'c\rd')));

        final otherLazy = createLazySourceFile(content, url: otherUrl);
        expect(
          () => lazy.span(0, 1).expand(otherLazy.span(2, 3)),
          throwsArgumentError,
        );
      },
    );
  });

  // =========================================================================
  // Group 7 — Typed Captures × Nullability × Subset Proofs × Overflow × build.yaml Override (6 tests)
  // =========================================================================
  group(
    'Group 7 — Typed Captures x Nullability x Subset Proofs x Overflow x build.yaml Override',
    () {
      late E2eTempPackageResult b3a;
      late E2eTempPackageResult b3b;
      late E2eTempPackageResult b3c;
      late Map<String, Object?> b3aReport;
      late Map<String, Object?> b3bReport;
      late Map<String, Object?> b3cReport;

      setUpAll(() async {
        // Contrasting @ScannerConfig mode vs build.yaml override proves every override is active.
        b3a = await E2eWorkspacePaths.runTempBuildAndExecute(
          libFiles: _buildBatchB3LibFiles(annotationMode: 'ScannerMode.table'),
          entryMainDart: _batchB3EntryMainDart,
          buildYamlContent: _buildOverrideYaml('code'),
        );
        expect(
          b3a.succeeded,
          isTrue,
          reason: 'Batch B3A (mode: code) failed:\n$b3a',
        );
        b3aReport = _decodeMarkedJsonMap(b3a.runResult!);

        b3b = await E2eWorkspacePaths.runTempBuildAndExecute(
          libFiles: _buildBatchB3LibFiles(annotationMode: 'ScannerMode.code'),
          entryMainDart: _batchB3EntryMainDart,
          buildYamlContent: _buildOverrideYaml('table'),
        );
        expect(
          b3b.succeeded,
          isTrue,
          reason: 'Batch B3B (mode: table) failed:\n$b3b',
        );
        b3bReport = _decodeMarkedJsonMap(b3b.runResult!);

        b3c = await E2eWorkspacePaths.runTempBuildAndExecute(
          libFiles: _buildBatchB3LibFiles(annotationMode: 'ScannerMode.table'),
          entryMainDart: _batchB3EntryMainDart,
          buildYamlContent: _buildOverrideYaml('regexp'),
        );
        expect(
          b3c.succeeded,
          isTrue,
          reason: 'Batch B3C (mode: regexp) failed:\n$b3c',
        );
        b3cReport = _decodeMarkedJsonMap(b3c.runResult!);
      });

      test(
        'T3.7.1: checkCaptureSubset across intType, doubleType, bigIntType x unicode x caseSensitive',
        () {
          for (final u in <bool>[true, false]) {
            for (final pat in <String>[
              r'[0-9]{1,9}',
              r'[+-]?[0-9]{1,18}',
              r'0[xX][0-9a-fA-F]{1,15}',
            ]) {
              final node = parseRegex(pat, unicode: u);
              final res = checkCaptureSubset(
                node,
                CaptureTargetType.intType,
                unicode: u,
              );
              expect(
                res.isValid,
                isTrue,
                reason: '$pat (u=$u) should be valid bounded int',
              );
              expect(
                res.isGuaranteed64BitInt,
                isTrue,
                reason: '$pat (u=$u) should be guaranteed 64-bit',
              );
              expect(res.counterexample, isNull);
            }

            for (final pat in <String>[r'[0-9]+', r'0[xX][0-9a-fA-F]+']) {
              final node = parseRegex(pat, unicode: u);
              final res = checkCaptureSubset(
                node,
                CaptureTargetType.intType,
                unicode: u,
              );
              expect(
                res.isValid,
                isTrue,
                reason: '$pat (u=$u) should be valid unbounded int',
              );
              expect(
                res.isGuaranteed64BitInt,
                isFalse,
                reason: '$pat (u=$u) is unbounded',
              );
              expect(res.counterexample, isNull);
            }

            // Case-insensitive hex passes for both unicode: true & false.
            final ciHexNode = parseRegex(
              r'0x[0-9a-f]+',
              unicode: u,
              caseSensitive: false,
            );
            final ciHexRes = checkCaptureSubset(
              ciHexNode,
              CaptureTargetType.intType,
              unicode: u,
              caseSensitive: false,
            );
            expect(ciHexRes.isValid, isTrue);
            expect(ciHexRes.isGuaranteed64BitInt, isFalse);

            // Invalid intType patterns + witness soundness.
            for (final pat in <String>[
              r'[0-9]*',
              r'[0-9a-fA-F]+',
              r'0x[0-9a-z]+',
              r'\s*[0-9]+',
            ]) {
              final node = parseRegex(pat, unicode: u);
              final res = checkCaptureSubset(
                node,
                CaptureTargetType.intType,
                unicode: u,
              );
              expect(
                res.isValid,
                isFalse,
                reason: '$pat (u=$u) must be rejected for intType',
              );
              final witness = res.counterexample;
              expect(witness, isNotNull);
              expect(
                RegExp('^($pat)\$', unicode: u).hasMatch(witness!),
                isTrue,
              );
              expect(
                RegExp(
                  r'^[+-]?(?:[0-9]+|0[xX][0-9a-fA-F]+)$',
                ).hasMatch(witness),
                isFalse,
                reason:
                    'Witness "$witness" for $pat (u=$u) must lie outside strict L_int',
              );
              if (pat == r'\s*[0-9]+') {
                expect(
                  RegExp(r'^\s').hasMatch(witness),
                  isTrue,
                  reason:
                      'Witness "$witness" for \\s*[0-9]+ must start with whitespace',
                );
                expect(witness.length, equals(2));
              } else {
                expect(int.tryParse(witness), isNull);
              }
              if (pat == r'[0-9]*') {
                expect(witness, equals(''));
              }
            }

            // Valid doubleType.
            for (final pat in <String>[
              r'[+-]?(?:[0-9]+\.[0-9]+|\.[0-9]+)(?:[eE][+-]?[0-9]+)?',
              r'Infinity|NaN',
            ]) {
              final node = parseRegex(pat, unicode: u);
              final res = checkCaptureSubset(
                node,
                CaptureTargetType.doubleType,
                unicode: u,
              );
              expect(res.isValid, isTrue, reason: '$pat (u=$u) valid double');
              expect(res.counterexample, isNull);
            }

            // Invalid doubleType: `[0-9]*\.[0-9]*` (witness '.') and `Infinity` case-insensitive.
            final dotNode = parseRegex(r'[0-9]*\.[0-9]*', unicode: u);
            final dotRes = checkCaptureSubset(
              dotNode,
              CaptureTargetType.doubleType,
              unicode: u,
            );
            expect(dotRes.isValid, isFalse);
            expect(dotRes.counterexample, equals('.'));
            expect(double.tryParse(dotRes.counterexample!), isNull);

            final infCiNode = parseRegex(
              r'Infinity',
              unicode: u,
              caseSensitive: false,
            );
            final infCiRes = checkCaptureSubset(
              infCiNode,
              CaptureTargetType.doubleType,
              unicode: u,
              caseSensitive: false,
            );
            expect(infCiRes.isValid, isFalse);
            expect(infCiRes.counterexample, isNotNull);
            expect(
              RegExp(
                r'^(Infinity)$',
                unicode: u,
                caseSensitive: false,
              ).hasMatch(infCiRes.counterexample!),
              isTrue,
            );
            expect(double.tryParse(infCiRes.counterexample!), isNull);

            // Valid & invalid bigIntType.
            for (final pat in <String>[r'[+-]?[0-9]+', r'0[xX][0-9a-fA-F]+']) {
              final node = parseRegex(pat, unicode: u);
              final res = checkCaptureSubset(
                node,
                CaptureTargetType.bigIntType,
                unicode: u,
              );
              expect(res.isValid, isTrue);
              expect(res.counterexample, isNull);
            }
            final badBigNode = parseRegex(r'[0-9]+\.[0-9]+', unicode: u);
            final badBigRes = checkCaptureSubset(
              badBigNode,
              CaptureTargetType.bigIntType,
              unicode: u,
            );
            expect(badBigRes.isValid, isFalse);
            expect(badBigRes.counterexample, isNotNull);
            expect(
              RegExp(
                r'^([0-9]+\.[0-9]+)$',
                unicode: u,
              ).hasMatch(badBigRes.counterexample!),
              isTrue,
            );
            expect(BigInt.tryParse(badBigRes.counterexample!), isNull);
          }
        },
      );

      test(
        'T3.7.2: optional nullable typed captures (FileSpan?, int?, double?, BigInt?, String?) present, absent & partial across B3A/B3B/B3C',
        () {
          for (final report in <Map<String, Object?>>[
            b3aReport,
            b3bReport,
            b3cReport,
          ]) {
            final records = _asMapList(report['records']);
            expect(records, hasLength(4));

            // rec:alpha:TAG#42@3.5$999999999999999999999999999999~ok
            expect(records[0]['name'], equals('alpha'));
            expect(records[0]['tagText'], equals('TAG'));
            expect(records[0]['tagStart'], equals(10));
            expect(records[0]['tagEnd'], equals(13));
            expect(records[0]['id'], equals(42));
            expect(records[0]['score'], equals(3.5));
            expect(records[0]['big'], equals('999999999999999999999999999999'));
            expect(records[0]['note'], equals('ok'));

            // rec:beta (all optional captures null)
            expect(records[1]['name'], equals('beta'));
            expect(records[1]['tagText'], isNull);
            expect(records[1]['tagStart'], isNull);
            expect(records[1]['tagEnd'], isNull);
            expect(records[1]['id'], isNull);
            expect(records[1]['score'], isNull);
            expect(records[1]['big'], isNull);
            expect(records[1]['note'], isNull);

            // rec:gamma#7~only
            expect(records[2]['name'], equals('gamma'));
            expect(records[2]['tagText'], isNull);
            expect(records[2]['id'], equals(7));
            expect(records[2]['score'], isNull);
            expect(records[2]['big'], isNull);
            expect(records[2]['note'], equals('only'));

            // rec:delta:SPAN@1.25
            expect(records[3]['name'], equals('delta'));
            expect(records[3]['tagText'], equals('SPAN'));
            expect(records[3]['id'], isNull);
            expect(records[3]['score'], equals(1.25));
            expect(records[3]['big'], isNull);
            expect(records[3]['note'], isNull);
          }
        },
      );

      test(
        'T3.7.3: bounded/max-int64/hex captures succeed while decimal & hex overflows point strictly to capture span [4..23]',
        () {
          for (final report in <Map<String, Object?>>[
            b3aReport,
            b3bReport,
            b3cReport,
          ]) {
            final numerics = _asMapList(report['numerics']);
            expect(numerics, hasLength(6));
            expect(
              numerics[0],
              equals(<String, Object?>{'kind': 'small', 'val': 999999999}),
            );
            expect(
              numerics[1],
              equals(<String, Object?>{
                'kind': 'big',
                'val': 9223372036854775807,
              }),
            );
            expect(
              numerics[2],
              equals(<String, Object?>{'kind': 'hex', 'val': 255}),
            );
            expect(
              numerics[3],
              equals(<String, Object?>{'kind': 'hex', 'val': 16}),
            );

            final ovDec = _asMap(report['overflowDec']);
            expect(ovDec['start'], equals(4));
            expect(ovDec['end'], equals(23));
            expect(ovDec['text'], equals('9223372036854775808'));

            final ovHex = _asMap(report['overflowHex']);
            expect(ovHex['start'], equals(4));
            expect(ovHex['end'], equals(23));
            expect(ovHex['text'], equals('0xFFFFFFFFFFFFFFFFF'));
          }
        },
      );

      test(
        'T3.7.4: double Infinity (1e99999), negative scientific (-2.5e3) & 30-digit BigInt parse without throwing across all 3 modes',
        () {
          for (final report in <Map<String, Object?>>[
            b3aReport,
            b3bReport,
            b3cReport,
          ]) {
            final numerics = _asMapList(report['numerics']);
            expect(
              numerics[4],
              equals(<String, Object?>{'kind': 'flt', 'val': 'Infinity'}),
            );
            expect(
              numerics[5],
              equals(<String, Object?>{'kind': 'flt', 'val': -2500.0}),
            );

            final records = _asMapList(report['records']);
            expect(records[0]['big'], equals('999999999999999999999999999999'));
          }
        },
      );

      test(
        'T3.7.5: build.yaml global mode override actively supersedes @ScannerConfig annotation on generated .g.dart files',
        () {
          final codeGen = b3a.generatedFiles['lib/typed_scanner.g.dart'];
          final tableGen = b3b.generatedFiles['lib/typed_scanner.g.dart'];
          final regexpGen = b3c.generatedFiles['lib/typed_scanner.g.dart'];

          expect(codeGen, isNotNull);
          expect(tableGen, isNotNull);
          expect(regexpGen, isNotNull);

          expect(codeGen, isNot(contains('ScannerTable')));
          expect(codeGen, isNot(contains('runTableMatch')));
          expect(codeGen, isNot(contains('RegExp(')));

          expect(tableGen, contains('ScannerTable'));
          expectSurrogateSafe15BitDartTables(tableGen!);

          expect(regexpGen, contains('RegExp('));
          expect(regexpGen, isNot(contains('ScannerTable')));
        },
      );

      test(
        'T3.7.6: full 3-way serialized output identity across code (B3A) == table (B3B) == regexp (B3C)',
        () {
          expect(b3bReport, equals(b3aReport));
          expect(b3cReport, equals(b3aReport));
        },
      );
    },
  );

  // =========================================================================
  // Group 8 — CLI × build_runner × Annotations (5 tests, Batch B4 + cliTempDir)
  // =========================================================================
  group('Group 8 — CLI x build_runner x Annotations', () {
    late E2eTempPackageResult b4;
    late Map<String, Object?> b4Report;
    Directory? cliTempDir;

    setUpAll(() async {
      b4 = await E2eWorkspacePaths.runTempBuildAndExecute(
        libFiles: const <String, String>{
          'lib/mixed_scanner.dart': _mixedScannerSource,
        },
        entryMainDart: _runMixedMainDart,
      );
      expect(b4.succeeded, isTrue, reason: 'Batch B4 failed:\n$b4');
      b4Report = _decodeMarkedJsonMap(b4.runResult!);

      cliTempDir = await _createCliTempPackage(
        files: const <String, String>{
          'lib/mixed_scanner.dart': _mixedScannerSource,
          'bin/run_mixed.dart': _runMixedMainDart,
        },
      );
    });

    tearDownAll(() async {
      final dir = cliTempDir;
      if (dir != null && dir.existsSync()) {
        await dir.delete(recursive: true);
      }
    });

    test(
      'T3.8.1: @ScanRule.string caseSensitive false/true + literal metacharacter escaping + @ScanRule regex rules',
      () {
        expect(
          b4Report['tokens'],
          equals(<String>[
            'SELECT:SELECT',
            'ID:col',
            'AS_LOWER:as',
            'ID:alias',
            'FROM:FROM',
            'ID:tbl',
            'ID:AS',
            'ID:upper',
            'INC:++',
            'POW:**',
            r'GLOB:$.*',
            'ELLIPSIS:(...)',
            'ID:selector',
            'NUM:42',
          ]),
        );
        expect(b4Report['dotsTokens'], equals(<String>['ID:abc']));

        final dollarErr = _asMap(b4Report['dollarErr']);
        expect(dollarErr['message'], equals('Unexpected character'));
        expect(dollarErr['offset'], equals(0));
        expect(dollarErr['text'], equals(r'$'));
      },
    );

    test(
      'T3.8.2: dart run re2dart compile lib/mixed_scanner.dart --mode=<all 6 modes> + validators + dart format parity',
      () async {
        const modeExtensions = <String, String>{
          'code': 'dart',
          'table': 'dart',
          'regexp': 'dart',
          'json': 'json',
          'dot': 'dot',
          'mermaid': 'mmd',
        };
        // Modes written via -o using mode-appropriate file extensions.
        final outFiles = <String, String>{};
        for (final mode in <String>['code', 'table', 'json']) {
          final outRel = 'out_$mode.${modeExtensions[mode]!}';
          final res = await E2eWorkspacePaths.runRe2dartCli(
            <String>[
              'compile',
              'lib/mixed_scanner.dart',
              '--mode=$mode',
              '-o',
              outRel,
            ],
            workingDirectory: cliTempDir!.path,
          );
          expect(
            res.succeeded,
            isTrue,
            reason: 'CLI compile --mode=$mode failed:\n$res',
          );
          outFiles[mode] = await File(
            p.join(cliTempDir!.path, outRel),
          ).readAsString();
        }

        // Modes written to stdout.
        for (final mode in <String>['regexp', 'dot', 'mermaid']) {
          final res = await E2eWorkspacePaths.runRe2dartCli(
            <String>['compile', 'lib/mixed_scanner.dart', '--mode=$mode'],
            workingDirectory: cliTempDir!.path,
          );
          expect(
            res.succeeded,
            isTrue,
            reason: 'CLI compile --mode=$mode (stdout) failed:\n$res',
          );
          outFiles[mode] = res.stdout;
        }

        expectValidScannerIrJson(
          outFiles['json']!,
          expectedRuleCount: 10,
          expectedUnicode: true,
          expectedMatchPolicy: 'longestMatch',
        );
        final irMatches = _scanAllIr(outFiles['json']!, _mixedInput);
        expect(irMatches, hasLength(27));
        expect(irMatches.where((m) => m.ruleId != 9), hasLength(14));

        expectValidDotGraph(outFiles['dot']!);
        expectValidMermaidDiagram(outFiles['mermaid']!);
        expect(outFiles['code']!, isNot(contains('ScannerTable')));
        expect(outFiles['code']!, isNot(contains('RegExp(')));
        expectSurrogateSafe15BitDartTables(outFiles['table']!);
        expect(outFiles['regexp']!, contains('RegExp('));
        expect(outFiles['regexp']!, isNot(contains('ScannerTable')));

        await _expectDartFormatted(
          outFiles['code']!,
          stdinName: 'mixed_code.g.dart',
          workingDirectory: cliTempDir!.path,
        );
        await _expectDartFormatted(
          outFiles['table']!,
          stdinName: 'mixed_table.g.dart',
          workingDirectory: cliTempDir!.path,
        );
        await _expectDartFormatted(
          outFiles['regexp']!,
          stdinName: 'mixed_regexp.g.dart',
          workingDirectory: cliTempDir!.path,
        );
      },
    );

    test(
      'T3.8.3: dart run re2dart compile with --code-strategy, --table-layout, --pattern & .json rule-spec input',
      () async {
        for (final strategy in <String>[
          'loopSwitch',
          'nestedIfs',
          'classSwitch',
          'stateFunctions',
        ]) {
          final res = await E2eWorkspacePaths.runRe2dartCli(
            <String>[
              'compile',
              'lib/mixed_scanner.dart',
              '--mode=code',
              '--code-strategy=$strategy',
            ],
            workingDirectory: cliTempDir!.path,
          );
          expect(
            res.succeeded,
            isTrue,
            reason: 'CLI --code-strategy=$strategy failed:\n$res',
          );
          expect(res.stdout.trim(), isNotEmpty);
          await _expectDartFormatted(
            res.stdout,
            stdinName: 'mixed_$strategy.g.dart',
            workingDirectory: cliTempDir!.path,
          );
        }

        for (final layout in <String>['equivalenceStride', 'rowDisplacement']) {
          final res = await E2eWorkspacePaths.runRe2dartCli(
            <String>[
              'compile',
              'lib/mixed_scanner.dart',
              '--mode=table',
              '--table-layout=$layout',
            ],
            workingDirectory: cliTempDir!.path,
          );
          expect(
            res.succeeded,
            isTrue,
            reason: 'CLI --table-layout=$layout failed:\n$res',
          );
          expectSurrogateSafe15BitDartTables(res.stdout);
          await _expectDartFormatted(
            res.stdout,
            stdinName: 'mixed_$layout.g.dart',
            workingDirectory: cliTempDir!.path,
          );
        }

        // --pattern single-pattern compilation for json, dot, mermaid.
        final patJson = await E2eWorkspacePaths.runRe2dartCli(
          const <String>['compile', '--pattern=(?<n>[0-9]+)', '--mode=json'],
          workingDirectory: cliTempDir!.path,
        );
        expect(
          patJson.succeeded,
          isTrue,
          reason: 'CLI --pattern json failed:\n$patJson',
        );
        expectValidScannerIrJson(patJson.stdout, expectedRuleCount: 1);
        final patMatch = interpretJsonIrString(patJson.stdout, '42', 0)!;
        expect((patMatch.start, patMatch.end), equals((0, 2)));
        expect(patMatch.namedCaptureText('42', 'n'), equals('42'));

        final patDot = await E2eWorkspacePaths.runRe2dartCli(
          const <String>['compile', '--pattern=(?<n>[0-9]+)', '--mode=dot'],
          workingDirectory: cliTempDir!.path,
        );
        expect(
          patDot.succeeded,
          isTrue,
          reason: 'CLI --pattern dot failed:\n$patDot',
        );
        expectValidDotGraph(patDot.stdout);

        final patMermaid = await E2eWorkspacePaths.runRe2dartCli(
          const <String>['compile', '--pattern=(?<n>[0-9]+)', '--mode=mermaid'],
          workingDirectory: cliTempDir!.path,
        );
        expect(
          patMermaid.succeeded,
          isTrue,
          reason: 'CLI --pattern mermaid failed:\n$patMermaid',
        );
        expectValidMermaidDiagram(patMermaid.stdout);

        // .json rule-spec input file.
        final rulesJsonFile = File(p.join(cliTempDir!.path, 'rules.json'));
        await rulesJsonFile.writeAsString(
          jsonEncode(<String, Object?>{
            'unicode': true,
            'matchPolicy': 'longestMatch',
            'rules': <Map<String, Object?>>[
              <String, Object?>{'name': 'num', 'pattern': '[0-9]+'},
              <String, Object?>{'name': 'word', 'pattern': '[a-z]+'},
            ],
          }),
        );

        final specJson = await E2eWorkspacePaths.runRe2dartCli(
          const <String>['compile', 'rules.json', '--mode=json'],
          workingDirectory: cliTempDir!.path,
        );
        expect(
          specJson.succeeded,
          isTrue,
          reason: 'CLI rules.json --mode=json failed:\n$specJson',
        );
        expectValidScannerIrJson(
          specJson.stdout,
          expectedRuleCount: 2,
          expectedUnicode: true,
        );
        final scanned = _scanAllIr(specJson.stdout, 'abc123');
        expect(
          scanned.map((m) => (m.ruleId, m.start, m.end)).toList(),
          equals(<(int, int, int)>[(1, 0, 3), (0, 3, 6)]),
        );

        final specTable = await E2eWorkspacePaths.runRe2dartCli(
          const <String>['compile', 'rules.json', '--mode=table'],
          workingDirectory: cliTempDir!.path,
        );
        expect(
          specTable.succeeded,
          isTrue,
          reason: 'CLI rules.json --mode=table failed:\n$specTable',
        );
        expectSurrogateSafe15BitDartTables(specTable.stdout);
      },
    );

    test(
      'T3.8.4: dart run re2dart --check lifecycle (missing -> generate -> pass -> drift -> regenerate -> pass) + dart format parity',
      () async {
        final brGen = b4.generatedFiles['lib/mixed_scanner.g.dart'];
        expect(brGen, isNotNull);
        await _expectDartFormatted(
          brGen!,
          stdinName: 'mixed_scanner_br.g.dart',
          workingDirectory: cliTempDir!.path,
        );

        final genFile = File(
          p.join(cliTempDir!.path, 'lib', 'mixed_scanner.g.dart'),
        );
        try {
          if (genFile.existsSync()) {
            await genFile.delete();
          }
          expect(genFile.existsSync(), isFalse);

          // 1. Missing .g.dart -> --check exits non-zero.
          final checkMissing = await E2eWorkspacePaths.runRe2dartCli(
            const <String>['--check', 'lib/mixed_scanner.dart'],
            workingDirectory: cliTempDir!.path,
          );
          expect(
            checkMissing.succeeded,
            isFalse,
            reason:
                'CLI --check must fail when lib/mixed_scanner.g.dart is absent:\n$checkMissing',
          );

          // 2. Generate .g.dart via CLI -> exits 0, creates formatted file.
          final genInitial = await E2eWorkspacePaths.runRe2dartCli(
            const <String>['lib/mixed_scanner.dart'],
            workingDirectory: cliTempDir!.path,
          );
          expect(
            genInitial.succeeded,
            isTrue,
            reason: 'Initial CLI generate failed:\n$genInitial',
          );
          expect(genFile.existsSync(), isTrue);
          await _expectDartFormatted(
            await genFile.readAsString(),
            stdinName: 'mixed_scanner.g.dart',
            workingDirectory: cliTempDir!.path,
          );

          // 3. --check on fresh CLI-generated output -> exits 0.
          final checkFresh = await E2eWorkspacePaths.runRe2dartCli(
            const <String>['--check', 'lib/mixed_scanner.dart'],
            workingDirectory: cliTempDir!.path,
          );
          expect(
            checkFresh.succeeded,
            isTrue,
            reason:
                'CLI --check should accept fresh CLI-generated output:\n$checkFresh',
          );

          // 4. Append drift comment -> --check exits non-zero.
          await genFile.writeAsString(
            '// drift\n',
            mode: FileMode.append,
          );

          final checkDrift = await E2eWorkspacePaths.runRe2dartCli(
            const <String>['--check', 'lib/mixed_scanner.dart'],
            workingDirectory: cliTempDir!.path,
          );
          expect(
            checkDrift.succeeded,
            isFalse,
            reason: 'CLI --check must fail on mutated .g.dart:\n$checkDrift',
          );

          // 5. Regenerate via CLI -> exits 0, drift removed, --check exits 0.
          final regen = await E2eWorkspacePaths.runRe2dartCli(
            const <String>['lib/mixed_scanner.dart'],
            workingDirectory: cliTempDir!.path,
          );
          expect(
            regen.succeeded,
            isTrue,
            reason: 'CLI regenerate failed:\n$regen',
          );
          final restoredSource = await genFile.readAsString();
          expect(restoredSource, isNot(contains('// drift')));
          await _expectDartFormatted(
            restoredSource,
            stdinName: 'mixed_scanner.g.dart',
            workingDirectory: cliTempDir!.path,
          );

          final checkAfter = await E2eWorkspacePaths.runRe2dartCli(
            const <String>['--check', 'lib/mixed_scanner.dart'],
            workingDirectory: cliTempDir!.path,
          );
          expect(
            checkAfter.succeeded,
            isTrue,
            reason: 'CLI --check must pass after regeneration:\n$checkAfter',
          );
        } finally {
          if (genFile.existsSync()) {
            await genFile.delete();
          }
        }
      },
    );

    test(
      'T3.8.5: runtime execution equivalence between CLI-generated .g.dart (code/table/regexp) and build_runner',
      () async {
        final genFile = File(
          p.join(cliTempDir!.path, 'lib', 'mixed_scanner.g.dart'),
        );
        try {
          final invocations = <(String, List<String>)>[
            ('code', const <String>['lib/mixed_scanner.dart']),
            ('table', const <String>['--mode=table', 'lib/mixed_scanner.dart']),
            (
              'regexp',
              const <String>['--mode=regexp', 'lib/mixed_scanner.dart'],
            ),
          ];

          for (final inv in invocations) {
            final gen = await E2eWorkspacePaths.runRe2dartCli(
              inv.$2,
              workingDirectory: cliTempDir!.path,
            );
            expect(
              gen.succeeded,
              isTrue,
              reason: 'CLI generate (${inv.$1}) failed:\n$gen',
            );
            expect(genFile.existsSync(), isTrue);

            final genSource = await genFile.readAsString();
            if (inv.$1 == 'code') {
              expect(genSource, isNot(contains('ScannerTable')));
              expect(genSource, isNot(contains('RegExp(')));
            } else if (inv.$1 == 'table') {
              expectSurrogateSafe15BitDartTables(genSource);
            } else {
              expect(genSource, contains('RegExp('));
              expect(genSource, isNot(contains('ScannerTable')));
            }
            await _expectDartFormatted(
              genSource,
              stdinName: 'mixed_scanner_${inv.$1}.g.dart',
              workingDirectory: cliTempDir!.path,
            );

            final proc = await Process.run(
              Platform.resolvedExecutable,
              const <String>['run', '--enable-asserts', 'bin/run_mixed.dart'],
              workingDirectory: cliTempDir!.path,
              stdoutEncoding: utf8,
              stderrEncoding: utf8,
            );
            final runRes = E2eProcessResult(
              exitCode: proc.exitCode,
              stdout: '${proc.stdout}',
              stderr: '${proc.stderr}',
            );
            expect(
              runRes.succeeded,
              isTrue,
              reason: 'Running CLI (${inv.$1}) failed:\n$runRes',
            );
            final cliReport = _decodeMarkedJsonMap(runRes);
            expect(
              cliReport,
              equals(b4Report),
              reason:
                  'CLI (${inv.$1}) output diverged from build_runner baseline',
            );
          }
        } finally {
          if (genFile.existsSync()) {
            await genFile.delete();
          }
        }
      },
    );
  });
}

// ===========================================================================
// Shared Local Helpers
// ===========================================================================

String _compileSingleJson(
  String pattern, {
  bool unicode = true,
  bool caseSensitive = true,
  bool multiLine = false,
  bool dotAll = false,
  MatchPolicy matchPolicy = MatchPolicy.leftmostFirst,
  bool allowEmptyMatch = true,
  bool minimize = true,
  bool allocateRegisters = true,
}) {
  final json = compileScanner(
    <RuleSpec>[
      RuleSpec(
        'r0',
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
    checkShadowing: false,
    minimize: minimize,
    allocateRegisters: allocateRegisters,
  ).toJson();
  expectValidScannerIrJson(
    json,
    expectedRuleCount: 1,
    expectedUnicode: unicode,
    expectedMatchPolicy: matchPolicy.name,
  );
  return json;
}

List<E2eIrMatch> _scanAllIr(String jsonStr, String input) {
  final matches = <E2eIrMatch>[];
  var pos = 0;
  while (pos < input.length) {
    final m = interpretJsonIrString(
      jsonStr,
      input,
      pos,
      stickySurrogateStepBack: false,
    );
    expect(m, isNotNull, reason: 'IR failed to match at pos=$pos of "$input"');
    expect(
      m!.end,
      greaterThan(pos),
      reason: 'IR made zero progress at pos=$pos',
    );
    matches.add(m);
    pos = m.end;
  }
  return matches;
}

Map<String, Object?> _asMap(Object? value) {
  expect(value, isA<Map<String, Object?>>());
  return value as Map<String, Object?>;
}

List<Map<String, Object?>> _asMapList(Object? value) {
  expect(value, isA<List<Object?>>());
  return <Map<String, Object?>>[
    for (final item in value as List<Object?>) _asMap(item),
  ];
}

Map<String, Object?> _decodeMarkedJsonMap(E2eProcessResult runResult) {
  final lines = const LineSplitter().convert(runResult.stdout);
  for (final line in lines) {
    if (line.startsWith(_jsonMarker)) {
      return jsonDecode(line.substring(_jsonMarker.length))
          as Map<String, Object?>;
    }
  }
  fail(
    'Missing $_jsonMarker line in stdout.\n'
    'STDOUT:\n${runResult.stdout}\nSTDERR:\n${runResult.stderr}',
  );
}

Future<void> _expectDartFormatted(
  String dartCode, {
  String stdinName = 'out.dart',
  String? workingDirectory,
}) async {
  final proc = await Process.start(
    Platform.resolvedExecutable,
    <String>['format', '--output=show', '--stdin-name=$stdinName'],
    workingDirectory: workingDirectory,
  );
  final stdoutFuture = proc.stdout.transform(utf8.decoder).join();
  final stderrFuture = proc.stderr.transform(utf8.decoder).join();
  proc.stdin.write(dartCode);
  await proc.stdin.close();
  final stdoutText = await stdoutFuture;
  final stderrText = await stderrFuture;
  final exitCode = await proc.exitCode;
  expect(
    exitCode,
    equals(0),
    reason: 'dart format failed on $stdinName (exit $exitCode):\n$stderrText',
  );
  expect(
    dartCode.replaceAll('\r\n', '\n'),
    equals(stdoutText.replaceAll('\r\n', '\n')),
    reason: '$stdinName does not match SDK dart format output',
  );
}

Future<Directory> _createCliTempPackage({
  required Map<String, String> files,
}) async {
  final tempDir = await Directory.systemTemp.createTemp('re2dart_e2e_cli_');
  try {
    final re2dartPathJson = jsonEncode(E2eWorkspacePaths.re2dartPackageDir);
    final pubspec =
        '''
name: ${E2eWorkspacePaths.tempPackageName}
publish_to: none

environment:
  sdk: ^3.11.0

dependencies:
  re2dart:
    path: $re2dartPathJson
  source_span: ^1.10.2
''';
    await File(p.join(tempDir.path, 'pubspec.yaml')).writeAsString(pubspec);
    for (final entry in files.entries) {
      final f = File(p.join(tempDir.path, entry.key));
      await f.parent.create(recursive: true);
      await f.writeAsString(entry.value);
    }

    var pubGet = await Process.run(
      Platform.resolvedExecutable,
      const <String>['pub', 'get', '--offline'],
      workingDirectory: tempDir.path,
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    if (pubGet.exitCode != 0) {
      pubGet = await Process.run(
        Platform.resolvedExecutable,
        const <String>['pub', 'get'],
        workingDirectory: tempDir.path,
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
    }
    expect(
      pubGet.exitCode,
      equals(0),
      reason:
          'CLI temp package pub get failed:\n${pubGet.stdout}\n${pubGet.stderr}',
    );
    return tempDir;
  } catch (_) {
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
    rethrow;
  }
}

String _buildOverrideYaml(String mode) =>
    '''
targets:
  \$default:
    builders:
      re2dart:re2dart:
        options:
          mode: $mode
''';

// ===========================================================================
// Group 5 (Batch B1) — Master 22-Rule Fixtures (7 Isolated Scanner Files)
// ===========================================================================

const _masterCorpus =
    'host : num(42)\n'
    'return returnValue // skip me\n'
    'if elseIf == 3.14e-2 ** 2 != 123456789012345678901234567890n\n'
    '#debug return: "hello" <= >= + - * = else x_1';

const _masterRuleSpecs = <RuleSpec>[
  RuleSpec('wrappedInt', RulePattern.regexp(r'num\((?<n>[0-9]+)\)')),
  RuleSpec(
    'label',
    RulePattern.regexp(r'(?<label>[a-zA-Z_][a-zA-Z0-9_]*)(?=\s*:)'),
  ),
  RuleSpec('kwReturn', RulePattern.string('return')),
  RuleSpec('kwIf', RulePattern.string('if')),
  RuleSpec('kwElse', RulePattern.string('else')),
  RuleSpec('opPow', RulePattern.string('**')),
  RuleSpec('opEqEq', RulePattern.string('==')),
  RuleSpec('opNotEq', RulePattern.string('!=')),
  RuleSpec('opLe', RulePattern.string('<=')),
  RuleSpec('opGe', RulePattern.string('>=')),
  RuleSpec('opPlus', RulePattern.string('+')),
  RuleSpec('opMinus', RulePattern.string('-')),
  RuleSpec('opStar', RulePattern.string('*')),
  RuleSpec('opAssign', RulePattern.string('=')),
  RuleSpec('opColon', RulePattern.string(':')),
  RuleSpec(
    'double',
    RulePattern.regexp(r'(?<val>[0-9]+\.[0-9]+(?:[eE][+-]?[0-9]+)?)'),
  ),
  RuleSpec('bigInt', RulePattern.regexp(r'(?<val>[0-9]+)n')),
  RuleSpec('int', RulePattern.regexp(r'(?<val>[0-9]+)')),
  RuleSpec('string', RulePattern.regexp(r'"(?<text>[^"\\]*)"')),
  RuleSpec('ident', RulePattern.regexp(r'(?<id>[a-zA-Z_][a-zA-Z0-9_]*)')),
  RuleSpec('pragma', RulePattern.regexp(r'#[a-zA-Z_][a-zA-Z0-9_]*')),
  RuleSpec('trivia', RulePattern.regexp(r'[ \t\r\n]+|//[^\r\n]*')),
];

const _masterTokenDart = r'''
import 'package:source_span/source_span.dart';

final class MasterTok {
  const MasterTok(
    this.kind,
    this.value,
    this.start,
    this.end,
    this.line,
    this.column,
    this.url,
  );

  factory MasterTok.fromSpan(String kind, String value, FileSpan span) => MasterTok(
    kind,
    value,
    span.start.offset,
    span.end.offset,
    span.start.line,
    span.start.column,
    span.sourceUrl?.toString(),
  );

  final String kind;
  final String value;
  final int start;
  final int end;
  final int line;
  final int column;
  final String? url;

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind,
    'value': value,
    'start': start,
    'end': end,
    'line': line,
    'column': column,
    'url': url,
  };
}
''';

const _masterRulesBody = r'''
  bool emitPragmas = false;

  @ScanRule(r'num\((?<n>[0-9]+)\)')
  MasterTok _wrappedInt(int n) => MasterTok.fromSpan('wrappedInt', '$n', match);

  @ScanRule(r'(?<label>[a-zA-Z_][a-zA-Z0-9_]*)(?=\s*:)')
  MasterTok _label(String label) => MasterTok.fromSpan('label', label, match);

  @ScanRule.string('return')
  MasterTok _kwReturn() => MasterTok.fromSpan('kwReturn', match.text, match);

  @ScanRule.string('if')
  MasterTok _kwIf() => MasterTok.fromSpan('kwIf', match.text, match);

  @ScanRule.string('else')
  MasterTok _kwElse() => MasterTok.fromSpan('kwElse', match.text, match);

  @ScanRule.string('**')
  MasterTok _opPow() => MasterTok.fromSpan('opPow', match.text, match);

  @ScanRule.string('==')
  MasterTok _opEqEq() => MasterTok.fromSpan('opEqEq', match.text, match);

  @ScanRule.string('!=')
  MasterTok _opNotEq() => MasterTok.fromSpan('opNotEq', match.text, match);

  @ScanRule.string('<=')
  MasterTok _opLe() => MasterTok.fromSpan('opLe', match.text, match);

  @ScanRule.string('>=')
  MasterTok _opGe() => MasterTok.fromSpan('opGe', match.text, match);

  @ScanRule.string('+')
  MasterTok _opPlus() => MasterTok.fromSpan('opPlus', match.text, match);

  @ScanRule.string('-')
  MasterTok _opMinus() => MasterTok.fromSpan('opMinus', match.text, match);

  @ScanRule.string('*')
  MasterTok _opStar() => MasterTok.fromSpan('opStar', match.text, match);

  @ScanRule.string('=')
  MasterTok _opAssign() => MasterTok.fromSpan('opAssign', match.text, match);

  @ScanRule.string(':')
  MasterTok _opColon() => MasterTok.fromSpan('opColon', match.text, match);

  @ScanRule(r'(?<val>[0-9]+\.[0-9]+(?:[eE][+-]?[0-9]+)?)')
  MasterTok _double(double val) => MasterTok.fromSpan('double', '$val', match);

  @ScanRule(r'(?<val>[0-9]+)n')
  MasterTok _bigInt(BigInt val) => MasterTok.fromSpan('bigInt', '$val', match);

  @ScanRule(r'(?<val>[0-9]+)')
  MasterTok _int(int val) => MasterTok.fromSpan('int', '$val', match);

  @ScanRule(r'"(?<text>[^"\\]*)"')
  MasterTok _string(String text) => MasterTok.fromSpan('string', text, match);

  @ScanRule(r'(?<id>[a-zA-Z_][a-zA-Z0-9_]*)')
  MasterTok _ident(FileSpan id) {
    assert(id.start.offset == matchStart && id.end.offset == matchEnd);
    return MasterTok.fromSpan('ident', id.text, id);
  }

  @ScanRule(r'#[a-zA-Z_][a-zA-Z0-9_]*')
  MasterTok? _pragma() => emitPragmas ? MasterTok.fromSpan('pragma', match.text, match) : null;

  @ScanRule(r'[ \t\r\n]+|//[^\r\n]*')
  void _trivia() {}
''';

String _masterScannerLibrary({
  required String partFileName,
  required String className,
  required String configArgs,
}) =>
    '''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

import 'master_token.dart';

part '$partFileName';

@ScannerConfig($configArgs)
abstract class $className extends Scanner<MasterTok> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

$_masterRulesBody
}
''';

Map<String, String> _buildBatchB1LibFiles() => <String, String>{
  'lib/master_token.dart': _masterTokenDart,
  'lib/master_code_loop_switch.dart': _masterScannerLibrary(
    partFileName: 'master_code_loop_switch.g.dart',
    className: 'MasterCodeLoopSwitch',
    configArgs: 'mode: ScannerMode.code, codeStrategy: CodeStrategy.loopSwitch',
  ),
  'lib/master_code_nested_ifs.dart': _masterScannerLibrary(
    partFileName: 'master_code_nested_ifs.g.dart',
    className: 'MasterCodeNestedIfs',
    configArgs: 'mode: ScannerMode.code, codeStrategy: CodeStrategy.nestedIfs',
  ),
  'lib/master_code_class_switch.dart': _masterScannerLibrary(
    partFileName: 'master_code_class_switch.g.dart',
    className: 'MasterCodeClassSwitch',
    configArgs:
        'mode: ScannerMode.code, codeStrategy: CodeStrategy.classSwitch',
  ),
  'lib/master_code_state_functions.dart': _masterScannerLibrary(
    partFileName: 'master_code_state_functions.g.dart',
    className: 'MasterCodeStateFunctions',
    configArgs:
        'mode: ScannerMode.code, codeStrategy: CodeStrategy.stateFunctions',
  ),
  'lib/master_table_equiv.dart': _masterScannerLibrary(
    partFileName: 'master_table_equiv.g.dart',
    className: 'MasterTableEquiv',
    configArgs:
        'mode: ScannerMode.table, tableLayout: TableLayout.equivalenceStride',
  ),
  'lib/master_table_row.dart': _masterScannerLibrary(
    partFileName: 'master_table_row.g.dart',
    className: 'MasterTableRow',
    configArgs:
        'mode: ScannerMode.table, tableLayout: TableLayout.rowDisplacement',
  ),
  'lib/master_regexp.dart': _masterScannerLibrary(
    partFileName: 'master_regexp.g.dart',
    className: 'MasterRegExp',
    configArgs: 'mode: ScannerMode.regexp',
  ),
};

const _batchB1EntryMainDart = r'''
import 'dart:convert';

import 'package:re2dart/re2dart.dart';
import 'package:re2dart_e2e_temp/master_code_class_switch.dart';
import 'package:re2dart_e2e_temp/master_code_loop_switch.dart';
import 'package:re2dart_e2e_temp/master_code_nested_ifs.dart';
import 'package:re2dart_e2e_temp/master_code_state_functions.dart';
import 'package:re2dart_e2e_temp/master_regexp.dart';
import 'package:re2dart_e2e_temp/master_table_equiv.dart';
import 'package:re2dart_e2e_temp/master_table_row.dart';
import 'package:re2dart_e2e_temp/master_token.dart';
import 'package:source_span/source_span.dart';

const _corpus =
    'host : num(42)\n'
    'return returnValue // skip me\n'
    'if elseIf == 3.14e-2 ** 2 != 123456789012345678901234567890n\n'
    '#debug return: "hello" <= >= + - * = else x_1';
const _ovPlain = 'x = 99999999999999999999999999999';
const _ovWrapped = 'num(99999999999999999999999999999)';
const _unmatched = 'if x\n  @bad';

List<Map<String, Object?>> _drain(Scanner<MasterTok> scanner) {
  final out = <Map<String, Object?>>[];
  while (true) {
    final t = scanner.scan();
    if (t == null) break;
    out.add(t.toJson());
  }
  return out;
}

Map<String, Object?> _captureErr(Scanner<MasterTok> scanner) {
  try {
    while (scanner.scan() != null) {}
    throw StateError('Expected SourceSpanFormatException');
  } on SourceSpanFormatException catch (e) {
    final s = e.span!;
    return <String, Object?>{
      'message': e.message,
      'start': s.start.offset,
      'end': s.end.offset,
      'line': s.start.line,
      'column': s.start.column,
      'text': s.text,
      'url': s.sourceUrl?.toString(),
    };
  }
}

Map<String, Object?> _exercise(
  Scanner<MasterTok> Function(String, {Uri? sourceUrl, bool emitPragmas}) make,
) {
  final url = Uri.parse('package:demo/master.src');
  return <String, Object?>{
    'noPragma': _drain(make(_corpus, sourceUrl: url, emitPragmas: false)),
    'withPragma': _drain(make(_corpus, sourceUrl: url, emitPragmas: true)),
    'overflowPlain': _captureErr(make(_ovPlain, sourceUrl: url, emitPragmas: false)),
    'overflowWrapped': _captureErr(make(_ovWrapped, sourceUrl: url, emitPragmas: false)),
    'unmatched': _captureErr(make(_unmatched, sourceUrl: url, emitPragmas: false)),
  };
}

void main() {
  final report = <String, Object?>{
    'code:loopSwitch': _exercise((s, {sourceUrl, emitPragmas = false}) {
      final sc = MasterCodeLoopSwitch(s, sourceUrl: sourceUrl);
      sc.emitPragmas = emitPragmas;
      return sc;
    }),
    'code:nestedIfs': _exercise((s, {sourceUrl, emitPragmas = false}) {
      final sc = MasterCodeNestedIfs(s, sourceUrl: sourceUrl);
      sc.emitPragmas = emitPragmas;
      return sc;
    }),
    'code:classSwitch': _exercise((s, {sourceUrl, emitPragmas = false}) {
      final sc = MasterCodeClassSwitch(s, sourceUrl: sourceUrl);
      sc.emitPragmas = emitPragmas;
      return sc;
    }),
    'code:stateFunctions': _exercise((s, {sourceUrl, emitPragmas = false}) {
      final sc = MasterCodeStateFunctions(s, sourceUrl: sourceUrl);
      sc.emitPragmas = emitPragmas;
      return sc;
    }),
    'table:equivalenceStride': _exercise((s, {sourceUrl, emitPragmas = false}) {
      final sc = MasterTableEquiv(s, sourceUrl: sourceUrl);
      sc.emitPragmas = emitPragmas;
      return sc;
    }),
    'table:rowDisplacement': _exercise((s, {sourceUrl, emitPragmas = false}) {
      final sc = MasterTableRow(s, sourceUrl: sourceUrl);
      sc.emitPragmas = emitPragmas;
      return sc;
    }),
    'regexp': _exercise((s, {sourceUrl, emitPragmas = false}) {
      final sc = MasterRegExp(s, sourceUrl: sourceUrl);
      sc.emitPragmas = emitPragmas;
      return sc;
    }),
  };

  print('__RE2DART_T3_JSON__${jsonEncode(report)}');
}
''';

// ===========================================================================
// Group 6 (Batch B2) — Scanner<void>, onUnmatched & SpanScanner Fixtures
// ===========================================================================

const _sinkCommonDart = r'''
import 'package:source_span/source_span.dart';

final class SinkEvent {
  const SinkEvent(
    this.key,
    this.val,
    this.start,
    this.end,
    this.length,
    this.line,
    this.column,
    this.url,
  );

  final String key;
  final int val;
  final int start;
  final int end;
  final int length;
  final int line;
  final int column;
  final String? url;

  Map<String, Object?> toJson() => <String, Object?>{
    'key': key,
    'val': val,
    'start': start,
    'end': end,
    'length': length,
    'line': line,
    'column': column,
    'url': url,
  };
}

final class CustomUnmatchedError implements Exception {
  const CustomUnmatchedError(this.span);
  final FileSpan span;
}
''';

String _sinkScannerLibrary({
  required String partFileName,
  required String className,
  required String modeExpr,
  required bool customOnUnmatched,
}) {
  final customOverride = customOnUnmatched
      ? '''
  final List<Map<String, Object?>> badChars = <Map<String, Object?>>[];

  @override
  Never onUnmatched(FileSpan span) {
    badChars.add(<String, Object?>{
      'offset': span.start.offset,
      'length': span.length,
      'text': span.text,
      'line': span.start.line,
      'column': span.start.column,
      'url': span.sourceUrl?.toString(),
    });
    throw CustomUnmatchedError(span);
  }
'''
      : '';

  return '''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

import 'sink_common.dart';

part '$partFileName';

@ScannerConfig(mode: $modeExpr)
abstract class $className extends Scanner<void> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  final List<SinkEvent> events = <SinkEvent>[];
$customOverride
  @ScanRule(r'(?<k>[a-z]+)=(?<v>[0-9]+)')
  void _kv(FileSpan k, int v) {
    events.add(
      SinkEvent(
        k.text,
        v,
        k.start.offset,
        k.end.offset,
        k.length,
        k.start.line,
        k.start.column,
        k.sourceUrl?.toString(),
      ),
    );
  }

  @ScanRule(r'[ \\t\\r\\n]+')
  void _ws() {}
}
''';
}

const _spanScannerDart = r'''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

part 'span_scanner.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class SpanScanner extends Scanner<FileSpan> {
  factory SpanScanner(String source, {Uri? sourceUrl}) = _$SpanScanner;
  SpanScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'[a-z]+')
  FileSpan _word() => match;

  @ScanRule(r'[\r\n ]+')
  void _sep() {}
}
''';

Map<String, String> _buildBatchB2LibFiles() => <String, String>{
  'lib/sink_common.dart': _sinkCommonDart,
  'lib/sink_code.dart': _sinkScannerLibrary(
    partFileName: 'sink_code.g.dart',
    className: 'SinkCodeScanner',
    modeExpr: 'ScannerMode.code',
    customOnUnmatched: false,
  ),
  'lib/sink_table.dart': _sinkScannerLibrary(
    partFileName: 'sink_table.g.dart',
    className: 'SinkTableScanner',
    modeExpr: 'ScannerMode.table',
    customOnUnmatched: false,
  ),
  'lib/sink_regexp.dart': _sinkScannerLibrary(
    partFileName: 'sink_regexp.g.dart',
    className: 'SinkRegExpScanner',
    modeExpr: 'ScannerMode.regexp',
    customOnUnmatched: false,
  ),
  'lib/custom_sink_code.dart': _sinkScannerLibrary(
    partFileName: 'custom_sink_code.g.dart',
    className: 'CustomSinkCodeScanner',
    modeExpr: 'ScannerMode.code',
    customOnUnmatched: true,
  ),
  'lib/custom_sink_table.dart': _sinkScannerLibrary(
    partFileName: 'custom_sink_table.g.dart',
    className: 'CustomSinkTableScanner',
    modeExpr: 'ScannerMode.table',
    customOnUnmatched: true,
  ),
  'lib/custom_sink_regexp.dart': _sinkScannerLibrary(
    partFileName: 'custom_sink_regexp.g.dart',
    className: 'CustomSinkRegExpScanner',
    modeExpr: 'ScannerMode.regexp',
    customOnUnmatched: true,
  ),
  'lib/span_scanner.dart': _spanScannerDart,
};

const _batchB2EntryMainDart = r'''
import 'dart:convert';

import 'package:re2dart/re2dart.dart';
import 'package:re2dart_e2e_temp/custom_sink_code.dart';
import 'package:re2dart_e2e_temp/custom_sink_regexp.dart';
import 'package:re2dart_e2e_temp/custom_sink_table.dart';
import 'package:re2dart_e2e_temp/sink_code.dart';
import 'package:re2dart_e2e_temp/sink_common.dart';
import 'package:re2dart_e2e_temp/sink_regexp.dart';
import 'package:re2dart_e2e_temp/sink_table.dart';
import 'package:re2dart_e2e_temp/span_scanner.dart';
import 'package:source_span/source_span.dart';

Map<String, Object?> _runOk(
  Scanner<void> scanner,
  List<SinkEvent> Function() getEvents,
) {
  scanner.scan();
  return <String, Object?>{
    'position': scanner.position,
    'sourceLength': scanner.source.length,
    'events': <Map<String, Object?>>[for (final e in getEvents()) e.toJson()],
  };
}

Map<String, Object?> _runDefaultUnmatched(
  Scanner<void> scanner,
  List<SinkEvent> Function() getEvents,
) {
  Map<String, Object?>? err;
  try {
    scanner.scan();
  } on SourceSpanFormatException catch (e) {
    final sp = e.span!;
    err = <String, Object?>{
      'message': e.message,
      'offset': sp.start.offset,
      'length': sp.length,
      'text': sp.text,
      'line': sp.start.line,
      'column': sp.start.column,
      'url': sp.sourceUrl?.toString(),
    };
  }
  return <String, Object?>{
    'events': <Map<String, Object?>>[for (final e in getEvents()) e.toJson()],
    'error': err,
  };
}

Map<String, Object?> _runCustomRecovery(
  Scanner<void> scanner,
  List<SinkEvent> Function() getEvents,
  List<Map<String, Object?>> Function() getBadChars,
) {
  while (scanner.position < scanner.source.length) {
    try {
      scanner.scan();
    } on CustomUnmatchedError {
      scanner.position++;
    }
  }
  return <String, Object?>{
    'events': <Map<String, Object?>>[for (final e in getEvents()) e.toJson()],
    'badChars': getBadChars(),
  };
}

Map<String, Object?> _spanMeta(SourceSpan sp) => <String, Object?>{
  'start': sp.start.offset,
  'end': sp.end.offset,
  'text': sp.text,
  'startLine': sp.start.line,
  'startCol': sp.start.column,
  'endLine': sp.end.line,
  'endCol': sp.end.column,
};

void main() {
  final url = Uri.parse('package:demo/events.log');
  const okInput = 'a=1\nb=2\r\nc=3';
  const badInput = 'a=1\nb=2\r\n  ?c=3';
  const recInput = 'a=1 ? b=2 ! c=3';

  final scCode = SinkCodeScanner(okInput, sourceUrl: url);
  final scTable = SinkTableScanner(okInput, sourceUrl: url);
  final scRegexp = SinkRegExpScanner(okInput, sourceUrl: url);

  final unmCode = SinkCodeScanner(badInput, sourceUrl: url);
  final unmTable = SinkTableScanner(badInput, sourceUrl: url);
  final unmRegexp = SinkRegExpScanner(badInput, sourceUrl: url);

  final cusCode = CustomSinkCodeScanner(recInput, sourceUrl: url);
  final cusTable = CustomSinkTableScanner(recInput, sourceUrl: url);
  final cusRegexp = CustomSinkRegExpScanner(recInput, sourceUrl: url);

  final spanScanner = SpanScanner(
    'aa\nbb\r\ncc\rdd',
    sourceUrl: Uri.parse('package:demo/mixed.txt'),
  );
  final spans = <FileSpan>[];
  while (true) {
    final s = spanScanner.scan();
    if (s == null) break;
    spans.add(s);
  }
  final expandAb = spans[0].expand(spans[1]);
  final expandCd = spans[2].expand(spans[3]);
  final subspanAb = expandAb.subspan(1, 4);
  final unionCd = spanScanner.file.span(7, 10).union(spans[3]);

  final report = <String, Object?>{
    'sinkOk': <String, Object?>{
      'code': _runOk(scCode, () => scCode.events),
      'table': _runOk(scTable, () => scTable.events),
      'regexp': _runOk(scRegexp, () => scRegexp.events),
    },
    'sinkDefaultUnmatched': <String, Object?>{
      'code': _runDefaultUnmatched(unmCode, () => unmCode.events),
      'table': _runDefaultUnmatched(unmTable, () => unmTable.events),
      'regexp': _runDefaultUnmatched(unmRegexp, () => unmRegexp.events),
    },
    'sinkCustomRecovery': <String, Object?>{
      'code': _runCustomRecovery(cusCode, () => cusCode.events, () => cusCode.badChars),
      'table': _runCustomRecovery(cusTable, () => cusTable.events, () => cusTable.badChars),
      'regexp': _runCustomRecovery(cusRegexp, () => cusRegexp.events, () => cusRegexp.badChars),
    },
    'spanOps': <String, Object?>{
      'words': <Map<String, Object?>>[
        for (final s in spans)
          <String, Object?>{
            'text': s.text,
            'start': s.start.offset,
            'end': s.end.offset,
            'line': s.start.line,
            'col': s.start.column,
            'url': s.sourceUrl?.toString(),
          },
      ],
      'expandAb': _spanMeta(expandAb),
      'expandCd': _spanMeta(expandCd),
      'subspanAb': _spanMeta(subspanAb),
      'unionCd': _spanMeta(unionCd),
    },
  };

  print('__RE2DART_T3_JSON__${jsonEncode(report)}');
}
''';

// ===========================================================================
// Group 7 (Batches B3A–B3C) — TypedCapScanner Fixtures (JSON-Safe Doubles)
// ===========================================================================

const _typedTokenDart = r'''
import 'package:source_span/source_span.dart';

Object? encodeJsonDouble(double? value) {
  if (value == null) return null;
  if (value.isNaN) return 'NaN';
  if (value.isInfinite) return value.isNegative ? '-Infinity' : 'Infinity';
  return value;
}

final class TypedTok {
  const TypedTok(this.payload);
  final Map<String, Object?> payload;

  factory TypedTok.record({
    required String name,
    FileSpan? tag,
    int? id,
    double? score,
    BigInt? big,
    String? note,
  }) => TypedTok(<String, Object?>{
    'kind': 'record',
    'name': name,
    'tagText': tag?.text,
    'tagStart': tag?.start.offset,
    'tagEnd': tag?.end.offset,
    'id': id,
    'score': encodeJsonDouble(score),
    'big': big?.toString(),
    'note': note,
  });

  factory TypedTok.numeric(String kind, Object? val) => TypedTok(<String, Object?>{
    'kind': kind,
    'val': val is double ? encodeJsonDouble(val) : val,
  });
}
''';

Map<String, String> _buildBatchB3LibFiles({required String annotationMode}) =>
    <String, String>{
      'lib/typed_token.dart': _typedTokenDart,
      'lib/typed_scanner.dart':
          '''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

import 'typed_token.dart';

part 'typed_scanner.g.dart';

@ScannerConfig(mode: $annotationMode)
abstract class TypedCapScanner extends Scanner<TypedTok> {
  factory TypedCapScanner(String source, {Uri? sourceUrl}) = _\$TypedCapScanner;
  TypedCapScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'rec:(?<name>[a-z]+)(?::(?<tag>[A-Z]+))?(?:#(?<id>[0-9]{1,9}))?(?:@(?<score>[0-9]+\\.[0-9]+))?(?:\\\$(?<big>[0-9]+))?(?:~(?<note>[a-z]+))?')
  TypedTok _record(
    String name,
    FileSpan? tag,
    int? id,
    double? score,
    BigInt? big,
    String? note,
  ) => TypedTok.record(
    name: name,
    tag: tag,
    id: id,
    score: score,
    big: big,
    note: note,
  );

  @ScanRule(r'small\\((?<v>[0-9]{1,9})\\)')
  TypedTok _small(int v) => TypedTok.numeric('small', v);

  @ScanRule(r'big\\((?<v>[0-9]+)\\)')
  TypedTok _big(int v) => TypedTok.numeric('big', v);

  @ScanRule(r'hex\\((?<v>0[xX][0-9a-fA-F]+)\\)')
  TypedTok _hex(int v) => TypedTok.numeric('hex', v);

  @ScanRule(r'flt\\((?<v>[+-]?[0-9]+(?:\\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)\\)')
  TypedTok _flt(double v) => TypedTok.numeric('flt', v);

  @ScanRule(r'[ \\t\\r\\n]+')
  void _ws() {}
}
''',
    };

const _batchB3EntryMainDart = r'''
import 'dart:convert';

import 'package:re2dart_e2e_temp/typed_scanner.dart';
import 'package:source_span/source_span.dart';

List<Map<String, Object?>> _drain(String input) {
  final sc = TypedCapScanner(input);
  final out = <Map<String, Object?>>[];
  while (true) {
    final t = sc.scan();
    if (t == null) break;
    out.add(t.payload);
  }
  return out;
}

Map<String, Object?> _captureOverflow(String input) {
  final sc = TypedCapScanner(input);
  try {
    while (sc.scan() != null) {}
    throw StateError('Expected SourceSpanFormatException for $input');
  } on SourceSpanFormatException catch (e) {
    final sp = e.span!;
    return <String, Object?>{
      'start': sp.start.offset,
      'end': sp.end.offset,
      'text': sp.text,
    };
  }
}

void main() {
  const recordsInput =
      'rec:alpha:TAG#42@3.5\$999999999999999999999999999999~ok '
      'rec:beta rec:gamma#7~only rec:delta:SPAN@1.25';
  const numericInput =
      'small(999999999) big(9223372036854775807) hex(0xFF) hex(0X10) '
      'flt(1e99999) flt(-2.5e3)';
  const overflowDecInput = 'big(9223372036854775808)';
  const overflowHexInput = 'hex(0xFFFFFFFFFFFFFFFFF)';

  final report = <String, Object?>{
    'records': _drain(recordsInput),
    'numerics': _drain(numericInput),
    'overflowDec': _captureOverflow(overflowDecInput),
    'overflowHex': _captureOverflow(overflowHexInput),
  };

  print('__RE2DART_T3_JSON__${jsonEncode(report)}');
}
''';

// ===========================================================================
// Group 8 (Batch B4 + CLI) — MixedScanner Fixture
// ===========================================================================

const _mixedInput =
    r'SELECT col as alias FROM tbl AS upper ++ ** $.* (...) selector 42';

const _mixedScannerSource = r'''
import 'package:re2dart/re2dart.dart';

part 'mixed_scanner.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class MixedScanner extends Scanner<String> {
  factory MixedScanner(String source, {Uri? sourceUrl}) = _$MixedScanner;
  MixedScanner._(super.source, {super.sourceUrl});

  @ScanRule.string('select', caseSensitive: false)
  String _kwSelect() => 'SELECT:${match.text}';

  @ScanRule.string('from', caseSensitive: false)
  String _kwFrom() => 'FROM:${match.text}';

  @ScanRule.string('as', caseSensitive: true)
  String _kwAsLower() => 'AS_LOWER:${match.text}';

  @ScanRule.string('++')
  String _inc() => 'INC:${match.text}';

  @ScanRule.string('**')
  String _pow() => 'POW:${match.text}';

  @ScanRule.string(r'$.*')
  String _glob() => 'GLOB:${match.text}';

  @ScanRule.string('(...)')
  String _ellipsis() => 'ELLIPSIS:${match.text}';

  @ScanRule(r'(?<num>[0-9]+)')
  String _num(int num) => 'NUM:$num';

  @ScanRule(r'(?<id>[a-zA-Z_][a-zA-Z0-9_]*)')
  String _ident(String id) => 'ID:$id';

  @ScanRule(r'[ \t\r\n]+')
  void _ws() {}
}
''';

const _runMixedMainDart = r'''
import 'dart:convert';

import 'package:re2dart_e2e_temp/mixed_scanner.dart';
import 'package:source_span/source_span.dart';

List<String> _drain(String input) {
  final sc = MixedScanner(input);
  final out = <String>[];
  while (true) {
    final t = sc.scan();
    if (t == null) break;
    out.add(t);
  }
  return out;
}

void main() {
  const mixedInput =
      r'SELECT col as alias FROM tbl AS upper ++ ** $.* (...) selector 42';
  const negativeDollar = r'$ab';
  const negativeDots = 'abc';

  Map<String, Object?>? dollarErr;
  try {
    _drain(negativeDollar);
  } on SourceSpanFormatException catch (e) {
    final sp = e.span!;
    dollarErr = <String, Object?>{
      'message': e.message,
      'offset': sp.start.offset,
      'text': sp.text,
    };
  }

  final report = <String, Object?>{
    'tokens': _drain(mixedInput),
    'dotsTokens': _drain(negativeDots),
    'dollarErr': dollarErr,
  };

  print('__RE2DART_T3_JSON__${jsonEncode(report)}');
}
''';
