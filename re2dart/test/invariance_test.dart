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

import 'package:re2dart/src/annotations.dart';
import 'package:re2dart/src/dfa/charset.dart';
import 'package:re2dart/src/dfa/determinize.dart';
import 'package:re2dart/src/dfa/fallback.dart';
import 'package:re2dart/src/dfa/ir.dart';
import 'package:re2dart/src/dfa/minimize.dart';
import 'package:re2dart/src/dfa/regalloc.dart';
import 'package:re2dart/src/dfa/tnfa.dart';
import 'package:re2dart/src/syntax/parser.dart';
import 'package:test/test.dart';

final class _RuleDef {
  const _RuleDef(
    this.name,
    this.pattern, {
    this.caseSensitive = true,
    this.multiLine = false,
    this.dotAll = false,
    this.isLiteral = false,
  });

  final String name;
  final String pattern;
  final bool caseSensitive;
  final bool multiLine;
  final bool dotAll;
  final bool isLiteral;
}

Tdfa _buildRawTdfa(
  List<_RuleDef> rules, {
  bool unicode = true,
  MatchPolicy matchPolicy = MatchPolicy.longestMatch,
}) {
  final lowered = <LoweredRule>[];
  for (var i = 0; i < rules.length; i++) {
    final r = rules[i];
    final ast = r.isLiteral
        ? parseStringLiteral(r.pattern, unicode: unicode)
        : parseRegex(
            r.pattern,
            unicode: unicode,
            caseSensitive: r.caseSensitive,
            multiLine: r.multiLine,
            dotAll: r.dotAll,
          );
    lowered.add(
      LoweredRule(
        id: i,
        name: r.name,
        root: lowerRegexToUtf16(
          ast,
          unicode: unicode,
          caseSensitive: r.caseSensitive,
          dotAll: r.dotAll,
        ),
      ),
    );
  }
  final alphabet = partitionAlphabet(
    <LoweredNode>[for (final r in lowered) r.root],
    unicode: unicode,
  );
  final tnfa = buildScannerTnfa(lowered, alphabet);
  return determinizeTnfa(tnfa, unicode: unicode, matchPolicy: matchPolicy);
}

void _verifyFourWayInvariance(
  List<_RuleDef> rules,
  List<String> inputs, {
  bool unicode = true,
  MatchPolicy matchPolicy = MatchPolicy.longestMatch,
  bool allowEmptyMatch = true,
  bool checkShadowing = false,
  bool alsoCheckPreFallback = true,
  bool checkJsonRoundTrip = true,
  bool alsoCheckNonStickySurrogate = false,
}) {
  final rawTdfa = _buildRawTdfa(
    rules,
    unicode: unicode,
    matchPolicy: matchPolicy,
  );

  // Optionally verify all 4 combinations BEFORE Pass 6 (fallbackAnalyzed == false).
  if (alsoCheckPreFallback) {
    _assertFourWayOnTdfa(
      rawTdfa,
      inputs,
      label: 'pre-fallback ${rules.map((r) => r.pattern).join(' | ')}',
      checkJsonRoundTrip: false,
      alsoCheckNonStickySurrogate: alsoCheckNonStickySurrogate,
    );
  }

  // Now run Pass 6 (fallback analysis) and verify all 4 combinations post-Pass 6.
  analyzeFallbacksAndDiagnostics(
    rawTdfa,
    allowEmptyMatch: allowEmptyMatch,
    checkShadowing: checkShadowing,
  );
  _assertFourWayOnTdfa(
    rawTdfa,
    inputs,
    label: 'post-fallback ${rules.map((r) => r.pattern).join(' | ')}',
    checkJsonRoundTrip: checkJsonRoundTrip,
    alsoCheckNonStickySurrogate: alsoCheckNonStickySurrogate,
  );
}

