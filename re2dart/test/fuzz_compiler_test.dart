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
import 'dart:math';

import 'package:re2dart/compiler.dart';
import 'package:source_span/source_span.dart';
import 'package:test/test.dart';

// ---------------------------------------------------------------------------
// Cross-SDK Safe Pattern & Input Generators
// ---------------------------------------------------------------------------

const List<String> _fastUnicodeProps = <String>[
  'ASCII',
  'ASCII_Hex_Digit',
  'Hex_Digit',
  'White_Space',
  'Emoji',
  'Emoji_Presentation',
  'Math',
  'Nd',
  'Sc',
  'Pd',
  'Zs',
  'Cs',
  'Any',
  'Script=Greek',
  'Script=Cyrillic',
  'Script=Hiragana',
  'Script=Katakana',
  'Script=Hebrew',
  'Script=Arabic',
  'Script=Deseret',
  'scx=Greek',
  'Upper',
  'Lower',
  'Lu',
  'Ll',
];

const List<String> _asciiAtomPool = <String>[
  'a',
  'b',
  'c',
  'k',
  's',
  'x',
  'A',
  'K',
  'S',
  '0',
  '1',
  '9',
  '_',
  ' ',
  '-',
  r'\t',
  r'\n',
  r'\r',
  r'\x00',
  r'\.',
  r'\$',
];

const List<String> _unicodeAtomPool = <String>[
  'ſ',
  'K',
  'ß',
  'α',
  'Ω',
  'Д',
  '中',
  '😀',
  '🚀',
  '𐐀',
  '𐐨',
  r'\u{1F600}',
  r'\u{10400}',
  r'\uD800',
  r'\uDC00',
  r'\u2028',
  r'\u2029',
];

const List<String> _legacyAtomPool = <String>[
  'ſ',
  'K',
  'ß',
  'α',
  'Ω',
  'Д',
  '中',
  r'\uD800',
  r'\uDC00',
  r'\uD83D',
  r'\uDE00',
  r'\u2028',
  r'\u2029',
];

const List<String> _shorthandPool = <String>[
  r'\d',
  r'\D',
  r'\w',
  r'\W',
  r'\s',
  r'\S',
];

const List<String> _assertionPool = <String>[r'^', r'$', r'\b', r'\B'];

const List<String> _inputTokens = <String>[
  'a',
  'b',
  'c',
  'k',
  's',
  'x',
  'A',
  'K',
  'S',
  '0',
  '1',
  '9',
  '_',
  ' ',
  '-',
  '\t',
  '\n',
  '\r',
  '\u2028',
  '\u2029',
  'ſ',
  'K',
  'ß',
  'α',
  'Ω',
  'Д',
  '中',
  '😀',
  '🚀',
  '𐐀',
  '𐐨',
  '\uD800',
  '\uDC00',
  '\uD83D',
  '\uDE00',
];

final class _ValidPatternGen {
  _ValidPatternGen(this._rng);

  final Random _rng;
  var _capIndex = 0;

  String generate({required bool unicode}) {
    _capIndex = 0;
    return _genAlt(unicode: unicode, depth: 0, allowLookahead: true);
  }

  String _genAlt({
    required bool unicode,
    required int depth,
    required bool allowLookahead,
  }) {
    final branches = 1 + _rng.nextInt(3);
    final parts = <String>[];
    for (var i = 0; i < branches; i++) {
      var seq = _genSeq(unicode: unicode, depth: depth + 1);
      if (allowLookahead && depth == 0 && _rng.nextInt(5) == 0) {
        final la = _genSeq(unicode: unicode, depth: depth + 2, minLen: 1);
        seq = '$seq(?=$la)';
      }
      parts.add(seq);
    }
    return parts.join('|');
  }

  String _genSeq({
    required bool unicode,
    required int depth,
    int minLen = 1,
  }) {
    final len = minLen + _rng.nextInt(3);
    final buf = StringBuffer();
    for (var i = 0; i < len; i++) {
      if (_rng.nextInt(7) == 0) {
        buf.write(_assertionPool[_rng.nextInt(_assertionPool.length)]);
      } else {
        final atom = _genAtom(unicode: unicode, depth: depth);
        if (_rng.nextInt(3) == 0) {
          // Keep group quantifiers bounded when followed by siblings so
          // backtracking dart:core RegExp never hits ReDoS.
          final q = atom.startsWith('(')
              ? _pickBoundedQuantifier()
              : _pickQuantifier();
          buf.write('$atom$q');
        } else {
          buf.write(atom);
        }
      }
    }
    return buf.toString();
  }

