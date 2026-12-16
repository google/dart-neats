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

import 'package:re2dart/src/annotations.dart';
import 'package:re2dart/src/dfa/charset.dart';
import 'package:re2dart/src/dfa/determinize.dart';
import 'package:re2dart/src/dfa/fallback.dart';
import 'package:re2dart/src/dfa/ir.dart';
import 'package:re2dart/src/dfa/subset_check.dart';
import 'package:re2dart/src/dfa/tnfa.dart';
import 'package:re2dart/src/syntax/ast.dart';
import 'package:re2dart/src/syntax/parser.dart';
import 'package:test/test.dart';

final RegExp _intTargetRe = RegExp(r'^[+-]?(?:[0-9]+|0[xX][0-9a-fA-F]+)$');
final RegExp _doubleTargetRe = RegExp(
  r'^[+-]?(?:(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?|Infinity|NaN)$',
);

final BigInt _minInt64 = BigInt.parse('-9223372036854775808');
final BigInt _maxInt64 = BigInt.parse('9223372036854775807');

RegexNode _parse(
  String pattern, {
  bool unicode = true,
  bool caseSensitive = true,
  bool multiLine = false,
  bool dotAll = false,
  int maxRepeat = 1000,
}) => parseRegex(
  pattern,
  unicode: unicode,
  caseSensitive: caseSensitive,
  multiLine: multiLine,
  dotAll: dotAll,
  maxRepeat: maxRepeat,
);

SubsetCheckResult _check(
  String pattern,
  CaptureTargetType target, {
  bool unicode = true,
  bool caseSensitive = true,
  bool dotAll = false,
  int maxDfaStates = 50000,
}) => checkCaptureSubset(
  _parse(
    pattern,
    unicode: unicode,
    caseSensitive: caseSensitive,
    dotAll: dotAll,
  ),
  target,
  unicode: unicode,
  caseSensitive: caseSensitive,
  dotAll: dotAll,
  maxDfaStates: maxDfaStates,
);

ScannerIr _compileSingleRuleIr(
  String pattern, {
  required MatchPolicy matchPolicy,
  bool unicode = true,
  bool caseSensitive = true,
  bool multiLine = false,
  bool dotAll = false,
}) {
  final ast = _parse(
    pattern,
    unicode: unicode,
    caseSensitive: caseSensitive,
    multiLine: multiLine,
    dotAll: dotAll,
  );
  final lowered = lowerRegexToUtf16(
    ast,
    unicode: unicode,
    caseSensitive: caseSensitive,
    dotAll: dotAll,
  );
  final alphabet = partitionAlphabet(<LoweredNode>[lowered], unicode: unicode);
  final tnfa = buildScannerTnfa(
    <LoweredRule>[LoweredRule(id: 0, name: 'r0', root: lowered)],
    alphabet,
  );
  final tdfa = determinizeTnfa(
    tnfa,
    unicode: unicode,
    matchPolicy: matchPolicy,
  );
  analyzeFallbacksAndDiagnostics(
    tdfa,
    allowEmptyMatch: true,
    checkShadowing: false,
  );
  return tdfa.toScannerIr()..validate();
}

/// Generates all strings up to [maxLen] over [chars].
Iterable<String> _enumerateStrings(List<String> chars, int maxLen) sync* {
  if (maxLen < 0) return;
  yield '';
  if (maxLen == 0) return;
  var layer = <String>[''];
  for (var len = 1; len <= maxLen; len++) {
    final next = <String>[];
    for (final prefix in layer) {
      for (final ch in chars) {
        final s = '$prefix$ch';
        yield s;
        next.add(s);
      }
    }
    layer = next;
  }
}

