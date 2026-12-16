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
import 'package:source_span/source_span.dart';
import 'package:test/test.dart';

import 'e2e_helpers.dart';

// ---------------------------------------------------------------------------
// Shared opaque-box helpers (Tier 2 — Features #14–#19)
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

void _verify16FlagMatrix(
  String name,
  String pattern,
  List<(String, int)> probes,
) {
  final observedSignatures = <String>{};

  for (final unicode in const <bool>[false, true]) {
    for (final caseSensitive in const <bool>[false, true]) {
      for (final multiLine in const <bool>[false, true]) {
        for (final dotAll in const <bool>[false, true]) {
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
          final outcomes = <String>[];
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
            outcomes.add(
              actual == null ? '-' : '${actual.start}..${actual.end}',
            );
          }
          observedSignatures.add(outcomes.join(','));
        }
      }
    }
  }

  expect(
    observedSignatures.length,
    equals(16),
    reason:
        'Expected all 16 (unicode x caseSensitive x multiLine x dotAll) '
        'permutations to produce distinct behavioral signatures on /$pattern/',
  );
}

/// Asserts that [action] throws [SourceSpanFormatException] for a `maxRepeat`
/// violation on [pattern] with a non-empty span starting in `[0, 2]` and
/// ending within `[0, pattern.length]`, without calling `e.toString()`.
void _expectMaxRepeatSpanError(
  void Function() action, {
  required String pattern,
}) {
  try {
    action();
    fail(
      'Expected SourceSpanFormatException for /$pattern/, '
      'but no exception was thrown.',
    );
  } on SourceSpanFormatException catch (e) {
    expect(e.message, isNotEmpty);
    final span = e.span;
    expect(
      span,
      isNotNull,
      reason: 'Expected non-null error span for /$pattern/',
    );
    expect(
      span!.start.offset,
      inInclusiveRange(0, 2),
      reason:
          'Expected maxRepeat span start offset in [0, 2] for /$pattern/, '
          'got ${span.start.offset} (message: ${e.message})',
    );
    expect(
      span.length,
      greaterThan(0),
      reason: 'Expected non-empty error span for /$pattern/',
    );
    expect(
      span.end.offset,
      lessThanOrEqualTo(pattern.length),
      reason:
          'Expected error span end <= ${pattern.length} for /$pattern/, '
          'got ${span.end.offset}',
    );
  }
}