  String _genAtom({required bool unicode, required int depth}) {
    final roll = _rng.nextInt(100);
    if (roll < 34) {
      return _asciiAtomPool[_rng.nextInt(_asciiAtomPool.length)];
    }
    if (roll < 50) {
      final pool = unicode ? _unicodeAtomPool : _legacyAtomPool;
      return pool[_rng.nextInt(pool.length)];
    }
    if (roll < 60) return '.';
    if (roll < 70) return _shorthandPool[_rng.nextInt(_shorthandPool.length)];
    if (roll < 82) return _genCharClass(unicode: unicode);
    if (unicode && roll < 90) {
      final p = _fastUnicodeProps[_rng.nextInt(_fastUnicodeProps.length)];
      return _rng.nextBool() ? '\\p{$p}' : '\\P{$p}';
    }
    if (depth < 2) {
      final inner = _genAlt(
        unicode: unicode,
        depth: depth + 1,
        allowLookahead: false,
      );
      if (_capIndex < 4 && _rng.nextInt(3) != 0) {
        final idx = _capIndex++;
        return _rng.nextBool() ? '(?<g$idx>$inner)' : '($inner)';
      }
      return '(?:$inner)';
    }
    return _asciiAtomPool[_rng.nextInt(_asciiAtomPool.length)];
  }

  String _genCharClass({required bool unicode}) {
    final neg = _rng.nextInt(3) == 0 ? '^' : '';
    final n = _rng.nextInt(4);
    if (n == 0) return '[$neg]';
    const items = <String>[
      'a',
      'b',
      'a-c',
      '0-9',
      'A-Z',
      '_',
      r'\-',
      r'\\',
      r'\]',
      r'\^',
      r'\n',
      r'\d',
      r'\w',
      r'\s',
      'ſ',
      'K',
      r'\uD800-\uDBFF',
      r'\uDC00-\uDFFF',
    ];
    final buf = StringBuffer('[$neg');
    for (var i = 0; i < n; i++) {
      if (unicode && _rng.nextInt(8) == 0) {
        final p = _fastUnicodeProps[_rng.nextInt(_fastUnicodeProps.length)];
        buf.write(_rng.nextBool() ? '\\p{$p}' : '\\P{$p}');
      } else {
        buf.write(items[_rng.nextInt(items.length)]);
      }
    }
    buf.write(']');
    return buf.toString();
  }

  String _pickBoundedQuantifier() {
    final lazy = _rng.nextInt(3) == 0 ? '?' : '';
    switch (_rng.nextInt(4)) {
      case 0:
        return '?$lazy';
      case 1:
        return '{${_rng.nextInt(3)}}$lazy';
      case 2:
        final m = _rng.nextInt(2);
        return '{$m,${m + 1}}$lazy';
      default:
        final m = _rng.nextInt(2);
        return '{$m,${m + 2}}$lazy';
    }
  }

  String _pickQuantifier() {
    final lazy = _rng.nextInt(3) == 0 ? '?' : '';
    switch (_rng.nextInt(6)) {
      case 0:
        return '*$lazy';
      case 1:
        return '+$lazy';
      case 2:
        return '?$lazy';
      case 3:
        return '{${_rng.nextInt(4)}}$lazy';
      case 4:
        return '{${_rng.nextInt(3)},}$lazy';
      default:
        final m = _rng.nextInt(3);
        final n = m + 1 + _rng.nextInt(3);
        return '{$m,$n}$lazy';
    }
  }
}

String _randomInput(Random rng, {int maxTokens = 10}) {
  final len = rng.nextInt(maxTokens + 1);
  final buf = StringBuffer();
  for (var i = 0; i < len; i++) {
    buf.write(_inputTokens[rng.nextInt(_inputTokens.length)]);
  }
  return buf.toString();
}