void main() {
  group('SubsetCheckResult model', () {
    test('equality, hashCode, and toString behave consistently', () {
      const a = SubsetCheckResult(isValid: true, isGuaranteed64BitInt: true);
      const b = SubsetCheckResult(isValid: true, isGuaranteed64BitInt: true);
      const c = SubsetCheckResult(isValid: true);
      const d = SubsetCheckResult(isValid: false, counterexample: 'a');
      const e = SubsetCheckResult(isValid: false, counterexample: 'a');

      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
      expect(a, isNot(equals(c)));
      expect(d, equals(e));
      expect(d.hashCode, equals(e.hashCode));
      expect(a.toString(), contains('isValid: true'));
      expect(d.toString(), contains('counterexample: a'));
    });
  });

  group('checkCaptureSubset — intType & bigIntType valid patterns', () {
    test('accepts standard decimal and hex integer patterns', () {
      final validPatterns = <(String, bool, List<String>)>[
        (r'[0-9]+', true, const ['0', '42', '007', '999999']),
        (r'\d+', true, const ['0', '123456789']),
        (r'[+-]?[0-9]+', true, const ['0', '+0', '-0', '+42', '-42']),
        (
          r'0[xX][0-9a-fA-F]+',
          true,
          const ['0x0', '0X1aF', '0xDEADBEEF'],
        ),
        (
          r'[+-]?0[xX][0-9a-fA-F]+',
          true,
          const ['0x1', '+0x1F', '-0X2a'],
        ),
        (
          r'[+-]?(?:[0-9]+|0[xX][0-9a-fA-F]+)',
          true,
          const ['0', '-0', '+123', '-0xFF', '+0X0'],
        ),
        (r'0x[0-9a-f]+', false, const ['0x0', '0X1aF', '0xbeef']),
        (r'42', true, const ['42']),
        (r'-0', true, const ['-0']),
        (r'\+0x1F', true, const ['+0x1F']),
      ];

      for (final (pat, cs, samples) in validPatterns) {
        final intRes = _check(
          pat,
          CaptureTargetType.intType,
          caseSensitive: cs,
        );
        expect(intRes.isValid, isTrue, reason: 'intType: $pat');
        expect(intRes.counterexample, isNull, reason: 'intType: $pat');

        final bigRes = _check(
          pat,
          CaptureTargetType.bigIntType,
          caseSensitive: cs,
        );
        expect(bigRes.isValid, isTrue, reason: 'bigIntType: $pat');
        expect(bigRes.counterexample, isNull, reason: 'bigIntType: $pat');
        expect(
          bigRes.isGuaranteed64BitInt,
          isFalse,
          reason: 'bigIntType: $pat',
        );

        for (final s in samples) {
          expect(_intTargetRe.hasMatch(s), isTrue, reason: '$pat sample $s');
          expect(() => int.parse(s), returnsNormally, reason: '$pat sample $s');
          expect(
            () => BigInt.parse(s),
            returnsNormally,
            reason: '$pat sample $s',
          );
        }
      }
    });

    test('empty language is vacuously valid for all target types', () {
      for (final pat in const [r'[^\s\S]', r'\P{Any}', r'(?!)a']) {
        // Construct empty language without negative lookahead syntax.
        if (pat == r'(?!)a') continue;
        final intRes = _check(pat, CaptureTargetType.intType);
        expect(intRes.isValid, isTrue, reason: pat);
        expect(intRes.counterexample, isNull);
        expect(intRes.isGuaranteed64BitInt, isTrue, reason: pat);

        final bigRes = _check(pat, CaptureTargetType.bigIntType);
        expect(bigRes.isValid, isTrue, reason: pat);
        expect(bigRes.isGuaranteed64BitInt, isFalse, reason: pat);

        final dblRes = _check(pat, CaptureTargetType.doubleType);
        expect(dblRes.isValid, isTrue, reason: pat);
        expect(dblRes.isGuaranteed64BitInt, isFalse, reason: pat);
      }

      // Direct-API empty character class `[]` (CharClassNode([], negated: false)).
      final emptyAst = CharClassNode(const <CharClassItem>[], negated: false);
      final intEmpty = checkCaptureSubset(emptyAst, CaptureTargetType.intType);
      expect(intEmpty.isValid, isTrue);
      expect(intEmpty.isGuaranteed64BitInt, isTrue);

      final bigEmpty = checkCaptureSubset(
        emptyAst,
        CaptureTargetType.bigIntType,
      );
      expect(bigEmpty.isValid, isTrue);
      expect(bigEmpty.isGuaranteed64BitInt, isFalse);
    });

    test('bigIntType always reports isGuaranteed64BitInt == false', () {
      for (final pat in const [r'1', r'[0-9]{1,5}', r'0+', r'0x[0-7]{1,10}']) {
        final res = _check(pat, CaptureTargetType.bigIntType);
        expect(res.isValid, isTrue, reason: pat);
        expect(res.isGuaranteed64BitInt, isFalse, reason: pat);
      }
    });
  });

  group(
    'checkCaptureSubset — intType & bigIntType invalid + shortest witness',
    () {
      test(
        'rejects invalid patterns with true shortest readable counterexamples',
        () {
          final invalidCases = <(String, int, String?)>[
            (r'[0-9]*', 0, ''),
            (r'[+-]?', 0, ''),
            (r'[+-]', 1, '+'),
            (r'[0-9a-fA-F]+', 1, 'a'),
            (r'0x[0-9a-fA-F]*', 2, '0x'),
            (r'\s*[0-9]+', 2, ' 0'), // Strict zero-whitespace rejection!
            (r'[0-9]+\s*', 2, '0 '),
            (r'[0-9]+\.[0-9]+', 3, '0.0'),
            (r'.+', 1, 'a'), // Readable ASCII 'a', NOT '\u0000'
            (r'00x1', 4, '00x1'),
            (r'\p{Nd}+', 1, null), // Non-ASCII Unicode decimal digit
            (
              r'[\u{1F600}-\u{1F64F}]+',
              2,
              '😀',
            ), // Valid astral surrogate pair!
          ];

          for (final (pat, expectedLen, exactWitness) in invalidCases) {
            final re = RegExp('^(?:$pat)\$', unicode: true);
            for (final target in const [
              CaptureTargetType.intType,
              CaptureTargetType.bigIntType,
            ]) {
              final res = _check(pat, target);
              expect(res.isValid, isFalse, reason: '$target: $pat');
              expect(
                res.isGuaranteed64BitInt,
                isFalse,
                reason: '$target: $pat',
              );
              final ce = res.counterexample!;
              expect(
                ce.length,
                equals(expectedLen),
                reason: '$target: $pat -> "$ce"',
              );
              if (exactWitness != null) {
                expect(ce, equals(exactWitness), reason: '$target: $pat');
              }
              expect(re.hasMatch(ce), isTrue, reason: '$pat must match "$ce"');
              expect(
                _intTargetRe.hasMatch(ce),
                isFalse,
                reason: 'target must reject "$ce" for $pat',
              );
              // Strict zero-whitespace: int.parse accepts " 0" / "0 ", while our
              // target DFA intentionally forbids whitespace.
              if (!ce.contains(' ')) {
                expect(
                  () => int.parse(ce),
                  throwsFormatException,
                  reason: 'int.parse should reject "$ce" for $pat',
                );
              }
            }
          }
        },
      );

      test(
        'verifies counterexample minimality exhaustively on small alphabets',
        () {
          final miniCases = <(String, List<String>)>[
            (r'(?:0|1|a){1,3}', const ['0', '1', 'a']),
            (r'0x[0-9a-f]*', const ['0', 'x', 'a']),
            (r'[+-]?[0-9]*', const ['+', '-', '0']),
            (r'[0-9]+(?:\.[0-9]+)?', const ['0', '.']),
            (r'00x[0-9]+', const ['0', 'x', '1']),
          ];

          for (final (pat, chars) in miniCases) {
            final res = _check(pat, CaptureTargetType.intType);
            expect(res.isValid, isFalse, reason: pat);
            final ce = res.counterexample!;
            final re = RegExp('^(?:$pat)\$', unicode: true);

            // No strictly shorter string over `chars` may be a counterexample.
            for (final s in _enumerateStrings(chars, ce.length - 1)) {
              final isCounterexample =
                  re.hasMatch(s) && !_intTargetRe.hasMatch(s);
              expect(
                isCounterexample,
                isFalse,
                reason: '$pat had shorter witness "$s" than "$ce"',
              );
            }
          }
        },
      );
    },
  );

  group('checkCaptureSubset — doubleType valid & invalid', () {
    test('accepts valid double patterns and matches live double.parse', () {
      final validPatterns = <(String, bool, List<String>)>[
        (r'[0-9]+', true, const ['0', '42']),
        (r'[+-]?[0-9]+(?:\.[0-9]*)?', true, const ['0', '1.', '-0.', '+1.5']),
        (r'[+-]?\.[0-9]+', true, const ['.1', '+.5', '-.25']),
        (
          r'[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?',
          true,
          const ['1.e2', '.1e-2', '+1.5E+3', '-0.', '1.'],
        ),
        (r'[+-]?Infinity', true, const ['Infinity', '+Infinity', '-Infinity']),
        (r'[+-]?NaN', true, const ['NaN', '+NaN', '-NaN']),
        (
          r'[+-]?(?:(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?|Infinity|NaN)',
          true,
          const ['0', '1.', '.5', '1e-9', '-Infinity', '+NaN'],
        ),
        (
          r'[0-9]+(?:e[+-]?[0-9]+)?',
          false,
          const ['1e2', '1E-2', '9E+0'],
        ),
        (r'1\.', true, const ['1.']),
        (r'\.5', true, const ['.5']),
      ];

      for (final (pat, cs, samples) in validPatterns) {
        final res = _check(
          pat,
          CaptureTargetType.doubleType,
          caseSensitive: cs,
        );
        expect(res.isValid, isTrue, reason: pat);
        expect(res.counterexample, isNull, reason: pat);
        expect(res.isGuaranteed64BitInt, isFalse, reason: pat);
        for (final s in samples) {
          expect(_doubleTargetRe.hasMatch(s), isTrue, reason: '$pat: $s');
          expect(() => double.parse(s), returnsNormally, reason: '$pat: $s');
        }
      }
    });

    test(
      'rejects invalid double patterns with shortest readable witnesses',
      () {
        final invalidCases = <(String, bool, int, String?)>[
          (r'[0-9]*', true, 0, ''),
          (r'[0-9]*\.[0-9]*', true, 1, '.'),
          (r'[0-9]+e[+-]?[0-9]*', true, 2, '0e'),
          (r'[0-9]+e[+-]', true, 3, '0e+'),
          (r'\.e[0-9]+', true, 3, '.e0'),
          (r'0x[0-9a-fA-F]+', true, 3, '0xa'),
          (
            r'Infinity',
            false,
            8,
            'infinity',
          ), // Case-insensitive fails double.parse!
          (r'NaN', false, 3, 'nan'),
          (r'\s*[0-9]+', true, 2, ' 0'), // Strict zero whitespace!
          (r'1.', true, 2, '1a'), // Unescaped dot!
        ];

        for (final (pat, cs, expectedLen, exactWitness) in invalidCases) {
          final res = _check(
            pat,
            CaptureTargetType.doubleType,
            caseSensitive: cs,
          );
          expect(res.isValid, isFalse, reason: pat);
          expect(res.isGuaranteed64BitInt, isFalse, reason: pat);
          final ce = res.counterexample!;
          expect(ce.length, equals(expectedLen), reason: '$pat -> "$ce"');
          if (exactWitness != null) {
            expect(ce, equals(exactWitness), reason: pat);
          }
          final re = RegExp('^(?:$pat)\$', unicode: true, caseSensitive: cs);
          expect(re.hasMatch(ce), isTrue, reason: '$pat must match "$ce"');
          expect(_doubleTargetRe.hasMatch(ce), isFalse, reason: '$pat: "$ce"');
          if (!ce.contains(' ')) {
            expect(
              () => double.parse(ce),
              throwsFormatException,
              reason: 'double.parse should reject "$ce" for $pat',
            );
          }
        }
      },
    );
  });

  group('checkCaptureSubset — sound over-approximation & flags', () {
    test('strips assertions and trailing lookahead soundly', () {
      final wbInt = _check(r'\b[0-9]+\b', CaptureTargetType.intType);
      expect(wbInt.isValid, isTrue);
      expect(wbInt.isGuaranteed64BitInt, isFalse);

      final anchoredInt = _check(r'^[0-9]{1,9}$', CaptureTargetType.intType);
      expect(anchoredInt.isValid, isTrue);
      expect(anchoredInt.isGuaranteed64BitInt, isTrue);

      final laInt = _check(r'[0-9]+(?=x)', CaptureTargetType.intType);
      expect(laInt.isValid, isTrue);

      // Impossible interior `^` is over-approximated to epsilon -> soundly rejected.
      final impAssert = _check(r'[0-9]+^a', CaptureTargetType.intType);
      expect(impAssert.isValid, isFalse);
      expect(impAssert.counterexample, equals('0a'));

      // Nullable body with word boundary -> soundly rejected with "".
      final nullableWb = _check(r'\b[0-9]*\b', CaptureTargetType.intType);
      expect(nullableWb.isValid, isFalse);
      expect(nullableWb.counterexample, equals(''));

      // Empty-language lookahead body makes whole rule empty -> vacuously valid.
      final deadLa = _check(r'[0-9]+(?=[^\s\S])', CaptureTargetType.intType);
      expect(deadLa.isValid, isTrue);
      expect(deadLa.isGuaranteed64BitInt, isTrue);
    });

    test('handles unicode: false and dotAll flags accurately', () {
      final legacyHex = _check(
        r'0x[0-9a-f]+',
        CaptureTargetType.intType,
        unicode: false,
        caseSensitive: false,
      );
      expect(legacyHex.isValid, isTrue);
      expect(legacyHex.isGuaranteed64BitInt, isFalse);

      final dotNoAll = _check(
        r'.+',
        CaptureTargetType.intType,
        unicode: false,
        dotAll: false,
      );
      expect(dotNoAll.isValid, isFalse);
      expect(dotNoAll.counterexample, equals('a'));

      final dotAllNewline = _check(
        r'.',
        CaptureTargetType.doubleType,
        unicode: false,
        dotAll: true,
      );
      expect(dotAllNewline.isValid, isFalse);
      expect(dotAllNewline.counterexample, equals('a'));
    });
  });

  group('checkCaptureSubset — exact 64-bit signed int proof', () {
    test('verifies exact signed 64-bit decimal boundaries and ranges', () {
      final cases = <(String, bool, List<String>)>[
        (r'9223372036854775807', true, const ['9223372036854775807']),
        (r'\+9223372036854775807', true, const ['+9223372036854775807']),
        (r'9223372036854775808', false, const []),
        (r'-9223372036854775808', true, const ['-9223372036854775808']),
        (r'-9223372036854775809', false, const []),
        (r'[+-]?9223372036854775808', false, const []),
        (
          r'[+-]?9223372036854775807',
          true,
          const [
            '9223372036854775807',
            '+9223372036854775807',
            '-9223372036854775807',
          ],
        ),
        (r'[0-9]{1,18}', true, const ['0', '999999999999999999']),
        (
          r'[+-]?[0-9]{1,18}',
          true,
          const ['+999999999999999999', '-999999999999999999'],
        ),
        (r'[0-9]{1,19}', false, const []),
        (r'[0-8][0-9]{18}', true, const ['8999999999999999999']),
        (r'9[0-1][0-9]{17}', true, const ['9199999999999999999']),
        (r'9223[0-3][0-9]{14}', false, const []),
      ];

      for (final (pat, expected64, samples) in cases) {
        final res = _check(pat, CaptureTargetType.intType);
        expect(res.isValid, isTrue, reason: pat);
        expect(res.isGuaranteed64BitInt, equals(expected64), reason: pat);
        for (final s in samples) {
          final big = BigInt.parse(s);
          expect(big >= _minInt64 && big <= _maxInt64, isTrue, reason: s);
          expect(() => int.parse(s), returnsNormally, reason: s);
        }
      }
    });

    test('verifies exact signed 64-bit hexadecimal boundaries', () {
      final cases = <(String, bool, List<String>)>[
        (r'0x[0-7][0-9a-fA-F]{15}', true, const ['0x7fffffffffffffff']),
        (r'0x[0-9a-fA-F]{1,15}', true, const ['0x0', '0xfffffffffffffff']),
        (r'0x[0-9a-fA-F]{16}', false, const []),
        (r'0x[0-8][0-9a-fA-F]{15}', false, const []),
        (r'-0x8000000000000000', true, const ['-0x8000000000000000']),
        (r'-0x8000000000000001', false, const []),
        (
          r'-0x[0-7][0-9a-fA-F]{15}',
          true,
          const ['-0x7fffffffffffffff', '-0x0000000000000000'],
        ),
      ];

      for (final (pat, expected64, samples) in cases) {
        final res = _check(pat, CaptureTargetType.intType);
        expect(res.isValid, isTrue, reason: pat);
        expect(res.isGuaranteed64BitInt, equals(expected64), reason: pat);
        for (final s in samples) {
          final big = BigInt.parse(s);
          expect(big >= _minInt64 && big <= _maxInt64, isTrue, reason: s);
          expect(() => int.parse(s), returnsNormally, reason: s);
        }
      }
    });

    test(
      'distinguishes leading-zero cycles from trailing-zero cycles and runs in polynomial time',
      () {
        final cycleCases = <(String, bool)>[
          (r'0+', true),
          (r'[+-]?0+', true),
          (r'0x0+', true),
          (r'0+9223372036854775807', true),
          (r'0+9223372036854775808', false),
          (r'-0+9223372036854775808', true),
          (r'-0+9223372036854775809', false),
          (r'0x0+7fffffffffffffff', true),
          (r'0x0+8000000000000000', false),
          (r'-0x0+8000000000000000', true),
          (r'10+', false),
          (r'-10+', false),
          (r'0*10+', false),
          (r'(?:0|1)0+', false),
          (r'(?:0+|1)', true),
          (r'0x10+', false),
          (r'(?:0*)*123', true),
          (r'[0-9]+', false),
          (r'0x[0-9a-fA-F]+', false),
          // Exponential-for-DFA pattern: must complete instantaneously via NFA x D_T!
          (r'[0-9]*1[0-9]{20}', false),
          // Co-reachability trim: dead infinite branch must not poison valid finite branch.
          (r'(?:[0-9]{1,5}|[0-9]+[^\s\S])', true),
          // Diamond DAG: Tarjan SCC + topological BigInt DP handles linearly.
          (r'(?:0|1){18}', true),
        ];

        for (final (pat, expected64) in cycleCases) {
          final res = _check(pat, CaptureTargetType.intType);
          expect(res.isValid, isTrue, reason: pat);
          expect(res.isGuaranteed64BitInt, equals(expected64), reason: pat);
        }
      },
    );
  });

  group('M4 conflict-graph queries — rulesOverlap & ruleIsStrictPrefixOf', () {
    test(
      'rulesOverlap handles overlap, disjointness, flags, empty, lookahead, and astral Unicode',
      () {
        expect(
          rulesOverlap(
            _parse('return'),
            _parse(r'[a-zA-Z_]\w*'),
            unicode: true,
          ),
          isTrue,
        );
        expect(
          rulesOverlap(_parse('if'), _parse('else'), unicode: true),
          isFalse,
        );
        expect(
          rulesOverlap(_parse(r'[0-9]+'), _parse(r'[a-z]+'), unicode: true),
          isFalse,
        );
        expect(
          rulesOverlap(
            _parse('foo', caseSensitive: false),
            _parse('FOO'),
            unicode: true,
            caseSensitiveA: false,
            caseSensitiveB: true,
          ),
          isTrue,
        );
        expect(
          rulesOverlap(
            _parse('.', dotAll: false),
            _parse(r'\n'),
            unicode: true,
            dotAllA: false,
          ),
          isFalse,
        );
        expect(
          rulesOverlap(
            _parse('.', dotAll: true),
            _parse(r'\n'),
            unicode: true,
            dotAllA: true,
          ),
          isTrue,
        );
        expect(
          rulesOverlap(
            CharClassNode(const <CharClassItem>[], negated: false),
            _parse('a'),
            unicode: true,
          ),
          isFalse,
        );
        expect(rulesOverlap(_parse('a*'), _parse('b*'), unicode: true), isTrue);
        // Sound over-approximation for trailing lookahead.
        expect(
          rulesOverlap(_parse('a(?=b)'), _parse('a(?=c)'), unicode: true),
          isTrue,
        );
        expect(
          rulesOverlap(_parse('😀'), _parse(r'\p{Emoji}'), unicode: true),
          isTrue,
        );
      },
    );

    test(
      'ruleIsStrictPrefixOf detects strict prefix relationships accurately',
      () {
        expect(
          ruleIsStrictPrefixOf(_parse(r'\+'), _parse(r'\+\+'), unicode: true),
          isTrue,
        );
        expect(
          ruleIsStrictPrefixOf(_parse(r'\+\+'), _parse(r'\+'), unicode: true),
          isFalse,
        );
        expect(
          ruleIsStrictPrefixOf(
            _parse('return'),
            _parse(r'[a-zA-Z_]\w*'),
            unicode: true,
          ),
          isTrue,
        );
        expect(
          ruleIsStrictPrefixOf(
            _parse(r'[a-zA-Z_]\w*'),
            _parse('return'),
            unicode: true,
          ),
          isTrue,
        );
        expect(
          ruleIsStrictPrefixOf(
            _parse(r'[0-9]+'),
            _parse(r'0x[0-9a-fA-F]+'),
            unicode: true,
          ),
          isTrue,
        );
        expect(
          ruleIsStrictPrefixOf(
            _parse(r'0x[0-9a-fA-F]+'),
            _parse(r'[0-9]+'),
            unicode: true,
          ),
          isFalse,
        );
        expect(
          ruleIsStrictPrefixOf(_parse('a(?=b)'), _parse('ab'), unicode: true),
          isTrue,
        );
        expect(
          ruleIsStrictPrefixOf(_parse('a'), _parse('a'), unicode: true),
          isFalse,
        );
        expect(
          ruleIsStrictPrefixOf(_parse(''), _parse('a'), unicode: true),
          isTrue,
        );
        expect(
          ruleIsStrictPrefixOf(_parse(''), _parse(''), unicode: true),
          isFalse,
        );
        expect(
          ruleIsStrictPrefixOf(
            _parse('0x', caseSensitive: false),
            _parse('0X1'),
            unicode: true,
            caseSensitivePrefix: false,
            caseSensitiveLonger: true,
          ),
          isTrue,
        );
      },
    );
  });

  group('M4 conflict-graph queries — hasLeftmostLongestConflict + IR oracle', () {
    void verifyWithOracle(
      String pattern, {
      required bool expectedConflict,
      required List<String> alphabetChars,
      int maxLen = 5,
      bool unicode = true,
      bool caseSensitive = true,
      bool dotAll = false,
      bool checkAllStarts = true,
    }) {
      final ast = _parse(
        pattern,
        unicode: unicode,
        caseSensitive: caseSensitive,
        dotAll: dotAll,
      );
      final actual = hasLeftmostLongestConflict(
        ast,
        unicode: unicode,
        caseSensitive: caseSensitive,
        dotAll: dotAll,
      );
      expect(actual, equals(expectedConflict), reason: 'pattern: $pattern');

      final irF = _compileSingleRuleIr(
        pattern,
        matchPolicy: MatchPolicy.leftmostFirst,
        unicode: unicode,
        caseSensitive: caseSensitive,
        dotAll: dotAll,
      );
      final irL = _compileSingleRuleIr(
        pattern,
        matchPolicy: MatchPolicy.longestMatch,
        unicode: unicode,
        caseSensitive: caseSensitive,
        dotAll: dotAll,
      );

      var foundDivergence = false;
      String? witnessDesc;
      for (final s in _enumerateStrings(alphabetChars, maxLen)) {
        final maxStart = checkAllStarts ? s.length : 0;
        for (var start = 0; start <= maxStart; start++) {
          final mF = interpretScannerIr(irF, s, start);
          final mL = interpretScannerIr(irL, s, start);
          if (mF != mL) {
            foundDivergence = true;
            witnessDesc = 'input="$s"@$start: F=$mF vs L=$mL';
            break;
          }
        }
        if (foundDivergence) break;
      }

      if (expectedConflict) {
        expect(
          foundDivergence,
          isTrue,
          reason:
              'Expected empirical witness for conflicting pattern: $pattern',
        );
      } else {
        expect(
          foundDivergence,
          isFalse,
          reason:
              'Unexpected divergence for conflict-free pattern $pattern: $witnessDesc',
        );
      }
    }

    test(
      'non-lookahead conflicting rules return true and have live IR witnesses',
      () {
        verifyWithOracle(
          r'a|ab',
          expectedConflict: true,
          alphabetChars: const ['a', 'b'],
        );
        verifyWithOracle(
          r'a(b|bc)',
          expectedConflict: true,
          alphabetChars: const ['a', 'b', 'c'],
        );
        verifyWithOracle(
          r'a+?',
          expectedConflict: true,
          alphabetChars: const ['a', 'b'],
        );
        verifyWithOracle(
          r'.*?b',
          expectedConflict: true,
          alphabetChars: const ['a', 'b'],
        );
        verifyWithOracle(
          r'^a|ab',
          expectedConflict: true,
          alphabetChars: const ['a', 'b'],
        );
        verifyWithOracle(
          r'\ba|ab',
          expectedConflict: true,
          alphabetChars: const ['a', 'b', ' '],
        );
        verifyWithOracle(
          r'a\b|a.',
          expectedConflict: true,
          alphabetChars: const ['a', ' '],
        );
      },
    );

    test(
      'non-lookahead conflict-free rules return false with zero IR divergences',
      () {
        verifyWithOracle(
          r'ab|a',
          expectedConflict: false,
          alphabetChars: const ['a', 'b'],
        );
        verifyWithOracle(
          r'(?:a|ab)c',
          expectedConflict: false,
          alphabetChars: const ['a', 'b', 'c'],
        );
        verifyWithOracle(
          r'[a-z]+',
          expectedConflict: false,
          alphabetChars: const ['a', 'b', '0'],
        );
        verifyWithOracle(
          r'\d+',
          expectedConflict: false,
          alphabetChars: const ['0', '1', 'a'],
        );
        verifyWithOracle(
          r'a$|ab',
          expectedConflict: false,
          alphabetChars: const ['a', 'b'],
        );
        verifyWithOracle(
          r'a+?b',
          expectedConflict: false,
          alphabetChars: const ['a', 'b'],
        );
        verifyWithOracle(
          r'a*',
          expectedConflict: false,
          alphabetChars: const ['a', 'b'],
        );

        // Empty language rule.
        expect(
          hasLeftmostLongestConflict(
            CharClassNode(const <CharClassItem>[], negated: false),
            unicode: true,
          ),
          isFalse,
        );
      },
    );

    test(
      'trailing-lookahead conflicting rules return true (Decision #5 & M3a Caveat #2)',
      () {
        verifyWithOracle(
          r'a(?=b+c)|ab(?=b+c)',
          expectedConflict: true,
          alphabetChars: const ['a', 'b', 'c'],
        );
        verifyWithOracle(
          r'a(?=bcde)|ab(?=c)',
          expectedConflict: true,
          alphabetChars: const ['a', 'b', 'c', 'd', 'e'],
          maxLen: 5,
          checkAllStarts: false,
        );
        verifyWithOracle(
          r'(?:a|ab)(?=|bc)',
          expectedConflict: true,
          alphabetChars: const ['a', 'b', 'c'],
        );
        verifyWithOracle(
          r'a(?=b)|ab(?=c)',
          expectedConflict: true,
          alphabetChars: const ['a', 'b', 'c'],
        );
        verifyWithOracle(
          r'a(?=b*)|ab',
          expectedConflict: true,
          alphabetChars: const ['a', 'b'],
        );
        verifyWithOracle(
          r'a(?=(?<t>b|bc))',
          expectedConflict: true,
          alphabetChars: const ['a', 'b', 'c'],
        );
      },
    );

    test(
      'trailing-lookahead conflict-free rules return false with zero false positives',
      () {
        verifyWithOracle(
          r'a(?=b)',
          expectedConflict: false,
          alphabetChars: const ['a', 'b'],
        );
        verifyWithOracle(
          r'(?:ab|a)(?=|bc)',
          expectedConflict: false,
          alphabetChars: const ['a', 'b', 'c'],
        );
        verifyWithOracle(
          r'a(?=b|bc)',
          expectedConflict: false,
          alphabetChars: const ['a', 'b', 'c'],
        );
        verifyWithOracle(
          r'a(?=b*)',
          expectedConflict: false,
          alphabetChars: const ['a', 'b'],
        );
        verifyWithOracle(
          r'a(?=b+)|a',
          expectedConflict: false,
          alphabetChars: const ['a', 'b'],
        );
        verifyWithOracle(
          r'a|a(?=b)',
          expectedConflict: false,
          alphabetChars: const ['a', 'b'],
        );
        verifyWithOracle(
          r'ab|a(?=b*)',
          expectedConflict: false,
          alphabetChars: const ['a', 'b'],
        );
        verifyWithOracle(
          r'a(?=b*c)',
          expectedConflict: false,
          alphabetChars: const ['a', 'b', 'c'],
        );
        verifyWithOracle(
          r'a(?=(?<t>b+))',
          expectedConflict: false,
          alphabetChars: const ['a', 'b'],
        );
        // `(?:a|ab)(?=b+c)` genuinely diverges on 'abbc': leftmostFirst gives
        // (0, 1), whereas longestMatch gives (0, 2).
        verifyWithOracle(
          r'(?:a|ab)(?=b+c)',
          expectedConflict: true,
          alphabetChars: const ['a', 'b', 'c'],
        );
      },
    );

    test(
      'Path B consuming trailing lookahead with non-lookahead captures detects '
      'Decision #5 capture divergences (cross-checked with RegExp)',
      () {
        void verifyCaptureConflict(
          String pattern,
          String witnessInput, {
          bool unicode = true,
          bool caseSensitive = true,
          bool dotAll = false,
        }) {
          final ast = _parse(
            pattern,
            unicode: unicode,
            caseSensitive: caseSensitive,
            dotAll: dotAll,
          );
          expect(
            hasLeftmostLongestConflict(
              ast,
              unicode: unicode,
              caseSensitive: caseSensitive,
              dotAll: dotAll,
            ),
            isTrue,
            reason:
                'Expected conflict for $pattern (unicode=$unicode, '
                'caseSensitive=$caseSensitive, dotAll=$dotAll)',
          );

          final irF = _compileSingleRuleIr(
            pattern,
            matchPolicy: MatchPolicy.leftmostFirst,
            unicode: unicode,
            caseSensitive: caseSensitive,
            dotAll: dotAll,
          );
          final irL = _compileSingleRuleIr(
            pattern,
            matchPolicy: MatchPolicy.longestMatch,
            unicode: unicode,
            caseSensitive: caseSensitive,
            dotAll: dotAll,
          );
          final mF = interpretScannerIr(irF, witnessInput, 0);
          final mL = interpretScannerIr(irL, witnessInput, 0);
          expect(
            mF,
            isNotNull,
            reason: 'mF null for $pattern on $witnessInput',
          );
          expect(
            mL,
            isNotNull,
            reason: 'mL null for $pattern on $witnessInput',
          );
          expect(
            mF,
            isNot(equals(mL)),
            reason: 'Expected mF != mL for $pattern on "$witnessInput"',
          );

          final re = RegExp(
            pattern,
            unicode: unicode,
            caseSensitive: caseSensitive,
            dotAll: dotAll,
          );
          final reMatch = re.matchAsPrefix(witnessInput, 0);
          expect(
            reMatch,
            isNotNull,
            reason: 'RegExp null for $pattern on "$witnessInput"',
          );
          expect(reMatch!.start, mF!.start);
          expect(reMatch.end, mF.end);
          expect(reMatch.groupCount, mF.captures.length);
          for (var g = 1; g <= reMatch.groupCount; g++) {
            final irCap = mF.captures[g - 1];
            final irText = irCap == null
                ? null
                : witnessInput.substring(irCap.$1, irCap.$2);
            expect(
              reMatch.group(g),
              irText,
              reason: 'RegExp vs leftmostFirst capture $g for $pattern',
            );
          }
        }

        // All 11 confirmed Decision #5 non-lookahead capture counterexamples.
        verifyCaptureConflict(r'(a)|a(?=b)', 'ab');
        verifyCaptureConflict(r'(a)|a(?=b)', 'ab', unicode: false);
        verifyCaptureConflict(r'(a)|a(?=b)', 'AB', caseSensitive: false);
        verifyCaptureConflict(r'(?<x>a)|a(?=b)', 'ab');
        verifyCaptureConflict(r'(?<x>a)(?=b)|a(?=bc)', 'abc');
        verifyCaptureConflict(r'(?<x>a)(?=b)|a(?=bc)', 'abc', unicode: false);
        verifyCaptureConflict(
          r'(?<x>a)(?=b)|a(?=bc)',
          'ABC',
          caseSensitive: false,
        );
        verifyCaptureConflict(r'a(?=b)|(a)(?=bc)', 'abc');
        verifyCaptureConflict(r'(a)b(?=c)|a(b)(?=cd)', 'abcd');
        verifyCaptureConflict(r'(a)b(?=c)|a(b)(?=cd)', 'abcd', unicode: false);
        verifyCaptureConflict(
          r'(a)b(?=c)|a(b)(?=cd)',
          'ABCD',
          caseSensitive: false,
        );
        verifyCaptureConflict(r'(a)?a(?=b)|a(a)?(?=bc)', 'aabc');
        verifyCaptureConflict(r'(a)b(?=c)|(?<a>ab)(?=cd)', 'abcd');
        verifyCaptureConflict(r'(a)(?=.)|a(?=..)', 'a\n\n', dotAll: true);
        verifyCaptureConflict(
          r'(a)(?=.)|a(?=..)',
          'a\n\n',
          unicode: false,
          dotAll: true,
        );
        verifyCaptureConflict(r'(a*?)(b)|((?:ab|a))(?=a*)', 'aba');
        verifyCaptureConflict(r'(a)b|(a)b(?=c)', 'abc');
        verifyCaptureConflict(r'()|(?=a)', 'a');
        verifyCaptureConflict(r'()|(?=a)', 'a', unicode: false);
      },
    );

    test(
      'Path B non-conflicting lookahead + capture controls return false',
      () {
        verifyWithOracle(
          r'(a)(?=b)|c(?=d)',
          expectedConflict: false,
          alphabetChars: const ['a', 'b', 'c', 'd'],
          maxLen: 4,
        );
        verifyWithOracle(
          r'(a)(?=b)|a(?=c)',
          expectedConflict: false,
          alphabetChars: const ['a', 'b', 'c'],
        );
        verifyWithOracle(
          r'(a)(?=b)|a(?=b)',
          expectedConflict: false,
          alphabetChars: const ['a', 'b'],
        );
        verifyWithOracle(
          r'(a)b(?=cd)|a(b)(?=c)',
          expectedConflict: false,
          alphabetChars: const ['a', 'b', 'c', 'd'],
          maxLen: 4,
        );
        verifyWithOracle(
          r'(?:(a)|a)(?=b|bc)',
          expectedConflict: false,
          alphabetChars: const ['a', 'b', 'c'],
        );
        verifyWithOracle(
          r'(a)(?=\b)|a(?=$)',
          expectedConflict: false,
          alphabetChars: const ['a', ' '],
        );
        verifyWithOracle(
          r'(a)(?=b*)|a(?=b+)',
          expectedConflict: false,
          alphabetChars: const ['a', 'b'],
        );
      },
    );
  });

  group('Bounds & error guards', () {
    test('throws RangeError for non-positive state budgets', () {
      final ast = _parse(r'[0-9]+');
      expect(
        () => checkCaptureSubset(
          ast,
          CaptureTargetType.intType,
          maxDfaStates: 0,
        ),
        throwsRangeError,
      );
      expect(
        () => rulesOverlap(ast, ast, unicode: true, maxDfaStates: 0),
        throwsRangeError,
      );
      expect(
        () => ruleIsStrictPrefixOf(ast, ast, unicode: true, maxDfaStates: 0),
        throwsRangeError,
      );
      expect(
        () => hasLeftmostLongestConflict(ast, unicode: true, maxTnfaStates: 0),
        throwsRangeError,
      );
      expect(
        () => hasLeftmostLongestConflict(ast, unicode: true, maxTdfaStates: 0),
        throwsRangeError,
      );
    });

    test(
      'throws ScannerCompileException when product or automaton bounds are exceeded',
      () {
        expect(
          () => _check(
            r'[0-9]{1,20}',
            CaptureTargetType.intType,
            maxDfaStates: 2,
          ),
          throwsA(isA<ScannerCompileException>()),
        );
        expect(
          () => rulesOverlap(
            _parse(r'a{10}'),
            _parse(r'a{10}'),
            unicode: true,
            maxDfaStates: 3,
          ),
          throwsA(isA<ScannerCompileException>()),
        );
        expect(
          () => ruleIsStrictPrefixOf(
            _parse(r'a{10}'),
            _parse(r'a{11}'),
            unicode: true,
            maxDfaStates: 3,
          ),
          throwsA(isA<ScannerCompileException>()),
        );
        expect(
          () => hasLeftmostLongestConflict(
            _parse(r'a{20}|a{10}'),
            unicode: true,
            maxTnfaStates: 5,
          ),
          throwsA(isA<ScannerCompileException>()),
        );
        expect(
          () => hasLeftmostLongestConflict(
            _parse(r'a{20}|a{10}'),
            unicode: true,
            maxTdfaStates: 3,
          ),
          throwsA(isA<ScannerCompileException>()),
        );
      },
    );
  });
}