void _assertFourWayOnTdfa(
  Tdfa baseTdfa,
  List<String> inputs, {
  required String label,
  required bool checkJsonRoundTrip,
  required bool alsoCheckNonStickySurrogate,
}) {
  // Snapshot base TDFA IR before running passes to assert zero input mutation.
  final irFF = baseTdfa.toScannerIr()..validate();
  final snapBefore = jsonEncode(irFF.toJson());

  final minOnly = minimizeTdfa(baseTdfa);
  final irTF = minOnly.toScannerIr()..validate();

  final regOnly = allocateRegisters(baseTdfa, minimizeAfter: false);
  final irFT = regOnly.toScannerIr()..validate();

  final minThenReg = allocateRegisters(minOnly, minimizeAfter: true);
  final irTT = minThenReg.toScannerIr()..validate();

  // Verify baseTdfa was completely unmutated by minimizeTdfa & allocateRegisters.
  final snapAfter = jsonEncode(baseTdfa.toScannerIr().toJson());
  expect(snapAfter, equals(snapBefore), reason: 'Input Tdfa mutated: $label');

  // Verify minOnly was also unmutated by allocateRegisters(minOnly, ...).
  final irTFAfter = minOnly.toScannerIr()..validate();
  expect(
    jsonEncode(irTFAfter.toJson()),
    equals(jsonEncode(irTF.toJson())),
    reason: 'Minimized Tdfa mutated by allocateRegisters: $label',
  );

  final configs = <(String, ScannerIr)>[
    ('(min=false, reg=false)', irFF),
    ('(min=true, reg=false)', irTF),
    ('(min=false, reg=true)', irFT),
    ('(min=true, reg=true)', irTT),
  ];

  if (checkJsonRoundTrip) {
    for (final (cfgName, ir) in configs) {
      final decoded = ScannerIr.fromJson(
        jsonDecode(jsonEncode(ir.toJson())) as Map<String, Object?>,
      );
      decoded.validate();
      expect(decoded, equals(ir), reason: 'JSON round-trip $cfgName: $label');
    }
  }

  for (final input in inputs) {
    for (var offset = 0; offset <= input.length; offset++) {
      final baseline = interpretScannerIr(irFF, input, offset);
      for (var ci = 1; ci < configs.length; ci++) {
        final (cfgName, ir) = configs[ci];
        final actual = interpretScannerIr(ir, input, offset);
        expect(
          actual,
          equals(baseline),
          reason: '$label $cfgName diverged on "$input"@$offset',
        );
      }

      if (alsoCheckNonStickySurrogate) {
        final baseNoStep = interpretScannerIr(
          irFF,
          input,
          offset,
          stickySurrogateStepBack: false,
        );
        for (var ci = 1; ci < configs.length; ci++) {
          final (cfgName, ir) = configs[ci];
          final actual = interpretScannerIr(
            ir,
            input,
            offset,
            stickySurrogateStepBack: false,
          );
          expect(
            actual,
            equals(baseNoStep),
            reason: '$label $cfgName (non-sticky) diverged on "$input"@$offset',
          );
        }
      }
    }
  }
}