void main() {
  // =========================================================================
  // Feature #14 — Boundary & Corner Cases (8)
  // =========================================================================
  group(
    'Feature #14: Boundary & Corner Cases — Fallback, Shadowing, Empty & Nullability',
    () {
      test(
        'F14-T2-1: multi-rule union shadowing (a + b shadowing [ab]) and duplicate rules are rejected',
        () {
          final unionRules = <RuleSpec>[
            _stringRule('onlyA', 'a'),
            _stringRule('onlyB', 'b'),
            _regexRule('eitherAB', r'[ab]'),
          ];
          expect(
            () => compileScanner(unionRules, checkShadowing: true),
            throwsA(
              isA<ScannerCompileException>().having(
                (e) => e.ruleName,
                'ruleName',
                equals('eitherAB'),
              ),
            ),
          );

          final allowed = compileScanner(unionRules, checkShadowing: false);
          final allowedJson = allowed.toJson();
          expectValidScannerIrJson(allowedJson, expectedRuleCount: 3);
          expect(
            interpretJsonIrString(allowedJson, 'a', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(
            interpretJsonIrString(allowedJson, 'b', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 1)),
          );

          expect(
            () => compileScanner(<RuleSpec>[
              _regexRule('r1', r'[0-9]+'),
              _regexRule('r2', r'[0-9]+'),
            ]),
            throwsA(
              isA<ScannerCompileException>().having(
                (e) => e.ruleName,
                'ruleName',
                equals('r2'),
              ),
            ),
          );
        },
      );

      test(
        'F14-T2-2: rules reachable ONLY via eofAcceptRule or lookaheadAcceptRule are NOT falsely flagged as shadowed',
        () {
          final eofScanner = compileScanner(<RuleSpec>[
            _regexRule('eofWord', r'[a-z]+$'),
            _regexRule('word', r'[a-z]+'),
          ], checkShadowing: true);
          final eofJson = eofScanner.toJson();
          expectValidScannerIrJson(eofJson, expectedRuleCount: 2);
          expect(
            interpretJsonIrString(eofJson, 'abc', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
          );
          expect(
            interpretJsonIrString(eofJson, 'abc!', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 3)),
          );

          final laScanner = compileScanner(<RuleSpec>[
            _regexRule('kwBound', r'foo\b'),
            _regexRule('prefix', r'foo'),
          ], checkShadowing: true);
          final laJson = laScanner.toJson();
          expectValidScannerIrJson(laJson, expectedRuleCount: 2);
          expect(
            interpretJsonIrString(laJson, 'foo!', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
          );
          expect(
            interpretJsonIrString(laJson, 'foo', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
          );
          expect(
            interpretJsonIrString(laJson, 'foobar', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 3)),
          );

          // Reversing order DOES shadow eofWord.
          expect(
            () => compileScanner(<RuleSpec>[
              _regexRule('word', r'[a-z]+'),
              _regexRule('eofWord', r'[a-z]+$'),
            ], checkShadowing: true),
            throwsA(
              isA<ScannerCompileException>().having(
                (e) => e.ruleName,
                'ruleName',
                equals('eofWord'),
              ),
            ),
          );
        },
      );

      test(
        'F14-T2-3: empty-rule rejection covers all empty-matching forms including assertions, empty string literal, and empty trailing lookahead',
        () {
          final emptyRules = <RuleSpec>[
            _regexRule('optAlt', r'(?:a|b)?'),
            _regexRule('emptyAlt', r'a|'),
            _regexRule('caretOnly', r'^'),
            _regexRule('dollarOnly', r'$'),
            _regexRule('wordBoundaryOnly', r'\b'),
            _regexRule('nonWordBoundaryOnly', r'\B'),
            _stringRule('emptyStr', ''),
            _regexRule('emptyLookahead', r'(?=a)'),
            _regexRule('starLookahead', r'a*(?=b)'),
          ];

          for (final rule in emptyRules) {
            expect(
              () => compileScanner(<RuleSpec>[rule], allowEmptyMatch: false),
              throwsA(
                isA<ScannerCompileException>().having(
                  (e) => e.ruleName,
                  'ruleName',
                  equals(rule.name),
                ),
              ),
              reason: 'Expected ${rule.name} to be rejected as empty-matching',
            );

            final allowed = compileScanner(
              <RuleSpec>[rule],
              allowEmptyMatch: true,
              matchPolicy: MatchPolicy.leftmostFirst,
            );
            expectValidScannerIrJson(
              allowed.toJson(),
              expectedRuleCount: 1,
              expectedMatchPolicy: 'leftmostFirst',
            );
          }

          // Multi-rule reports exact offending rule name.
          expect(
            () => compileScanner(<RuleSpec>[
              _regexRule('nonEmpty', r'[a-z]+'),
              _regexRule('emptySecond', r'[0-9]*'),
            ], allowEmptyMatch: false),
            throwsA(
              isA<ScannerCompileException>().having(
                (e) => e.ruleName,
                'ruleName',
                equals('emptySecond'),
              ),
            ),
          );

          // Verify trailing-lookahead empty rules when allowEmptyMatch: true.
          final laEmptyJson = compileScanner(
            <RuleSpec>[_regexRule('la', r'(?=a)')],
            allowEmptyMatch: true,
            matchPolicy: MatchPolicy.leftmostFirst,
          ).toJson();
          expect(
            interpretJsonIrString(laEmptyJson, 'a', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
          );
          expect(interpretJsonIrString(laEmptyJson, 'b', 0), isNull);

          final starLaJson = compileScanner(
            <RuleSpec>[_regexRule('starLa', r'a*(?=b)')],
            allowEmptyMatch: true,
            matchPolicy: MatchPolicy.leftmostFirst,
          ).toJson();
          expect(
            interpretJsonIrString(starLaJson, 'b', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
          );
          expect(
            interpretJsonIrString(starLaJson, 'aab', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
          );
          expect(interpretJsonIrString(starLaJson, 'aa', 0), isNull);

          // Non-empty assertion-bearing rules compile cleanly by default.
          for (final nonEmpty in <RuleSpec>[
            _regexRule('startA', r'^a'),
            _regexRule('endA', r'a$'),
            _regexRule('boundFoo', r'foo\b'),
          ]) {
            final compiled = compileScanner(<RuleSpec>[
              nonEmpty,
            ], allowEmptyMatch: false);
            expectValidScannerIrJson(compiled.toJson(), expectedRuleCount: 1);
          }
        },
      );

      test(
        r'F14-T2-4: lookahead-only fallback across word boundary, multiLine $, and lone lead surrogate sets needsMarker == true',
        () {
          // (a) word boundary lookahead fallback
          const wbPat = r'foo\b(?:\s+\d+)?';
          final wbJson = compileScanner(
            <RuleSpec>[_regexRule('wb', wbPat)],
            matchPolicy: MatchPolicy.leftmostFirst,
          ).toJson();
          expectValidScannerIrJson(
            wbJson,
            expectedRuleCount: 1,
            expectedMatchPolicy: 'leftmostFirst',
          );
          final wbIr = _decodeIrJson(wbJson);
          expect(wbIr['needsMarker'], isTrue);
          for (final inp in const <String>[
            'foo   bar',
            'foo   ',
            'foo 123',
            'foobar',
            'foo',
            'foo ',
          ]) {
            expectMatchesRegExpOracle(
              wbPat,
              inp,
              0,
              interpretJsonIr(wbIr, inp, 0),
            );
          }

          // (b) multiLine $ lookahead fallback
          const mlPat = r'a$(?:\nb)?';
          final mlJson = compileScanner(
            <RuleSpec>[_regexRule('ml', mlPat, multiLine: true)],
            matchPolicy: MatchPolicy.leftmostFirst,
          ).toJson();
          expectValidScannerIrJson(
            mlJson,
            expectedRuleCount: 1,
            expectedMatchPolicy: 'leftmostFirst',
          );
          final mlIr = _decodeIrJson(mlJson);
          expect(mlIr['needsMarker'], isTrue);
          for (final inp in const <String>['a\nx', 'a\nb', 'a\n', 'a', 'ab']) {
            expectMatchesRegExpOracle(
              mlPat,
              inp,
              0,
              interpretJsonIr(mlIr, inp, 0),
              multiLine: true,
            );
          }

          // (c) lone lead surrogate notTrailSurrogate lookahead fallback
          const surPat = r'[\uD800-\uDBFF](?:ab)?';
          final surJson = compileScanner(
            <RuleSpec>[_regexRule('sur', surPat)],
            unicode: true,
            matchPolicy: MatchPolicy.leftmostFirst,
          ).toJson();
          expectValidScannerIrJson(
            surJson,
            expectedRuleCount: 1,
            expectedUnicode: true,
            expectedMatchPolicy: 'leftmostFirst',
          );
          final surIr = _decodeIrJson(surJson);
          expect(surIr['needsMarker'], isTrue);
          for (final inp in const <String>[
            '\uD83Dax',
            '\uD83Dab',
            '😀ab',
            '\uD83D',
          ]) {
            expectMatchesRegExpOracle(
              surPat,
              inp,
              0,
              interpretJsonIr(surIr, inp, 0),
              unicode: true,
            );
          }
        },
      );

      test(
        'F14-T2-5: EOF fallback distinguishes eofAcceptRule from acceptRule on truncated prefix at EOF',
        () {
          // Scanner A: truncated fallthru at EOF rewinds to rule 0.
          final jsonA = compileScanner(<RuleSpec>[
            _regexRule('a', r'a'),
            _regexRule('abbc', r'ab+c'),
          ]).toJson();
          expectValidScannerIrJson(jsonA, expectedRuleCount: 2);
          expect(
            interpretJsonIrString(jsonA, 'abbb', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );

          // Scanner B: eofAcceptRule wins at EOF, falls back on trailing char.
          final jsonB = compileScanner(<RuleSpec>[
            _regexRule('short', r'a'),
            _regexRule('eofLong', r'ab$'),
          ]).toJson();
          expectValidScannerIrJson(jsonB, expectedRuleCount: 2);
          expect(
            interpretJsonIrString(jsonB, 'ab', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 2)),
          );
          expect(
            interpretJsonIrString(jsonB, 'abx', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );
          expect(
            interpretJsonIrString(jsonB, 'a', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
          );

          // Scanner C: pure EOF-only accepting state has acceptRule == null.
          final jsonC = compileScanner(<RuleSpec>[
            _regexRule('onlyEof', r'foo$'),
          ]).toJson();
          expectValidScannerIrJson(jsonC, expectedRuleCount: 1);
          final irC = _decodeIrJson(jsonC);
          expect(
            _irStates(irC).any(
              (s) => s['acceptRule'] == null && s['eofAcceptRule'] == 0,
            ),
            isTrue,
          );
          expect(
            interpretJsonIr(irC, 'foo', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
          );
          expect(interpretJsonIr(irC, 'foo!', 0), isNull);
          expect(interpretJsonIr(irC, 'fo', 0), isNull);
        },
      );

      test(
        'F14-T2-6: start-state saveMarker with capture does not double-execute on empty input or fail on EOF/dead fallback',
        () {
          const optCapPat = r'(?:(a)b)?';
          final optJson = compileScanner(
            <RuleSpec>[_regexRule('optCap', optCapPat)],
            allowEmptyMatch: true,
            matchPolicy: MatchPolicy.leftmostFirst,
          ).toJson();
          expectValidScannerIrJson(
            optJson,
            expectedRuleCount: 1,
            expectedMatchPolicy: 'leftmostFirst',
          );
          final optIr = _decodeIrJson(optJson);
          expect(optIr['needsMarker'], isTrue);
          final startStates = optIr['startStates']! as Map<String, Object?>;
          final startIdx = startStates['startOfInput']! as int;
          expect(_irStates(optIr)[startIdx]['saveMarker'], isTrue);

          for (final inp in const <String>['', 'a', 'ax', 'ab', 'abx']) {
            expectMatchesRegExpOracle(
              optCapPat,
              inp,
              0,
              interpretJsonIr(optIr, inp, 0),
            );
          }

          const eofSavePat = r'(a+)(?:b+c)?';
          final eofSaveJson = compileScanner(
            <RuleSpec>[_regexRule('eofSave', eofSavePat)],
            matchPolicy: MatchPolicy.leftmostFirst,
          ).toJson();
          expectValidScannerIrJson(
            eofSaveJson,
            expectedRuleCount: 1,
            expectedMatchPolicy: 'leftmostFirst',
          );
          final eofSaveIr = _decodeIrJson(eofSaveJson);
          expect(eofSaveIr['needsMarker'], isTrue);

          for (final inp in const <String>[
            'aaa',
            'aaabbb',
            'aaabbbc',
            'aaabbbx',
          ]) {
            expectMatchesRegExpOracle(
              eofSavePat,
              inp,
              0,
              interpretJsonIr(eofSaveIr, inp, 0),
            );
          }
          expect(
            interpretJsonIr(eofSaveIr, 'aaa', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 3,
                captures: [(0, 3)],
              ),
            ),
          );
        },
      );

      test(
        'F14-T2-7: single-rule fallback preserves earlier capture and keeps failed optional capture null',
        () {
          const pattern = r'(?<a>a)b(?:(?<b>c)d)?';
          final jsonStr = compileScanner(
            <RuleSpec>[_regexRule('capFb', pattern)],
            matchPolicy: MatchPolicy.leftmostFirst,
          ).toJson();
          expectValidScannerIrJson(
            jsonStr,
            expectedRuleCount: 1,
            expectedMatchPolicy: 'leftmostFirst',
          );
          final ir = _decodeIrJson(jsonStr);
          expect(ir['needsMarker'], isTrue);

          for (final inp in const <String>[
            'ab',
            'abc',
            'abcx',
            'abcd',
            'acx',
          ]) {
            expectMatchesRegExpOracle(
              pattern,
              inp,
              0,
              interpretJsonIr(ir, inp, 0),
            );
          }

          for (final fallbackInp in const <String>['abc', 'abcx']) {
            expect(
              interpretJsonIr(ir, fallbackInp, 0),
              equals(
                const E2eIrMatch(
                  ruleId: 0,
                  start: 0,
                  end: 2,
                  captures: [(0, 1), null],
                  namedCaptures: {'a': (0, 1), 'b': null},
                ),
              ),
            );
          }
          expect(
            interpretJsonIr(ir, 'abcd', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 4,
                captures: [(0, 1), (2, 3)],
                namedCaptures: {'a': (0, 1), 'b': (2, 3)},
              ),
            ),
          );
        },
      );

      test(
        'F14-T2-8: multi-rule trailing lookahead longestMatch sets saveMarker on competing predecessor rule',
        () {
          final compiled = compileScanner(<RuleSpec>[
            _regexRule('aBeforeBB', r'a+(?=bb)'),
            _regexRule('aPlain', r'a+'),
          ], matchPolicy: MatchPolicy.longestMatch);
          final jsonStr = compiled.toJson();
          expectValidScannerIrJson(
            jsonStr,
            expectedRuleCount: 2,
            expectedMatchPolicy: 'longestMatch',
          );
          final ir = _decodeIrJson(jsonStr);
          expect(ir['needsMarker'], isTrue);
          expect(_irRules(ir)[0]['matchEndReg'], isNotNull);

          expect(
            interpretJsonIr(ir, 'aaabb', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
          );
          expect(
            interpretJsonIr(ir, 'aaabx', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 3)),
          );
          expect(
            interpretJsonIr(ir, 'aaab', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 3)),
          );
          expect(
            interpretJsonIr(ir, 'aaa', 0),
            equals(const E2eIrMatch(ruleId: 1, start: 0, end: 3)),
          );
        },
      );
    },
  );

  // =========================================================================
  // Feature #15 — Boundary & Corner Cases (8)
  // =========================================================================
  group('Feature #15: Boundary & Corner Cases — DFA Subset Checker', () {
    test(
      'F15-T2-1: strictly rejects leading and trailing whitespace despite Dart tryParse trimming',
      () {
        final cases = <(String, CaptureTargetType, int)>[
          (r'\s*[0-9]+', CaptureTargetType.intType, 2),
          (r'\s*[0-9]+', CaptureTargetType.bigIntType, 2),
          (r'[0-9]+\s*', CaptureTargetType.intType, 2),
          (r'\s*[0-9]+\.[0-9]+', CaptureTargetType.doubleType, 4),
          (r'[ ]?[0-9]+', CaptureTargetType.intType, 2),
        ];

        for (final (pat, target, minLen) in cases) {
          final res = checkCaptureSubset(
            parseRegex(pat, unicode: true),
            target,
            unicode: true,
          );
          _expectInvalidSubset(
            res,
            pat,
            target,
            expectedMinLength: minLen,
            expectDartTryParseNull: false,
          );
        }
      },
    );

    test(
      'F15-T2-2: caseSensitive: false rejects lowercase/mixed-case NaN and Infinity for double while accepting hex int and scientific double',
      () {
        final ciNanInf = checkCaptureSubset(
          parseRegex(r'NaN|Infinity', unicode: true, caseSensitive: false),
          CaptureTargetType.doubleType,
          unicode: true,
          caseSensitive: false,
        );
        _expectInvalidSubset(
          ciNanInf,
          r'NaN|Infinity',
          CaptureTargetType.doubleType,
          expectedMinLength: 3,
          caseSensitive: false,
          expectDartTryParseNull: true,
        );

        final lowerNan = checkCaptureSubset(
          parseRegex('nan', unicode: true, caseSensitive: true),
          CaptureTargetType.doubleType,
          unicode: true,
          caseSensitive: true,
        );
        _expectInvalidSubset(
          lowerNan,
          'nan',
          CaptureTargetType.doubleType,
          expectedMinLength: 3,
          exactWitness: 'nan',
        );

        final lowerInf = checkCaptureSubset(
          parseRegex('infinity', unicode: true, caseSensitive: true),
          CaptureTargetType.doubleType,
          unicode: true,
          caseSensitive: true,
        );
        _expectInvalidSubset(
          lowerInf,
          'infinity',
          CaptureTargetType.doubleType,
          expectedMinLength: 8,
          exactWitness: 'infinity',
        );

        final ciHexInt = checkCaptureSubset(
          parseRegex(r'0x[0-9a-f]+', unicode: true, caseSensitive: false),
          CaptureTargetType.intType,
          unicode: true,
          caseSensitive: false,
        );
        expect(ciHexInt.isValid, isTrue);
        expect(ciHexInt.counterexample, isNull);

        final ciSciDouble = checkCaptureSubset(
          parseRegex(
            r'[0-9]+e[+-]?[0-9]+',
            unicode: true,
            caseSensitive: false,
          ),
          CaptureTargetType.doubleType,
          unicode: true,
          caseSensitive: false,
        );
        expect(ciSciDouble.isValid, isTrue);
        expect(ciSciDouble.counterexample, isNull);
      },
    );

    test(
      r'F15-T2-3: rejects Unicode non-ASCII digits (\p{Nd}+) while accepting ASCII \d+ under unicode: true',
      () {
        for (final target in CaptureTargetType.values) {
          final asciiDigits = checkCaptureSubset(
            parseRegex(r'\d+', unicode: true),
            target,
            unicode: true,
          );
          expect(
            asciiDigits.isValid,
            isTrue,
            reason: 'Expected \\d+ valid for $target',
          );
          expect(asciiDigits.counterexample, isNull);

          final unicodeDigits = checkCaptureSubset(
            parseRegex(r'\p{Nd}+', unicode: true),
            target,
            unicode: true,
          );
          _expectInvalidSubset(
            unicodeDigits,
            r'\p{Nd}+',
            target,
            expectedMinLength: 1,
            unicode: true,
            expectDartTryParseNull: true,
          );
        }
      },
    );

    test(
      'F15-T2-4: exact double edge syntax: accepts 1.e5, .5e-2, +NaN, -Infinity; rejects ., +., .e5, 1e+, e5, 0x1p2',
      () {
        const validEdges = <String>[
          r'[+-]?[0-9]+\.[eE][+-]?[0-9]+',
          r'[+-]?\.[0-9]+[eE][+-]?[0-9]+',
          r'[+-]NaN',
          r'[+-]Infinity',
        ];
        for (final pat in validEdges) {
          final res = checkCaptureSubset(
            parseRegex(pat, unicode: true),
            CaptureTargetType.doubleType,
            unicode: true,
          );
          expect(res.isValid, isTrue, reason: 'Expected /$pat/ valid double');
          expect(res.counterexample, isNull);
        }

        final invalidEdges = <(String, int, String?)>[
          (r'\.', 1, '.'),
          (r'[+-]\.', 2, null),
          (r'\.e[0-9]+', 3, null),
          (r'[0-9]+e[+-]', 3, null),
          (r'e[0-9]+', 2, null),
          (r'0x[0-9a-f]+p[0-9]+', 5, null),
        ];
        for (final (pat, minLen, exact) in invalidEdges) {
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
      'F15-T2-5: signed hex and double-sign edge syntax for int and BigInt',
      () {
        const validPatterns = <String>[
          r'[+-]0[xX][0-9a-fA-F]+',
          r'00+[0-9]+',
        ];
        const invalidCases = <(String, int)>[
          (r'[+-]0[xX]', 3),
          (r'[+-]{2}[0-9]+', 3),
          (r'[0-9]+[+-]', 2),
          (r'0[bB][01]+', 3),
          (r'0[oO][0-7]+', 3),
          (r'[0-9]+_[0-9]+', 3),
        ];

        for (final target in const <CaptureTargetType>[
          CaptureTargetType.intType,
          CaptureTargetType.bigIntType,
        ]) {
          for (final pat in validPatterns) {
            final res = checkCaptureSubset(
              parseRegex(pat, unicode: true),
              target,
              unicode: true,
            );
            expect(
              res.isValid,
              isTrue,
              reason: 'Expected /$pat/ valid $target',
            );
            expect(res.counterexample, isNull);
          }
          for (final (pat, minLen) in invalidCases) {
            final res = checkCaptureSubset(
              parseRegex(pat, unicode: true),
              target,
              unicode: true,
            );
            _expectInvalidSubset(
              res,
              pat,
              target,
              expectedMinLength: minLen,
            );
          }
        }
      },
    );

    test(
      'F15-T2-6: empty language [] is vacuously a valid subset for all target types',
      () {
        for (final unicode in const <bool>[true, false]) {
          for (final target in CaptureTargetType.values) {
            final res = checkCaptureSubset(
              parseRegex('[]', unicode: unicode),
              target,
              unicode: unicode,
            );
            expect(
              res.isValid,
              isTrue,
              reason: 'Empty language [] must be valid subset for $target',
            );
            expect(res.counterexample, isNull);
          }
        }
      },
    );

    test(
      'F15-T2-7: interior zero-width assertions are handled soundly (valid numeric core passes; invalid suffix fails)',
      () {
        for (final validPat in const <String>[
          r'\b[0-9]+\b',
          r'^[+-]?[0-9]+$',
        ]) {
          final res = checkCaptureSubset(
            parseRegex(validPat, unicode: true),
            CaptureTargetType.intType,
            unicode: true,
          );
          expect(res.isValid, isTrue, reason: 'Expected /$validPat/ valid int');
          expect(res.counterexample, isNull);
        }

        const invalidPat = r'[0-9]+\b!';
        final invalidRes = checkCaptureSubset(
          parseRegex(invalidPat, unicode: true),
          CaptureTargetType.intType,
          unicode: true,
        );
        _expectInvalidSubset(
          invalidRes,
          invalidPat,
          CaptureTargetType.intType,
          expectedMinLength: 2,
          expectDartTryParseNull: true,
        );
      },
    );

    test(
      'F15-T2-8: deeply nested shortest counterexample discovery prefers minimal-length witness over longer invalid paths',
      () {
        const patA = r'(?:[0-9]{10}x|[0-9]{2}y|[0-9]+)';
        final resA = checkCaptureSubset(
          parseRegex(patA, unicode: true),
          CaptureTargetType.intType,
          unicode: true,
        );
        _expectInvalidSubset(
          resA,
          patA,
          CaptureTargetType.intType,
          expectedMinLength: 3,
        );
        expect(resA.counterexample!.endsWith('y'), isTrue);

        const patB = r'(?:[0-9]{5}\.[0-9]+|z|[0-9]+)';
        final resB = checkCaptureSubset(
          parseRegex(patB, unicode: true),
          CaptureTargetType.intType,
          unicode: true,
        );
        _expectInvalidSubset(
          resB,
          patB,
          CaptureTargetType.intType,
          expectedMinLength: 1,
          exactWitness: 'z',
        );
      },
    );
  });

  // =========================================================================
  // Feature #16 — Boundary & Corner Cases (7)
  // =========================================================================
  group(
    'Feature #16: Boundary & Corner Cases — Minimization Invariance',
    () {
      test(
        'F16-T2-1: dead lookahead arcs (to == null with lookaheadAcceptRule != null) remain distinct under minimization',
        () {
          const laPat = r'(a|\s\s)+\b';
          _expectMinimizationInvariant(
            <RuleSpec>[_regexRule('la', laPat)],
            const <String>[
              'a ',
              'a  ',
              'a   ',
              'a  a',
              'a  a ',
              '  a',
              'a',
              'aa',
            ],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: laPat,
          );

          _expectMinimizationInvariant(
            <RuleSpec>[
              _regexRule('aB', r'a\b'),
              _regexRule('bNB', r'b\B'),
            ],
            const <String>['a!', 'ab', 'a', 'ba', 'b!', 'b', 'bb'],
            matchPolicy: MatchPolicy.longestMatch,
          );
        },
      );

      test(
        r'F16-T2-2: multi-context startStates (^, $, \b, \B with multiLine: true) preserve all 5 lookbehind contexts',
        () {
          _expectMinimizationInvariant(
            <RuleSpec>[
              _regexRule('lineWord', r'^(?<w>[a-z]+)\b', multiLine: true),
              _regexRule('endMid', r'\B(?<m>[a-z]+)$', multiLine: true),
              _regexRule('sep', r'[^a-z]+', dotAll: true),
            ],
            const <String>[
              'hello\nworld\r\nfoo bar\u2028baz\u2029qux',
              '😀\nfoo\uD83Dbar',
              '',
            ],
          );
        },
      );

      test(
        'F16-T2-3: UTF-16 astral surrogate pairs and lone surrogates (unicode: true) are invariant at every offset including mid-surrogate',
        () {
          const inputs = <String>[
            '😀😁a',
            '😀\uD83D',
            '😀\uDE00',
            '\uD83D\uDE00',
            '\uD83Da',
            '\uDE00a',
            '😀😁',
            '',
          ];
          const emojiPat = r'(?<head>[\u{1F600}-\u{1F605}]+)(?<tail>.?)';

          _expectMinimizationInvariant(
            <RuleSpec>[
              _regexRule('emoji', emojiPat, dotAll: true),
              _regexRule('lone', r'[\uD800-\uDFFF]'),
            ],
            inputs,
            unicode: true,
            matchPolicy: MatchPolicy.longestMatch,
          );

          _expectMinimizationInvariant(
            <RuleSpec>[_regexRule('emoji', emojiPat, dotAll: true)],
            inputs,
            unicode: true,
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: emojiPat,
            oracleDotAll: true,
          );
        },
      );

      test(
        'F16-T2-4: nullable quantifier bodies ((a)?)* and (a*)+ with allowEmptyMatch: true preserve ECMA-262 RepeatMatcher captures',
        () {
          const inputs = <String>['', 'a', 'aa', 'b', 'ab', 'ba'];
          for (final (name, pat) in const <(String, String)>[
            ('nullStar', r'((a)?)*'),
            ('starPlus', r'(a*)+'),
            ('optBound', r'(?:(a)|b?){1,2}'),
          ]) {
            _expectMinimizationInvariant(
              <RuleSpec>[_regexRule(name, pat)],
              inputs,
              allowEmptyMatch: true,
              matchPolicy: MatchPolicy.leftmostFirst,
              singleRuleOraclePattern: pat,
            );
          }
        },
      );

      test(
        'F16-T2-5: full 2x2 optimization matrix (minimize x allocateRegisters) produces 100% identical outputs',
        () {
          final rules = <RuleSpec>[
            _regexRule('assign', r'(?<k>[a-z]+)(?<sep>=)'),
            _regexRule('stmt', r'(?<k>[a-z]+)=(?<v>[a-z]+)(?<semi>;)'),
            _regexRule('la', r'(?<w>[a-z]+)\b'),
          ];

          final irs = <(bool, bool), Map<String, Object?>>{};
          for (final min in const <bool>[false, true]) {
            for (final alloc in const <bool>[false, true]) {
              final jsonStr = compileScanner(
                rules,
                minimize: min,
                allocateRegisters: alloc,
              ).toJson();
              expectValidScannerIrJson(jsonStr, expectedRuleCount: 3);
              irs[(min, alloc)] = _decodeIrJson(jsonStr);
            }
          }

          expect(
            _irStates(irs[(true, true)]!).length,
            lessThanOrEqualTo(_irStates(irs[(false, true)]!).length),
          );
          expect(
            _irStates(irs[(true, false)]!).length,
            lessThanOrEqualTo(_irStates(irs[(false, false)]!).length),
          );

          const sample = 'foo=bar; foo=bar! foo=bar foo baz';
          final baseline = irs[(false, false)]!;
          for (var pos = 0; pos <= sample.length; pos++) {
            final expected = interpretJsonIr(baseline, sample, pos);
            for (final entry in irs.entries) {
              expect(
                interpretJsonIr(entry.value, sample, pos),
                equals(expected),
                reason: 'Divergence at pos=$pos for config ${entry.key}',
              );
            }
          }
        },
      );

      test(
        r'F16-T2-6: case-insensitive /iu word boundary (\w with U+017F and U+212A) is invariant under minimization',
        () {
          const pattern = r'(?<w>\w+)\b';
          _expectMinimizationInvariant(
            <RuleSpec>[_regexRule('iuWord', pattern, caseSensitive: false)],
            const <String>[
              'a\u017Fb',
              'k\u212A ',
              'abc!',
              '\u017F',
              '\u212A',
              '\u017F!',
              '\u212A!',
            ],
            unicode: true,
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: pattern,
            oracleCaseSensitive: false,
          );
        },
      );

      test(
        'F16-T2-7: complex multi-rule JSON/token lexer minimizes strictly and matches identically across all offsets',
        () {
          _expectMinimizationInvariant(
            <RuleSpec>[
              _stringRule('kwTrue', 'true'),
              _stringRule('kwFalse', 'false'),
              _stringRule('kwNull', 'null'),
              _regexRule('str', r'"(?:[^"\\]|\\.)*"'),
              _regexRule(
                'num',
                r'-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?',
              ),
              _regexRule('identTok', r'foo_token|bar_token|baz_token'),
              _regexRule('ws', r'[ \t\r\n]+'),
            ],
            const <String>[
              r'{"k": [true, false, null, -12.34e+5, "hi\n\"there\"", foo_token, bar_token, baz_token]}',
            ],
            expectStrictStateReduction: true,
          );
        },
      );
    },
  );

  // =========================================================================
  // Feature #17 — Boundary & Corner Cases (8)
  // =========================================================================
  group(
    'Feature #17: Boundary & Corner Cases — Tag Register Allocation Invariance',
    () {
      test(
        'F17-T2-1: nested looped captures ((a)(b))+ and (([a-z])([0-9]))+ preserve overlapping lifetimes and mid-loop fallback',
        () {
          const abPat = r'((a)(b))+';
          _expectRegAllocInvariant(
            <RuleSpec>[_regexRule('ab', abPat)],
            const <String>['', 'a', 'ab', 'aba', 'abab', 'ababab'],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: abPat,
          );

          const pairPat = r'(([a-z])([0-9]))+';
          final pairRules = <RuleSpec>[_regexRule('pair', pairPat)];
          _expectRegAllocInvariant(
            pairRules,
            const <String>['a1', 'a1b', 'a1b2c', 'a1b2c3'],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: pairPat,
          );

          final pairJson = compileScanner(
            pairRules,
            matchPolicy: MatchPolicy.leftmostFirst,
            allocateRegisters: true,
          ).toJson();
          expect(
            interpretJsonIrString(pairJson, 'a1b2c', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 4,
                captures: [(2, 4), (2, 3), (3, 4)],
              ),
            ),
          );
        },
      );

      test(
        'F17-T2-2: ambiguous overlapping greedy and reluctant split-point captures (a+)(a+)(a+) and (a+?)(a+?)(a+)',
        () {
          const greedyPat = r'(a+)(a+)(a+)';
          const reluctantPat = r'(a+?)(a+?)(a+)';
          const ambigPat = r'(a|ab)(b|bc)(c|cd)';

          final greedyRules = <RuleSpec>[_regexRule('greedy3', greedyPat)];
          _expectRegAllocInvariant(
            greedyRules,
            const <String>['aa', 'aaa', 'aaaa', 'aaaaa', 'aaaaaa'],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: greedyPat,
          );

          final reluctantRules = <RuleSpec>[
            _regexRule('reluct3', reluctantPat),
          ];
          _expectRegAllocInvariant(
            reluctantRules,
            const <String>['aa', 'aaa', 'aaaa', 'aaaaa', 'aaaaaa'],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: reluctantPat,
          );

          _expectRegAllocInvariant(
            <RuleSpec>[_regexRule('ambig', ambigPat)],
            const <String>['abc', 'abcd', 'abbc', 'abcc'],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: ambigPat,
          );

          final greedyJson = compileScanner(
            greedyRules,
            matchPolicy: MatchPolicy.leftmostFirst,
          ).toJson();
          expect(
            interpretJsonIrString(greedyJson, 'aaaaa', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 5,
                captures: [(0, 3), (3, 4), (4, 5)],
              ),
            ),
          );

          final reluctantJson = compileScanner(
            reluctantRules,
            matchPolicy: MatchPolicy.leftmostFirst,
          ).toJson();
          expect(
            interpretJsonIrString(reluctantJson, 'aaaaa', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 5,
                captures: [(0, 1), (1, 2), (2, 5)],
              ),
            ),
          );
        },
      );

      test(
        r'F17-T2-3: lookahead-before-consume capture preservation on (a|\s\s)+(?<end>\b) across speculative \s\s overwrites',
        () {
          const pattern = r'(a|\s\s)+(?<end>\b)';
          final rules = <RuleSpec>[_regexRule('laEnd', pattern)];
          _expectRegAllocInvariant(
            rules,
            const <String>[
              'a ',
              'a  ',
              'a   ',
              'a  a',
              'a  a ',
              'a  a  ',
              '  a',
              'a',
            ],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: pattern,
          );

          final allocJson = compileScanner(
            rules,
            matchPolicy: MatchPolicy.leftmostFirst,
            allocateRegisters: true,
          ).toJson();
          for (final inp in const <String>['a ', 'a  ']) {
            expect(
              interpretJsonIrString(allocJson, inp, 0),
              equals(
                const E2eIrMatch(
                  ruleId: 0,
                  start: 0,
                  end: 1,
                  captures: [(0, 1), (1, 1)],
                  namedCaptures: {'end': (1, 1)},
                ),
              ),
            );
          }
          expect(
            interpretJsonIrString(allocJson, 'a  a', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 4,
                captures: [(3, 4), (4, 4)],
                namedCaptures: {'end': (4, 4)},
              ),
            ),
          );
        },
      );

      test(
        'F17-T2-4: trailing lookahead @matchEnd register coexists safely with required and optional named captures',
        () {
          const singlePat = r'(?<k>[a-z]+)(?:-(?<sub_k>[a-z]+))?(?=\s*:)';
          final singleRules = <RuleSpec>[_regexRule('key', singlePat)];
          _expectRegAllocInvariant(
            singleRules,
            const <String>[
              'foo:',
              'foo  :',
              'foo-bar:',
              'foo-bar  :',
              'foo bar',
              'foo-:',
              ':',
            ],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: singlePat,
          );
          final singleIr = _decodeIrJson(
            compileScanner(
              singleRules,
              matchPolicy: MatchPolicy.leftmostFirst,
            ).toJson(),
          );
          expect(_irRules(singleIr)[0]['matchEndReg'], isNotNull);

          final multiRules = <RuleSpec>[
            _regexRule('key', r'(?<k>[a-z]+)(?=\s*:)'),
            _regexRule('word', r'(?<w>[a-z]+)'),
          ];
          _expectRegAllocInvariant(
            multiRules,
            const <String>['foo:', 'foo  :', 'foo bar', 'foo'],
            matchPolicy: MatchPolicy.longestMatch,
          );
          final multiJson = compileScanner(
            multiRules,
            matchPolicy: MatchPolicy.longestMatch,
          ).toJson();
          final multiIr = _decodeIrJson(multiJson);
          expect(_irRules(multiIr)[0]['matchEndReg'], isNotNull);
          expect(
            interpretJsonIr(multiIr, 'foo  :', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 3,
                captures: [(0, 3)],
                namedCaptures: {'k': (0, 3)},
              ),
            ),
          );
          expect(
            interpretJsonIr(multiIr, 'foo bar', 0),
            equals(
              const E2eIrMatch(
                ruleId: 1,
                start: 0,
                end: 3,
                captures: [(0, 3)],
                namedCaptures: {'w': (0, 3)},
              ),
            ),
          );
        },
      );

      test(
        'F17-T2-5: optional captures alternating between null (SetNeg) and matched spans across iterations',
        () {
          const altLoopPat = r'(?:(?<a>a)|(?<b>b))+';
          _expectRegAllocInvariant(
            <RuleSpec>[_regexRule('altLoop', altLoopPat)],
            const <String>['a', 'b', 'ab', 'ba', 'aba', 'bab'],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: altLoopPat,
          );

          const pairAltPat = r'(?:(x)y|(z)w)+';
          final pairAltRules = <RuleSpec>[_regexRule('pairAlt', pairAltPat)];
          _expectRegAllocInvariant(
            pairAltRules,
            const <String>['xy', 'zw', 'xyzw', 'zwxy', 'xyzwx'],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: pairAltPat,
          );
          final pairAltJson = compileScanner(
            pairAltRules,
            matchPolicy: MatchPolicy.leftmostFirst,
          ).toJson();
          expect(
            interpretJsonIrString(pairAltJson, 'xyzwx', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 4,
                captures: [null, (2, 3)],
              ),
            ),
          );

          const optTailPat = r'(?:(?<p>a)|(?<q>b))+(?<r>c)?';
          _expectRegAllocInvariant(
            <RuleSpec>[_regexRule('optTail', optTailPat)],
            const <String>['abac', 'aba', 'ba', 'bc', 'c'],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: optTailPat,
          );
        },
      );

      test(
        'F17-T2-6: speculative overwritten captures alongside live captures and fallback under DCE stress',
        () {
          const dceLoopPat = r'(?:(?<p>[a-z])(?<q>[0-9]))+(?<tail>[a-z]+)';
          final dceLoopRules = <RuleSpec>[_regexRule('dceLoop', dceLoopPat)];
          _expectRegAllocInvariant(
            dceLoopRules,
            const <String>['a1b2xyz', 'a1b2', 'a1x', 'a1b2c3z', 'a1'],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: dceLoopPat,
          );
          final dceLoopJson = compileScanner(
            dceLoopRules,
            matchPolicy: MatchPolicy.leftmostFirst,
          ).toJson();
          expect(
            interpretJsonIrString(dceLoopJson, 'a1b2', 0),
            equals(
              const E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 3,
                captures: [(0, 1), (1, 2), (2, 3)],
                namedCaptures: {'p': (0, 1), 'q': (1, 2), 'tail': (2, 3)},
              ),
            ),
          );

          const dceBranchPat = r'(?:(?<a>a)b|a(?<b>c))d';
          _expectRegAllocInvariant(
            <RuleSpec>[_regexRule('dceBranch', dceBranchPat)],
            const <String>['abd', 'acd', 'abx', 'acx'],
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: dceBranchPat,
          );
        },
      );

      test(
        'F17-T2-7: multi-rule fallback with overlapping capture lifetimes across competing rules',
        () {
          final rules = <RuleSpec>[
            _regexRule('short', r'(?<head>[a-z]+)(?<sep>=)'),
            _regexRule('long', r'(?<head>[a-z]+)=(?<val>[a-z]+)(?<semi>;)'),
          ];
          _expectRegAllocInvariant(
            rules,
            const <String>[
              'abc=def!',
              'abc=def',
              'abc=def;',
              'a=b;c=d!',
              'abc',
            ],
            matchPolicy: MatchPolicy.longestMatch,
          );

          final jsonStr = compileScanner(
            rules,
            matchPolicy: MatchPolicy.longestMatch,
          ).toJson();
          for (final inp in const <String>['abc=def!', 'abc=def']) {
            expect(
              interpretJsonIrString(jsonStr, inp, 0),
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
          }
          expect(
            interpretJsonIrString(jsonStr, 'abc=def;', 0),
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
        'F17-T2-8: register allocation invariance with minimization disabled (minimize: false)',
        () {
          const laEndPat = r'(a|\s\s)+(?<end>\b)';
          _expectRegAllocInvariant(
            <RuleSpec>[_regexRule('laEnd', laEndPat)],
            const <String>['a ', 'a  ', 'a  a', 'a1b2c', 'a1b2c3'],
            minimize: false,
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: laEndPat,
          );

          const pairPat = r'(([a-z])([0-9]))+';
          _expectRegAllocInvariant(
            <RuleSpec>[_regexRule('pair', pairPat)],
            const <String>['a ', 'a  ', 'a  a', 'a1b2c', 'a1b2c3'],
            minimize: false,
            matchPolicy: MatchPolicy.leftmostFirst,
            singleRuleOraclePattern: pairPat,
          );
        },
      );
    },
  );

  // =========================================================================
  // Feature #18 — Boundary & Corner Cases (7)
  // =========================================================================
  group(
    'Feature #18: Boundary & Corner Cases — Compiler API & Interchange/Viz Emitters',
    () {
      test(
        'T2-18.1: empty rule list compileScanner([]) & zero/tight invalid bounds',
        () {
          expect(
            () => compileScanner(<RuleSpec>[]),
            throwsA(
              anyOf(isA<ScannerCompileException>(), isA<ArgumentError>()),
            ),
          );

          expect(
            () => compileScanner(<RuleSpec>[
              _stringRule('a', 'a'),
            ], maxTnfaStates: 0),
            throwsA(
              anyOf(isA<ScannerCompileException>(), isA<ArgumentError>()),
            ),
          );

          expect(
            () => compileScanner(<RuleSpec>[
              _stringRule('a', 'a'),
            ], maxTdfaStates: 0),
            throwsA(
              anyOf(isA<ScannerCompileException>(), isA<ArgumentError>()),
            ),
          );

          expect(
            () => compileScanner(<RuleSpec>[
              _regexRule('a', 'a{1}'),
            ], maxRepeat: 0),
            throwsA(
              anyOf(
                isA<SourceSpanFormatException>(),
                isA<ScannerCompileException>(),
                isA<ArgumentError>(),
              ),
            ),
          );
        },
      );

      test(
        'T2-18.2: toDot() & toMermaid() exhaustive special-character escaping (sequential single-char edges + char-class edges)',
        () {
          final sequentialRules = <RuleSpec>[
            _regexRule('quote_bs', r'"\\'),
            _regexRule('colon_semi', r':;'),
            _regexRule('angles_braces', r'<>\{\}'),
            _regexRule('brackets_parens', r'\[\]\(\)'),
            _regexRule('ctrl_ws', r'\n\r\t\x00\x01\x1f\x7f'),
          ];
          final classRules = <RuleSpec>[
            _regexRule(
              'special_class',
              r'''["\\:;<>\{\}\[\]()\n\r\t\x00\x01\x1f\x7f]+''',
            ),
          ];

          for (final unicode in const <bool>[true, false]) {
            final seqCompiled = compileScanner(
              sequentialRules,
              unicode: unicode,
            );
            final seqJson = seqCompiled.toJson();
            expectValidScannerIrJson(
              seqJson,
              expectedRuleCount: 5,
              expectedUnicode: unicode,
            );
            expectValidDotGraph(seqCompiled.toDot());
            expectValidMermaidDiagram(seqCompiled.toMermaid());

            expect(
              interpretJsonIrString(seqJson, r'"\', 0),
              equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
            );
            expect(
              interpretJsonIrString(seqJson, ':;', 0),
              equals(const E2eIrMatch(ruleId: 1, start: 0, end: 2)),
            );
            expect(
              interpretJsonIrString(seqJson, '<>{}', 0),
              equals(const E2eIrMatch(ruleId: 2, start: 0, end: 4)),
            );
            expect(
              interpretJsonIrString(seqJson, '[]()', 0),
              equals(const E2eIrMatch(ruleId: 3, start: 0, end: 4)),
            );
            expect(
              interpretJsonIrString(seqJson, '\n\r\t\x00\x01\x1f\x7f', 0),
              equals(const E2eIrMatch(ruleId: 4, start: 0, end: 7)),
            );

            final classCompiled = compileScanner(classRules, unicode: unicode);
            final classJson = classCompiled.toJson();
            expectValidScannerIrJson(
              classJson,
              expectedRuleCount: 1,
              expectedUnicode: unicode,
            );
            expectValidDotGraph(classCompiled.toDot());
            expectValidMermaidDiagram(classCompiled.toMermaid());
            const all19 = '"\\:;<>{}[]()\n\r\t\x00\x01\x1f\x7f';
            expect(
              interpretJsonIrString(classJson, all19, 0),
              equals(const E2eIrMatch(ruleId: 0, start: 0, end: 19)),
            );
          }
        },
      );

      test(
        'T2-18.3: toDot() custom graphName boundary escaping (spaces, hyphens, quotes, backslashes, reserved DOT keywords)',
        () {
          final compiled = compileScanner(<RuleSpec>[
            _regexRule('id', r'[a-z]+'),
          ]);

          const names = <String>[
            'my_lexer',
            'my-scanner "v1"',
            r'a\b c',
            'digraph',
            'graph',
            'node',
            'edge',
            'strict',
            'subgraph',
          ];

          for (final name in names) {
            expectValidDotGraph(
              compiled.toDot(graphName: name),
              expectedGraphName: name,
            );
          }
        },
      );

      test(
        'T2-18.4: toDot() & toMermaid() lone-surrogate & unicode: false split-surrogate UTF-16 safety',
        () {
          final surrogateRules = <RuleSpec>[
            _regexRule('lead', r'\uD800'),
            _regexRule('trail', r'\uDC00'),
          ];
          for (final unicode in const <bool>[true, false]) {
            final compiled = compileScanner(surrogateRules, unicode: unicode);
            expectValidScannerIrJson(
              compiled.toJson(),
              expectedRuleCount: 2,
              expectedUnicode: unicode,
            );
            expectValidDotGraph(compiled.toDot());
            expectValidMermaidDiagram(compiled.toMermaid());
          }

          final splitEmoji = compileScanner(<RuleSpec>[
            _stringRule('emoji_units', '😀'),
          ], unicode: false);
          expectValidScannerIrJson(
            splitEmoji.toJson(),
            expectedRuleCount: 1,
            expectedUnicode: false,
          );
          expectValidDotGraph(splitEmoji.toDot());
          expectValidMermaidDiagram(splitEmoji.toMermaid());
        },
      );

      test(
        'T2-18.5: rule names containing DOT/Mermaid-hostile punctuation',
        () {
          const hostileName = r'rule:"a\b"<c>;[d]{e}';
          final compiled = compileScanner(<RuleSpec>[
            _stringRule(hostileName, 'xyz'),
          ]);

          final jsonStr = compiled.toJson();
          expectValidScannerIrJson(jsonStr, expectedRuleCount: 1);
          final ir = _decodeIrJson(jsonStr);
          expect(_irRules(ir)[0]['name'], equals(hostileName));

          expectValidDotGraph(compiled.toDot());
          expectValidMermaidDiagram(compiled.toMermaid());
        },
      );

      test(
        'T2-18.6: ScannerIr schema boundary corners (registerCount == 0, 5-context startStates, lookahead-only dead arc)',
        () {
          // Case A: zero-register literal scanner across all 5 lookbehind contexts.
          final litCompiled = compileScanner(<RuleSpec>[
            _stringRule('lit', 'abc'),
          ], unicode: false);
          final litJson = litCompiled.toJson();
          expectValidScannerIrJson(
            litJson,
            expectedRuleCount: 1,
            expectedUnicode: false,
            expectedMatchPolicy: 'longestMatch',
          );
          final litIr = _decodeIrJson(litJson);
          expect(litIr['registerCount'], equals(0));
          expect(litIr['tagCommands'], equals(<Object?>[<Object?>[]]));
          expect(litIr['needsMarker'], isFalse);

          final litStatesLen = _irStates(litIr).length;
          final litStartStates = litIr['startStates']! as Map<String, Object?>;
          for (final ctx in const <String>[
            'startOfInput',
            'afterLineTerminator',
            'afterWord',
            'afterLeadSurrogate',
            'afterNonWord',
          ]) {
            final stateId = litStartStates[ctx]! as int;
            expect(stateId, inInclusiveRange(0, litStatesLen - 1));
          }

          for (final (input, offset) in const <(String, int)>[
            ('abc', 0),
            ('\nabc', 1),
            ('xabc', 1),
            ('\uD800abc', 1),
            ('!abc', 1),
          ]) {
            expect(
              interpretJsonIr(litIr, input, offset),
              equals(
                E2eIrMatch(ruleId: 0, start: offset, end: offset + 3),
              ),
            );
          }

          // Case B: distinct 5-context startStates with captures & lone trail surrogate.
          const ctxPat = r'^(?:(?<a>a)|b)+$|(?<trail>\uDC00)|\b(?<w>x)\b';
          final ctxCompiled = compileScanner(
            <RuleSpec>[_regexRule('ctx', ctxPat, multiLine: true)],
            unicode: true,
            matchPolicy: MatchPolicy.leftmostFirst,
          );
          final ctxJson = ctxCompiled.toJson();
          expectValidScannerIrJson(
            ctxJson,
            expectedRuleCount: 1,
            expectedUnicode: true,
            expectedMatchPolicy: 'leftmostFirst',
          );
          expectValidDotGraph(ctxCompiled.toDot());
          expectValidMermaidDiagram(ctxCompiled.toMermaid());

          final ctxIr = _decodeIrJson(ctxJson);
          for (final (input, offset) in const <(String, int)>[
            ('ab', 0),
            ('z\nab\nz', 2),
            ('a\uDC00', 1),
            ('\uD800\uDC00', 1),
            (' x ', 1),
            ('yx ', 1),
          ]) {
            expectMatchesRegExpOracle(
              ctxPat,
              input,
              offset,
              interpretJsonIr(ctxIr, input, offset),
              unicode: true,
              multiLine: true,
            );
          }

          // Case C: trailing word-boundary lookahead (\b) at end of rule —
          // exercises lookahead-only / dead-exit transitions.
          final wbCompiled = compileScanner(<RuleSpec>[
            _regexRule('wb', r'foo\b'),
          ]);
          final wbJson = wbCompiled.toJson();
          expectValidScannerIrJson(wbJson, expectedRuleCount: 1);
          expectValidDotGraph(wbCompiled.toDot());
          expectValidMermaidDiagram(wbCompiled.toMermaid());
          expect(
            interpretJsonIrString(wbJson, 'foo!', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
          );
          expect(
            interpretJsonIrString(wbJson, 'foo', 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
          );
          expect(interpretJsonIrString(wbJson, 'foobar', 0), isNull);
        },
      );

      test(
        'T2-18.7: transitive pure-Dart web portability proof via dart compile js -O1 --dump-info=json',
        () async {
          final tempDir = Directory.systemTemp.createTempSync(
            're2dart_e2e_m4_js_',
          );
          try {
            final entryPath = p.join(tempDir.path, 'entry.dart');
            final outJsPath = p.join(tempDir.path, 'out.js');
            File(entryPath).writeAsStringSync(r'''
import 'package:re2dart/compiler.dart';

void main() {
  final compiled = compileScanner(<RuleSpec>[
    RuleSpec('num', RulePattern.regexp(r'(?<n>[0-9]+)')),
    RuleSpec('kw', RulePattern.string('hello')),
    RuleSpec('ws', RulePattern.regexp(r'\s+')),
  ]);
  final ir = compiled.toIr();
  final jsonStr = compiled.toJson();
  final dotStr = compiled.toDot();
  final mermaidStr = compiled.toMermaid();
  final intAst = parseRegex(r'[0-9]+');
  final doubleAst = parseRegex(r'[0-9]+\.[0-9]+');
  final bigIntAst = parseRegex(r'[+-]?[0-9]+');
  final literalAst = parseStringLiteral('hello');
  final intCheck = checkCaptureSubset(intAst, CaptureTargetType.intType);
  final doubleCheck = checkCaptureSubset(
    doubleAst,
    CaptureTargetType.doubleType,
  );
  final bigIntCheck = checkCaptureSubset(
    bigIntAst,
    CaptureTargetType.bigIntType,
  );
  print(
    '${ir.toJson().length}:${jsonStr.length}:${dotStr.length}:'
    '${mermaidStr.length}:${literalAst.spanEnd}:${literalAst.toJson().length}:'
    '${intCheck.isValid}:${intCheck.isGuaranteed64BitInt}:'
    '${intCheck.counterexample}:${doubleCheck.isValid}:${bigIntCheck.isValid}',
  );
}
''');

            final result = await Process.run(
              Platform.resolvedExecutable,
              <String>[
                'compile',
                'js',
                '-O1',
                '--dump-info=json',
                '--packages=${E2eWorkspacePaths.e2ePackageConfigPath}',
                entryPath,
                '-o',
                outJsPath,
              ],
            );

            expect(
              result.exitCode,
              equals(0),
              reason:
                  'dart compile js failed (exit ${result.exitCode}):\n'
                  'stdout:\n${result.stdout}\nstderr:\n${result.stderr}',
            );

            final outJsFile = File(outJsPath);
            expect(outJsFile.existsSync(), isTrue);
            expect(outJsFile.lengthSync(), greaterThan(0));

            final infoFile = File('$outJsPath.info.json');
            expect(infoFile.existsSync(), isTrue);
            final infoJson =
                jsonDecode(infoFile.readAsStringSync()) as Map<String, Object?>;
            final elements = infoJson['elements']! as Map<String, Object?>;
            final rawLibraries = elements['library'];
            final List<Object?> libraryEntries;
            if (rawLibraries is Map<String, Object?>) {
              libraryEntries = rawLibraries.values.toList();
            } else if (rawLibraries is List<Object?>) {
              libraryEntries = rawLibraries;
            } else {
              fail(
                'Unexpected elements.library shape in dump-info JSON: '
                '${rawLibraries.runtimeType}',
              );
            }
            expect(libraryEntries, isNotEmpty);

            final canonicalUris = <String>[];
            for (final entry in libraryEntries) {
              final libMap = entry! as Map<String, Object?>;
              final uri = libMap['canonicalUri'];
              if (uri is String) {
                canonicalUris.add(uri);
              }
            }

            expect(
              canonicalUris.any(
                (uri) =>
                    uri == 'package:re2dart/compiler.dart' ||
                    uri.startsWith('package:re2dart/'),
              ),
              isTrue,
              reason:
                  'Expected package:re2dart/ libraries in compiled JS graph, '
                  'got: $canonicalUris',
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

            for (final uri in canonicalUris) {
              expect(
                forbiddenExact.contains(uri),
                isFalse,
                reason:
                    'Forbidden transitive library $uri pulled in by '
                    'package:re2dart/compiler.dart',
              );
              for (final prefix in forbiddenPrefixes) {
                expect(
                  uri.startsWith(prefix),
                  isFalse,
                  reason:
                      'Forbidden transitive library $uri pulled in by '
                      'package:re2dart/compiler.dart',
                );
              }
            }
          } finally {
            tempDir.deleteSync(recursive: true);
          }
        },
      );
    },
  );

  // =========================================================================
  // Feature #19 — Boundary & Corner Cases (7)
  // =========================================================================
  group(
    'Feature #19: Boundary & Corner Cases — State Bounds, 4-Way Invariance & 16-Flag Matrix',
    () {
      test(
        'T2-19.1: maxTnfaStates tight-bound deterministic rejection & positive companion',
        () {
          const complexPat = r'(?:[a-z0-9_]+|foo|bar|baz){3,5}';
          const repPat = r'a{20}';

          expect(
            () => compileScanner(<RuleSpec>[
              _regexRule('r', complexPat),
            ], maxTnfaStates: 5),
            throwsA(isA<ScannerCompileException>()),
          );
          expect(
            () => compileScanner(<RuleSpec>[
              _regexRule('r', repPat),
            ], maxTnfaStates: 5),
            throwsA(isA<ScannerCompileException>()),
          );

          final okRep = compileScanner(
            <RuleSpec>[_regexRule('r', repPat)],
            matchPolicy: MatchPolicy.leftmostFirst,
          );
          final repJson = okRep.toJson();
          expectValidScannerIrJson(
            repJson,
            expectedRuleCount: 1,
            expectedMatchPolicy: 'leftmostFirst',
          );
          final twentyA = 'a' * 20;
          expectMatchesRegExpOracle(
            repPat,
            twentyA,
            0,
            interpretJsonIrString(repJson, twentyA, 0),
          );

          final okComplex = compileScanner(
            <RuleSpec>[_regexRule('r', complexPat)],
            matchPolicy: MatchPolicy.leftmostFirst,
          );
          final complexJson = okComplex.toJson();
          expectValidScannerIrJson(
            complexJson,
            expectedRuleCount: 1,
            expectedMatchPolicy: 'leftmostFirst',
          );
          expectMatchesRegExpOracle(
            complexPat,
            'foobarbaz',
            0,
            interpretJsonIrString(complexJson, 'foobarbaz', 0),
          );
        },
      );

      test(
        'T2-19.2: maxTdfaStates subset-blowup rejection ([ab]*a[ab]{8}, 512 minimal DFA states) & positive companion',
        () {
          const blowupPat = r'[ab]*a[ab]{8}';
          final rules = <RuleSpec>[_regexRule('blowup', blowupPat)];

          expect(
            () => compileScanner(
              rules,
              matchPolicy: MatchPolicy.longestMatch,
              maxTnfaStates: 1000,
              maxTdfaStates: 3,
            ),
            throwsA(isA<ScannerCompileException>()),
          );
          expect(
            () => compileScanner(
              rules,
              matchPolicy: MatchPolicy.longestMatch,
              maxTnfaStates: 1000,
              maxTdfaStates: 50,
            ),
            throwsA(isA<ScannerCompileException>()),
          );

          final okCompiled = compileScanner(
            rules,
            matchPolicy: MatchPolicy.leftmostFirst,
            maxTnfaStates: 1000,
            maxTdfaStates: 1000,
          );
          final jsonStr = okCompiled.toJson();
          expectValidScannerIrJson(
            jsonStr,
            expectedRuleCount: 1,
            expectedMatchPolicy: 'leftmostFirst',
          );

          const matchingInput = 'bbbbbabbbbbbbb';
          const shortInput = 'bbbbbabbbbbbb';
          final matchYes = interpretJsonIrString(jsonStr, matchingInput, 0);
          final matchNo = interpretJsonIrString(jsonStr, shortInput, 0);
          expect(
            matchYes,
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 14)),
          );
          expect(matchNo, isNull);
          expectMatchesRegExpOracle(blowupPat, matchingInput, 0, matchYes);
          expectMatchesRegExpOracle(blowupPat, shortInput, 0, matchNo);
        },
      );

      test(
        'T2-19.3: maxRepeat exact boundary (a{101} rejected vs a{100} accepted with maxRepeat: 100, plus default 1000)',
        () {
          _expectMaxRepeatSpanError(
            () => parseRegex('a{101}', maxRepeat: 100),
            pattern: 'a{101}',
          );

          for (final overPat in const <String>[
            'a{101}',
            'a{0,101}',
            'a{101,}',
          ]) {
            expect(
              () => compileScanner(
                <RuleSpec>[_regexRule('r', overPat)],
                maxRepeat: 100,
                allowEmptyMatch: true,
              ),
              throwsA(
                anyOf(
                  isA<SourceSpanFormatException>(),
                  isA<ScannerCompileException>(),
                ),
              ),
              reason: 'Expected $overPat to fail with maxRepeat: 100',
            );
          }

          final exact100 = compileScanner(
            <RuleSpec>[_regexRule('r', 'a{100}')],
            maxRepeat: 100,
          );
          final exact100Json = exact100.toJson();
          expectValidScannerIrJson(exact100Json, expectedRuleCount: 1);
          expect(
            interpretJsonIrString(exact100Json, 'a' * 100, 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 100)),
          );
          expect(
            interpretJsonIrString(exact100Json, 'a' * 101, 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 100)),
          );
          expect(interpretJsonIrString(exact100Json, 'a' * 99, 0), isNull);

          final zeroTo100 = compileScanner(
            <RuleSpec>[_regexRule('r', 'a{0,100}')],
            maxRepeat: 100,
            allowEmptyMatch: true,
          );
          expectValidScannerIrJson(zeroTo100.toJson(), expectedRuleCount: 1);

          final atLeast100 = compileScanner(
            <RuleSpec>[_regexRule('r', 'a{100,}')],
            maxRepeat: 100,
          );
          expectValidScannerIrJson(atLeast100.toJson(), expectedRuleCount: 1);

          // Default maxRepeat == 1000 boundary.
          _expectMaxRepeatSpanError(
            () => parseRegex('a{1001}'),
            pattern: 'a{1001}',
          );
          final default1000 = compileScanner(<RuleSpec>[
            _regexRule('r', 'a{1000}'),
          ]);
          final default1000Json = default1000.toJson();
          expectValidScannerIrJson(default1000Json, expectedRuleCount: 1);
          expect(
            interpretJsonIrString(default1000Json, 'a' * 1000, 0),
            equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1000)),
          );
        },
      );

      test(
        'T2-19.4: 4-way optimization invariance matrix (minimize x allocateRegisters) on single-rule leftmostFirst patterns',
        () {
          final cases = <(String, String, bool, List<String>)>[
            (
              'laFallback',
              r'(?<first>a|\s\s)+\b',
              false,
              const <String>['a ', '  ', 'a  a!', 'aa'],
            ),
            (
              'nestedOpt',
              r'(?<outer>(?<inner>a)?)?(?<tail>b+)',
              false,
              const <String>['abb', 'bb', 'b'],
            ),
            (
              'nullableRepeat',
              r'(?:(?<x>a)|b?){1,2}',
              true,
              const <String>['a', 'aa', 'ab', ''],
            ),
            (
              'trailingLa',
              r'(?<head>[a-z]+)(?:-(?<mid>\d+))?(?=[,;])',
              false,
              const <String>['abc-42;rest', 'abc,rest', 'abc-x;rest'],
            ),
            (
              'jsonStr',
              r'"(?<content>(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*)"',
              false,
              const <String>['"hi 😀 \uD800"', '""', '"bad\x01"'],
            ),
          ];

          for (final (name, pat, allowEmpty, inputs) in cases) {
            final rules = <RuleSpec>[_regexRule(name, pat)];
            final variants = <Map<String, Object?>>[];
            for (final min in const <bool>[false, true]) {
              for (final alloc in const <bool>[false, true]) {
                final jsonStr = compileScanner(
                  rules,
                  matchPolicy: MatchPolicy.leftmostFirst,
                  allowEmptyMatch: allowEmpty,
                  minimize: min,
                  allocateRegisters: alloc,
                ).toJson();
                expectValidScannerIrJson(
                  jsonStr,
                  expectedRuleCount: 1,
                  expectedMatchPolicy: 'leftmostFirst',
                );
                variants.add(_decodeIrJson(jsonStr));
              }
            }

            for (final input in inputs) {
              for (var pos = 0; pos <= input.length; pos++) {
                final firstMatch = interpretJsonIr(variants[0], input, pos);
                expectMatchesRegExpOracle(pat, input, pos, firstMatch);
                for (var i = 1; i < variants.length; i++) {
                  expect(
                    interpretJsonIr(variants[i], input, pos),
                    equals(firstMatch),
                    reason:
                        '4-way invariance divergence on $name '
                        '${jsonEncode(input)}@$pos (variant $i)',
                  );
                }
              }
            }
          }
        },
      );

      test(
        'T2-19.5: 4-way optimization invariance matrix (minimize x allocateRegisters) on multi-rule longestMatch scanner',
        () {
          final rules = <RuleSpec>[
            _stringRule('kw_return', 'return'),
            _regexRule('fn_call', r'(?<fn>[a-z]+)(?=\s*\()'),
            _regexRule('ident', r'(?<id>[a-zA-Z_]\w*)'),
            _regexRule('number', r'(?<num>\d+(?:\.\d+)?)'),
            _regexRule('punct', r'[()+;,=.]'),
            _regexRule('ws', r'\s+'),
          ];

          const input = 'return foo(123.45, returnValue + 99.x);';
          List<E2eIrMatch> tokenize(Map<String, Object?> ir) {
            final tokens = <E2eIrMatch>[];
            var pos = 0;
            while (pos < input.length) {
              final m = interpretJsonIr(ir, input, pos);
              expect(
                m,
                isNotNull,
                reason: 'Expected token at pos=$pos in ${jsonEncode(input)}',
              );
              final match = m!;
              expect(match.start, equals(pos));
              expect(match.end, greaterThan(pos));
              tokens.add(match);
              pos = match.end;
            }
            return tokens;
          }

          List<E2eIrMatch>? baselineTokens;
          for (final min in const <bool>[false, true]) {
            for (final alloc in const <bool>[false, true]) {
              final jsonStr = compileScanner(
                rules,
                matchPolicy: MatchPolicy.longestMatch,
                minimize: min,
                allocateRegisters: alloc,
              ).toJson();
              expectValidScannerIrJson(
                jsonStr,
                expectedRuleCount: 6,
                expectedMatchPolicy: 'longestMatch',
              );
              final tokens = tokenize(_decodeIrJson(jsonStr));
              if (baselineTokens == null) {
                baselineTokens = tokens;
              } else {
                expect(
                  tokens,
                  equals(baselineTokens),
                  reason:
                      'Token stream diverged for minimize=$min, '
                      'allocateRegisters=$alloc',
                );
              }
            }
          }

          final nonWs = <E2eIrMatch>[
            for (final tok in baselineTokens!)
              if (tok.ruleId != 5) tok,
          ];
          expect(
            <(int, String)>[
              for (final tok in nonWs) (tok.ruleId, tok.text(input)),
            ],
            equals(const <(int, String)>[
              (0, 'return'),
              (1, 'foo'),
              (4, '('),
              (3, '123.45'),
              (4, ','),
              (2, 'returnValue'),
              (4, '+'),
              (3, '99'),
              (4, '.'),
              (2, 'x'),
              (4, ')'),
              (4, ';'),
            ]),
          );
        },
      );

      test(
        'T2-19.6: all 16 flag permutations (unicode x caseSensitive x multiLine x dotAll) — Pattern F3 (16/16 distinct signatures)',
        () {
          _verify16FlagMatrix(
            'flagMatrixF3',
            r'^\b(?<word>[ks]\w*)\b(?<sep>.)(?<rest>\w+)?$',
            const <(String, int)>[
              ('k!', 0),
              ('K!', 0),
              ('x\nk!\ny', 2),
              ('k\n', 0),
              ('k😀', 0),
              ('\u212A!', 0),
              ('\u017F!', 0),
              ('x\rK\r\ny', 2),
              ('a\u2028\u212A\u2029\u017F\u2028b', 2),
              ('k\uD800', 0),
              ('k\uDC00', 0),
              ('k😀', 2),
            ],
          );
        },
      );

      test(
        'T2-19.7: all 16 flag permutations (unicode x caseSensitive x multiLine x dotAll) — Pattern F4 (16/16 distinct signatures + sticky step-back)',
        () {
          _verify16FlagMatrix(
            'flagMatrixF4',
            r'^(?<lead>.)(?<mid>[a-z])(?<tail>.)\B$',
            const <(String, int)>[
              ('!a!', 0),
              ('!A!', 0),
              ('z\n!a!\nz', 2),
              ('\na\r', 0),
              ('😀a𝄞', 0),
              ('😀a𝄞', 1),
              ('!\u017F!', 0),
              ('!\u212A!', 0),
              ('z\u2028\n\u212A\u2029\rz', 2),
              ('\uD800a\uDC00', 0),
            ],
          );
        },
      );
    },
  );
}