void _assertMatchesDartRegExp(
  ScannerIr ir,
  String pattern, {
  required bool unicode,
  required bool caseSensitive,
  required bool multiLine,
  required bool dotAll,
  required List<String> inputs,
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

  for (final input in inputs) {
    for (var start = 0; start <= input.length; start++) {
      final expected = re.matchAsPrefix(input, start) as RegExpMatch?;
      final actual = interpretScannerIr(ir, input, start);
      if (expected == null) {
        expect(
          actual,
          isNull,
          reason: 'Unexpected match for /$pattern/ on "$input" @ $start',
        );
        continue;
      }
      expect(
        actual,
        isNotNull,
        reason: 'Missed match for /$pattern/ on "$input" @ $start',
      );
      expect(actual!.ruleId, 0);
      expect(actual.start, expected.start);
      expect(actual.end, expected.end);
      expect(actual.captures.length, expected.groupCount);
      final maxEnd = hasLookahead ? input.length : actual.end;
      for (var g = 1; g <= expected.groupCount; g++) {
        final capMeta = ruleMeta.captures[g - 1];
        final expText = expected.group(g);
        final span = actual.captures[g - 1];
        if (expText == null) {
          expect(span, isNull);
          continue;
        }
        expect(span, isNotNull);
        expect(span!.$1, greaterThanOrEqualTo(actual.start));
        expect(span.$1, lessThanOrEqualTo(span.$2));
        expect(span.$2, lessThanOrEqualTo(maxEnd));
        final actText = input.substring(span.$1, span.$2);
        expect(actText, expText);
        if (capMeta.name != null) {
          expect(expected.namedGroup(capMeta.name!), actText);
        }
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  group(
    'Group 1 — Valid single-rule leftmostFirst fuzzer vs dart:core RegExp',
    () {
      test('250 seeded patterns across all 16 flag tuples match RegExp and '
          'round-trip JSON/DOT/Mermaid cleanly', () {
        final rng = Random(0xF022_0001);
        final gen = _ValidPatternGen(rng);

        var compiledCount = 0;
        var skippedCaps = 0;

        for (var i = 0; i < 250; i++) {
          final unicode = (i & 8) != 0;
          final caseSensitive = (i & 4) != 0;
          final multiLine = (i & 2) != 0;
          final dotAll = (i & 1) != 0;
          final pattern = gen.generate(unicode: unicode);

          final CompiledScanner compiled;
          try {
            compiled = compileScanner(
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
              matchPolicy: MatchPolicy.leftmostFirst,
              allowEmptyMatch: true,
              checkShadowing: false,
              maxTdfaStates: 5000,
            );
          } on ScannerCompileException {
            skippedCaps++;
            continue;
          }
          compiledCount++;

          final ir = compiled.toIr()..validate();
          final compactJson = compiled.toJson(pretty: false);
          final decoded = ScannerIr.fromJson(
            jsonDecode(compactJson) as Map<String, Object?>,
          )..validate();
          expect(decoded, equals(ir));

          if (i % 5 == 0) {
            final prettyDecoded = ScannerIr.fromJson(
              jsonDecode(compiled.toJson()) as Map<String, Object?>,
            );
            expect(prettyDecoded, equals(ir));
          }

          final dot = compiled.toDot();
          expect(dot, startsWith('digraph '));
          expect(dot, contains('}'));
          final mermaid = compiled.toMermaid();
          expect(mermaid, startsWith('stateDiagram-v2'));

          final inputs = <String>[
            for (var k = 0; k < 8; k++) _randomInput(rng, maxTokens: 9),
          ];
          _assertMatchesDartRegExp(
            ir,
            pattern,
            unicode: unicode,
            caseSensitive: caseSensitive,
            multiLine: multiLine,
            dotAll: dotAll,
            inputs: inputs,
          );
        }

        expect(skippedCaps, lessThanOrEqualTo(10));
        expect(compiledCount, greaterThanOrEqualTo(240));
      });
    },
  );

  group(
    'Group 2 — Multi-rule longestMatch fuzzer (full vs raw invariance)',
    () {
      test(
        '80 seeded multi-rule scanners mixing regexp & string preserve '
        'full/raw equivalence, nonNullCaptureGroups soundness, and emitters',
        () {
          final rng = Random(0xF022_0002);
          final gen = _ValidPatternGen(rng);

          const stringLiterals = <String>[
            'if',
            'else',
            '==',
            '===',
            r'[a-z]+(x)$^*?\',
            '',
            '😀',
            '\uD800',
            '\uDC00',
            'ſK',
            '-->',
            '%%',
          ];
          const trickyNames = <String>[
            'tok',
            '',
            'dup',
            'dup',
            'q"s\\n\n',
            'm%%:;[{}]-->',
            'emoji😀',
          ];

          var compiledCount = 0;
          var skippedCaps = 0;

          for (var i = 0; i < 80; i++) {
            final unicode = rng.nextBool();
            final ruleCount = 2 + rng.nextInt(5); // 2..6 rules
            final rules = <RuleSpec>[];

            for (var r = 0; r < ruleCount; r++) {
              final name = i % 4 == 0
                  ? trickyNames[rng.nextInt(trickyNames.length)]
                  : 'r$r';
              if (rng.nextInt(3) == 0) {
                final lit = stringLiterals[rng.nextInt(stringLiterals.length)];
                rules.add(
                  RuleSpec(
                    name,
                    RulePattern.string(lit, caseSensitive: rng.nextBool()),
                  ),
                );
              } else {
                final pattern = gen.generate(unicode: unicode);
                rules.add(
                  RuleSpec(
                    name,
                    RulePattern.regexp(
                      pattern,
                      caseSensitive: rng.nextBool(),
                      multiLine: rng.nextBool(),
                      dotAll: rng.nextBool(),
                    ),
                  ),
                );
              }
            }

            final CompiledScanner full;
            final CompiledScanner raw;
            try {
              full = compileScanner(
                rules,
                unicode: unicode,
                matchPolicy: MatchPolicy.longestMatch,
                allowEmptyMatch: true,
                checkShadowing: false,
                maxTdfaStates: 5000,
              );
              raw = compileScanner(
                rules,
                unicode: unicode,
                matchPolicy: MatchPolicy.longestMatch,
                allowEmptyMatch: true,
                checkShadowing: false,
                maxTdfaStates: 5000,
                minimize: false,
                allocateRegisters: false,
              );
            } on ScannerCompileException {
              skippedCaps++;
              continue;
            }
            compiledCount++;

            final fullIr = full.toIr()..validate();
            final rawIr = raw.toIr()..validate();

            // JSON round-trip and DOT/Mermaid smoke checks.
            final decoded = ScannerIr.fromJson(
              jsonDecode(full.toJson(pretty: false)) as Map<String, Object?>,
            )..validate();
            expect(decoded, equals(fullIr));
            expect(full.toDot(), startsWith('digraph '));
            expect(full.toMermaid(), startsWith('stateDiagram-v2'));

            // Pass 6 nonNullCaptureGroups invariance between full and raw.
            for (var r = 0; r < rules.length; r++) {
              expect(full.nonNullCaptureGroups(r), raw.nonNullCaptureGroups(r));
            }

            // 10 randomized multi-script inputs tested at every UTF-16 offset.
            for (var k = 0; k < 10; k++) {
              final input = _randomInput(rng, maxTokens: 10);
              for (var start = 0; start <= input.length; start++) {
                final mFull = interpretScannerIr(fullIr, input, start);
                final mRaw = interpretScannerIr(rawIr, input, start);
                expect(mFull, equals(mRaw));
                // Determinism check on repeat invocation.
                expect(interpretScannerIr(fullIr, input, start), equals(mFull));

                if (mFull != null) {
                  expect(mFull.ruleId, inInclusiveRange(0, rules.length - 1));
                  expect(mFull.start, inInclusiveRange(0, input.length));
                  expect(
                    mFull.end,
                    inInclusiveRange(mFull.start, input.length),
                  );

                  final ruleMeta = fullIr.rules[mFull.ruleId];
                  expect(mFull.captures.length, ruleMeta.captures.length);
                  final maxCapEnd = ruleMeta.matchEndReg != null
                      ? input.length
                      : mFull.end;
                  for (final span in mFull.captures) {
                    if (span != null) {
                      expect(span.$1, greaterThanOrEqualTo(mFull.start));
                      expect(span.$1, lessThanOrEqualTo(span.$2));
                      expect(span.$2, lessThanOrEqualTo(maxCapEnd));
                    }
                  }

                  // Pass 6 nonNullCaptureGroups soundness invariant!
                  for (final g in full.nonNullCaptureGroups(mFull.ruleId)) {
                    expect(
                      mFull.captures[g - 1],
                      isNotNull,
                      reason:
                          'Rule ${mFull.ruleId} guaranteed capture $g non-null '
                          'but got null on "$input" @ $start',
                    );
                  }
                }
              }
            }
          }

          expect(skippedCaps, lessThanOrEqualTo(5));
          expect(compiledCount, greaterThanOrEqualTo(75));
        },
      );
    },
  );

  group('Group 3 — Adversarial & mutated crash fuzzer', () {
    const adversarialPatterns = <String>[
      // Backreferences.
      r'(a)\1',
      r'(?<a>x)\k<a>',
      r'\k<missing>',
      r'\1',
      // Lookbehind & negative lookahead.
      r'(?<=a)b',
      r'(?<!a)b',
      r'(?!a)b',
      r'a(?!b)',
      // Invalid positive lookahead placement.
      r'(?=a)b',
      r'((?=a))',
      r'(?:(?=a))b',
      r'(?=a)+',
      r'(?=(?=a))',
      r'(?:a(?=b))+',
      // Duplicate capture names (including ES2025 alternation).
      r'(?<a>x)(?<a>y)',
      r'(?<a>x)|(?<a>y)',
      // Inline flag modifiers & v-flag syntax / string properties.
      r'(?i:abc)',
      r'(?-m:^a)',
      r'[a--b]',
      r'[a&&b]',
      r'[[a]]',
      r'\p{Basic_Emoji}',
      r'\p{RGI_Emoji}',
      r'\q{abc}',
      // Malformed syntax, octals, escapes, ranges, quantifiers.
      r'(',
      r')',
      r'[',
      r'[]',
      r'[z-a]',
      r'[\d-a]',
      r'*',
      r'+',
      r'?',
      r'a**',
      r'a???',
      r'^*',
      r'$+',
      r'\b?',
      r'a{5,2}',
      r'a{999999}',
      r'\01',
      r'\u',
      r'\u12',
      r'\u{}',
      r'\u{110000}',
      r'\x1',
      r'\p{}',
      r'\p{NoSuchProp}',
      r'\\',
      r'\',
      r'(?<>a)',
      r'(?<1a>a)',
      // Bare CR error-formatting stress.
      'abc\r(',
      '(\r',
      '[\r',
      'a\r\n(',
      '\\\r',
      'a\\\r',
      // Lone surrogates in pattern source.
      '\uD800',
      '\uDC00',
      '\uD800[',
      '[\uD800-\uDFFF]',
      '[\uDC00-\uD800]',
    ];

    void runCrashCheck(String pattern, {required bool unicode}) {
      try {
        final compiled = compileScanner(
          <RuleSpec>[RuleSpec('fuzz', RulePattern.regexp(pattern))],
          unicode: unicode,
          matchPolicy: MatchPolicy.leftmostFirst,
          allowEmptyMatch: true,
          checkShadowing: false,
          maxRepeat: 100,
          maxTnfaStates: 10000,
          maxTdfaStates: 2000,
        );
        final ir = compiled.toIr()..validate();
        compiled.toJson(pretty: false);
        compiled.toDot();
        compiled.toMermaid();
        interpretScannerIr(ir, 'a\uD83D\uDE00\n', 0);
      } on SourceSpanFormatException catch (e) {
        expect(e.message, isNotEmpty);
        final span = e.span;
        expect(span, isNotNull);
        expect(span!.start.offset, inInclusiveRange(0, pattern.length));
        expect(
          span.end.offset,
          inInclusiveRange(span.start.offset, pattern.length),
        );
        final isKnownSourceSpanBareCrBug =
            span.text.endsWith('\r') &&
            span.start.column > 0 &&
            span.end.column == 0 &&
            span.start.line == span.end.line - 1 &&
            span.text.length - 1 < span.start.column;
        if (isKnownSourceSpanBareCrBug) {
          // Known upstream bug in package:source_span 1.10.2
          // Highlighter._normalizeEndOfLine on single-line spans ending in bare
          // '\r' where stripped endColumn < startColumn. Verify live parity
          // with eager SourceFile.fromString.
          expect(e.toString, throwsRangeError);
          expect(
            () => SourceFile.fromString(
              pattern,
            ).span(span.start.offset, span.end.offset).highlight(),
            throwsRangeError,
          );
        } else {
          expect(e.toString(), isNotEmpty);
        }
      } on ScannerCompileException catch (e) {
        expect(e.toString(), isNotEmpty);
      }
    }

    test('explicit adversarial catalog & extreme depth-1200 nesting never '
        'crash or overflow the stack', () {
      for (final p in adversarialPatterns) {
        for (final u in const <bool>[true, false]) {
          runCrashCheck(p, unicode: u);
        }
      }

      // Extreme nesting (> _maxNestingDepth = 1024) must throw
      // SourceSpanFormatException, never StackOverflowError.
      final deepCap = '${'(' * 1200}a${')' * 1200}';
      final deepNonCap = '${'(?:' * 1200}a${')' * 1200}';
      for (final deep in <String>[deepCap, deepNonCap]) {
        for (final u in const <bool>[true, false]) {
          expect(
            () => compileScanner(
              <RuleSpec>[RuleSpec('deep', RulePattern.regexp(deep))],
              unicode: u,
              allowEmptyMatch: true,
              checkShadowing: false,
            ),
            throwsA(isA<SourceSpanFormatException>()),
          );
        }
      }
    });

    test('600 seeded random mutations produce only valid compilations or '
        'SourceSpanFormatException / ScannerCompileException', () {
      final rng = Random(0xF022_0003);
      const baseSeeds = <String>[
        r'^(#{1,6})[ \t]+(.+?)$',
        r'(?<k>[a-z]+)(?:=(?<v>\d+))?',
        r'\p{ASCII}+(?=\b\w+)',
        r'"(?:[^"\\\x00-\x1F]|\\u[0-9A-Fa-f]{4})*"',
        r'(?:a*|b?){1,3}',
        r'[\uD800-\uDFFF]+',
        r'0[xX][0-9A-Fa-f]+',
        r'a(?=(b+))|c(?=d)',
      ];
      const injectTokens = <String>[
        '(',
        ')',
        '[',
        ']',
        '{',
        '}',
        '*',
        '+',
        '?',
        '|',
        r'\',
        '^',
        r'$',
        '(?=',
        '(?!',
        '(?<=',
        '(?<a',
        r'\1',
        r'\p{',
        r'\u{',
        '{999}',
        '\r',
        '\n',
        '\x00',
        '\uD800',
        '\uDC00',
        '--',
        '&&',
      ];

      for (var i = 0; i < 600; i++) {
        final unicode = i.isEven;
        var p = baseSeeds[rng.nextInt(baseSeeds.length)];
        final opCount = 1 + rng.nextInt(3);
        for (var op = 0; op < opCount; op++) {
          switch (rng.nextInt(5)) {
            case 0:
              // Random char deletion.
              if (p.isNotEmpty) {
                final idx = rng.nextInt(p.length);
                p = p.substring(0, idx) + p.substring(idx + 1);
              }
            case 1:
              // Random metachar / surrogate / CR / null insertion.
              final idx = rng.nextInt(p.length + 1);
              final tok = injectTokens[rng.nextInt(injectTokens.length)];
              p = '${p.substring(0, idx)}$tok${p.substring(idx)}';
            case 2:
              // Splice with another base pattern.
              final other = baseSeeds[rng.nextInt(baseSeeds.length)];
              final cut1 = rng.nextInt(p.length + 1);
              final cut2 = rng.nextInt(other.length + 1);
              p = p.substring(0, cut1) + other.substring(cut2);
            case 3:
              // Bracket / paren / brace corruption.
              final idx = rng.nextInt(p.length + 1);
              const brackets = <String>['[', ']', '(', ')', '{', '}'];
              p =
                  '${p.substring(0, idx)}'
                  '${brackets[rng.nextInt(brackets.length)]}'
                  '${p.substring(idx)}';
            default:
              // Repeat / quantifier injection.
              final idx = rng.nextInt(p.length + 1);
              const quants = <String>['*', '+', '?', '{2,1}', '{0,500}', '*?'];
              p =
                  '${p.substring(0, idx)}'
                  '${quants[rng.nextInt(quants.length)]}'
                  '${p.substring(idx)}';
          }
        }
        runCrashCheck(p, unicode: unicode);
      }
    });
  });

  group('Group 4 — Explicit maxRepeat, maxTnfaStates, maxTdfaStates bounds', () {
    test(
      'invalid parameter bounds fail up front with ScannerCompileException',
      () {
        expect(
          () => compileScanner(const <RuleSpec>[]),
          throwsA(isA<ScannerCompileException>()),
        );
        const r = <RuleSpec>[RuleSpec('a', RulePattern.regexp('a'))];
        expect(
          () => compileScanner(r, maxRepeat: -1),
          throwsA(isA<ScannerCompileException>()),
        );
        expect(
          () => compileScanner(r, maxTnfaStates: 0),
          throwsA(isA<ScannerCompileException>()),
        );
        expect(
          () => compileScanner(r, maxTnfaStates: -10),
          throwsA(isA<ScannerCompileException>()),
        );
        expect(
          () => compileScanner(r, maxTdfaStates: 0),
          throwsA(isA<ScannerCompileException>()),
        );
        expect(
          () => compileScanner(r, maxTdfaStates: -5),
          throwsA(isA<ScannerCompileException>()),
        );

        // maxRepeat: 0 accepts non-repeating & {0}, rejects {1}.
        expect(
          compileScanner(
            const <RuleSpec>[RuleSpec('lit', RulePattern.regexp('abc'))],
            maxRepeat: 0,
          ).toIr().states,
          isNotEmpty,
        );
        expect(
          compileScanner(
            const <RuleSpec>[RuleSpec('z', RulePattern.regexp('a{0}'))],
            maxRepeat: 0,
            allowEmptyMatch: true,
          ).toIr().states,
          isNotEmpty,
        );
        expect(
          () => compileScanner(
            const <RuleSpec>[RuleSpec('one', RulePattern.regexp('a{1}'))],
            maxRepeat: 0,
          ),
          throwsA(isA<SourceSpanFormatException>()),
        );
      },
    );

    test('maxRepeat enforces default & custom caps with rapid termination', () {
      // Default maxRepeat: 1000 accepts a{1000}, rejects >1000 rapidly.
      final atLimit = compileScanner(const <RuleSpec>[
        RuleSpec('exact1000', RulePattern.regexp('a{1000}')),
      ]);
      expect(
        interpretScannerIr(atLimit.toIr(), 'a' * 1000, 0)?.end,
        1000,
      );

      for (final over in const <String>['a{1001}', 'a{999999}', 'a{0,1001}']) {
        final sw = Stopwatch()..start();
        expect(
          () => compileScanner(
            <RuleSpec>[RuleSpec('over', RulePattern.regexp(over))],
            allowEmptyMatch: true,
          ),
          throwsA(isA<SourceSpanFormatException>()),
        );
        sw.stop();
        expect(sw.elapsedMilliseconds, lessThan(1000));
      }

      // Custom maxRepeat: 5.
      final five = compileScanner(
        const <RuleSpec>[RuleSpec('five', RulePattern.regexp('a{5}'))],
        maxRepeat: 5,
      );
      expect(interpretScannerIr(five.toIr(), 'aaaaa', 0)?.end, 5);

      for (final over in const <String>['a{6}', 'a{2,6}']) {
        final sw = Stopwatch()..start();
        expect(
          () => compileScanner(
            <RuleSpec>[RuleSpec('over5', RulePattern.regexp(over))],
            maxRepeat: 5,
          ),
          throwsA(isA<SourceSpanFormatException>()),
        );
        sw.stop();
        expect(sw.elapsedMilliseconds, lessThan(500));
      }
    });

    test(
      'maxTnfaStates enforces default & custom caps with rapid termination',
      () {
        // Default maxTnfaStates: 100000.
        final swDefault = Stopwatch()..start();
        expect(
          () => compileScanner(const <RuleSpec>[
            RuleSpec(
              'tnfaDefault',
              RulePattern.regexp(r'(?:(?:(?:a|b){50}){50}){50}'),
            ),
          ]),
          throwsA(isA<ScannerCompileException>()),
        );
        swDefault.stop();
        expect(swDefault.elapsedMilliseconds, lessThan(5000));

        // Custom maxTnfaStates: 50.
        final sw50 = Stopwatch()..start();
        expect(
          () => compileScanner(
            const <RuleSpec>[RuleSpec('tnfa50', RulePattern.regexp('a{100}'))],
            maxTnfaStates: 50,
          ),
          throwsA(isA<ScannerCompileException>()),
        );
        sw50.stop();
        expect(sw50.elapsedMilliseconds, lessThan(1000));

        // Custom maxTnfaStates: 1000.
        final sw1000 = Stopwatch()..start();
        expect(
          () => compileScanner(
            const <RuleSpec>[
              RuleSpec('tnfa1000', RulePattern.regexp(r'(?:(?:a|b){20}){20}')),
            ],
            maxTnfaStates: 1000,
          ),
          throwsA(isA<ScannerCompileException>()),
        );
        sw1000.stop();
        expect(sw1000.elapsedMilliseconds, lessThan(1000));
      },
    );

    test('maxTdfaStates aborts exponential NFA->DFA blowup rapidly (tight, '
        'default 50000, multi-rule, and exact boundary)', () {
      // Tight cap 5000 on classic 2^26 blowup [ab]*a[ab]{25}.
      final swTight = Stopwatch()..start();
      expect(
        () => compileScanner(
          const <RuleSpec>[
            RuleSpec('blowup', RulePattern.regexp(r'[ab]*a[ab]{25}')),
          ],
          maxTdfaStates: 5000,
        ),
        throwsA(isA<ScannerCompileException>()),
      );
      swTight.stop();
      expect(swTight.elapsedMilliseconds, lessThan(5000));

      // Default cap 50000 on [ab]*a[ab]{25} must terminate rapidly without hang.
      final swDefault = Stopwatch()..start();
      expect(
        () => compileScanner(const <RuleSpec>[
          RuleSpec('blowupDefault', RulePattern.regexp(r'[ab]*a[ab]{25}')),
        ]),
        throwsA(isA<ScannerCompileException>()),
      );
      swDefault.stop();
      expect(swDefault.elapsedMilliseconds, lessThan(10000));

      // Multi-rule exponential blowup with maxTdfaStates: 2000.
      final swMulti = Stopwatch()..start();
      expect(
        () => compileScanner(
          const <RuleSpec>[
            RuleSpec('r0', RulePattern.regexp(r'[ab]*a[ab]{10}')),
            RuleSpec('r1', RulePattern.regexp(r'[ab]*b[ab]{10}')),
            RuleSpec('r2', RulePattern.regexp(r'[bc]*c[bc]{10}')),
          ],
          maxTdfaStates: 2000,
        ),
        throwsA(isA<ScannerCompileException>()),
      );
      swMulti.stop();
      expect(swMulti.elapsedMilliseconds, lessThan(5000));

      // Exact tight boundary check: raw TDFA state count N succeeds at N, fails at N - 1.
      final raw = compileScanner(
        const <RuleSpec>[RuleSpec('abcd', RulePattern.regexp('abcd'))],
        minimize: false,
        allocateRegisters: false,
      );
      final exactStates = raw.toIr().states.length;
      expect(
        compileScanner(
          const <RuleSpec>[RuleSpec('abcd', RulePattern.regexp('abcd'))],
          maxTdfaStates: exactStates,
        ).toIr().states,
        isNotEmpty,
      );
      expect(
        () => compileScanner(
          const <RuleSpec>[RuleSpec('abcd', RulePattern.regexp('abcd'))],
          maxTdfaStates: exactStates - 1,
        ),
        throwsA(isA<ScannerCompileException>()),
      );

      // Linear-time ReDoS immunity: classic catastrophic backtracking patterns
      // execute in linear time on a 200-char failing string.
      for (final redos in const <String>[r'(a+)+b', r'(?<g>\B\S|\S{0,3})+s']) {
        final compiled = compileScanner(
          <RuleSpec>[RuleSpec('redos', RulePattern.regexp(redos))],
          matchPolicy: MatchPolicy.leftmostFirst,
        );
        final sw = Stopwatch()..start();
        final m = interpretScannerIr(compiled.toIr(), 'a' * 200, 0);
        sw.stop();
        expect(m, isNull);
        expect(sw.elapsedMilliseconds, lessThan(500));
      }
    });
  });
}