void main() {
  group('4-way (minimize x allocateRegisters) invariance — classic & 3-site', () {
    test(
      'classic DFA redundancy, tag-distinguished tails, and keyword tries',
      () {
        _verifyFourWayInvariance(
          const [_RuleDef('r0', r'a(c)|bc')],
          const ['', 'a', 'ac', 'bc', 'abc', 'cac', 'cbc'],
        );
        _verifyFourWayInvariance(
          const [_RuleDef('r0', r'(a|b)*abb')],
          const ['', 'abb', 'aabb', 'babb', 'abababb', 'aba', 'bbb'],
        );
        _verifyFourWayInvariance(
          const [
            _RuleDef('if', 'if', isLiteral: true),
            _RuleDef('in', 'in', isLiteral: true),
            _RuleDef('int', 'int', isLiteral: true),
            _RuleDef('else', 'else', isLiteral: true),
            _RuleDef('return', 'return', isLiteral: true),
            _RuleDef('ident', r'[a-zA-Z_][a-zA-Z0-9_]*'),
          ],
          const [
            'if',
            'in',
            'int',
            'into',
            'else',
            'elseif',
            'return',
            'ret',
            'x1',
          ],
          allowEmptyMatch: false,
          checkShadowing: true,
        );
      },
    );

    test(
      'all 3 acceptance sites: state accept, EOF accept, live & dead lookahead',
      () {
        _verifyFourWayInvariance(
          const [_RuleDef('r0', r'(\w+)\b')],
          const ['', 'a', 'abc', 'abc def', '  foo!bar', '123_'],
          allowEmptyMatch: false,
          checkShadowing: true,
        );
        _verifyFourWayInvariance(
          const [_RuleDef('r0', r'^(\w+)$', multiLine: true)],
          const ['', 'abc', 'abc\ndef', 'abc\r\ndef', ' a\nb '],
          allowEmptyMatch: false,
          checkShadowing: true,
        );
        _verifyFourWayInvariance(
          const [_RuleDef('r0', r'foo\b(?:\s+\d+)?')],
          const ['foo', 'foo 123', 'foo   bar', 'foobar', 'foo   42x'],
          allowEmptyMatch: false,
          checkShadowing: true,
        );
        _verifyFourWayInvariance(
          const [_RuleDef('r0', r'a$(?:\nb)?', multiLine: true)],
          const ['a', 'a\n', 'a\nb', 'a\nx', 'ax'],
          allowEmptyMatch: false,
          checkShadowing: true,
        );
        _verifyFourWayInvariance(
          const [_RuleDef('r0', r'foo\b')],
          const ['foo', 'foo ', 'foobar', 'xfoo'],
          allowEmptyMatch: false,
          checkShadowing: true,
        );
        _verifyFourWayInvariance(
          const [_RuleDef('r0', r'(foo)\b'), _RuleDef('r1', r'(foo)bar')],
          const ['foo', 'foo ', 'foobar', 'foobaz'],
          allowEmptyMatch: false,
          checkShadowing: true,
        );
      },
    );

    test('fallback protection and start-state saveMarker', () {
      _verifyFourWayInvariance(
        const [_RuleDef('r0', r'(a|\s\s)+\b')],
        const ['a', 'a  ', 'a  a', 'a   ', 'a  a ', '  a  x'],
        allowEmptyMatch: false,
        checkShadowing: true,
      );
      _verifyFourWayInvariance(
        const [_RuleDef('num', r'(\d+)(\.\d+)?([eE][+-]?\d+)?')],
        const [
          '1',
          '123',
          '123.',
          '123.45',
          '123e',
          '123e+',
          '123e+45',
          '1.2e-',
        ],
        allowEmptyMatch: false,
        checkShadowing: true,
      );
      _verifyFourWayInvariance(
        const [_RuleDef('opt', r'(?:(a)b)?')],
        const ['', 'a', 'ab', 'abc', 'b'],
        allowEmptyMatch: true,
        checkShadowing: true,
      );
    });
  });

  group(
    '4-way invariance — Decision #4, Decision #5, swaps & nullable quantifiers',
    () {
      test(
        'Decision #4 EOF non-idempotence on saveMarker states with copy chains',
        () {
          _verifyFourWayInvariance(
            const [_RuleDef('r0', r'(?:(a)(b))+')],
            const ['', 'a', 'ab', 'aba', 'abab', 'ababa', 'ababab'],
            allowEmptyMatch: false,
            checkShadowing: true,
          );
          _verifyFourWayInvariance(
            const [_RuleDef('r0', r'(?:(a)b|(c)d)*')],
            const ['', 'a', 'ab', 'abc', 'abcd', 'abcda', 'abcdab', 'cdab'],
            allowEmptyMatch: true,
            checkShadowing: true,
          );
        },
      );

      test(
        'Decision #5 single-rule & multi-rule longestMatch and leftmostFirst trailing lookahead',
        () {
          for (final policy in const [
            MatchPolicy.longestMatch,
            MatchPolicy.leftmostFirst,
          ]) {
            _verifyFourWayInvariance(
              const [_RuleDef('r0', r'(a)(?=bcd)|(ab)(?=c)')],
              const ['', 'a', 'ab', 'abc', 'abcd', 'abcde', 'abx'],
              matchPolicy: policy,
              allowEmptyMatch: false,
              checkShadowing: true,
            );
            _verifyFourWayInvariance(
              const [_RuleDef('r0', r'a(?=bcd)|ab(?=c)')],
              const ['', 'a', 'ab', 'abc', 'abcd', 'abx'],
              matchPolicy: policy,
              allowEmptyMatch: false,
              checkShadowing: true,
            );
            _verifyFourWayInvariance(
              const [_RuleDef('r0', r'a+?(?=a+b)')],
              const ['', 'a', 'ab', 'aab', 'aaab', 'aaaab', 'aaaa'],
              matchPolicy: policy,
              allowEmptyMatch: false,
              checkShadowing: true,
            );
            _verifyFourWayInvariance(
              const [_RuleDef('r0', r'(?:ab|a)(?=|bc)')],
              const ['', 'a', 'ab', 'abc', 'abbc', 'ax'],
              matchPolicy: policy,
              allowEmptyMatch: false,
              checkShadowing: true,
            );
            _verifyFourWayInvariance(
              const [_RuleDef('r0', r'a(?=(b+))')],
              const ['', 'a', 'ab', 'abb', 'abbb', 'abbbc'],
              matchPolicy: policy,
              allowEmptyMatch: false,
              checkShadowing: true,
            );
            _verifyFourWayInvariance(
              const [_RuleDef('r0', r'a(?=(b*))')],
              const ['', 'a', 'ab', 'abb', 'abbb', 'ax'],
              matchPolicy: policy,
              allowEmptyMatch: false,
              checkShadowing: true,
            );
            // Under both policies, r0='ab' (end=2) unconditionally beats
            // r1='a(?=bcd)' (effective end=1 < 2), so r1 is genuinely shadowed.
            _verifyFourWayInvariance(
              const [_RuleDef('r0', r'ab'), _RuleDef('r1', r'a(?=bcd)')],
              const ['', 'a', 'ab', 'abc', 'abcd', 'abcde'],
              matchPolicy: policy,
              allowEmptyMatch: false,
              checkShadowing: false,
            );
            // Note: r0=(a)(?=(b+)) and r1=(ab)(?=(b*)) match the exact same full
            // strings ab+ (r1 wins every string under longestMatch; r0 wins every
            // string under leftmostFirst), so one rule shadows the other.
            _verifyFourWayInvariance(
              const [
                _RuleDef('r0', r'(a)(?=(b+))'),
                _RuleDef('r1', r'(ab)(?=(b*))'),
              ],
              const ['', 'a', 'ab', 'abb', 'abbb', 'abbbc'],
              matchPolicy: policy,
              allowEmptyMatch: false,
              checkShadowing: false,
            );
            // Non-shadowed competing multi-rule lookahead with captures.
            _verifyFourWayInvariance(
              const [
                _RuleDef('r0', r'(a)(?=(b+c))'),
                _RuleDef('r1', r'(ab)(?=(b+))'),
              ],
              const ['', 'a', 'ab', 'abc', 'abb', 'abbc', 'abbbc'],
              matchPolicy: policy,
              allowEmptyMatch: false,
              checkShadowing: true,
            );
            _verifyFourWayInvariance(
              const [
                _RuleDef('r0', r'[ab]*a(?=[abx]+)'),
                _RuleDef('r1', r'[ab]*b(?=[abx]+)'),
              ],
              const ['', 'a', 'b', 'ab', 'aba', 'ababx', 'bbax', 'aabx'],
              matchPolicy: policy,
              allowEmptyMatch: false,
              checkShadowing: true,
            );
          }
        },
      );

      test(
        'parallel copy chains, swap cycles, and ECMA-262 nullable quantifiers',
        () {
          for (final policy in const [
            MatchPolicy.longestMatch,
            MatchPolicy.leftmostFirst,
          ]) {
            _verifyFourWayInvariance(
              const [_RuleDef('swap', r'(?:(a)(b)|(b)(a))+')],
              const ['', 'ab', 'ba', 'abba', 'baab', 'ababba', 'aba'],
              matchPolicy: policy,
              allowEmptyMatch: false,
              checkShadowing: true,
            );
            _verifyFourWayInvariance(
              const [_RuleDef('alt4', r'(?:(a)|(b)){1,4}')],
              const ['', 'a', 'b', 'ab', 'ba', 'aabb', 'baba', 'ababa'],
              matchPolicy: policy,
              allowEmptyMatch: false,
              checkShadowing: true,
            );
            for (final pat in const [
              r'(a?){1,2}',
              r'(a?){2,2}',
              r'((a)??(a)?)?',
              r'(?:(a)|b?){1,2}',
              r'(a*)*',
            ]) {
              _verifyFourWayInvariance(
                [_RuleDef('q', pat)],
                const ['', 'a', 'aa', 'aaa', 'b', 'ab', 'ba', 'bb'],
                matchPolicy: policy,
                allowEmptyMatch: true,
                checkShadowing: true,
              );
            }
          }
        },
      );
    },
  );

  group('4-way invariance — Unicode, zero-register, shadowed & real tokenizers', () {
    test(
      'astral emoji, lone surrogates, /iu word boundaries, and mid-surrogate offsets',
      () {
        final lead = String.fromCharCode(0xD83D);
        final trail = String.fromCharCode(0xDE00);
        final emoji = '$lead$trail'; // 😀
        final inputs = <String>[
          '',
          'a',
          emoji,
          '$emoji$emoji',
          'a${emoji}b',
          lead,
          trail,
          '$lead$lead',
          '$trail$lead',
          'ſa',
          'Kb',
          'ſ K',
        ];

        _verifyFourWayInvariance(
          const [_RuleDef('emoji', r'😀+')],
          inputs,
          alsoCheckNonStickySurrogate: true,
        );
        _verifyFourWayInvariance(
          const [_RuleDef('two', r'..')],
          inputs,
          alsoCheckNonStickySurrogate: true,
        );
        _verifyFourWayInvariance(
          const [_RuleDef('lazy', r'.+?')],
          inputs,
          matchPolicy: MatchPolicy.leftmostFirst,
          alsoCheckNonStickySurrogate: true,
        );
        _verifyFourWayInvariance(
          const [_RuleDef('lone', r'[\uD800-\uDFFF]')],
          inputs,
          alsoCheckNonStickySurrogate: true,
        );
        _verifyFourWayInvariance(
          const [_RuleDef('word', r'(\p{L}+)\b', caseSensitive: false)],
          const ['abc', 'ſabc', 'Kxyz', 'aſ Kb', '123ſ!', 'αβγ def'],
          alsoCheckNonStickySurrogate: true,
        );
      },
    );

    test(
      'zero-register scanners and shadowed-rule scanners (checkShadowing: false)',
      () {
        _verifyFourWayInvariance(
          const [
            _RuleDef('ws', r'[ \t\r\n]+'),
            _RuleDef('id', r'[a-z]+'),
            _RuleDef('num', r'[0-9]+'),
          ],
          const ['foo 123\nbar\t456'],
          allowEmptyMatch: false,
          checkShadowing: true,
        );

        // Shadowed rule carries captures whose registers must stay valid in bounds!
        _verifyFourWayInvariance(
          const [
            _RuleDef('broad', r'[a-z]+'),
            _RuleDef('shadowed', r'(if)(a)?'),
            _RuleDef('num', r'([0-9]+)'),
          ],
          const ['if', 'ifa', 'hello', '42'],
          allowEmptyMatch: false,
          checkShadowing: false,
        );
      },
    );

    test('real-world tokenizers: Calc/Dart, JSON, SemVer, Markdown inline, URI', () {
      // 1. Calc / Dart-like tokenizer.
      _verifyFourWayInvariance(
        const [
          _RuleDef('ws', r'[ \t\r\n]+'),
          _RuleDef('hex', r'0[xX]([0-9a-fA-F]+)'),
          _RuleDef('float', r'(\d+\.\d+|\.\d+)([eE][+-]?\d+)?'),
          _RuleDef('int', r'(\d+)'),
          _RuleDef('kw', r'(?:if|else|while|return)\b'),
          _RuleDef('ident', r'([a-zA-Z_]\w*)'),
          _RuleDef('op2', r'==|!=|<=|>=|\+\+|--|&&|\|\|'),
          _RuleDef('op1', r'[+\-*/=<>!&|();,{}]'),
        ],
        const [
          'if (x == 0xFF) return 3.14e-2 + y++;',
          'while (a <= 42) { foo_1 != .5; }',
          'ifelse 0x 123.e+',
        ],
        allowEmptyMatch: false,
        checkShadowing: true,
      );

      // 2. JSON tokenizer.
      _verifyFourWayInvariance(
        const [
          _RuleDef('ws', r'[ \t\r\n]+'),
          _RuleDef(
            'str',
            r'"((?:[^"\\\x00-\x1F]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*)"',
          ),
          _RuleDef('num', r'-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?'),
          _RuleDef('lit', r'true|false|null'),
          _RuleDef('punct', r'[\{\}\[\]:,]'),
        ],
        const [
          '{"key": [1, -2.5e+3, true, false, null, "hi\\n\\u0041"]}',
          '"unterminated',
          '-01.2e+',
        ],
        allowEmptyMatch: false,
        checkShadowing: true,
      );

      // 3. SemVer matcher.
      _verifyFourWayInvariance(
        const [
          _RuleDef(
            'semver',
            r'(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?',
          ),
        ],
        const [
          '1.2.3',
          '0.1.0-alpha.1+build.123',
          '10.20.30-rc-1',
          '1.2.3-',
          '1.2.3+',
          '01.2.3',
        ],
        allowEmptyMatch: false,
        checkShadowing: true,
      );

      // 4. Markdown inline scanner.
      _verifyFourWayInvariance(
        const [
          _RuleDef('code', r'`([^`]+)`'),
          _RuleDef('strong', r'\*\*([^*]+)\*\*'),
          _RuleDef('em', r'\*([^*]+)\*'),
          _RuleDef('link', r'\[([^\]]+)\]\(([^)]+)\)'),
          _RuleDef('text', r'[^`*\[\]]+'),
        ],
        const [
          'Hello **bold** and *em* and `code` and [link](https://example.com)!',
          '**unclosed *em* text',
        ],
        allowEmptyMatch: false,
        checkShadowing: true,
      );

      // 5. URI matcher.
      _verifyFourWayInvariance(
        const [
          _RuleDef(
            'uri',
            r'([a-zA-Z][a-zA-Z0-9+.-]*):(?://([^/?#]*))?([^?#]*)(?:\?([^#]*))?(?:#(.*))?',
          ),
        ],
        const [
          'https://user@example.com:8080/a/b?k=v#frag',
          'mailto:test@example.org',
          'foo:/bar?q',
          '123:invalid',
        ],
        allowEmptyMatch: false,
        checkShadowing: true,
      );
    });
  });

  group('4-way invariance — seeded randomized >=50-pattern stress matrix', () {
    test(
      '60 seeded randomized single- & multi-rule patterns match across all 4 configs',
      () {
        final rng = Random(0x5EED3B);
        const atoms = <String>[
          'a',
          'b',
          'c',
          '[ab]',
          '[bc]',
          r'\w',
          r'\d',
          '.',
        ];
        const quants = <String>[
          '',
          '',
          '?',
          '*',
          '+',
          '*?',
          '+?',
          '{1,2}',
          '{0,2}',
        ];

        String genTerm(int depth) {
          if (depth <= 0 || rng.nextInt(3) == 0) {
            final atom = atoms[rng.nextInt(atoms.length)];
            final q = quants[rng.nextInt(quants.length)];
            return rng.nextBool() ? '($atom)$q' : '$atom$q';
          }
          final kind = rng.nextInt(4);
          if (kind == 0) {
            // Sequence of 2..3 terms.
            final len = 2 + rng.nextInt(2);
            return List<String>.generate(len, (_) => genTerm(depth - 1)).join();
          } else if (kind == 1) {
            // Alternation of 2 branches.
            final left = genTerm(depth - 1);
            final right = genTerm(depth - 1);
            return rng.nextBool() ? '(?:$left|$right)' : '($left|$right)';
          } else if (kind == 2) {
            // Quantified group.
            final body = genTerm(depth - 1);
            final q = quants[2 + rng.nextInt(quants.length - 2)];
            return rng.nextBool() ? '(?:$body)$q' : '($body)$q';
          } else {
            // Optional assertion + term.
            const asserts = <String>[r'\b', r'\B', '^', r'$'];
            final a = asserts[rng.nextInt(asserts.length)];
            return rng.nextBool()
                ? '$a${genTerm(depth - 1)}'
                : '${genTerm(depth - 1)}$a';
          }
        }

        String genRulePattern() {
          var pat = genTerm(2);
          // 30% chance of trailing positive lookahead.
          if (rng.nextInt(10) < 3) {
            final laBody = genTerm(1);
            pat = '$pat(?=$laBody)';
          }
          return pat;
        }

        const sampleAlphabet = <String>['a', 'b', 'c', '1', ' ', '\n'];
        String genInput() {
          final len = rng.nextInt(8);
          final buf = StringBuffer();
          for (var i = 0; i < len; i++) {
            buf.write(sampleAlphabet[rng.nextInt(sampleAlphabet.length)]);
          }
          return buf.toString();
        }

        var tested = 0;
        for (var i = 0; i < 60; i++) {
          final ruleCount = 1 + rng.nextInt(3);
          final rules = <_RuleDef>[];
          for (var r = 0; r < ruleCount; r++) {
            rules.add(
              _RuleDef(
                'r$r',
                genRulePattern(),
                caseSensitive: rng.nextBool(),
                multiLine: rng.nextBool(),
                dotAll: rng.nextBool(),
              ),
            );
          }
          final policy = i.isEven
              ? MatchPolicy.longestMatch
              : MatchPolicy.leftmostFirst;
          final inputs = <String>[
            '',
            'a',
            'ab',
            'abc',
            'aba1 ',
            for (var k = 0; k < 5; k++) genInput(),
          ];

          _verifyFourWayInvariance(
            rules,
            inputs,
            matchPolicy: policy,
            allowEmptyMatch: true,
            checkShadowing: false,
            alsoCheckPreFallback: i < 20,
            checkJsonRoundTrip: i < 20,
          );
          tested++;
        }
        expect(tested, greaterThanOrEqualTo(60));
      },
    );
  });
}
