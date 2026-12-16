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
import 'dart:typed_data';

import 'package:re2dart/src/annotations.dart';
import 'package:re2dart/src/dfa/charset.dart';
import 'package:re2dart/src/dfa/determinize.dart';
import 'package:re2dart/src/dfa/fallback.dart';
import 'package:re2dart/src/dfa/ir.dart';
import 'package:re2dart/src/dfa/minimize.dart';
import 'package:re2dart/src/dfa/regalloc.dart';
import 'package:re2dart/src/dfa/tnfa.dart';
import 'package:re2dart/src/syntax/ast.dart';
import 'package:re2dart/src/syntax/parser.dart';
import 'package:re2dart/src/third_party/unicode/unicode_tables.g.dart';
import 'package:source_span/source_span.dart';
import 'package:test/test.dart';

// ---------------------------------------------------------------------------
// Test Helpers
// ---------------------------------------------------------------------------

final class _CompiledPipeline {
  _CompiledPipeline({
    required this.loweredRules,
    required this.alphabet,
    required this.tnfa,
    required this.tdfa,
    required this.ir,
  });

  final List<LoweredRule> loweredRules;
  final AlphabetPartition alphabet;
  final Tnfa tnfa;
  final Tdfa tdfa;
  final ScannerIr ir;
}

final class _RuleInput {
  const _RuleInput(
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

_CompiledPipeline _compileRules(
  List<_RuleInput> specs, {
  bool unicode = true,
  MatchPolicy matchPolicy = MatchPolicy.longestMatch,
  int maxRepeat = 1000,
  int maxTnfaStates = 100000,
  int maxTdfaStates = 50000,
}) {
  final lowered = <LoweredRule>[];
  for (var i = 0; i < specs.length; i++) {
    final s = specs[i];
    final ast = s.isLiteral
        ? parseStringLiteral(s.pattern, unicode: unicode)
        : parseRegex(
            s.pattern,
            unicode: unicode,
            caseSensitive: s.caseSensitive,
            multiLine: s.multiLine,
            dotAll: s.dotAll,
            maxRepeat: maxRepeat,
          );
    final node = lowerRegexToUtf16(
      ast,
      unicode: unicode,
      caseSensitive: s.caseSensitive,
      dotAll: s.dotAll,
    );
    lowered.add(LoweredRule(id: i, name: s.name, root: node));
  }
  final alphabet = partitionAlphabet(
    <LoweredNode>[for (final r in lowered) r.root],
    unicode: unicode,
  );
  final tnfa = buildScannerTnfa(
    lowered,
    alphabet,
    maxTnfaStates: maxTnfaStates,
  );
  final tdfa = determinizeTnfa(
    tnfa,
    unicode: unicode,
    matchPolicy: matchPolicy,
    maxTdfaStates: maxTdfaStates,
  );
  final ir = tdfa.toScannerIr();
  ir.validate();
  return _CompiledPipeline(
    loweredRules: lowered,
    alphabet: alphabet,
    tnfa: tnfa,
    tdfa: tdfa,
    ir: ir,
  );
}

_CompiledPipeline _compileSingle(
  String pattern, {
  bool unicode = true,
  bool caseSensitive = true,
  bool multiLine = false,
  bool dotAll = false,
  MatchPolicy matchPolicy = MatchPolicy.leftmostFirst,
  int maxRepeat = 1000,
  int maxTnfaStates = 100000,
  int maxTdfaStates = 50000,
}) => _compileRules(
  <_RuleInput>[
    _RuleInput(
      'r0',
      pattern,
      caseSensitive: caseSensitive,
      multiLine: multiLine,
      dotAll: dotAll,
    ),
  ],
  unicode: unicode,
  matchPolicy: matchPolicy,
  maxRepeat: maxRepeat,
  maxTnfaStates: maxTnfaStates,
  maxTdfaStates: maxTdfaStates,
);

/// Compares `interpretScannerIr` (under `leftmostFirst`) bit-for-bit against
/// `dart:core` `RegExp.matchAsPrefix` on `(start, end)` and every capture group.
void _expectMatchesDartRegExp(
  ScannerIr ir,
  String pattern,
  String input, {
  int start = 0,
  bool unicode = true,
  bool caseSensitive = true,
  bool multiLine = false,
  bool dotAll = false,
  bool stickySurrogateStepBack = true,
}) {
  final re = RegExp(
    pattern,
    unicode: unicode,
    caseSensitive: caseSensitive,
    multiLine: multiLine,
    dotAll: dotAll,
  );
  final expected = re.matchAsPrefix(input, start);
  final actual = interpretScannerIr(
    ir,
    input,
    start,
    stickySurrogateStepBack: stickySurrogateStepBack,
  );

  if (expected == null) {
    expect(
      actual,
      isNull,
      reason:
          'Pattern /$pattern/ (u=$unicode, cs=$caseSensitive, m=$multiLine, '
          's=$dotAll) on ${_debugStr(input)}@$start expected null, got $actual',
    );
    return;
  }

  expect(
    actual,
    isNotNull,
    reason:
        'Pattern /$pattern/ (u=$unicode, cs=$caseSensitive, m=$multiLine, '
        's=$dotAll) on ${_debugStr(input)}@$start expected '
        '[${expected.start}..${expected.end}], got null',
  );
  expect(
    actual!.start,
    expected.start,
    reason: 'start mismatch for /$pattern/ on ${_debugStr(input)}@$start',
  );
  expect(
    actual.end,
    expected.end,
    reason: 'end mismatch for /$pattern/ on ${_debugStr(input)}@$start',
  );
  expect(
    actual.captures.length,
    expected.groupCount,
    reason: 'groupCount mismatch for /$pattern/ on ${_debugStr(input)}@$start',
  );
  for (var g = 1; g <= expected.groupCount; g++) {
    final expText = expected.group(g);
    final actSpan = actual.captures[g - 1];
    final actText = actSpan == null
        ? null
        : input.substring(actSpan.$1, actSpan.$2);
    expect(
      actText,
      expText,
      reason:
          'group $g mismatch for /$pattern/ on ${_debugStr(input)}@$start '
          '(expected $expText, got $actText [$actSpan])',
    );
  }
}

String _debugStr(String s) {
  final buf = StringBuffer('"');
  for (var i = 0; i < s.length; i++) {
    final cu = s.codeUnitAt(i);
    if (cu >= 0x20 && cu <= 0x7E && cu != 0x22 && cu != 0x5C) {
      buf.writeCharCode(cu);
    } else {
      buf.write(r'\u');
      buf.write(cu.toRadixString(16).padLeft(4, '0'));
    }
  }
  buf.write('"');
  return buf.toString();
}

/// Checks whether a TNFA has zero epsilon-cycles via 3-color DFS over
/// `TnfaAlt`, `TnfaTag`, and `TnfaAssert` edges.
bool _hasEpsilonCycle(Tnfa tnfa) {
  final n = tnfa.states.length;
  final color = List<int>.filled(n, 0); // 0=white, 1=gray, 2=black
  final stack = <(int, bool)>[];
  for (var start = 0; start < n; start++) {
    if (color[start] != 0) continue;
    stack.add((start, false));
    while (stack.isNotEmpty) {
      final (u, exiting) = stack.removeLast();
      if (exiting) {
        color[u] = 2;
        continue;
      }
      if (color[u] == 2) continue;
      if (color[u] == 1) return true;
      color[u] = 1;
      stack.add((u, true));
      final s = tnfa.states[u];
      switch (s) {
        case TnfaAlt(:final out1, :final out2):
          if (color[out1.id] == 1 || color[out2.id] == 1) return true;
          if (color[out2.id] == 0) stack.add((out2.id, false));
          if (color[out1.id] == 0) stack.add((out1.id, false));
        case TnfaTag(:final out):
          if (color[out.id] == 1) return true;
          if (color[out.id] == 0) stack.add((out.id, false));
        case TnfaAssert(:final out):
          if (color[out.id] == 1) return true;
          if (color[out.id] == 0) stack.add((out.id, false));
        case TnfaRan() || TnfaFin():
          break;
      }
    }
  }
  return false;
}

/// Verifies all structural invariants on a [Tnfa].
void _assertTnfaInvariants(Tnfa tnfa) {
  for (var i = 0; i < tnfa.states.length; i++) {
    final s = tnfa.states[i];
    expect(s.id, i);
    if (s is TnfaAlt) {
      expect(s.out1.id, inInclusiveRange(0, tnfa.states.length - 1));
      expect(s.out2.id, inInclusiveRange(0, tnfa.states.length - 1));
    } else if (s is TnfaRan) {
      expect(s.classes, isNotEmpty);
      for (var j = 1; j < s.classes.length; j++) {
        expect(s.classes[j], greaterThan(s.classes[j - 1]));
      }
      // Verify matchesClass bitset / linear parity across all classes.
      final classSet = s.classes.toSet();
      for (var ec = 0; ec < tnfa.alphabet.classCount; ec++) {
        expect(s.matchesClass(ec), classSet.contains(ec));
      }
    }
  }
  expect(tnfa.ruleStarts.length, tnfa.rules.length);
  for (var i = 0; i < tnfa.tags.length; i++) {
    expect(tnfa.tags[i].id, i);
  }
  var expectedOffset = 0;
  for (var r = 0; r < tnfa.rules.length; r++) {
    final rule = tnfa.rules[r];
    expect(rule.id, r);
    expect(rule.tagOffset, expectedOffset);
    final expectedCount =
        rule.captures.length * 2 + (rule.matchEndTag != null ? 1 : 0);
    expect(rule.tagCount, expectedCount);
    for (var k = 0; k < rule.tagCount; k++) {
      expect(tnfa.tags[rule.tagOffset + k].ruleId, r);
    }
    expectedOffset += rule.tagCount;
  }
  expect(expectedOffset, tnfa.tagCount);
  expect(
    _hasEpsilonCycle(tnfa),
    isFalse,
    reason: 'TNFA must have 0 eps-cycles',
  );
}

/// Generates all strings of length `0..maxLen` over [alphabet].
Iterable<String> _allStrings(List<String> alphabet, int maxLen) sync* {
  yield '';
  var frontier = <String>[''];
  for (var len = 1; len <= maxLen; len++) {
    final next = <String>[];
    for (final prefix in frontier) {
      for (final ch in alphabet) {
        final s = '$prefix$ch';
        next.add(s);
        yield s;
      }
    }
    frontier = next;
  }
}

void main() {
  // =========================================================================
  // 1. charset.dart
  // =========================================================================
  group('charset.dart — ScannerCompileException', () {
    test('formats message, ruleName, counterexample, and null span', () {
      const ex = ScannerCompileException(
        'Capture is not a subset of int',
        ruleName: 'number',
        counterexample: '12a\n\t\r"\\\x00\x1f\x7f\uD800\uDC00\uD800\u{1F600}',
      );
      final text = ex.toString();
      expect(text, startsWith("ScannerCompileException: Rule 'number': "));
      expect(text, contains('Capture is not a subset of int'));
      expect(text, contains(r'12a\n\t\r\"\\\u0000\u001f\u007f'));
      // Valid surrogate pair U+D800 U+DC00 (U+10000) and U+1F600 preserved,
      // while lone lead \uD800 before U+1F600 is escaped as \ud800.
      expect(text, contains(r'\ud800'));
      expect(text, contains('\u{1F600}'));
    });

    test('formats normal SourceSpan via span.message', () {
      final file = SourceFile.fromString('foo bar baz', url: Uri.parse('a.re'));
      final ex = ScannerCompileException(
        'Bad token',
        span: file.span(4, 7),
        ruleName: 'tok',
      );
      final text = ex.toString();
      expect(text, contains('ScannerCompileException:'));
      expect(text, contains("Rule 'tok': Bad token"));
      expect(text, contains('bar'));
    });

    test('guards against package:source_span 1.10.2 bare-CR RangeError', () {
      final bareCr = SourceFile.fromString('abc\rdef', url: Uri.parse('cr.re'));
      final ex1 = ScannerCompileException(
        'Bare CR end',
        span: bareCr.span(0, 4),
      );
      expect(ex1.toString, returnsNormally);
      expect(ex1.toString(), contains('Bare CR end'));

      final crlf = SourceFile.fromString('a\r\nb', url: Uri.parse('crlf.re'));
      final ex2 = ScannerCompileException(
        'Split CRLF',
        span: crlf.span(1, 2),
      );
      expect(ex2.toString, returnsNormally);
      expect(ex2.toString(), contains('Split CRLF'));
    });
  });

  group('charset.dart — ECMA-262 case-folding algebra vs dart:core RegExp', () {
    // Representative probe code points spanning ASCII, Latin-1, fold-specials
    // (ſ U+017F, K U+212A, ß U+00DF, ẞ U+1E9E, ᾀ U+1F80, ᾈ U+1F88, ι U+1FBE,
    // ͅ U+0345, Ι U+0399, ι U+03B9), line terminators, whitespace, surrogates,
    // and astral Deseret case pairs (U+10400 <-> U+10428).
    final probeCodePoints = <int>[
      for (var cp = 0; cp <= 0xFF; cp++) cp,
      0x017F, // ſ
      0x0345, 0x0399, 0x03B9, // Greek iota / ypogegrammeni
      0x1680, 0x1E9E, // Ogham space, ẞ
      0x1F80, 0x1F88, 0x1FBE, // Greek ypogegrammeni / prosgegrammeni
      0x2000, 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x212A, // K
      0x3000, 0xD7FF, 0xD800, 0xDBFF, 0xDC00, 0xDFFF, 0xE000, 0xFEFF, 0xFFFF,
      0x10000, 0x10400, 0x10405, 0x10428, 0x1042D, 0x1F600, 0x10FFFF,
    ];

    void verifyClassParity(
      String pattern, {
      required bool unicode,
      required bool caseSensitive,
      bool dotAll = false,
    }) {
      final compiled = _compileSingle(
        pattern,
        unicode: unicode,
        caseSensitive: caseSensitive,
        dotAll: dotAll,
      );
      final re = RegExp(
        pattern,
        unicode: unicode,
        caseSensitive: caseSensitive,
        dotAll: dotAll,
      );
      for (final cp in probeCodePoints) {
        if (!unicode && cp >= 0x10000) continue;
        final input = String.fromCharCode(cp);
        final exp = re.matchAsPrefix(input);
        final act = interpretScannerIr(compiled.ir, input, 0);
        if (exp == null) {
          expect(
            act,
            isNull,
            reason:
                '/$pattern/ (u=$unicode, cs=$caseSensitive, s=$dotAll) on '
                'U+${cp.toRadixString(16)}: expected null, got $act',
          );
        } else {
          expect(
            act?.end,
            exp.end,
            reason:
                '/$pattern/ (u=$unicode, cs=$caseSensitive, s=$dotAll) on '
                'U+${cp.toRadixString(16)}: expected end=${exp.end}, got $act',
          );
        }
      }
    }

    test(
      'matches Dart RegExp on all tricky /iu, /u, /i, and legacy classes',
      () {
        final iuPatterns = <String>[
          r'\d',
          r'\D',
          r'\s',
          r'\S',
          r'\w',
          r'\W',
          r'[\W]',
          r'[^\w]',
          r'[^\W]',
          r'\p{ASCII}',
          r'[^\p{ASCII}]',
          r'\P{ASCII}',
          r'[\P{ASCII}]',
          r'[^\P{ASCII}]',
          r'\P{Lowercase}',
          r'[^\P{Lowercase}]',
          r'[^\p{Any}]',
          r'\P{Any}',
          r'[^\P{Any}]',
          r'[\W\u017f]',
          r'[^\W\P{ASCII}]',
          r'[^a]',
          r'[^k]',
          r'[]',
          r'[^]',
          r'[\u017f]',
          r'[\u1fbe]',
          r'[\u1f80]',
          r'\u1e9e',
          r'\u{10400}',
          r'[\u{10400}-\u{10405}]',
        ];
        for (final p in iuPatterns) {
          verifyClassParity(p, unicode: true, caseSensitive: false);
        }

        // Case-sensitive /u checks.
        for (final p in <String>[
          r'\w',
          r'\W',
          r'\P{ASCII}',
          r'[^\P{ASCII}]',
          r'\p{Cs}',
          r'\P{Cs}',
          r'[]',
          r'[^]',
          r'.',
        ]) {
          verifyClassParity(p, unicode: true, caseSensitive: true);
        }
        verifyClassParity(
          r'.',
          unicode: true,
          caseSensitive: true,
          dotAll: true,
        );

        // Legacy /i (unicode: false, caseSensitive: false) checks.
        for (final p in <String>[
          r'\w',
          r'\W',
          r'[^\w]',
          r'[^k]',
          r'[\u017f]',
          r'[\u1fbe]',
          r'[\u1f80]',
          r'\u1e9e',
          r'[]',
          r'[^]',
          r'.',
        ]) {
          verifyClassParity(p, unicode: false, caseSensitive: false);
        }
        verifyClassParity(
          r'.',
          unicode: false,
          caseSensitive: true,
          dotAll: true,
        );
      },
    );

    test('empty sets lower strictly to LoweredNever and preserve captures', () {
      for (final p in <String>[r'[]', r'[^\s\S]', r'\P{Any}', r'[^\p{Any}]']) {
        final ast = parseRegex(p, unicode: true, caseSensitive: false);
        final lowered = lowerRegexToUtf16(
          ast,
          unicode: true,
          caseSensitive: false,
          dotAll: false,
        );
        expect(lowered, const LoweredNever(), reason: 'Pattern $p');
      }

      // Captures wrapping LoweredNever or inside {0} MUST be preserved.
      final deadCapAst = parseRegex(r'a|[](b)');
      final deadCapLowered = lowerRegexToUtf16(
        deadCapAst,
        unicode: true,
        caseSensitive: true,
        dotAll: false,
      );
      expect(deadCapLowered, isA<LoweredAlternation>());
      final alt = deadCapLowered as LoweredAlternation;
      expect(alt.alternatives[1], isA<LoweredSequence>());
      final seq = alt.alternatives[1] as LoweredSequence;
      expect(seq.children[0], const LoweredNever());
      expect(seq.children[1], isA<LoweredCapture>());

      final zeroQuantAst = parseRegex(r'a(b){0}');
      final zeroQuantLowered = lowerRegexToUtf16(
        zeroQuantAst,
        unicode: true,
        caseSensitive: true,
        dotAll: false,
      );
      expect(zeroQuantLowered, isA<LoweredSequence>());
      final q = (zeroQuantLowered as LoweredSequence).children[1];
      expect(q, isA<LoweredQuantifier>());
      expect((q as LoweredQuantifier).body, isA<LoweredCapture>());
    });

    test(
      'rejects astral code points and Unicode properties when unicode: false',
      () {
        expect(
          () => lowerRegexToUtf16(
            const LiteralNode(0x1F600),
            unicode: false,
            caseSensitive: true,
            dotAll: false,
          ),
          throwsA(isA<ScannerCompileException>()),
        );
        expect(
          () => lowerRegexToUtf16(
            CharClassNode(
              const <CharClassItem>[CharClassLiteral(0x10000)],
              negated: false,
            ),
            unicode: false,
            caseSensitive: true,
            dotAll: false,
          ),
          throwsA(isA<ScannerCompileException>()),
        );
        expect(
          () => lowerRegexToUtf16(
            CharClassNode(
              const <CharClassItem>[CharClassRange(0x41, 0x10000)],
              negated: false,
            ),
            unicode: false,
            caseSensitive: true,
            dotAll: false,
          ),
          throwsA(isA<ScannerCompileException>()),
        );
        expect(
          () => lowerRegexToUtf16(
            CharClassNode(
              const <CharClassItem>[
                CharClassUnicodeProperty('L', null, negated: false),
              ],
              negated: false,
            ),
            unicode: false,
            caseSensitive: true,
            dotAll: false,
          ),
          throwsA(isA<ScannerCompileException>()),
        );
        expect(
          () => lowerCodePointRangesToUtf16(
            const <CodePointRange>[CodePointRange(0x10000, 0x10001)],
            unicode: false,
          ),
          throwsA(isA<ScannerCompileException>()),
        );
      },
    );
  });

  group('charset.dart — 4-bucket UTF-16 lowering & 2-pass suffix trie', () {
    /// Extracts all astral (leadSet, trailSet) pairs from a lowered node and
    /// verifies 100% bijection over all 1,048,576 astral code points plus
    /// strict pairwise lead-surrogate disjointness.
    int verifyAstralTrieBijection(
      String propName,
      String? propValue, {
      required int maxExpectedAstralBranches,
    }) {
      final fullRanges = lookupUnicodeProperty(propName, propValue)!;
      final astralOnly = <CodePointRange>[
        for (final r in fullRanges)
          if (r.end > 0x10000)
            CodePointRange(r.start < 0x10000 ? 0x10000 : r.start, r.end),
      ];
      final lowered = lowerCodePointRangesToUtf16(astralOnly, unicode: true);
      final List<LoweredNode> branches;
      if (lowered is LoweredAlternation) {
        branches = lowered.alternatives;
      } else {
        branches = <LoweredNode>[lowered];
      }

      expect(
        branches.length,
        lessThanOrEqualTo(maxExpectedAstralBranches),
        reason: '$propName astral branch count',
      );

      // Verify pairwise lead-disjointness and collect reconstructed code points.
      final seenLeads = <int>{};
      final decodedCps = <CodePointRange>[];
      var prevLeadStart = -1;
      for (final b in branches) {
        expect(b, isA<LoweredSequence>());
        final seq = b as LoweredSequence;
        expect(seq.children.length, 2);
        final leadNode = seq.children[0] as LoweredUnitRange;
        final trailNode = seq.children[1] as LoweredUnitRange;
        expect(leadNode.ranges.first.start, greaterThan(prevLeadStart));
        prevLeadStart = leadNode.ranges.first.start;

        for (final lr in leadNode.ranges) {
          for (var l = lr.start; l < lr.end; l++) {
            expect(
              seenLeads.add(l),
              isTrue,
              reason: 'Lead 0x${l.toRadixString(16)} appeared in >1 branch!',
            );
            final leadOffset = (l - 0xD800) << 10;
            for (final tr in trailNode.ranges) {
              final cpStart = 0x10000 + leadOffset + (tr.start - 0xDC00);
              final cpEnd = 0x10000 + leadOffset + (tr.end - 0xDC00);
              decodedCps.add(CodePointRange(cpStart, cpEnd));
            }
          }
        }
      }

      final reconstructed = normalizeRanges(decodedCps);
      expect(
        reconstructed,
        equals(astralOnly),
        reason: 'Bijection mismatch for $propName=$propValue',
      );
      return branches.length;
    }

    test('Myhill-Nerode 2-pass trie achieves optimal disjoint bijection', () {
      expect(
        verifyAstralTrieBijection('L', null, maxExpectedAstralBranches: 36),
        36,
      );
      expect(
        verifyAstralTrieBijection('Emoji', null, maxExpectedAstralBranches: 3),
        3,
      );
      expect(
        verifyAstralTrieBijection(
          'Extended_Pictographic',
          null,
          maxExpectedAstralBranches: 4,
        ),
        4,
      );
      expect(
        verifyAstralTrieBijection(
          'Script',
          'Han',
          maxExpectedAstralBranches: 10,
        ),
        10,
      );
      expect(
        verifyAstralTrieBijection(
          'Assigned',
          null,
          maxExpectedAstralBranches: 44,
        ),
        44,
      );
      expect(
        verifyAstralTrieBijection('Any', null, maxExpectedAstralBranches: 1),
        1,
      );
    });

    test('surrogate buckets & guards match live Dart RegExp exactly', () {
      final surrogateCases = <(String, bool, List<String>)>[
        (r'[\uD800][\uDC00]', true, <String>['\uD800\uDC00', '\uD800a']),
        (r'[\uD800][\uDC00]', false, <String>['\uD800\uDC00']),
        (r'\u{D800}\u{DC00}', true, <String>['\uD800\uDC00', '\uD800\uD800']),
        (r'\uD800\uDC00', true, <String>['\uD800\uDC00', '\uD800a']),
        (r'(?:\uD800)(?:\uDC00)', true, <String>['\uD800\uDC00']),
        (r'\uD800\uD800', true, <String>['\uD800\uD800', '\uD800\uDC00']),
        (r'\uDC00\uDC00', true, <String>['\uDC00\uDC00']),
        (r'\uDC00\uD800', true, <String>['\uDC00\uD800']),
        (
          r'[\uD800-\uDFFF]+',
          true,
          <String>[
            '\uD800\uDC00',
            '\uD800\uD800',
            '\uDC00\uD800',
            '\uDC00\uDC00',
          ],
        ),
        (
          r'(.)(.)',
          true,
          <String>[
            '\uD800\uD800\uDC00',
            '\uD800\uDC00\uDC00',
            '\u{1F600}x',
          ],
        ),
        (r'\p{Cs}', true, <String>['\uD800\uDC00', '\uD800a', '\uDC00a']),
        (r'\P{Cs}', true, <String>['\uD800\uDC00', '\uD800a', '\uDC00a', 'a']),
      ];

      for (final (pattern, unicode, inputs) in surrogateCases) {
        final compiled = _compileSingle(pattern, unicode: unicode);
        for (final input in inputs) {
          _expectMatchesDartRegExp(
            compiled.ir,
            pattern,
            input,
            unicode: unicode,
          );
        }
      }

      // unicode: false lowers directly to a single LoweredUnitRange with 0 guards.
      final legacyLowered = lowerCodePointRangesToUtf16(
        const <CodePointRange>[CodePointRange(0, 0x10000)],
        unicode: false,
      );
      expect(
        legacyLowered,
        LoweredUnitRange(const <UnitRange>[UnitRange(0, 0x10000)]),
      );
    });
  });

  group('charset.dart — partitionAlphabet', () {
    test('minimal classCount == 4 on (\\d+) + [ \\t\\r\\n]+', () {
      final r0 = lowerRegexToUtf16(
        parseRegex(r'(\d+)'),
        unicode: true,
        caseSensitive: true,
        dotAll: false,
      );
      final r1 = lowerRegexToUtf16(
        parseRegex(r'[ \t\r\n]+'),
        unicode: true,
        caseSensitive: true,
        dotAll: false,
      );
      final alpha = partitionAlphabet(<LoweredNode>[r0, r1], unicode: true);
      expect(AlphabetPartition.eofClass, 0);
      expect(alpha.classCount, 4);
      expect(alpha.hasLineTerminatorClasses, isFalse);
      expect(alpha.hasAsciiWordClasses, isFalse);
      expect(alpha.hasUnicodeIgnoreCaseWordClasses, isFalse);
      expect(alpha.hasLeadSurrogateClasses, isFalse);
      expect(alpha.hasTrailSurrogateClasses, isFalse);

      // Verify digits share 1 class, whitespace shares 1 class, everything else 1.
      final digitClass = alpha.classOf(0x30);
      for (var cu = 0x30; cu <= 0x39; cu++) {
        expect(alpha.classOf(cu), digitClass);
      }
      final wsClass = alpha.classOf(0x20);
      expect(wsClass, isNot(digitClass));
      for (final cu in <int>[0x09, 0x0A, 0x0D, 0x20]) {
        expect(alpha.classOf(cu), wsClass);
      }
      final otherClass = alpha.classOf(0x41);
      expect(otherClass, isNot(digitClass));
      expect(otherClass, isNot(wsClass));
      expect(alpha.classOf(0xFFFF), otherClass);

      // Valid IR alphabet.
      final irAlpha = alpha.toIrAlphabet();
      expect(irAlpha.classCount, 4);
      expect(irAlpha.ranges.first.start, 0);
      expect(irAlpha.ranges.last.end, 0x10000);
    });

    test(
      'empty & assertion-only rules yield classCount == 2 covering [0, 65536)',
      () {
        for (final rules in <List<LoweredNode>>[
          const <LoweredNode>[],
          const <LoweredNode>[LoweredEmpty()],
          const <LoweredNode>[LoweredNever()],
          const <LoweredNode>[
            LoweredAssertion(LoweredAssertionKind.startOfInput),
          ],
          const <LoweredNode>[
            LoweredAssertion(LoweredAssertionKind.endOfInput),
          ],
        ]) {
          final alpha = partitionAlphabet(rules, unicode: true);
          expect(alpha.classCount, 2);
          expect(alpha.ranges, const <IrAlphabetRange>[
            IrAlphabetRange(start: 0, end: 0x10000, classId: 1),
          ]);
          expect(alpha.representativeCodeUnit(1), 0);
          expect(() => alpha.representativeCodeUnit(0), throwsRangeError);
          expect(() => alpha.representativeCodeUnit(2), throwsRangeError);
        }
      },
    );

    test(
      'mixed assertion predicate purity across all 65,536 UTF-16 code units',
      () {
        final rules = <LoweredNode>[
          lowerRegexToUtf16(
            parseRegex(r'^\ba$', multiLine: true, caseSensitive: true),
            unicode: true,
            caseSensitive: true,
            dotAll: false,
          ),
          lowerRegexToUtf16(
            parseRegex(r'\b.', multiLine: false, caseSensitive: false),
            unicode: true,
            caseSensitive: false,
            dotAll: false,
          ),
        ];
        final alpha = partitionAlphabet(rules, unicode: true);
        expect(alpha.hasLineTerminatorClasses, isTrue);
        expect(alpha.hasAsciiWordClasses, isTrue);
        expect(alpha.hasUnicodeIgnoreCaseWordClasses, isTrue);
        expect(alpha.hasLeadSurrogateClasses, isTrue);
        expect(alpha.hasTrailSurrogateClasses, isTrue);

        // EOF class 0 returns false for every predicate.
        expect(alpha.isLineTerminatorClass(0), isFalse);
        expect(alpha.isAsciiWordClass(0), isFalse);
        expect(alpha.isUnicodeIgnoreCaseWordClass(0), isFalse);
        expect(alpha.isLeadSurrogateClass(0), isFalse);
        expect(alpha.isTrailSurrogateClass(0), isFalse);
        expect(alpha.rangesForClass(0), isEmpty);

        final irAlpha = alpha.toIrAlphabet();
        for (var cu = 0; cu < 0x10000; cu++) {
          final ec = alpha.classOf(cu);
          expect(ec, irAlpha.classify(cu));
          final isLt = cu == 0x0A || cu == 0x0D || cu == 0x2028 || cu == 0x2029;
          final isAw =
              (cu >= 0x30 && cu <= 0x39) ||
              (cu >= 0x41 && cu <= 0x5A) ||
              cu == 0x5F ||
              (cu >= 0x61 && cu <= 0x7A);
          final isUw = isAw || cu == 0x017F || cu == 0x212A;
          final isLead = cu >= 0xD800 && cu < 0xDC00;
          final isTrail = cu >= 0xDC00 && cu < 0xE000;

          expect(alpha.isLineTerminatorClass(ec), isLt);
          expect(alpha.isAsciiWordClass(ec), isAw);
          expect(alpha.isUnicodeIgnoreCaseWordClass(ec), isUw);
          expect(alpha.isLeadSurrogateClass(ec), isLead);
          expect(alpha.isTrailSurrogateClass(ec), isTrail);
        }

        // Verify classesForRanges throws ArgumentError on straddling range.
        final aClass = alpha.classOf(0x61); // 'a'
        final bClass = alpha.classOf(0x62); // 'b'
        expect(aClass, isNot(bClass)); // 'a' was explicitly separated by rule 0
        // 'b' and 'c' share the same class, so querying only 'b' straddles [b..z].
        expect(
          () =>
              alpha.classesForRanges(const <UnitRange>[UnitRange.single(0x62)]),
          throwsArgumentError,
        );
      },
    );

    test('rejects Unicode-only assertions when unicode: false', () {
      expect(
        () => partitionAlphabet(
          const <LoweredNode>[
            LoweredAssertion(LoweredAssertionKind.notTrailSurrogate),
          ],
          unicode: false,
        ),
        throwsA(isA<ScannerCompileException>()),
      );
      expect(
        () => partitionAlphabet(
          const <LoweredNode>[
            LoweredAssertion(
              LoweredAssertionKind.wordBoundaryUnicodeIgnoreCase,
            ),
          ],
          unicode: false,
        ),
        throwsA(isA<ScannerCompileException>()),
      );
    });
  });

  // =========================================================================
  // 2. tnfa.dart
  // =========================================================================
  group('tnfa.dart — structural invariants, linearity, lookahead & bounds', () {
    test(
      'zero epsilon-cycles and valid structural invariants on nullable loops',
      () {
        final patterns = <String>[
          r'(a*)*',
          r'((a?){1,2})*',
          r'(a??b?)*',
          r'(((a?)?)+)',
          r'(\b|a)*',
          r'(?:(a?)*)*',
          r'(a*?)*',
          r'((a)??(a)?)+',
          // >4 equivalence classes (and >32 classes) to exercise Uint32List bitset.
          r'[^a-zA-Z0-9]|a|b|c|d|e|f|g|h|i|j|k|l|m|n|o|p|q|r|s|t|u|v|w|x|y|z|0|1|2|3|4|5|6|7|8|9',
        ];
        for (final p in patterns) {
          final compiled = _compileSingle(p);
          _assertTnfaInvariants(compiled.tnfa);
        }
      },
    );

    test('strict linear O(k) state growth & O(1) pure-empty short-circuit', () {
      // (a?a?...a?)* with k = 50 must stay O(k) (< 400 states, not O(k^2)!).
      final seq50 = '(${'a?' * 50})*';
      final c1 = _compileSingle(seq50);
      _assertTnfaInvariants(c1.tnfa);
      expect(c1.tnfa.states.length, lessThan(400));

      // ((?:a?){50})* (non-capturing) must stay O(min) (< 400 states).
      final c2 = _compileSingle(r'((?:a?){50})*');
      _assertTnfaInvariants(c2.tnfa);
      expect(c2.tnfa.states.length, lessThan(400));

      // Capturing ((a?){k})* also scales strictly linearly O(k) (not O(k^2)).
      final cCap50 = _compileSingle(r'((a?){50})*');
      final cCap100 = _compileSingle(r'((a?){100})*');
      _assertTnfaInvariants(cCap50.tnfa);
      _assertTnfaInvariants(cCap100.tnfa);
      expect(cCap50.tnfa.states.length, lessThan(700));
      expect(
        cCap100.tnfa.states.length,
        lessThan((cCap50.tnfa.states.length * 2.1).ceil()),
      );

      // (?:(?:(?:(?:){10}){10}){10}){10} must short-circuit in O(1)!
      final c3 = _compileSingle(r'(?:(?:(?:(?:){10}){10}){10}){10}');
      _assertTnfaInvariants(c3.tnfa);
      expect(c3.tnfa.states.length, lessThan(10));
      _expectMatchesDartRegExp(
        c3.ir,
        r'(?:(?:(?:(?:){10}){10}){10}){10}',
        'abc',
      );

      // Nested {0} with capture completes in O(1) and preserves group 1.
      final c4 = _compileSingle(r'((((a){10}){10}){0})');
      _assertTnfaInvariants(c4.tnfa);
      expect(c4.tnfa.rules[0].captures.length, 4);
      _expectMatchesDartRegExp(c4.ir, r'((((a){10}){10}){0})', 'a');
    });

    test(
      'pre-scans captures on dead & {0} branches and handles all-dead rules',
      () {
        final cZero = _compileSingle(r'a(b){0}');
        _assertTnfaInvariants(cZero.tnfa);
        expect(cZero.tnfa.rules[0].captures.length, 1);
        _expectMatchesDartRegExp(cZero.ir, r'a(b){0}', 'a');
        _expectMatchesDartRegExp(cZero.ir, r'a(b){0}', 'ab');

        final cDeadBranch = _compileSingle(r'a|[](b)');
        _assertTnfaInvariants(cDeadBranch.tnfa);
        expect(cDeadBranch.tnfa.rules[0].captures.length, 1);
        _expectMatchesDartRegExp(cDeadBranch.ir, r'a|[](b)', 'a');

        final cAllDead = _compileSingle(r'[]');
        _assertTnfaInvariants(cAllDead.tnfa);
        expect(cAllDead.tnfa.start, isNull);
        expect(cAllDead.tnfa.ruleStarts, const <TnfaState?>[null]);
        expect(cAllDead.tnfa.rules[0].finStateId, isNull);
        expect(cAllDead.tdfa.states.length, 1);
        expect(interpretScannerIr(cAllDead.ir, 'a', 0), isNull);

        // Multi-rule scanner where rule 0 is dead with a capture and rule 1 is live.
        final cMixedDead = _compileRules(const <_RuleInput>[
          _RuleInput('dead', r'[](a)'),
          _RuleInput('live', r'(b)'),
        ]);
        _assertTnfaInvariants(cMixedDead.tnfa);
        expect(cMixedDead.tnfa.rules[0].captures.length, 1);
        expect(cMixedDead.tnfa.rules[0].finStateId, isNull);
        final m = interpretScannerIr(cMixedDead.ir, 'b', 0);
        expect(m?.ruleId, 1);
        expect(m?.captures, const <(int, int)?>[(0, 1)]);
      },
    );

    test(
      'Option 2 trailing lookahead elision and all-path @matchEnd initialization',
      () {
        // Non-consuming lookaheads elide matchEndTag completely.
        for (final p in <String>[
          r'foo(?=)',
          r'(?=)',
          r'foo(?=$)',
          r'foo(?=\b)',
        ]) {
          final c = _compileSingle(p);
          _assertTnfaInvariants(c.tnfa);
          expect(c.tnfa.rules[0].matchEndTag, isNull, reason: p);
          expect(c.tdfa.rules[0].matchEndReg, isNull, reason: p);
        }

        // Consuming lookahead allocates matchEndTag.
        final cLa = _compileSingle(r'foo(?=bar)');
        _assertTnfaInvariants(cLa.tnfa);
        expect(cLa.tnfa.rules[0].matchEndTag, isNotNull);
        _expectMatchesDartRegExp(cLa.ir, r'foo(?=bar)', 'foobar');
        _expectMatchesDartRegExp(cLa.ir, r'foo(?=bar)', 'foobaz');

        // Mixed lookahead + non-lookahead branch initializes matchEndReg on EVERY
        // accepting path (no SetNeg on matchEndReg at Fin!).
        for (final p in <String>[r'foo(?=bar)|baz', r'foo(?:(?=bar)|baz)']) {
          final c = _compileSingle(p);
          _assertTnfaInvariants(c.tnfa);
          final meReg = c.tdfa.rules[0].matchEndReg!;
          for (final s in c.tdfa.states) {
            if (s.acceptRule == 0) {
              final ops = c.tdfa.tagCommands[s.finalTagCmd];
              expect(
                ops.where(
                  (op) => op.dst == meReg && op.op == IrTagOpKind.setNeg,
                ),
                isEmpty,
                reason:
                    '$p must set matchEndReg >= start on all accepting paths',
              );
            }
          }
          _expectMatchesDartRegExp(c.ir, p, 'foobar');
          _expectMatchesDartRegExp(c.ir, p, 'baz');
          _expectMatchesDartRegExp(c.ir, p, 'foobaz');
        }

        // Captures inside lookahead.
        final cCapLa = _compileSingle(r'(foo)(?=(bar))');
        _assertTnfaInvariants(cCapLa.tnfa);
        _expectMatchesDartRegExp(cCapLa.ir, r'(foo)(?=(bar))', 'foobar');
      },
    );

    test(
      'enforces maxTnfaStates exact boundary and rejects invalid bounds',
      () {
        final lowered = lowerRegexToUtf16(
          parseRegex(r'abc'),
          unicode: true,
          caseSensitive: true,
          dotAll: false,
        );
        final alpha = partitionAlphabet(<LoweredNode>[lowered], unicode: true);
        final rules = <LoweredRule>[
          LoweredRule(id: 0, name: 'abc', root: lowered),
        ];

        expect(
          () => buildScannerTnfa(rules, alpha, maxTnfaStates: 0),
          throwsRangeError,
        );
        expect(
          () => buildScannerTnfa(rules, alpha, maxTnfaStates: -1),
          throwsRangeError,
        );

        final exact = buildScannerTnfa(rules, alpha, maxTnfaStates: 100);
        final exactCount = exact.states.length;

        // Exact inclusive boundary succeeds.
        expect(
          buildScannerTnfa(
            rules,
            alpha,
            maxTnfaStates: exactCount,
          ).states.length,
          exactCount,
        );
        // exactCount - 1 throws ScannerCompileException with ruleName.
        expect(
          () => buildScannerTnfa(rules, alpha, maxTnfaStates: exactCount - 1),
          throwsA(
            isA<ScannerCompileException>().having(
              (e) => e.ruleName,
              'ruleName',
              'abc',
            ),
          ),
        );

        // Exponentially nested bounded quantifier aborts immediately.
        expect(
          () => _compileSingle(r'(a{50}){50}', maxTnfaStates: 500),
          throwsA(
            isA<ScannerCompileException>().having(
              (e) => e.ruleName,
              'ruleName',
              'r0',
            ),
          ),
        );
      },
    );

    test(
      'collapses zero-width capturing & assertion quantifiers to O(|AST|) '
      'with ECMA-262 RepeatMatcher parity',
      () {
        // Exponentially nested capturing empty groups and huge-min zero-width
        // capturing / assertion quantifiers must stay tiny (< 20 TNFA states).
        const blowupCases = <String>[
          '((((?:){10}){10}){10}){10}',
          '((((((?:){10}){10}){10}){10}){10}){10}',
          '(()){50000}',
          r'(\b){50000}',
        ];
        for (final pat in blowupCases) {
          final compiled = _compileSingle(
            pat,
            maxRepeat: 50000,
            maxTnfaStates: 100,
          );
          expect(
            compiled.tnfa.states.length,
            lessThan(20),
            reason: '/$pat/ must collapse to < 20 TNFA states',
          );
          _assertTnfaInvariants(compiled.tnfa);
          expect(_hasEpsilonCycle(compiled.tnfa), isFalse);
          for (final input in const <String>['', 'a', ' a']) {
            for (var off = 0; off <= input.length; off++) {
              _expectMatchesDartRegExp(compiled.ir, pat, input, start: off);
            }
          }
        }

        // Verify exact ECMA-262 RepeatMatcher parity across zero-width
        // capturing, assertion, optional, and mixed quantifiers.
        const parityPatterns = <String>[
          '(()){0,5}',
          '(()){0,5}?',
          r'(\b){0,5}',
          r'(\b){1,5}',
          r'((?:a{0}){1,5})*',
          r'((?:(\b)|())){2}',
          r'((?:(\b)|a)){2}',
          r'(?:(\b)|()){2}\B',
          r'((a){0}){2}',
          r'((\b){2}a?)*',
        ];
        for (final pat in parityPatterns) {
          final compiled = _compileSingle(pat, maxTnfaStates: 200);
          _assertTnfaInvariants(compiled.tnfa);
          expect(_hasEpsilonCycle(compiled.tnfa), isFalse);
          for (final input in const <String>['', 'a', ' a', 'aa', ' ']) {
            for (var off = 0; off <= input.length; off++) {
              _expectMatchesDartRegExp(compiled.ir, pat, input, start: off);
            }
          }
        }
      },
    );

    test(
      'rejects nested, quantified, captured, non-trailing, and dead-branch '
      'LoweredLookahead when buildScannerTnfa is invoked directly',
      () {
        final unitA = LoweredUnitRange(const <UnitRange>[
          UnitRange(0x61, 0x62),
        ]);
        final unitB = LoweredUnitRange(const <UnitRange>[
          UnitRange(0x62, 0x63),
        ]);
        final unitC = LoweredUnitRange(const <UnitRange>[
          UnitRange(0x63, 0x64),
        ]);

        void expectRejected(
          String ruleName,
          LoweredNode root,
          String expectedMessageSubstring,
        ) {
          final alpha = partitionAlphabet(<LoweredNode>[root], unicode: true);
          expect(
            () => buildScannerTnfa(<LoweredRule>[
              LoweredRule(id: 0, name: ruleName, root: root),
            ], alpha),
            throwsA(
              isA<ScannerCompileException>()
                  .having((e) => e.ruleName, 'ruleName', ruleName)
                  .having(
                    (e) => e.message,
                    'message',
                    contains(expectedMessageSubstring),
                  ),
            ),
            reason:
                'Direct-API rule "$ruleName" must throw '
                'ScannerCompileException("$expectedMessageSubstring")',
          );
        }

        // Consuming nested lookahead: a(?=b(?=c))
        expectRejected(
          'nested_la',
          LoweredSequence(<LoweredNode>[
            unitA,
            LoweredLookahead(
              LoweredSequence(<LoweredNode>[unitB, LoweredLookahead(unitC)]),
            ),
          ]),
          'Nested lookahead',
        );

        // Non-consuming nested lookahead: (?=(?=))
        expectRejected(
          'nested_empty_la',
          const LoweredLookahead(LoweredLookahead(LoweredEmpty())),
          'Nested lookahead',
        );

        // Zero-width lookahead inside a quantifier: (?=){0,5}
        expectRejected(
          'quant_la',
          const LoweredQuantifier(
            LoweredLookahead(LoweredEmpty()),
            min: 0,
            max: 5,
            greedy: true,
          ),
          'trailing rule position',
        );

        // {0} quantified lookaheads: (?=a){0}, (?=){0}, (?=\b){0}, (?:a(?=b)){0}
        expectRejected(
          'quant_zero_a',
          LoweredQuantifier(
            LoweredLookahead(unitA),
            min: 0,
            max: 0,
            greedy: true,
          ),
          'trailing rule position',
        );
        expectRejected(
          'quant_zero_empty',
          const LoweredQuantifier(
            LoweredLookahead(LoweredEmpty()),
            min: 0,
            max: 0,
            greedy: true,
          ),
          'trailing rule position',
        );
        expectRejected(
          'quant_zero_word_boundary',
          const LoweredQuantifier(
            LoweredLookahead(
              LoweredAssertion(LoweredAssertionKind.wordBoundaryAscii),
            ),
            min: 0,
            max: 0,
            greedy: true,
          ),
          'trailing rule position',
        );
        expectRejected(
          'quant_zero_seq_la',
          LoweredQuantifier(
            LoweredSequence(<LoweredNode>[unitA, LoweredLookahead(unitB)]),
            min: 0,
            max: 0,
            greedy: true,
          ),
          'trailing rule position',
        );

        // Nested / outer-quantified lookahead hidden inside {0}:
        // (?=(?=a){0}) and ((?=a){0})+
        expectRejected(
          'nested_inside_quant_zero',
          LoweredLookahead(
            LoweredQuantifier(
              LoweredLookahead(unitA),
              min: 0,
              max: 0,
              greedy: true,
            ),
          ),
          'Nested lookahead',
        );
        expectRejected(
          'outer_plus_quant_zero',
          LoweredQuantifier(
            LoweredQuantifier(
              LoweredLookahead(unitA),
              min: 0,
              max: 0,
              greedy: true,
            ),
            min: 1,
            max: null,
            greedy: true,
          ),
          'trailing rule position',
        );

        // {1} quantified lookaheads: (?=a){1}, (?=){1}, (?:a(?=b)){1}
        expectRejected(
          'quant_one_a',
          LoweredQuantifier(
            LoweredLookahead(unitA),
            min: 1,
            max: 1,
            greedy: true,
          ),
          'trailing rule position',
        );
        expectRejected(
          'quant_one_empty',
          const LoweredQuantifier(
            LoweredLookahead(LoweredEmpty()),
            min: 1,
            max: 1,
            greedy: true,
          ),
          'trailing rule position',
        );
        expectRejected(
          'quant_one_seq_la',
          LoweredQuantifier(
            LoweredSequence(<LoweredNode>[unitA, LoweredLookahead(unitB)]),
            min: 1,
            max: 1,
            greedy: true,
          ),
          'trailing rule position',
        );

        // Dead LoweredNever branches containing invalid lookaheads:
        // a | Never(?=(?=b)), Never(?=a)b, Never((?=a){0}), Never((?=a)),
        // Never((?=a)*)
        expectRejected(
          'dead_branch_nested',
          LoweredAlternation(<LoweredNode>[
            unitA,
            LoweredSequence(<LoweredNode>[
              const LoweredNever(),
              LoweredLookahead(LoweredLookahead(unitB)),
            ]),
          ]),
          'Nested lookahead',
        );
        expectRejected(
          'dead_branch_non_trailing',
          LoweredSequence(<LoweredNode>[
            const LoweredNever(),
            LoweredLookahead(unitA),
            unitB,
          ]),
          'trailing rule position',
        );
        expectRejected(
          'dead_branch_quant_zero',
          LoweredSequence(<LoweredNode>[
            const LoweredNever(),
            LoweredQuantifier(
              LoweredLookahead(unitA),
              min: 0,
              max: 0,
              greedy: true,
            ),
          ]),
          'trailing rule position',
        );
        expectRejected(
          'dead_branch_capture_la',
          LoweredSequence(<LoweredNode>[
            const LoweredNever(),
            LoweredCapture(
              index: 1,
              name: null,
              body: LoweredLookahead(unitA),
            ),
          ]),
          'trailing rule position',
        );
        expectRejected(
          'dead_branch_quant_star',
          LoweredSequence(<LoweredNode>[
            const LoweredNever(),
            LoweredQuantifier(
              LoweredLookahead(unitA),
              min: 0,
              max: null,
              greedy: true,
            ),
          ]),
          'trailing rule position',
        );

        // Positive checks:
        // 1. Sibling (non-nested) trailing lookaheads in an alternation compile
        //    and match cleanly.
        final sibling = _compileSingle(r'a(?=b)|c(?=d)');
        expect(interpretScannerIr(sibling.ir, 'ab', 0)?.end, 1);
        expect(interpretScannerIr(sibling.ir, 'cd', 0)?.end, 1);
        expect(interpretScannerIr(sibling.ir, 'ac', 0), isNull);

        // 2. Capturing inside a trailing lookahead `a(?=(b+))` compiles and
        //    matches cleanly (only lookahead inside capture is forbidden).
        final capInLa = _compileSingle(r'a(?=(b+))');
        final m = interpretScannerIr(capInLa.ir, 'abbb', 0);
        expect(m, isNotNull);
        expect(m!.start, 0);
        expect(m.end, 1);
        expect(m.captures, <(int, int)?>[(1, 4)]);
        _expectMatchesDartRegExp(capInLa.ir, r'a(?=(b+))', 'abbb');
        _expectMatchesDartRegExp(capInLa.ir, r'a(?=(b+))', 'ac');

        // 3. Valid trailing lookahead on a dead rule `[](?=a)` still compiles
        //    as a dead rule without falsely throwing.
        final deadValid = LoweredSequence(<LoweredNode>[
          const LoweredNever(),
          LoweredLookahead(unitA),
        ]);
        final deadAlpha = partitionAlphabet(<LoweredNode>[
          deadValid,
        ], unicode: true);
        final deadTnfa = buildScannerTnfa(<LoweredRule>[
          LoweredRule(id: 0, name: 'dead_valid_la', root: deadValid),
        ], deadAlpha);
        expect(deadTnfa.ruleStarts[0], isNull);
        expect(deadTnfa.rules[0].finStateId, isNull);
      },
    );
  });

  // =========================================================================
  // 3. determinize.dart
  // =========================================================================
  group('determinize.dart — RepeatMatcher & nullable quantifier parity', () {
    test('matches live dart:core RegExp across all 84+ tricky patterns', () {
      const patterns = <String>[
        r'(a?){2}',
        r'(?:(a)?){2}',
        r'(a?){1,2}',
        r'(a?){0,2}',
        r'(?:(a)|b?){1,2}',
        r'(?:(a)|b?){2}',
        r'((a)??(a)?)?',
        r'(a?)*?',
        r'(a?)*?b',
        r'((a)?)*?b',
        r'(a*)*',
        r'(a*)+',
        r'((a)??(a)?)+',
        r'(a*?)*',
        r'((a){0,2}?){1,2}',
        r'(?:(a?){2})?',
        r'((a)?){2,3}',
        r'(((a?)?)+)',
        r'(((a?)?)*?)b',
        r'((a??){1,2}?)?',
        r'(a??){1,2}',
        r'(a??){1,2}?',
        r'(((a)?)(b?))?',
        r'(\b|a)*a',
        r'(\b|a)+a',
        r'(?:(a)|b{0}){2}',
        r'(?:(a)|b{0}){1,2}',
        r'a(b){0}',
        r'a|[](b)',
        r'(foo)(?=(bar))',
        r'foo(?=bar)|baz',
        r'foo(?:(?=bar)|baz)',
        r'foo(?=bar)|foobar',
        r'()*',
        r'()+',
        r'[]*',
        r'[]+',
        r'([])*',
        r'([]|a)',
        r'((a?){2})*',
        r'((a?)+)*',
        r'((a?){2,})*',
        r'(a?|b?){2}',
        r'((a)|(b)?){2}',
        r'((a)|(b)?){1,3}',
        r'(a|b?)*b',
        r'(a?|b?)*?ab',
        r'(?:(a)|b?)*',
        r'((a)?|b)*',
        r'((a?)*)b',
        r'((a??)*)b',
        r'(a*b?)*',
        r'(a*?b??)*',
        r'(?:(a)|(b)){0,2}',
        r'(?:(a)|(b)){0,2}?',
        r'((a)?b?)+',
        r'((a)?b?)+?',
        r'a(?:bc)?|ab',
        r'(a|ab)b?',
        r'a(?=bc)|ab',
        r'(a)(?=bc)|ab(?=cd)',
        r'a(?=b)|cd',
        r'a(?=b*)|ab',
        r'a(?=)',
        r'(?=a)',
        r'()',
        r'(foo)\b|(foo)',
        r'a\b y|a',
        r'(a|b)*(a)(b)?',
        r'(?:(a)?b)*',
        r'((a)??){2}',
        r'((a)??){1,2}',
        r'((a)??){0,2}',
        r'(?:(a)??){2}',
        r'(?:(a)?(b)?){2}',
        r'(?:(a)?(b)?){1,2}',
        r'(?:(a)?(b)?)*',
        r'(a*){2}',
        r'(a*){1,2}',
        r'(a*?){2}',
        r'(a*?){1,2}',
        r'((a*)){2}',
        r'((a?)(b?)){2}',
        r'((a??)(b??)){2}',
      ];

      const inputs = <String>[
        '',
        'a',
        'aa',
        'aaa',
        'ab',
        'abb',
        'aba',
        'aab',
        'abc',
        'abcd',
        'abx',
        'b',
        'bb',
        'ba',
        'cd',
        'foo',
        'foo ',
        'foox',
        'foobar',
        'foobaz',
        'baz',
        'a y',
        'a x',
        'a ',
      ];

      expect(patterns.length, greaterThanOrEqualTo(84));
      for (final pattern in patterns) {
        final compiled = _compileSingle(
          pattern,
          matchPolicy: MatchPolicy.leftmostFirst,
        );
        _assertTnfaInvariants(compiled.tnfa);
        for (final input in inputs) {
          _expectMatchesDartRegExp(compiled.ir, pattern, input);
        }
      }
    });
  });

  group('determinize.dart — 0-rule, StartContexts, projection & mixed \\b', () {
    test('0-rule and unsatisfiable scanners validate and return null', () {
      final zeroRules = _compileRules(const <_RuleInput>[]);
      expect(zeroRules.tdfa.states.length, 1);
      expect(zeroRules.tdfa.startStates.values, const <int>[0, 0, 0, 0, 0]);
      expect(interpretScannerIr(zeroRules.ir, 'abc', 0), isNull);

      final impossible = _compileSingle(r'a^', multiLine: false);
      expect(interpretScannerIr(impossible.ir, 'a', 0), isNull);
      expect(interpretScannerIr(impossible.ir, 'aa', 0), isNull);
    });

    test(
      'assertion-free scanner collapses all 5 start contexts to 1 state',
      () {
        final c = _compileSingle(
          r'[a-z]+',
          matchPolicy: MatchPolicy.longestMatch,
        );
        final starts = c.tdfa.startStates.values.toSet();
        expect(starts.length, 1);
        expect(c.tdfa.unicodeIgnoreCaseWordBoundary, isFalse);
      },
    );

    test('all 5 StartContexts, ^, \\b, \\B, and lookbehind-behind-lookahead', () {
      // Non-multiLine ^a vs multiLine ^a.
      final caretSingle = _compileSingle(r'^a', multiLine: false);
      final caretMulti = _compileSingle(r'^a', multiLine: true);
      for (final (input, start) in <(String, int)>[
        ('a', 0),
        ('\na', 1),
        ('\ra', 1),
        ('\u2028a', 1),
        ('\u2029a', 1),
        ('xa', 1),
        (' a', 1),
      ]) {
        _expectMatchesDartRegExp(
          caretSingle.ir,
          r'^a',
          input,
          start: start,
          multiLine: false,
        );
        _expectMatchesDartRegExp(
          caretMulti.ir,
          r'^a',
          input,
          start: start,
          multiLine: true,
        );
      }

      // \ba and \Ba across ASCII and /iu (including ſ U+017F and K U+212A).
      for (final pattern in <String>[
        r'\ba',
        r'\Ba',
        r'\b\u017f\b',
        r'a\b\u017f',
        r'a\B\u017f',
      ]) {
        for (final (u, cs) in <(bool, bool)>[
          (true, true),
          (true, false),
          (false, false),
        ]) {
          final c = _compileSingle(pattern, unicode: u, caseSensitive: cs);
          for (final (input, start) in <(String, int)>[
            ('a', 0),
            (' a', 1),
            ('xa', 1),
            ('\na', 1),
            ('\u017fa', 1),
            ('\u212aa', 1),
            ('\u017f', 0),
            ('a\u017f', 0),
          ]) {
            _expectMatchesDartRegExp(
              c.ir,
              pattern,
              input,
              start: start,
              unicode: u,
              caseSensitive: cs,
            );
          }
        }
      }

      // Pure /iu \b collapses unicodeIcOnlyWord with afterWord (no duplicate states).
      final pureIu = _compileSingle(
        r'a\u017f\b!',
        unicode: true,
        caseSensitive: false,
      );
      expect(pureIu.tdfa.unicodeIgnoreCaseWordBoundary, isTrue);
      _expectMatchesDartRegExp(
        pureIu.ir,
        r'a\u017f\b!',
        'a\u017f!',
        unicode: true,
        caseSensitive: false,
      );

      // Lookbehind-behind-lookahead: \b^a (multiLine: true).
      final bCaret = _compileSingle(r'\b^a', multiLine: true);
      for (final (input, start) in <(String, int)>[
        ('a', 0),
        ('\na', 1),
        (' a', 1),
        ('xa', 1),
      ]) {
        _expectMatchesDartRegExp(
          bCaret.ir,
          r'\b^a',
          input,
          start: start,
          multiLine: true,
        );
      }

      // Lookbehind-behind-lookahead: \b\uDC00 (unicode: true).
      final bTrail = _compileSingle(r'\b\uDC00', unicode: true);
      _expectMatchesDartRegExp(
        bTrail.ir,
        r'\b\uDC00',
        'a\uDC00',
        start: 1,
        unicode: true,
      );
      _expectMatchesDartRegExp(
        bTrail.ir,
        r'\b\uDC00',
        '\uD83D\uDC00',
        start: 1,
        unicode: true,
      );
      expect(
        interpretScannerIr(
          bTrail.ir,
          '\uD83D\uDC00',
          1,
          stickySurrogateStepBack: false,
        ),
        isNull,
      );

      // Sticky surrogate step-back at mid-surrogate offset.
      final dotCompiled = _compileSingle(r'.', unicode: true);
      _expectMatchesDartRegExp(
        dotCompiled.ir,
        r'.',
        '\u{1F600}',
        start: 1,
        unicode: true,
      );
    });

    test('mixed-flag \\b treats interior U+017F / U+212A distinctly per rule', () {
      // Rule 0 (caseSensitive: true):  `x.\b!` -> after ſ (non-word in ASCII),
      //   '!' is non-word, so `\b` is FALSE!
      // Rule 1 (caseSensitive: false): `x.\b!` -> after ſ (word in /iu),
      //   '!' is non-word, so `\b` is TRUE!
      // Rule 2 (caseSensitive: true):  `x.\B!` -> after ſ (non-word in ASCII),
      //   '!' is non-word, so `\B` is TRUE!
      final mixed = _compileRules(
        const <_RuleInput>[
          _RuleInput('cs_wb', r'x.\b!', caseSensitive: true),
          _RuleInput('ic_wb', r'x.\b!', caseSensitive: false),
          _RuleInput('cs_nwb', r'x.\B!', caseSensitive: true),
        ],
        unicode: true,
        matchPolicy: MatchPolicy.longestMatch,
      );
      expect(mixed.tdfa.unicodeIgnoreCaseWordBoundary, isTrue);

      // After ASCII word 'a' before '!': Rule 0 (`cs_wb`) wins by priority!
      final mAscii = interpretScannerIr(mixed.ir, 'xa!', 0);
      expect(mAscii?.ruleId, 0);
      expect(mAscii?.end, 3);

      // After interior U+017F (ſ) before '!': Rule 0 (`cs_wb`) MUST FAIL,
      // while Rule 1 (`ic_wb`) SUCCEEDS!
      final mLongS = interpretScannerIr(mixed.ir, 'x\u017f!', 0);
      expect(mLongS?.ruleId, 1);
      expect(mLongS?.end, 3);

      // After interior U+212A (K) before '!': Rule 0 (`cs_wb`) MUST FAIL,
      // while Rule 1 (`ic_wb`) SUCCEEDS!
      final mKelvin = interpretScannerIr(mixed.ir, 'x\u212a!', 0);
      expect(mKelvin?.ruleId, 1);
      expect(mKelvin?.end, 3);

      // After interior non-word '-' before '!': Rules 0 & 1 fail; Rule 2 (`cs_nwb`) wins!
      final mDash = interpretScannerIr(mixed.ir, 'x-!', 0);
      expect(mDash?.ruleId, 2);
      expect(mDash?.end, 3);

      // Reverse order: verify `cs_nwb` wins over `ic_wb` on interior U+017F
      // when `cs_nwb` is declared first, proving BOTH rules evaluate exact
      // interior word-boundary semantics simultaneously!
      final mixedRev = _compileRules(
        const <_RuleInput>[
          _RuleInput('cs_nwb', r'x.\B!', caseSensitive: true),
          _RuleInput('ic_wb', r'x.\b!', caseSensitive: false),
        ],
        unicode: true,
        matchPolicy: MatchPolicy.longestMatch,
      );
      expect(interpretScannerIr(mixedRev.ir, 'x\u017f!', 0)?.ruleId, 0);
      expect(interpretScannerIr(mixedRev.ir, 'xa!', 0)?.ruleId, 1);
    });
  });

  group('determinize.dart — 3-site acceptance promotion', () {
    test(
      'promotes foo\\b|foo unconditionally while keeping (foo)\\b|(foo) lookahead',
      () {
        // foo\b|foo: same ruleId (0) and same tagCmd (0) across all ec -> promoted!
        final promoted = _compileSingle(r'foo\b|foo');
        final acceptStates = promoted.tdfa.states
            .where((s) => s.acceptRule == 0)
            .toList();
        expect(acceptStates, isNotEmpty);
        for (final s in promoted.tdfa.states) {
          if (s.acceptRule != null) {
            expect(s.eofAcceptRule, s.acceptRule);
            expect(s.eofTagCmd, s.finalTagCmd);
            for (final t in s.transitions) {
              expect(t.lookaheadAcceptRule, isNull);
            }
          }
        }
        for (final input in <String>['foo', 'foo ', 'foox']) {
          _expectMatchesDartRegExp(promoted.ir, r'foo\b|foo', input);
        }

        // (foo)\b|(foo): same ruleId (0), DISTINCT tagCmdId -> NOT promoted!
        final notPromoted = _compileSingle(r'(foo)\b|(foo)');
        expect(
          notPromoted.tdfa.states.where((s) => s.acceptRule != null),
          isEmpty,
        );
        expect(
          notPromoted.tdfa.states.any(
            (s) =>
                s.eofAcceptRule == 0 &&
                s.transitions.any((t) => t.lookaheadAcceptRule == 0),
          ),
          isTrue,
        );
        for (final input in <String>['foo', 'foo ', 'foox']) {
          _expectMatchesDartRegExp(notPromoted.ir, r'(foo)\b|(foo)', input);
        }
      },
    );

    test(
      'dead lookahead arcs (foo\$, foo\\b) and live lookahead arcs (foo\\b|foobar, a\\b y|a)',
      () {
        // foo$ -> eofAcceptRule == 0, no lookahead arcs on non-EOF.
        final endOnly = _compileSingle(r'foo$');
        expect(
          endOnly.tdfa.states.any(
            (s) => s.acceptRule == null && s.eofAcceptRule == 0,
          ),
          isTrue,
        );
        _expectMatchesDartRegExp(endOnly.ir, r'foo$', 'foo');
        _expectMatchesDartRegExp(endOnly.ir, r'foo$', 'foox');

        // foo\b -> dead lookahead arcs (to == null, tagCmd == 0, lookaheadAcceptRule == 0)
        // on non-word classes + eofAcceptRule == 0.
        final wbOnly = _compileSingle(r'foo\b');
        expect(
          wbOnly.tdfa.states.any(
            (s) =>
                s.acceptRule == null &&
                s.eofAcceptRule == 0 &&
                s.transitions.any(
                  (t) =>
                      t.to == null &&
                      t.tagCmd == 0 &&
                      t.lookaheadAcceptRule == 0,
                ),
          ),
          isTrue,
        );
        for (final input in <String>['foo', 'foo ', 'foox']) {
          _expectMatchesDartRegExp(wbOnly.ir, r'foo\b', input);
        }

        // foo\b|foobar -> live 'b' arc AND lookaheadAcceptRule on non-word/EOF.
        final wbOrLong = _compileSingle(r'foo\b|foobar');
        for (final input in <String>[
          'foo',
          'foo ',
          'foobar',
          'foobaz',
          'foox',
        ]) {
          _expectMatchesDartRegExp(wbOrLong.ir, r'foo\b|foobar', input);
        }

        // a\b y|a -> promoted unconditional accept with live ' ' arc and saveMarker.
        final aSpaceY = _compileSingle(r'a\b y|a');
        expect(
          aSpaceY.ir.states.any(
            (s) =>
                s.acceptRule == 0 &&
                s.saveMarker &&
                s.transitions.any((t) => t.to != null),
          ),
          isTrue,
        );
        for (final input in <String>['a', 'a ', 'a y', 'a x', 'ay']) {
          _expectMatchesDartRegExp(aSpaceY.ir, r'a\b y|a', input);
        }
      },
    );
  });

  group('determinize.dart — longestMatch, tie-breaking & Tier-1 > Tier-2', () {
    test('multi-rule longestMatch keyword vs identifier and tie-breaking', () {
      final lexer = _compileRules(
        const <_RuleInput>[
          _RuleInput('kw_if', 'if', isLiteral: true),
          _RuleInput('ident', r'[a-zA-Z_][a-zA-Z0-9_]*'),
          _RuleInput('number', r'[0-9]+'),
        ],
        matchPolicy: MatchPolicy.longestMatch,
      );

      final m1 = interpretScannerIr(lexer.ir, 'if ', 0);
      expect(m1?.ruleId, 0);
      expect(m1?.end, 2);

      final m2 = interpretScannerIr(lexer.ir, 'ifdef ', 0);
      expect(m2?.ruleId, 1);
      expect(m2?.end, 5);

      final m3 = interpretScannerIr(lexer.ir, '420', 0);
      expect(m3?.ruleId, 2);
      expect(m3?.end, 3);
    });

    test('leftmostFirst vs longestMatch divergence on a(?:bc)?|ab', () {
      final lm = _compileSingle(
        r'a(?:bc)?|ab',
        matchPolicy: MatchPolicy.longestMatch,
      );
      final lf = _compileSingle(
        r'a(?:bc)?|ab',
        matchPolicy: MatchPolicy.leftmostFirst,
      );
      expect(interpretScannerIr(lf.ir, 'ab', 0)?.end, 1);
      expect(interpretScannerIr(lm.ir, 'ab', 0)?.end, 2);
      _expectMatchesDartRegExp(lf.ir, r'a(?:bc)?|ab', 'ab');
      _expectMatchesDartRegExp(lf.ir, r'a(?:bc)?|ab', 'abc');
    });

    test(
      'Tier-1 > Tier-2 lookahead resolution in multi-rule & single-rule longestMatch',
      () {
        // Multi-rule: Rule 0 `a(?=bc)` (effective end 1, Tier 2 at pos 3) vs
        // Rule 1 `abc` (effective end 3, Tier 1 at pos 3) -> Rule 1 MUST win!
        final multiTier = _compileRules(
          const <_RuleInput>[
            _RuleInput('la', r'a(?=bc)'),
            _RuleInput('full', r'abc'),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        );
        final mFull = interpretScannerIr(multiTier.ir, 'abc', 0);
        expect(mFull?.ruleId, 1);
        expect(mFull?.end, 3);

        // Multi-rule: Rule 0 `a(?=bc)` (effective end 1) vs Rule 1 `ab` (effective end 2)
        // -> runtime useEffectiveEnd preserves Rule 1 [0..2] over Rule 0 [0..1]!
        final multiPrefix = _compileRules(
          const <_RuleInput>[
            _RuleInput('la', r'a(?=bc)'),
            _RuleInput('ab', r'ab'),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        );
        final mAb = interpretScannerIr(multiPrefix.ir, 'abc', 0);
        expect(mAb?.ruleId, 1);
        expect(mAb?.end, 2);

        // Multi-rule equal effective end tie-break: Rule 0 `a(?=bc)` vs Rule 1 `a`
        // on 'abc' -> both have effective end 1, Rule 0 wins by declaration order!
        final multiTie = _compileRules(
          const <_RuleInput>[
            _RuleInput('la', r'a(?=bc)'),
            _RuleInput('a', r'a'),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        );
        final mTie = interpretScannerIr(multiTie.ir, 'abc', 0);
        expect(mTie?.ruleId, 0);
        expect(mTie?.end, 1);
        final mFallback = interpretScannerIr(multiTie.ir, 'ax', 0);
        expect(mFallback?.ruleId, 1);
        expect(mFallback?.end, 1);

        // Single-rule `a(?=bc)|abc` under longestMatch -> Tier-1 `abc` beats Tier-2
        // `a(?=bc)` at Fin(0) (tests the FinState closStamp exception!).
        final singleTier = _compileSingle(
          r'a(?=bc)|abc',
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(interpretScannerIr(singleTier.ir, 'abc', 0)?.end, 3);

        // Single-rule `a(?=b*)|ab`: longestMatch -> [0..2], leftmostFirst -> [0..1].
        final laStarLm = _compileSingle(
          r'a(?=b*)|ab',
          matchPolicy: MatchPolicy.longestMatch,
        );
        final laStarLf = _compileSingle(
          r'a(?=b*)|ab',
          matchPolicy: MatchPolicy.leftmostFirst,
        );
        expect(interpretScannerIr(laStarLm.ir, 'ab', 0)?.end, 2);
        expect(interpretScannerIr(laStarLf.ir, 'ab', 0)?.end, 1);
        _expectMatchesDartRegExp(laStarLf.ir, r'a(?=b*)|ab', 'ab');
      },
    );
  });

  group('determinize.dart — parallel copies, cycles, pre-fallback & bounds', () {
    test('DAG copy chains, Copy-before-SetPos & 2-/3-cycle swap loops vs RegExp', () {
      // Binary alphabet patterns tested exhaustively on ALL 127 strings of len 0..6.
      const binaryPatterns = <String>[
        r'((a)(b)|(b)(a))*',
        r'(a|b)*(a)(b)?',
        r'(?:(a)|(b))+(a|b)',
        r'((a)|b)*',
        r'((a)(b)|(b)(a))+',
        r'(a|b)*(a)(b)(a|b)',
      ];
      final binaryInputs = _allStrings(const <String>['a', 'b'], 6).toList();
      var sawTransitionCopy = false;

      for (final pattern in binaryPatterns) {
        final compiled = _compileSingle(
          pattern,
          matchPolicy: MatchPolicy.leftmostFirst,
        );
        for (final s in compiled.tdfa.states) {
          for (final t in s.transitions) {
            if (compiled.tdfa.tagCommands[t.tagCmd].any(
              (op) => op.op == IrTagOpKind.copy,
            )) {
              sawTransitionCopy = true;
            }
          }
        }
        for (final input in binaryInputs) {
          _expectMatchesDartRegExp(compiled.ir, pattern, input);
        }
      }
      expect(
        sawTransitionCopy,
        isTrue,
        reason: 'At least one pattern must emit transition Copy ops',
      );

      // Ternary alphabet patterns exercising 3-way permutation / copy cycles
      // across all 364 strings of length 0..5.
      const ternaryPatterns = <String>[
        r'((a)(b)(c)|(b)(c)(a)|(c)(a)(b))*',
        r'(?:(a)(b)|(b)(a)|c)+',
        r'(?:(a)(b)(c)|(c)(b)(a)|a|b|c)*',
      ];
      final ternaryInputs = _allStrings(
        const <String>['a', 'b', 'c'],
        5,
      ).toList();
      for (final pattern in ternaryPatterns) {
        final compiled = _compileSingle(
          pattern,
          matchPolicy: MatchPolicy.leftmostFirst,
        );
        for (final input in ternaryInputs) {
          _expectMatchesDartRegExp(compiled.ir, pattern, input);
        }
      }

      // Verify multi-branch loop patterns with competing capture histories
      // against live dart:core RegExp.
      const loop2Pattern = r'a?(a)(?:a|c)(?:cc)*d';
      final loop2 = _compileSingle(
        loop2Pattern,
        matchPolicy: MatchPolicy.leftmostFirst,
      );
      for (var cCount = 0; cCount <= 8; cCount++) {
        final cs = 'c' * cCount;
        _expectMatchesDartRegExp(loop2.ir, loop2Pattern, 'aa${cs}d');
        _expectMatchesDartRegExp(loop2.ir, loop2Pattern, 'a${cs}d');
      }

      const loop3Pattern = r'a{0,2}(a)(?:aa|ac|cc)(?:ccc)*d';
      final loop3 = _compileSingle(
        loop3Pattern,
        matchPolicy: MatchPolicy.leftmostFirst,
      );
      for (var cCount = 0; cCount <= 10; cCount++) {
        final cs = 'c' * cCount;
        _expectMatchesDartRegExp(loop3.ir, loop3Pattern, 'aaa${cs}d');
        _expectMatchesDartRegExp(loop3.ir, loop3Pattern, 'aa${cs}d');
        _expectMatchesDartRegExp(loop3.ir, loop3Pattern, 'a${cs}d');
      }

      // Deterministically exercise genuine 2-cycle (`r1 <-> r2`) and 3-cycle
      // (`r1 -> r2 -> r3 -> r1`) simultaneous register swaps in
      // `_lowerParallelAssign`, verifying `_cycleTempReg` emission AND exact
      // runtime capture outputs on every branch.
      bool hasCycleBreakerTemp(Tdfa tdfa) {
        for (final cmd in tdfa.tagCommands) {
          final written = <int>{};
          for (final op in cmd) {
            if (op.op == IrTagOpKind.copy) {
              if (written.contains(op.src)) {
                return true;
              }
              written.add(op.dst);
            }
          }
        }
        return false;
      }

      // 2-cycle TNFA: after 'aa', prio 0 holds r1 (pos 1) -> x->P,
      // prio 1 holds r0 (pos 0) -> x->Q | y->P, prio 2 holds r1 (pos 1) -> y->Q.
      // Transition 'x' creates T=[(P, r1), (Q, r0)]; transition 'y' lands on T
      // with [(P, r0), (Q, r1)] forcing a pure 2-cycle swap `r1 <-> r0`.
      {
        final alpha = partitionAlphabet(
          <LoweredNode>[
            lowerRegexToUtf16(
              parseRegex(r'a|x|y|p|q'),
              unicode: true,
              caseSensitive: true,
              dotAll: false,
            ),
          ],
          unicode: true,
        );
        Int32List cl(String ch) => Int32List.fromList(<int>[
          alpha.classOf(ch.codeUnitAt(0)),
        ]);
        var nextId = 0;
        final states = <TnfaState>[];
        T add<T extends TnfaState>(T s) {
          states.add(s);
          return s;
        }

        final fin = add(TnfaFin(nextId++, ruleId: 0));
        final pRan = add(TnfaRan(nextId++, classes: cl('p'), out: fin));
        final qRan = add(TnfaRan(nextId++, classes: cl('q'), out: fin));

        final aX = add(TnfaRan(nextId++, classes: cl('x'), out: pRan));
        final a2 = add(TnfaRan(nextId++, classes: cl('a'), out: aX));
        final aTag = add(
          TnfaTag(nextId++, tagId: 0, isNegative: false, out: a2),
        );
        final a1 = add(TnfaRan(nextId++, classes: cl('a'), out: aTag));

        final bX = add(TnfaRan(nextId++, classes: cl('x'), out: qRan));
        final bY = add(TnfaRan(nextId++, classes: cl('y'), out: pRan));
        final bAlt = add(TnfaAlt(nextId++, out1: bX, out2: bY));
        final b2 = add(TnfaRan(nextId++, classes: cl('a'), out: bAlt));
        final b1 = add(TnfaRan(nextId++, classes: cl('a'), out: b2));
        final bTag = add(
          TnfaTag(nextId++, tagId: 0, isNegative: false, out: b1),
        );

        final cY = add(TnfaRan(nextId++, classes: cl('y'), out: qRan));
        final c2 = add(TnfaRan(nextId++, classes: cl('a'), out: cY));
        final cTag = add(
          TnfaTag(nextId++, tagId: 0, isNegative: false, out: c2),
        );
        final c1 = add(TnfaRan(nextId++, classes: cl('a'), out: cTag));

        final altBC = add(TnfaAlt(nextId++, out1: bTag, out2: c1));
        final start = add(TnfaAlt(nextId++, out1: a1, out2: altBC));

        final tnfa = Tnfa(
          alphabet: alpha,
          rules: <TnfaRule>[
            TnfaRule(
              id: 0,
              name: 'cycle2',
              captures: const <TnfaCaptureInfo>[
                TnfaCaptureInfo(group: 1, name: null, startTag: 0, endTag: 0),
              ],
              tagOffset: 0,
              tagCount: 1,
              finStateId: fin.id,
            ),
          ],
          tags: const <TnfaTagInfo>[
            TnfaTagInfo(
              id: 0,
              ruleId: 0,
              kind: TnfaTagKind.captureStart,
              groupIndex: 1,
            ),
          ],
          states: states,
          start: start,
          ruleStarts: <TnfaState?>[start],
          hasAnyAssertion: false,
          hasLookbehindAssertion: false,
          hasLookaheadAssertion: false,
          hasStartOfInputOrLine: false,
          hasMultiLineStart: false,
          hasAsciiWordBoundary: false,
          hasUnicodeIgnoreCaseWordBoundary: false,
          hasLoneTrailSurrogateGuard: false,
        );
        final tdfa = determinizeTnfa(
          tnfa,
          unicode: true,
          matchPolicy: MatchPolicy.leftmostFirst,
        );
        expect(
          hasCycleBreakerTemp(tdfa),
          isTrue,
          reason: '2-cycle TNFA must trigger cycle-breaker temp register',
        );
        final ir = tdfa.toScannerIr();
        ir.validate();
        // 'aaxp': branch A (tag=1); 'aaxq': branch B (tag=0);
        // 'aayp': branch B (tag=0); 'aayq': branch C (tag=1).
        expect(interpretScannerIr(ir, 'aaxp', 0)?.captures, const <(int, int)?>[
          (1, 1),
        ]);
        expect(interpretScannerIr(ir, 'aaxq', 0)?.captures, const <(int, int)?>[
          (0, 0),
        ]);
        expect(interpretScannerIr(ir, 'aayp', 0)?.captures, const <(int, int)?>[
          (0, 0),
        ]);
        expect(interpretScannerIr(ir, 'aayq', 0)?.captures, const <(int, int)?>[
          (1, 1),
        ]);
      }

      // 3-cycle TNFA: after 'aaa', interleaved registers
      // [r2(pos2), r1(pos1), r0(pos0), r2(pos2)] map:
      //   on 'x': P<-r2, Q<-r1, R<-r0  (target state T, xRegs=[r2, r1, r0])
      //   on 'y': P<-r1, Q<-r0, R<-r2  (hits T, pure 3-cycle r2<-r1<-r0<-r2!).
      {
        final alpha = partitionAlphabet(
          <LoweredNode>[
            lowerRegexToUtf16(
              parseRegex(r'a|x|y|p|q|r'),
              unicode: true,
              caseSensitive: true,
              dotAll: false,
            ),
          ],
          unicode: true,
        );
        Int32List cl(String ch) => Int32List.fromList(<int>[
          alpha.classOf(ch.codeUnitAt(0)),
        ]);
        var nextId = 0;
        final states = <TnfaState>[];
        T add<T extends TnfaState>(T s) {
          states.add(s);
          return s;
        }

        final fin = add(TnfaFin(nextId++, ruleId: 0));
        final pRan = add(TnfaRan(nextId++, classes: cl('p'), out: fin));
        final qRan = add(TnfaRan(nextId++, classes: cl('q'), out: fin));
        final rRan = add(TnfaRan(nextId++, classes: cl('r'), out: fin));

        // Branch 0: pos 2 -> x->P
        final b0x = add(TnfaRan(nextId++, classes: cl('x'), out: pRan));
        final b0a3 = add(TnfaRan(nextId++, classes: cl('a'), out: b0x));
        final b0t = add(
          TnfaTag(nextId++, tagId: 0, isNegative: false, out: b0a3),
        );
        final b0a2 = add(TnfaRan(nextId++, classes: cl('a'), out: b0t));
        final b0a1 = add(TnfaRan(nextId++, classes: cl('a'), out: b0a2));

        // Branch 1: pos 1 -> x->Q | y->P
        final b1x = add(TnfaRan(nextId++, classes: cl('x'), out: qRan));
        final b1y = add(TnfaRan(nextId++, classes: cl('y'), out: pRan));
        final b1alt = add(TnfaAlt(nextId++, out1: b1x, out2: b1y));
        final b1a3 = add(TnfaRan(nextId++, classes: cl('a'), out: b1alt));
        final b1a2 = add(TnfaRan(nextId++, classes: cl('a'), out: b1a3));
        final b1t = add(
          TnfaTag(nextId++, tagId: 0, isNegative: false, out: b1a2),
        );
        final b1a1 = add(TnfaRan(nextId++, classes: cl('a'), out: b1t));

        // Branch 2: pos 0 -> x->R | y->Q
        final b2x = add(TnfaRan(nextId++, classes: cl('x'), out: rRan));
        final b2y = add(TnfaRan(nextId++, classes: cl('y'), out: qRan));
        final b2alt = add(TnfaAlt(nextId++, out1: b2x, out2: b2y));
        final b2a3 = add(TnfaRan(nextId++, classes: cl('a'), out: b2alt));
        final b2a2 = add(TnfaRan(nextId++, classes: cl('a'), out: b2a3));
        final b2a1 = add(TnfaRan(nextId++, classes: cl('a'), out: b2a2));
        final b2t = add(
          TnfaTag(nextId++, tagId: 0, isNegative: false, out: b2a1),
        );

        // Branch 3: pos 2 -> y->R (shares r2 with Branch 0!)
        final b3y = add(TnfaRan(nextId++, classes: cl('y'), out: rRan));
        final b3a3 = add(TnfaRan(nextId++, classes: cl('a'), out: b3y));
        final b3t = add(
          TnfaTag(nextId++, tagId: 0, isNegative: false, out: b3a3),
        );
        final b3a2 = add(TnfaRan(nextId++, classes: cl('a'), out: b3t));
        final b3a1 = add(TnfaRan(nextId++, classes: cl('a'), out: b3a2));

        final alt23 = add(TnfaAlt(nextId++, out1: b2t, out2: b3a1));
        final alt123 = add(TnfaAlt(nextId++, out1: b1a1, out2: alt23));
        final start = add(TnfaAlt(nextId++, out1: b0a1, out2: alt123));

        final tnfa = Tnfa(
          alphabet: alpha,
          rules: <TnfaRule>[
            TnfaRule(
              id: 0,
              name: 'cycle3',
              captures: const <TnfaCaptureInfo>[
                TnfaCaptureInfo(group: 1, name: null, startTag: 0, endTag: 0),
              ],
              tagOffset: 0,
              tagCount: 1,
              finStateId: fin.id,
            ),
          ],
          tags: const <TnfaTagInfo>[
            TnfaTagInfo(
              id: 0,
              ruleId: 0,
              kind: TnfaTagKind.captureStart,
              groupIndex: 1,
            ),
          ],
          states: states,
          start: start,
          ruleStarts: <TnfaState?>[start],
          hasAnyAssertion: false,
          hasLookbehindAssertion: false,
          hasLookaheadAssertion: false,
          hasStartOfInputOrLine: false,
          hasMultiLineStart: false,
          hasAsciiWordBoundary: false,
          hasUnicodeIgnoreCaseWordBoundary: false,
          hasLoneTrailSurrogateGuard: false,
        );
        final tdfa = determinizeTnfa(
          tnfa,
          unicode: true,
          matchPolicy: MatchPolicy.leftmostFirst,
        );
        expect(
          hasCycleBreakerTemp(tdfa),
          isTrue,
          reason: '3-cycle TNFA must trigger cycle-breaker temp register',
        );
        final ir = tdfa.toScannerIr();
        ir.validate();
        expect(
          interpretScannerIr(ir, 'aaaxp', 0)?.captures,
          const <(int, int)?>[(2, 2)],
        );
        expect(
          interpretScannerIr(ir, 'aaaxq', 0)?.captures,
          const <(int, int)?>[(1, 1)],
        );
        expect(
          interpretScannerIr(ir, 'aaaxr', 0)?.captures,
          const <(int, int)?>[(0, 0)],
        );
        expect(
          interpretScannerIr(ir, 'aaayp', 0)?.captures,
          const <(int, int)?>[(1, 1)],
        );
        expect(
          interpretScannerIr(ir, 'aaayq', 0)?.captures,
          const <(int, int)?>[(0, 0)],
        );
        expect(
          interpretScannerIr(ir, 'aaayr', 0)?.captures,
          const <(int, int)?>[(2, 2)],
        );
      }

      // Verify `((a)|b)*` keeps working regs strictly non-negative (zero SetNeg
      // on working regs; SetNeg only on OutRegs in finalTagCmd).
      final optCap = _compileSingle(r'((a)|b)*');
      final outCount = optCap.tdfa.outputRegisterCount;
      for (final s in optCap.tdfa.states) {
        for (final t in s.transitions) {
          for (final op in optCap.tdfa.tagCommands[t.tagCmd]) {
            expect(
              op.op,
              isNot(IrTagOpKind.setNeg),
              reason: 'Working transitions must never emit SetNeg',
            );
            expect(
              op.dst,
              greaterThanOrEqualTo(outCount),
              reason: 'Working transitions must never write OutRegs [0, T)',
            );
          }
        }
      }
      for (final input in const <String>['', 'a', 'ab', 'aba', 'b', 'bb']) {
        _expectMatchesDartRegExp(optCap.ir, r'((a)|b)*', input);
      }
    });

    test(
      'pre-fallback toScannerIr() is non-mutating and passes validate()',
      () {
        final c = _compileSingle(
          r'a+|ab',
          matchPolicy: MatchPolicy.longestMatch,
        );
        final tdfa = c.tdfa;
        expect(tdfa.fallbackAnalyzed, isFalse);
        expect(tdfa.fallthru, isNull);
        expect(tdfa.needsMarker, isFalse);
        for (final s in tdfa.states) {
          expect(s.saveMarker, isFalse);
        }

        final ir = tdfa.toScannerIr();
        ir.validate();
        expect(ir.needsMarker, isTrue);
        expect(ir.states.any((s) => s.saveMarker), isTrue);

        // Verify `toScannerIr()` did NOT mutate `tdfa`.
        expect(tdfa.fallbackAnalyzed, isFalse);
        expect(tdfa.fallthru, isNull);
        expect(tdfa.needsMarker, isFalse);
        for (final s in tdfa.states) {
          expect(s.saveMarker, isFalse);
        }
      },
    );

    test(
      'enforces maxTdfaStates exact boundary and rejects invalid bounds',
      () {
        final lowered = lowerRegexToUtf16(
          parseRegex(r'[ab]*a[ab]{12}'),
          unicode: true,
          caseSensitive: true,
          dotAll: false,
        );
        final alpha = partitionAlphabet(<LoweredNode>[lowered], unicode: true);
        final tnfa = buildScannerTnfa(
          <LoweredRule>[LoweredRule(id: 0, name: 'blowup', root: lowered)],
          alpha,
        );

        expect(
          () => determinizeTnfa(
            tnfa,
            unicode: true,
            matchPolicy: MatchPolicy.longestMatch,
            maxTdfaStates: 0,
          ),
          throwsRangeError,
        );
        expect(
          () => determinizeTnfa(
            tnfa,
            unicode: true,
            matchPolicy: MatchPolicy.longestMatch,
            maxTdfaStates: -5,
          ),
          throwsRangeError,
        );

        // Exponential DFA blowup pattern aborts synchronously at limit 50.
        expect(
          () => determinizeTnfa(
            tnfa,
            unicode: true,
            matchPolicy: MatchPolicy.longestMatch,
            maxTdfaStates: 50,
          ),
          throwsA(isA<ScannerCompileException>()),
        );

        // Exact boundary test on a small pattern.
        final smallLowered = lowerRegexToUtf16(
          parseRegex(r'abcd'),
          unicode: true,
          caseSensitive: true,
          dotAll: false,
        );
        final smallAlpha = partitionAlphabet(
          <LoweredNode>[smallLowered],
          unicode: true,
        );
        final smallTnfa = buildScannerTnfa(
          <LoweredRule>[LoweredRule(id: 0, name: 'small', root: smallLowered)],
          smallAlpha,
        );
        final exact = determinizeTnfa(
          smallTnfa,
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
        );
        final exactStates = exact.states.length;

        expect(
          determinizeTnfa(
            smallTnfa,
            unicode: true,
            matchPolicy: MatchPolicy.longestMatch,
            maxTdfaStates: exactStates,
          ).states.length,
          exactStates,
        );
        expect(
          () => determinizeTnfa(
            smallTnfa,
            unicode: true,
            matchPolicy: MatchPolicy.longestMatch,
            maxTdfaStates: exactStates - 1,
          ),
          throwsA(isA<ScannerCompileException>()),
        );
      },
    );

    test(
      'preserves captures and @matchEnd when TnfaAlt fans out aliased tvers '
      'across temp-to-perm remapping (single-rule & multi-rule)',
      () {
        // Minimal C1-C8 counterexamples (single-rule leftmostFirst) verified
        // against both live dart:core RegExp and exact integer capture bounds.
        final c1 = _compileSingle(r'a(b)^|(a)b+', unicode: false);
        _expectMatchesDartRegExp(c1.ir, r'a(b)^|(a)b+', 'ab', unicode: false);
        expect(
          interpretScannerIr(c1.ir, 'ab', 0),
          IrMatch(
            ruleId: 0,
            start: 0,
            end: 2,
            captures: const <(int, int)?>[null, (0, 1)],
          ),
        );

        final c2 = _compileSingle(r'(b){2}|(?=b*)', unicode: false);
        _expectMatchesDartRegExp(c2.ir, r'(b){2}|(?=b*)', 'b', unicode: false);
        expect(
          interpretScannerIr(c2.ir, 'b', 0),
          IrMatch(
            ruleId: 0,
            start: 0,
            end: 0,
            captures: const <(int, int)?>[null],
          ),
        );

        final c3 = _compileSingle(r'(?:a(b)^|a)(?=b+)', unicode: false);
        _expectMatchesDartRegExp(
          c3.ir,
          r'(?:a(b)^|a)(?=b+)',
          'abb',
          unicode: false,
        );
        expect(
          interpretScannerIr(c3.ir, 'abb', 0),
          IrMatch(
            ruleId: 0,
            start: 0,
            end: 1,
            captures: const <(int, int)?>[null],
          ),
        );

        final c4 = _compileSingle(r'(?:a(b)^|((a))(?:b)+)', unicode: false);
        _expectMatchesDartRegExp(
          c4.ir,
          r'(?:a(b)^|((a))(?:b)+)',
          'ab',
          unicode: false,
        );
        expect(
          interpretScannerIr(c4.ir, 'ab', 0),
          IrMatch(
            ruleId: 0,
            start: 0,
            end: 2,
            captures: const <(int, int)?>[null, (0, 1), (0, 1)],
          ),
        );

        // C5 (#723 /u)
        final c5 = _compileSingle(r'(((a){2})*)(?=a(?:\W?))', unicode: true);
        _expectMatchesDartRegExp(
          c5.ir,
          r'(((a){2})*)(?=a(?:\W?))',
          'aabb',
          start: 1,
          unicode: true,
        );
        expect(
          interpretScannerIr(c5.ir, 'aabb', 1),
          IrMatch(
            ruleId: 0,
            start: 1,
            end: 1,
            captures: const <(int, int)?>[(1, 1), null, null],
          ),
        );

        // C6 (#305 /ui and non-unicode)
        final c6 = _compileSingle(
          r'(?:((.)|()\w){0,}\w)(?:\])?',
          unicode: true,
          caseSensitive: false,
        );
        _expectMatchesDartRegExp(
          c6.ir,
          r'(?:((.)|()\w){0,}\w)(?:\])?',
          'ab',
          unicode: true,
          caseSensitive: false,
        );
        expect(
          interpretScannerIr(c6.ir, 'ab', 0),
          IrMatch(
            ruleId: 0,
            start: 0,
            end: 2,
            captures: const <(int, int)?>[(0, 1), (0, 1), null],
          ),
        );

        // C7 (#515 /u)
        final c7 = _compileSingle(r'(?:((c)|)+^(?:[^]+))', unicode: true);
        _expectMatchesDartRegExp(
          c7.ir,
          r'(?:((c)|)+^(?:[^]+))',
          'c',
          unicode: true,
        );
        expect(
          interpretScannerIr(c7.ir, 'c', 0),
          IrMatch(
            ruleId: 0,
            start: 0,
            end: 1,
            captures: const <(int, int)?>[(0, 0), null],
          ),
        );

        // C8 (#1553 /ui)
        final c8 = _compileSingle(
          r'((( )[a]){2}|(\w?\W)+)',
          unicode: true,
          caseSensitive: false,
        );
        _expectMatchesDartRegExp(
          c8.ir,
          r'((( )[a]){2}|(\w?\W)+)',
          ' a ',
          unicode: true,
          caseSensitive: false,
        );
        expect(
          interpretScannerIr(c8.ir, ' a ', 0),
          IrMatch(
            ruleId: 0,
            start: 0,
            end: 3,
            captures: const <(int, int)?>[(0, 3), null, null, (1, 3)],
          ),
        );

        // Single-rule longestMatch cases.
        final singleLmLa = _compileSingle(
          r'(?:a(b)^|a)(?=b*)',
          unicode: false,
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          interpretScannerIr(singleLmLa.ir, 'ab', 0),
          IrMatch(
            ruleId: 0,
            start: 0,
            end: 1,
            captures: const <(int, int)?>[null],
          ),
        );

        final singleLmCap = _compileSingle(
          r'(?:a(b)^|(a)b+)',
          unicode: false,
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          interpretScannerIr(singleLmCap.ir, 'ab', 0),
          IrMatch(
            ruleId: 0,
            start: 0,
            end: 2,
            captures: const <(int, int)?>[null, (0, 1)],
          ),
        );

        // Multi-rule longestMatch cross-rule cases: Rule 0's dead capture must
        // never corrupt Rule 1's independent @matchEnd or capture register.
        final crossLa = _compileRules(
          const <_RuleInput>[
            _RuleInput('r0', r'a(b)^'),
            _RuleInput('r1', r'a(?=b*)'),
          ],
          unicode: false,
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          interpretScannerIr(crossLa.ir, 'ab', 0),
          IrMatch(ruleId: 1, start: 0, end: 1),
        );

        final crossCap = _compileRules(
          const <_RuleInput>[
            _RuleInput('r0', r'a(b)^'),
            _RuleInput('r1', r'(a)b+'),
          ],
          unicode: false,
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          interpretScannerIr(crossCap.ir, 'ab', 0),
          IrMatch(
            ruleId: 1,
            start: 0,
            end: 2,
            captures: const <(int, int)?>[(0, 1)],
          ),
        );
      },
    );

    test(
      'resolves competing Tier-2 multi-rule longestMatch trailing lookaheads '
      'by chronological @matchEnd rank across all 3 acceptance sites',
      () {
        // 1. Unconditional acceptRule site: a(?=bc) vs ab(?=c) on "abc"
        final acc = _compileRules(
          const <_RuleInput>[
            _RuleInput('r0', r'a(?=bc)'),
            _RuleInput('r1', r'ab(?=c)'),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          interpretScannerIr(acc.ir, 'abc', 0),
          IrMatch(ruleId: 1, start: 0, end: 2),
        );

        // 2. eofAcceptRule site: a(?=bc$) vs ab(?=c$) on "abc"
        final eof = _compileRules(
          const <_RuleInput>[
            _RuleInput('r0', r'a(?=bc$)'),
            _RuleInput('r1', r'ab(?=c$)'),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          interpretScannerIr(eof.ir, 'abc', 0),
          IrMatch(ruleId: 1, start: 0, end: 2),
        );
        expect(interpretScannerIr(eof.ir, 'abcd', 0), isNull);

        // 3. lookaheadAcceptRule (+ EOF) barrier site: a(?=bc\b) vs ab(?=c\b)
        final barrier = _compileRules(
          const <_RuleInput>[
            _RuleInput('r0', r'a(?=bc\b)'),
            _RuleInput('r1', r'ab(?=c\b)'),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          interpretScannerIr(barrier.ir, 'abc ', 0),
          IrMatch(ruleId: 1, start: 0, end: 2),
        );
        expect(
          interpretScannerIr(barrier.ir, 'abc!', 0),
          IrMatch(ruleId: 1, start: 0, end: 2),
        );
        expect(
          interpretScannerIr(barrier.ir, 'abc', 0),
          IrMatch(ruleId: 1, start: 0, end: 2),
        );
        expect(interpretScannerIr(barrier.ir, 'abcd', 0), isNull);

        // Mixed barrier + unconditional Tier-2 rules.
        final mixedBarrier = _compileRules(
          const <_RuleInput>[
            _RuleInput('r0', r'a(?=bc)'),
            _RuleInput('r1', r'ab(?=c\b)'),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          interpretScannerIr(mixedBarrier.ir, 'abc!', 0),
          IrMatch(ruleId: 1, start: 0, end: 2),
        );
        expect(
          interpretScannerIr(mixedBarrier.ir, 'abcd', 0),
          IrMatch(ruleId: 0, start: 0, end: 1),
        );

        // 4. Cyclic variable-length lookahead (verifies finite termination!).
        final cyclic = _compileRules(
          const <_RuleInput>[
            _RuleInput('r0', r'a+(?=a+b)'),
            _RuleInput('r1', r'a+(?=b)'),
          ],
          matchPolicy: MatchPolicy.longestMatch,
          maxTdfaStates: 50,
        );
        expect(cyclic.tdfa.states.length, lessThan(20));
        expect(
          interpretScannerIr(cyclic.ir, 'aaab', 0),
          IrMatch(ruleId: 1, start: 0, end: 3),
        );
        expect(
          interpretScannerIr(cyclic.ir, 'aaaaaaaab', 0),
          IrMatch(ruleId: 1, start: 0, end: 8),
        );

        // 5. Quantified lookahead: a(?=b+) vs ab(?=b) on "abb"
        final quantLa = _compileRules(
          const <_RuleInput>[
            _RuleInput('r0', r'a(?=b+)'),
            _RuleInput('r1', r'ab(?=b)'),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          interpretScannerIr(quantLa.ir, 'abb', 0),
          IrMatch(ruleId: 1, start: 0, end: 2),
        );

        // 6. Captures on prefix: (a)(?=bc) vs (ab)(?=c) on "abc"
        final prefixCap = _compileRules(
          const <_RuleInput>[
            _RuleInput('r0', r'(a)(?=bc)'),
            _RuleInput('r1', r'(ab)(?=c)'),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          interpretScannerIr(prefixCap.ir, 'abc', 0),
          IrMatch(
            ruleId: 1,
            start: 0,
            end: 2,
            captures: const <(int, int)?>[(0, 2)],
          ),
        );

        // 7. Variable-length Tier-2 swaps: [ab]*a(?=[abx]+) vs [ab]*b(?=[abx]+)
        final swaps = _compileRules(
          const <_RuleInput>[
            _RuleInput('r0', r'[ab]*a(?=[abx]+)'),
            _RuleInput('r1', r'[ab]*b(?=[abx]+)'),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          interpretScannerIr(swaps.ir, 'abx', 0),
          IrMatch(ruleId: 1, start: 0, end: 2),
        );
        expect(
          interpretScannerIr(swaps.ir, 'aabx', 0),
          IrMatch(ruleId: 1, start: 0, end: 3),
        );
        expect(
          interpretScannerIr(swaps.ir, 'aabbx', 0),
          IrMatch(ruleId: 1, start: 0, end: 4),
        );
        expect(
          interpretScannerIr(swaps.ir, 'bbaax', 0),
          IrMatch(ruleId: 0, start: 0, end: 4),
        );

        // 8. Fallback lookahead capture preservation:
        //    (a)(?=(b+)) vs (ab)(?=(b*)) on "abb" -> r1 with ["ab", "b"].
        final fallbackCap = _compileRules(
          const <_RuleInput>[
            _RuleInput('r0', r'(a)(?=(b+))'),
            _RuleInput('r1', r'(ab)(?=(b*))'),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          interpretScannerIr(fallbackCap.ir, 'abb', 0),
          IrMatch(
            ruleId: 1,
            start: 0,
            end: 2,
            captures: const <(int, int)?>[(0, 2), (2, 3)],
          ),
        );

        // 9. Equal-rank Tier-2 tie breaks by declaration order (rule 0 wins).
        final equalTie = _compileRules(
          const <_RuleInput>[
            _RuleInput('r0', r'ab(?=c)'),
            _RuleInput('r1', r'ab(?=c)'),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          interpretScannerIr(equalTie.ir, 'abc', 0),
          IrMatch(ruleId: 0, start: 0, end: 2),
        );

        final equalTieMultiStep = _compileRules(
          const <_RuleInput>[
            _RuleInput('r0', r'ab(?=cd)'),
            _RuleInput('r1', r'ab(?=cd)'),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          interpretScannerIr(equalTieMultiStep.ir, 'abcd', 0),
          IrMatch(ruleId: 0, start: 0, end: 2),
        );

        // 10. Lazy prefix lookahead: [a+?(?=a+b), z] on "aaab" -> r0 (0..2)
        // under longestMatch, and r0 (0..1) under leftmostFirst.
        final lazy = _compileRules(
          const <_RuleInput>[
            _RuleInput('r0', r'a+?(?=a+b)'),
            _RuleInput('r1', r'z'),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          interpretScannerIr(lazy.ir, 'aaab', 0),
          IrMatch(ruleId: 0, start: 0, end: 2),
        );
        final lazyLeftmost = _compileRules(
          const <_RuleInput>[
            _RuleInput('r0', r'a+?(?=a+b)'),
            _RuleInput('r1', r'z'),
          ],
          matchPolicy: MatchPolicy.leftmostFirst,
        );
        expect(
          interpretScannerIr(lazyLeftmost.ir, 'aaab', 0),
          IrMatch(ruleId: 0, start: 0, end: 1),
        );

        // Verify working-register non-negativity and non-mutating toScannerIr()
        // on rank-tracked TDFAs.
        for (final compiled in <_CompiledPipeline>[
          acc,
          eof,
          barrier,
          cyclic,
          swaps,
          fallbackCap,
        ]) {
          final outCount = compiled.tdfa.outputRegisterCount;
          for (final s in compiled.tdfa.states) {
            for (final t in s.transitions) {
              for (final op in compiled.tdfa.tagCommands[t.tagCmd]) {
                expect(op.op, isNot(IrTagOpKind.setNeg));
                expect(op.dst, greaterThanOrEqualTo(outCount));
              }
            }
          }
          final snapFallback = compiled.tdfa.fallbackAnalyzed;
          final snapNeeds = compiled.tdfa.needsMarker;
          final ir2 = compiled.tdfa.toScannerIr();
          ir2.validate();
          expect(compiled.tdfa.fallbackAnalyzed, snapFallback);
          expect(compiled.tdfa.needsMarker, snapNeeds);
        }
      },
    );
  });

  // =========================================================================
  // Part 2 (M3b): Fallback, Diagnostics, Minimization & Register Allocation
  // =========================================================================

  group('fallback.dart — 3-site fallthru, saveMarker & needsMarker', () {
    test('no-fallback scanner sets needsMarker=false and saveMarker=false', () {
      final res = _compileWithFallback(const <_RuleInput>[
        _RuleInput('ident', r'[a-z]+'),
        _RuleInput('num', r'[0-9]+'),
      ]);
      expect(res.fallback.needsMarker, isFalse);
      expect(res.tdfa.needsMarker, isFalse);
      expect(res.tdfa.fallbackAnalyzed, isTrue);
      for (final s in res.tdfa.states) {
        expect(s.saveMarker, isFalse);
      }
      expect(
        interpretScannerIr(res.ir, 'abc123', 0),
        IrMatch(ruleId: 0, start: 0, end: 3),
      );
      expect(
        interpretScannerIr(res.ir, 'abc123', 3),
        IrMatch(ruleId: 1, start: 3, end: 6),
      );
    });

    test('state-level fallback sets saveMarker and fallthru accurately', () {
      final res = _compileWithFallback(const <_RuleInput>[
        _RuleInput('num', r'\d+(\.\d+)?([eE][+-]?\d+)?'),
      ]);
      expect(res.fallback.needsMarker, isTrue);
      expect(res.tdfa.needsMarker, isTrue);
      expect(res.tdfa.fallbackAnalyzed, isTrue);

      // Walk '1', 'e', '+' from startOfInput.
      final s0 = res.tdfa.startStates.startOfInput;
      final c1 = res.alphabet.classOf(0x31); // '1'
      final ce = res.alphabet.classOf(0x65); // 'e'
      final cp = res.alphabet.classOf(0x2B); // '+'
      final s1 = res.tdfa.states[s0].transitionFor(c1)!.to!;
      final sE = res.tdfa.states[s1].transitionFor(ce)!.to!;
      final sPlus = res.tdfa.states[sE].transitionFor(cp)!.to!;

      expect(res.tdfa.states[s1].acceptRule, 0);
      expect(res.tdfa.states[s1].saveMarker, isTrue);
      expect(res.fallback.fallthru[sE], isTrue);
      expect(res.fallback.fallthru[sPlus], isTrue);

      expect(
        interpretScannerIr(res.ir, '123e+', 0),
        IrMatch(
          ruleId: 0,
          start: 0,
          end: 3,
          captures: const <(int, int)?>[null, null],
        ),
      );
      expect(
        interpretScannerIr(res.ir, '123e+4', 0),
        IrMatch(
          ruleId: 0,
          start: 0,
          end: 6,
          captures: const <(int, int)?>[null, (3, 6)],
        ),
      );
    });

    test('lookahead-only transition fallback sets needsMarker without '
        'state saveMarker', () {
      final wb = _compileWithFallback(const <_RuleInput>[
        _RuleInput('foo', r'foo\b(?:\s+\d+)?'),
      ]);
      // Every state has saveMarker == false (since 'foo' accepts only via
      // lookaheadAcceptRule on \s / non-word or eofAcceptRule), yet
      // needsMarker MUST be true because the space transition has both
      // lookaheadAcceptRule != null and to != null with fallthru[to] == true.
      for (final s in wb.tdfa.states) {
        expect(s.saveMarker, isFalse);
      }
      expect(wb.fallback.needsMarker, isTrue);
      expect(
        interpretScannerIr(wb.ir, 'foo   bar', 0),
        IrMatch(ruleId: 0, start: 0, end: 3),
      );
      expect(
        interpretScannerIr(wb.ir, 'foo   42', 0),
        IrMatch(ruleId: 0, start: 0, end: 8),
      );

      final ml = _compileWithFallback(const <_RuleInput>[
        _RuleInput('a', r'a$(?:\nb)?', multiLine: true),
      ]);
      for (final s in ml.tdfa.states) {
        expect(s.saveMarker, isFalse);
      }
      expect(ml.fallback.needsMarker, isTrue);
      expect(
        interpretScannerIr(ml.ir, 'a\nx', 0),
        IrMatch(ruleId: 0, start: 0, end: 1),
      );
      expect(
        interpretScannerIr(ml.ir, 'a\nb', 0),
        IrMatch(ruleId: 0, start: 0, end: 3),
      );
    });

    test('omitted pure dead arc marks fallthru=true (a\$ and [a, ab\$])', () {
      final single = _compileWithFallback(const <_RuleInput>[
        _RuleInput('aEof', r'a$'),
      ]);
      final s0 = single.tdfa.startStates.startOfInput;
      final sA = single.tdfa.states[s0]
          .transitionFor(single.alphabet.classOf(0x61))!
          .to!;
      expect(single.tdfa.states[sA].acceptRule, isNull);
      expect(single.tdfa.states[sA].eofAcceptRule, 0);
      expect(single.tdfa.states[sA].transitions, isEmpty);
      expect(single.fallback.fallthru[sA], isTrue);

      final multi = _compileWithFallback(const <_RuleInput>[
        _RuleInput('a', r'a'),
        _RuleInput('abEof', r'ab$'),
      ]);
      expect(multi.fallback.needsMarker, isTrue);
      expect(
        interpretScannerIr(multi.ir, 'abx', 0),
        IrMatch(ruleId: 0, start: 0, end: 1),
      );
      expect(
        interpretScannerIr(multi.ir, 'ab', 0),
        IrMatch(ruleId: 1, start: 0, end: 2),
      );
    });

    test(
      'Decision #4 EOF non-double-execution invariant holds on a\$ + a/ab',
      () {
        for (final rules in const <List<_RuleInput>>[
          <_RuleInput>[_RuleInput('aEof', r'a$'), _RuleInput('a', r'a')],
          <_RuleInput>[_RuleInput('a', r'a'), _RuleInput('aEof', r'a$')],
          <_RuleInput>[
            _RuleInput('ab', r'ab'),
            _RuleInput('a', r'a'),
            _RuleInput('aEof', r'a$'),
          ],
        ]) {
          final res = _compileWithFallback(
            rules,
            checkShadowing: false,
          );
          for (final s in res.tdfa.states) {
            if (s.saveMarker) {
              expect(s.acceptRule, isNotNull);
              expect(s.eofAcceptRule, s.acceptRule);
              expect(s.eofTagCmd, s.finalTagCmd);
            }
          }
          res.ir.validate();
        }
      },
    );

    test(
      'unreachable synthetic state gets fallthru=false & saveMarker=false',
      () {
        final base = _compileRules(const <_RuleInput>[_RuleInput('a', r'a')]);
        final tdfa = base.tdfa;
        final deadId = tdfa.states.length;
        tdfa.states.add(
          TdfaState(
            id: deadId,
            acceptRule: 0,
            eofAcceptRule: 0,
            saveMarker: true,
          ),
        );
        final fb = analyzeFallbacksAndDiagnostics(tdfa);
        expect(fb.fallthru[deadId], isFalse);
        expect(tdfa.states[deadId].saveMarker, isFalse);
        tdfa.toScannerIr().validate();
      },
    );

    test('0-rule TDFA succeeds cleanly with needsMarker=false', () {
      final alphabet = _makeSimpleAlphabet(r'a');
      final tdfa = Tdfa(
        unicode: true,
        unicodeIgnoreCaseWordBoundary: false,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alphabet,
        rules: <TdfaRule>[],
        startStates: TdfaStartStates.uniform(0),
        registerCount: 0,
        outputRegisterCount: 0,
        needsMarker: true,
        tagCommands: <List<IrTagOp>>[const <IrTagOp>[]],
        states: <TdfaState>[TdfaState(id: 0)],
      );
      final fb = analyzeFallbacksAndDiagnostics(tdfa);
      expect(fb.needsMarker, isFalse);
      expect(fb.nonNullCaptureGroups, isEmpty);
      expect(tdfa.fallbackAnalyzed, isTrue);
      tdfa.toScannerIr().validate();
    });
  });

  group('fallback.dart & ir.dart — Decision #5 single-rule & multi-rule '
      'longestMatch lookahead', () {
    test('single-rule (?:ab|a)(?=|bc) and (?:a|ab)(?=|bc) under longestMatch '
        'vs leftmostFirst', () {
      final abFirstLongest = _compileWithFallback(
        const <_RuleInput>[_RuleInput('r0', r'(?:ab|a)(?=|bc)')],
        matchPolicy: MatchPolicy.longestMatch,
      );
      expect(abFirstLongest.fallback.needsMarker, isTrue);
      final s0 = abFirstLongest.tdfa.startStates.startOfInput;
      final cA = abFirstLongest.alphabet.classOf(0x61);
      final cB = abFirstLongest.alphabet.classOf(0x62);
      final cC = abFirstLongest.alphabet.classOf(0x63);
      final s1 = abFirstLongest.tdfa.states[s0].transitionFor(cA)!.to!;
      final s2 = abFirstLongest.tdfa.states[s1].transitionFor(cB)!.to!;
      final s3 = abFirstLongest.tdfa.states[s2].transitionFor(cC)!.to!;
      expect(abFirstLongest.tdfa.states[s2].saveMarker, isTrue);
      expect(abFirstLongest.fallback.fallthru[s3], isTrue);
      expect(
        interpretScannerIr(abFirstLongest.ir, 'abc', 0),
        IrMatch(ruleId: 0, start: 0, end: 2),
      );

      final abFirstLeftmost = _compileWithFallback(
        const <_RuleInput>[_RuleInput('r0', r'(?:ab|a)(?=|bc)')],
        matchPolicy: MatchPolicy.leftmostFirst,
      );
      expect(
        interpretScannerIr(abFirstLeftmost.ir, 'abc', 0),
        IrMatch(ruleId: 0, start: 0, end: 2),
      );

      final aFirstLeftmost = _compileWithFallback(
        const <_RuleInput>[_RuleInput('r0', r'(?:a|ab)(?=|bc)')],
        matchPolicy: MatchPolicy.leftmostFirst,
      );
      expect(
        interpretScannerIr(aFirstLeftmost.ir, 'abc', 0),
        IrMatch(ruleId: 0, start: 0, end: 1),
      );

      final aFirstLongest = _compileWithFallback(
        const <_RuleInput>[_RuleInput('r0', r'(?:a|ab)(?=|bc)')],
        matchPolicy: MatchPolicy.longestMatch,
      );
      expect(
        interpretScannerIr(aFirstLongest.ir, 'abc', 0),
        IrMatch(ruleId: 0, start: 0, end: 2),
      );
    });

    test('single-rule a(?=bc)|ab and a(?=b*)|ab under longestMatch', () {
      final p1 = _compileWithFallback(
        const <_RuleInput>[_RuleInput('r0', r'a(?=bc)|ab')],
        matchPolicy: MatchPolicy.longestMatch,
      );
      expect(
        interpretScannerIr(p1.ir, 'abc', 0),
        IrMatch(ruleId: 0, start: 0, end: 2),
      );

      final p2 = _compileWithFallback(
        const <_RuleInput>[_RuleInput('r0', r'a(?=b*)|ab')],
        matchPolicy: MatchPolicy.longestMatch,
      );
      expect(
        interpretScannerIr(p2.ir, 'abbb', 0),
        IrMatch(ruleId: 0, start: 0, end: 2),
      );
    });

    test('multi-rule effective-end comparison & bestRegs preservation', () {
      final m1 = _compileWithFallback(
        const <_RuleInput>[
          _RuleInput('r0', r'a(?=b+c)'),
          _RuleInput('r1', r'ab(?=b+c)'),
        ],
        matchPolicy: MatchPolicy.longestMatch,
      );
      expect(
        interpretScannerIr(m1.ir, 'abbc', 0),
        IrMatch(ruleId: 1, start: 0, end: 2),
      );

      final m2 = _compileWithFallback(
        const <_RuleInput>[
          _RuleInput('r0', r'(a)(?=bcde)'),
          _RuleInput('r1', r'(ab)(?=c)'),
        ],
        matchPolicy: MatchPolicy.longestMatch,
        checkShadowing: false,
      );
      expect(
        interpretScannerIr(m2.ir, 'abcde', 0),
        IrMatch(
          ruleId: 1,
          start: 0,
          end: 2,
          captures: const <(int, int)?>[(0, 2)],
        ),
      );
    });

    test('equal effective-end tie-breaking prefers earlier rule', () {
      final t1 = _compileWithFallback(
        const <_RuleInput>[
          _RuleInput('r0', r'a(?=bc)'),
          _RuleInput('r1', r'a(?=b)'),
        ],
        matchPolicy: MatchPolicy.longestMatch,
      );
      expect(
        interpretScannerIr(t1.ir, 'abc', 0),
        IrMatch(ruleId: 0, start: 0, end: 1),
      );

      final t2 = _compileWithFallback(
        const <_RuleInput>[
          _RuleInput('r0', r'a(?=b)'),
          _RuleInput('r1', r'a(?=bc)'),
        ],
        matchPolicy: MatchPolicy.longestMatch,
        checkShadowing: false,
      );
      expect(
        interpretScannerIr(t2.ir, 'abc', 0),
        IrMatch(ruleId: 0, start: 0, end: 1),
      );
    });

    test(
      'same-rule greedy trailing-lookahead captures preserve <= tie-break',
      () {
        for (final pattern in const <String>[r'a(?=(b+))', r'a(?=(b*))']) {
          final res = _compileWithFallback(
            <_RuleInput>[_RuleInput('r0', pattern)],
            matchPolicy: MatchPolicy.longestMatch,
          );
          expect(
            interpretScannerIr(res.ir, 'abbb', 0),
            IrMatch(
              ruleId: 0,
              start: 0,
              end: 1,
              captures: const <(int, int)?>[(1, 4)],
            ),
            reason: 'pattern=$pattern',
          );
        }
      },
    );

    test('Decision #5 on eofAcceptRule and lookaheadAcceptRule', () {
      final eofCase = _compileWithFallback(
        const <_RuleInput>[
          _RuleInput('r0', r'ab'),
          _RuleInput('r1', r'a(?=bc$)'),
          _RuleInput('r2', r'abc.', dotAll: true),
        ],
        matchPolicy: MatchPolicy.longestMatch,
        checkShadowing: false,
      );
      final s0 = eofCase.tdfa.startStates.startOfInput;
      final s1 = eofCase.tdfa.states[s0]
          .transitionFor(eofCase.alphabet.classOf(0x61))!
          .to!;
      final s2 = eofCase.tdfa.states[s1]
          .transitionFor(eofCase.alphabet.classOf(0x62))!
          .to!;
      final s3 = eofCase.tdfa.states[s2]
          .transitionFor(eofCase.alphabet.classOf(0x63))!
          .to!;
      expect(eofCase.fallback.fallthru[s3], isTrue);
      expect(eofCase.tdfa.states[s2].saveMarker, isTrue);
      expect(
        interpretScannerIr(eofCase.ir, 'abc', 0),
        IrMatch(ruleId: 0, start: 0, end: 2),
      );

      final laCase = _compileWithFallback(
        const <_RuleInput>[
          _RuleInput('r0', r'ab'),
          _RuleInput('r1', r'a(?=bc\b)'),
          _RuleInput('r2', r'abc\w'),
          _RuleInput('r3', r'abc$'),
        ],
        matchPolicy: MatchPolicy.longestMatch,
        checkShadowing: false,
      );
      final l0 = laCase.tdfa.startStates.startOfInput;
      final l1 = laCase.tdfa.states[l0]
          .transitionFor(laCase.alphabet.classOf(0x61))!
          .to!;
      final l2 = laCase.tdfa.states[l1]
          .transitionFor(laCase.alphabet.classOf(0x62))!
          .to!;
      final l3 = laCase.tdfa.states[l2]
          .transitionFor(laCase.alphabet.classOf(0x63))!
          .to!;
      expect(laCase.fallback.fallthru[l3], isTrue);
      expect(laCase.tdfa.states[l2].saveMarker, isTrue);
      expect(
        interpretScannerIr(laCase.ir, 'abc ', 0),
        IrMatch(ruleId: 0, start: 0, end: 2),
      );
    });
  });

  group('fallback.dart — shadowed-rule diagnostics (checkShadowing)', () {
    test('duplicate rules throw ScannerCompileException and keep TDFA '
        'unmutated (atomic rollback)', () {
      final compiled = _compileRules(const <_RuleInput>[
        _RuleInput('r0', r'foo'),
        _RuleInput('r1', r'foo'),
      ]);
      expect(compiled.tdfa.fallbackAnalyzed, isFalse);
      expect(
        () => analyzeFallbacksAndDiagnostics(compiled.tdfa),
        throwsA(
          isA<ScannerCompileException>().having(
            (e) => e.ruleName,
            'ruleName',
            'r1',
          ),
        ),
      );
      expect(compiled.tdfa.fallbackAnalyzed, isFalse);
      expect(compiled.tdfa.fallthru, isNull);
    });

    test('strict subset shadowed by broader rule fails; reversed succeeds', () {
      final bad = _compileRules(const <_RuleInput>[
        _RuleInput('ident', r'[a-z]+'),
        _RuleInput('kw_if', r'if'),
      ]);
      expect(
        () => analyzeFallbacksAndDiagnostics(bad.tdfa),
        throwsA(
          isA<ScannerCompileException>().having(
            (e) => e.ruleName,
            'ruleName',
            'kw_if',
          ),
        ),
      );

      final good = _compileWithFallback(const <_RuleInput>[
        _RuleInput('kw_if', r'if'),
        _RuleInput('ident', r'[a-z]+'),
      ]);
      expect(good.tdfa.fallbackAnalyzed, isTrue);
      expect(
        interpretScannerIr(good.ir, 'if', 0),
        IrMatch(ruleId: 0, start: 0, end: 2),
      );
      expect(
        interpretScannerIr(good.ir, 'iffy', 0),
        IrMatch(ruleId: 1, start: 0, end: 4),
      );
    });

    test('impossible rule a^ is rejected as shadowed/unreachable', () {
      final compiled = _compileRules(const <_RuleInput>[
        _RuleInput('ok', r'a'),
        _RuleInput('dead', r'a^'),
      ]);
      expect(
        () => analyzeFallbacksAndDiagnostics(compiled.tdfa),
        throwsA(
          isA<ScannerCompileException>().having(
            (e) => e.ruleName,
            'ruleName',
            'dead',
          ),
        ),
      );
    });

    test('subtle lookahead-overshadowed rule [a\$, a\\b, a.] rejects wb_a', () {
      final compiled = _compileRules(
        const <_RuleInput>[
          _RuleInput('eof_a', r'a$'),
          _RuleInput('wb_a', r'a\b'),
          _RuleInput('any2', r'a.', dotAll: true),
        ],
        matchPolicy: MatchPolicy.longestMatch,
      );
      expect(
        () => analyzeFallbacksAndDiagnostics(compiled.tdfa),
        throwsA(
          isA<ScannerCompileException>().having(
            (e) => e.ruleName,
            'ruleName',
            'wb_a',
          ),
        ),
      );
    });

    test('checkShadowing: false permits shadowed and dead rules', () {
      final res = _compileWithFallback(
        const <_RuleInput>[
          _RuleInput('r0', r'foo'),
          _RuleInput('r1', r'foo'),
          _RuleInput('dead', r'a^'),
        ],
        checkShadowing: false,
      );
      expect(res.tdfa.fallbackAnalyzed, isTrue);
      res.ir.validate();
    });

    test('Decision #5 exact shadowing under longestMatch detects lookahead-'
        'overshadowed rules in rule-index order with atomic rollback', () {
      const cases = <(List<String>, String)>[
        (<String>[r'a', r'a(?=b)'], 'r1'),
        (<String>[r'a(?=bc)', r'ab'], 'r0'),
        (<String>[r'a(?=b)', r'a(?=bc)'], 'r1'),
        (<String>[r'(?=ab)', r'a'], 'r0'),
        (<String>[r'(?=abc)', r'a'], 'r0'),
        (<String>[r'a(?=bc)', r'a(?=b)', r'ab'], 'r0'),
        (<String>[r'\w(?=\w)|\w(?=\W)|\w$', r'^\b'], 'r1'),
        (<String>[r'ab', r'(?=abc)'], 'r1'),
        (<String>[r'a+', r'a*(?=bc)', r'a(?=b)'], 'r2'),
        (<String>[r'(?=abc)', r'^a', r'a|b'], 'r0'),
      ];

      for (final (patterns, expectedShadowed) in cases) {
        final specs = <_RuleInput>[
          for (var i = 0; i < patterns.length; i++)
            _RuleInput('r$i', patterns[i]),
        ];
        final compiled = _compileRules(
          specs,
          matchPolicy: MatchPolicy.longestMatch,
        );
        final beforeJson = jsonEncode(compiled.tdfa.toScannerIr().toJson());
        final beforeSaveMarkers = <bool>[
          for (final s in compiled.tdfa.states) s.saveMarker,
        ];
        final beforeNeedsMarker = compiled.tdfa.needsMarker;

        expect(
          () => analyzeFallbacksAndDiagnostics(
            compiled.tdfa,
            allowEmptyMatch: true,
            checkShadowing: true,
          ),
          throwsA(
            isA<ScannerCompileException>().having(
              (e) => e.ruleName,
              'ruleName',
              expectedShadowed,
            ),
          ),
          reason:
              'Expected $expectedShadowed shadowed for ${patterns.join(", ")}',
        );

        // Atomic rollback verification.
        expect(compiled.tdfa.fallbackAnalyzed, isFalse);
        expect(compiled.tdfa.fallthru, isNull);
        expect(compiled.tdfa.needsMarker, beforeNeedsMarker);
        expect(
          <bool>[for (final s in compiled.tdfa.states) s.saveMarker],
          beforeSaveMarkers,
        );
        expect(
          jsonEncode(compiled.tdfa.toScannerIr().toJson()),
          beforeJson,
        );
      }
    });
  });

  group('fallback.dart — empty-match diagnostics (allowEmptyMatch)', () {
    test('Case A direct start-state empty matches are rejected', () {
      const cases = <_RuleInput>[
        _RuleInput('star', r'a*'),
        _RuleInput('opt', r'a?'),
        _RuleInput('caret_ml', r'^', multiLine: true),
        _RuleInput('dollar', r'$'),
        _RuleInput('wb', r'\b'),
        _RuleInput('nwb', r'\B'),
        _RuleInput('empty_cap', r'()'),
        _RuleInput('star_la', r'a*(?=)'),
      ];
      for (final spec in cases) {
        final compiled = _compileRules(<_RuleInput>[spec]);
        expect(
          () => analyzeFallbacksAndDiagnostics(compiled.tdfa),
          throwsA(
            isA<ScannerCompileException>().having(
              (e) => e.ruleName,
              'ruleName',
              spec.name,
            ),
          ),
          reason: 'Case A pattern "${spec.pattern}" must be rejected',
        );
        expect(compiled.tdfa.fallbackAnalyzed, isFalse);
      }
    });

    test('Case B consuming lookahead with empty r1 is rejected', () {
      const patterns = <String>[
        r'(?=b)',
        r'(?=a+)',
        r'a*(?=b)',
        r'(?:|a)(?=b)',
        r'(?:^|a)(?=b)',
        r'(?:a|)(?=a+b)',
        r'(?=b$)',
        r'(?=b\b)',
        r'\b(?=a)',
        r'(?=(b))',
      ];
      for (var i = 0; i < patterns.length; i++) {
        final name = 'empty_la_$i';
        final compiled = _compileRules(<_RuleInput>[
          _RuleInput(name, patterns[i]),
        ]);
        expect(
          () => analyzeFallbacksAndDiagnostics(compiled.tdfa),
          throwsA(
            isA<ScannerCompileException>().having(
              (e) => e.ruleName,
              'ruleName',
              name,
            ),
          ),
          reason: 'Case B pattern "${patterns[i]}" must be rejected',
        );
      }
    });

    test('(?=a+)|a+ and (?=a+b)|a reject under leftmostFirst, accept under '
        'longestMatch', () {
      for (final pattern in const <String>[r'(?=a+)|a+', r'(?=a+b)|a']) {
        final lm = _compileRules(
          <_RuleInput>[_RuleInput('r0', pattern)],
          matchPolicy: MatchPolicy.leftmostFirst,
        );
        expect(
          () => analyzeFallbacksAndDiagnostics(lm.tdfa),
          throwsA(
            isA<ScannerCompileException>().having(
              (e) => e.ruleName,
              'ruleName',
              'r0',
            ),
          ),
          reason: '$pattern must fail empty-match under leftmostFirst',
        );

        final longest = _compileWithFallback(
          <_RuleInput>[_RuleInput('r0', pattern)],
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          longest.tdfa.fallbackAnalyzed,
          isTrue,
          reason: '$pattern must succeed under longestMatch',
        );
      }
    });

    test(
      'non-empty lookahead rules are accepted with zero false positives',
      () {
        for (final pattern in const <String>[
          r'a+(?=b)',
          r'a(?=b+)',
          r'(?:a|ab)(?=c)',
          r'(?:|a)b',
        ]) {
          final res = _compileWithFallback(<_RuleInput>[
            _RuleInput('ok', pattern),
          ]);
          expect(res.tdfa.fallbackAnalyzed, isTrue, reason: pattern);
        }
        final impossible = _compileWithFallback(
          const <_RuleInput>[_RuleInput('dead', r'a^')],
          checkShadowing: false,
        );
        expect(impossible.tdfa.fallbackAnalyzed, isTrue);
      },
    );

    test('allowEmptyMatch: true accepts both Case A and Case B patterns', () {
      for (final pattern in const <String>[
        r'a*',
        r'^',
        r'()',
        r'(?=b)',
        r'a*(?=b)',
      ]) {
        final res = _compileWithFallback(
          <_RuleInput>[_RuleInput('ok', pattern)],
          allowEmptyMatch: true,
        );
        expect(res.tdfa.fallbackAnalyzed, isTrue, reason: pattern);
      }
    });

    test('Decision #5 exact empty-match check avoids false positive on '
        r'[\w(?=\w)|\w(?=\W)|\w$, ^\b] under longestMatch', () {
      final res = _compileWithFallback(
        const <_RuleInput>[
          _RuleInput('r0', r'\w(?=\w)|\w(?=\W)|\w$'),
          _RuleInput('r1', r'^\b'),
        ],
        matchPolicy: MatchPolicy.longestMatch,
        allowEmptyMatch: false,
        checkShadowing: false,
      );
      expect(res.tdfa.fallbackAnalyzed, isTrue);
      for (final input in const <String>['', 'a', 'ab', 'a!', '!a', '0']) {
        final m = interpretScannerIr(res.ir, input, 0);
        if (m != null) {
          expect(m.end, greaterThan(m.start), reason: 'input="$input"');
          expect(m.ruleId, 0, reason: 'input="$input"');
        }
      }
    });

    test('direct/synthetic TDFA with saveMarker[q]==true and '
        'lookaheadAcceptRule!=null avoids false-positive empty-match throws '
        '(Probe 5 Cases 5a & 5b)', () {
      final alphabet = _makeSimpleAlphabet(r'abc');
      final cA = alphabet.classOf(0x61);
      final cB = alphabet.classOf(0x62);
      final cC = alphabet.classOf(0x63);

      // Case 5a: q1 at depth 1 has saveMarker=true accepting r0 (matchEndReg ==
      // null => marker=1 > 0), dominating outgoing lookaheadAcceptRule=1
      // (r1.matchEndReg = reg 0, set to pos=0 on q0->q1). Runtime on "ac"
      // returns r0 (0, 1) — never empty!
      final tdfa5a = Tdfa(
        unicode: true,
        unicodeIgnoreCaseWordBoundary: false,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alphabet,
        rules: <TdfaRule>[
          TdfaRule(id: 0, name: 'r0', captures: const <TdfaCapture>[]),
          TdfaRule(
            id: 1,
            name: 'r1',
            matchEndReg: 0,
            captures: const <TdfaCapture>[],
          ),
        ],
        startStates: TdfaStartStates.uniform(0),
        registerCount: 1,
        outputRegisterCount: 1,
        needsMarker: false,
        tagCommands: <List<IrTagOp>>[
          const <IrTagOp>[],
          const <IrTagOp>[IrTagOp.setPos(0)],
        ],
        states: <TdfaState>[
          TdfaState(
            id: 0,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cA, to: 1, tagCmd: 1),
            ],
          ),
          TdfaState(
            id: 1,
            acceptRule: 0,
            eofAcceptRule: 0,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cB, to: 2),
              TdfaTransition(
                classId: cC,
                to: null,
                lookaheadAcceptRule: 1,
                lookaheadTagCmd: 0,
              ),
            ]..sort((a, b) => a.classId.compareTo(b.classId)),
          ),
          TdfaState(id: 2),
        ],
      );
      final fb5a = analyzeFallbacksAndDiagnostics(
        tdfa5a,
        allowEmptyMatch: false,
        checkShadowing: false,
      );
      expect(fb5a.tdfa.states[1].saveMarker, isTrue);
      // Note: ScannerIr.validate() forbids co-located acceptRule and
      // lookaheadAcceptRule on the same state; Probe 5 exercises direct
      // synthetic Tdfa inputs passed to analyzeFallbacksAndDiagnostics.
      final ir5a = fb5a.tdfa.toScannerIr();
      expect(
        interpretScannerIr(ir5a, 'ac', 0),
        IrMatch(ruleId: 0, start: 0, end: 1),
      );
      expect(
        interpretScannerIr(ir5a, 'ab', 0),
        IrMatch(ruleId: 0, start: 0, end: 1),
      );

      // Case 5b: q1 at depth 1 has saveMarker=true whose finalTagCmd executes
      // SetPos(0) (clearing mayStart on reg 0 to 0 before lookaheadAcceptRule=0
      // runs on transition 'c'). Must pass under BOTH leftmostFirst (Step B3
      // transBaseVec) and longestMatch (exact BFS).
      for (final policy in const <MatchPolicy>[
        MatchPolicy.leftmostFirst,
        MatchPolicy.longestMatch,
      ]) {
        final tdfa5b = Tdfa(
          unicode: true,
          unicodeIgnoreCaseWordBoundary: false,
          matchPolicy: policy,
          alphabet: alphabet,
          rules: <TdfaRule>[
            TdfaRule(
              id: 0,
              name: 'r0',
              matchEndReg: 0,
              captures: const <TdfaCapture>[],
            ),
          ],
          startStates: TdfaStartStates.uniform(0),
          registerCount: 1,
          outputRegisterCount: 1,
          needsMarker: false,
          tagCommands: <List<IrTagOp>>[
            const <IrTagOp>[],
            const <IrTagOp>[IrTagOp.setPos(0)],
          ],
          states: <TdfaState>[
            TdfaState(
              id: 0,
              transitions: <TdfaTransition>[
                TdfaTransition(classId: cA, to: 1, tagCmd: 1),
              ],
            ),
            TdfaState(
              id: 1,
              acceptRule: 0,
              finalTagCmd: 1,
              eofAcceptRule: 0,
              eofTagCmd: 1,
              transitions: <TdfaTransition>[
                TdfaTransition(classId: cB, to: 2),
                TdfaTransition(
                  classId: cC,
                  to: null,
                  lookaheadAcceptRule: 0,
                  lookaheadTagCmd: 0,
                ),
              ]..sort((a, b) => a.classId.compareTo(b.classId)),
            ),
            TdfaState(id: 2),
          ],
        );
        final fb5b = analyzeFallbacksAndDiagnostics(
          tdfa5b,
          allowEmptyMatch: false,
          checkShadowing: true,
        );
        expect(fb5b.tdfa.states[1].saveMarker, isTrue, reason: '$policy');
        final ir5b = fb5b.tdfa.toScannerIr();
        expect(
          interpretScannerIr(ir5b, 'ac', 0),
          IrMatch(ruleId: 0, start: 0, end: 1),
          reason: '$policy on "ac"',
        );
        expect(
          interpretScannerIr(ir5b, 'ab', 0),
          IrMatch(ruleId: 0, start: 0, end: 1),
          reason: '$policy on "ab"',
        );
      }
    });
  });

  group('fallback.dart — optional-capture nullability '
      '(computeNonNullCaptures)', () {
    test('basic required vs optional captures', () {
      final cases = <(String, Set<int>)>[
        (r'(a)', <int>{1}),
        (r'(a)?', <int>{}),
        (r'(a)(b)?', <int>{1}),
        (r'(a)|b', <int>{}),
        (r'((a)b)|c', <int>{}),
      ];
      for (final (pattern, expected) in cases) {
        final compiled = _compileRules(<_RuleInput>[_RuleInput('r0', pattern)]);
        final prePass = computeNonNullCaptures(compiled.tdfa);
        final fb = analyzeFallbacksAndDiagnostics(
          compiled.tdfa,
          allowEmptyMatch: true,
        );
        expect(prePass, <Set<int>>[expected], reason: 'pre-pass $pattern');
        expect(
          fb.nonNullCaptureGroups,
          <Set<int>>[expected],
          reason: 'post-pass $pattern',
        );
      }
    });

    test('acceptance-site coverage (lookahead, EOF, empty capture)', () {
      final wb = _compileWithFallback(const <_RuleInput>[
        _RuleInput('w', r'(\w+)\b'),
      ]);
      expect(wb.fallback.nonNullCaptureGroups, <Set<int>>[
        <int>{1},
      ]);

      final anchored = _compileWithFallback(const <_RuleInput>[
        _RuleInput('a', r'^(\w+)$'),
      ]);
      expect(anchored.fallback.nonNullCaptureGroups, <Set<int>>[
        <int>{1},
      ]);

      final empty = _compileWithFallback(
        const <_RuleInput>[_RuleInput('e', r'()')],
        allowEmptyMatch: true,
      );
      expect(empty.fallback.nonNullCaptureGroups, <Set<int>>[
        <int>{1},
      ]);
    });

    test('nullable quantifiers and ECMA-262 inner-capture clearing', () {
      final cases = <(String, Set<int>)>[
        (r'(a?)+', <int>{1}),
        (r'((a)?)+', <int>{1}),
        (r'(?:(a)?)+', <int>{}),
        (r'(?:(a)|b)+', <int>{}),
        (r'(?:(a)|b)+(a)', <int>{2}),
      ];
      for (final (pattern, expected) in cases) {
        final res = _compileWithFallback(
          <_RuleInput>[_RuleInput('r0', pattern)],
          allowEmptyMatch: true,
        );
        expect(
          res.fallback.nonNullCaptureGroups,
          <Set<int>>[expected],
          reason: pattern,
        );
      }
    });

    test('captures inside trailing lookahead', () {
      final req = _compileWithFallback(const <_RuleInput>[
        _RuleInput('r0', r'a(?=(b+))'),
      ]);
      expect(req.fallback.nonNullCaptureGroups, <Set<int>>[
        <int>{1},
      ]);

      final opt = _compileWithFallback(const <_RuleInput>[
        _RuleInput('r0', r'a(?=(b)?)'),
      ]);
      expect(opt.fallback.nonNullCaptureGroups, <Set<int>>[<int>{}]);
    });

    test('multi-rule mixed captures, shadowed rule, pre-pass equality & '
        'unmodifiability', () {
      final compiled = _compileRules(const <_RuleInput>[
        _RuleInput('r0', r'a'),
        _RuleInput('r1', r'(a)'),
        _RuleInput('r2', r'(b)(c)?'),
      ]);
      final prePass = computeNonNullCaptures(compiled.tdfa);
      expect(compiled.tdfa.fallbackAnalyzed, isFalse);

      final fb = analyzeFallbacksAndDiagnostics(
        compiled.tdfa,
        checkShadowing: false,
      );
      expect(fb.nonNullCaptureGroups, <Set<int>>[
        <int>{},
        <int>{},
        <int>{1},
      ]);
      expect(prePass, fb.nonNullCaptureGroups);
      expect(
        () => fb.nonNullCaptureGroups[0].add(99),
        throwsUnsupportedError,
      );
      expect(
        () => fb.nonNullCaptureGroups.add(<int>{1}),
        throwsUnsupportedError,
      );
      expect(
        () => fb.fallthru.add(false),
        throwsUnsupportedError,
      );
    });
  });

  group('minimize.dart — Valmari-Lehtinen O((n+m) log n) white-box tests', () {
    test('strict state reduction and idempotence', () {
      final compiled = _compileWithFallback(const <_RuleInput>[
        _RuleInput('r0', r'aa|ba|ca'),
      ]);
      final min1 = minimizeTdfa(compiled.tdfa);
      final min2 = minimizeTdfa(min1);
      expect(min1.states.length, lessThan(compiled.tdfa.states.length));
      expect(min2.states.length, min1.states.length);

      final ir1 = min1.toScannerIr()..validate();
      final ir2 = min2.toScannerIr()..validate();
      expect(jsonEncode(ir2.toJson()), jsonEncode(ir1.toJson()));

      for (final input in const <String>['aa', 'ba', 'ca', 'da', 'a', 'ab']) {
        expect(
          interpretScannerIr(ir1, input, 0),
          interpretScannerIr(compiled.ir, input, 0),
          reason: 'input=$input',
        );
      }
    });

    test('tag-distinguished tails a(c)|bc do not merge', () {
      final compiled = _compileWithFallback(const <_RuleInput>[
        _RuleInput('r0', r'a(c)|bc'),
      ]);
      final min = minimizeTdfa(compiled.tdfa);
      final ir = min.toScannerIr()..validate();
      expect(
        interpretScannerIr(ir, 'ac', 0),
        IrMatch(
          ruleId: 0,
          start: 0,
          end: 2,
          captures: const <(int, int)?>[(1, 2)],
        ),
      );
      expect(
        interpretScannerIr(ir, 'bc', 0),
        IrMatch(
          ruleId: 0,
          start: 0,
          end: 2,
          captures: const <(int, int)?>[null],
        ),
      );
    });

    test('explicit DEAD block separates dead lookahead arcs from missing arcs '
        'and live sink states', () {
      final alphabet = _makeSimpleAlphabet(r'abc');
      final cA = alphabet.classOf(0x61);
      final cB = alphabet.classOf(0x62);
      final cC = alphabet.classOf(0x63);

      // State 0 dispatches 'a' -> 1, 'b' -> 2, 'c' -> 3.
      // State 1 has dead lookahead arc on 'a': (to: null, lookaheadAcceptRule: 0).
      // State 2 has NO arc on 'a' (missing arc).
      // State 3 has live arc on 'a': (to: 4, lookaheadAcceptRule: 0) where 4 is
      // an accepting live sink state (no outgoing arcs).
      final tdfa = Tdfa(
        unicode: true,
        unicodeIgnoreCaseWordBoundary: false,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alphabet,
        rules: <TdfaRule>[
          TdfaRule(id: 0, name: 'r0', captures: <TdfaCapture>[]),
        ],
        startStates: TdfaStartStates.uniform(0),
        registerCount: 0,
        outputRegisterCount: 0,
        needsMarker: false,
        tagCommands: <List<IrTagOp>>[const <IrTagOp>[]],
        states: <TdfaState>[
          TdfaState(
            id: 0,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cA, to: 1),
              TdfaTransition(classId: cB, to: 2),
              TdfaTransition(classId: cC, to: 3),
            ]..sort((a, b) => a.classId.compareTo(b.classId)),
          ),
          TdfaState(
            id: 1,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cA, to: null, lookaheadAcceptRule: 0),
            ],
          ),
          TdfaState(id: 2),
          TdfaState(
            id: 3,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cA, to: 4, lookaheadAcceptRule: 0),
            ],
          ),
          TdfaState(id: 4, acceptRule: 0, eofAcceptRule: 0),
        ],
      );

      final origIr = tdfa.toScannerIr()..validate();
      final min = minimizeTdfa(tdfa);
      final minIr = min.toScannerIr()..validate();

      // States 1, 2, 3 are pairwise non-equivalent!
      final m0 = min.startStates.startOfInput;
      final tA = min.states[m0].transitionFor(cA)!.to!;
      final tB = min.states[m0].transitionFor(cB)!.to!;
      final tC = min.states[m0].transitionFor(cC)!.to!;
      expect(tA, isNot(tB));
      expect(tA, isNot(tC));
      expect(tB, isNot(tC));

      for (final input in const <String>['aa', 'ba', 'ca', 'a', 'b', 'c']) {
        expect(
          interpretScannerIr(minIr, input, 0),
          interpretScannerIr(origIr, input, 0),
          reason: 'input=$input',
        );
      }
    });

    test('pure dead arc normalization strips to==null && lookahead==null', () {
      final alphabet = _makeSimpleAlphabet(r'ab');
      final cA = alphabet.classOf(0x61);
      final cB = alphabet.classOf(0x62);
      final tdfa = Tdfa(
        unicode: true,
        unicodeIgnoreCaseWordBoundary: false,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alphabet,
        rules: <TdfaRule>[
          TdfaRule(id: 0, name: 'r0', captures: <TdfaCapture>[]),
        ],
        startStates: TdfaStartStates.uniform(0),
        registerCount: 0,
        outputRegisterCount: 0,
        needsMarker: false,
        tagCommands: <List<IrTagOp>>[const <IrTagOp>[]],
        states: <TdfaState>[
          TdfaState(
            id: 0,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cA, to: 1),
              // Pure dead arc that violates ScannerIr.validate() if not stripped.
              TdfaTransition(classId: cB, to: null),
            ]..sort((a, b) => a.classId.compareTo(b.classId)),
          ),
          TdfaState(id: 1, acceptRule: 0, eofAcceptRule: 0),
        ],
      );

      final min = minimizeTdfa(tdfa);
      final ir = min.toScannerIr()..validate();
      for (final s in min.states) {
        for (final t in s.transitions) {
          expect(t.to != null || t.lookaheadAcceptRule != null, isTrue);
        }
      }
      expect(
        interpretScannerIr(ir, 'a', 0),
        IrMatch(ruleId: 0, start: 0, end: 1),
      );
      expect(interpretScannerIr(ir, 'b', 0), isNull);
    });

    test('unreachable state pruning, canonical BFS renumbering & tagCommands '
        'compaction', () {
      final alphabet = _makeSimpleAlphabet(r'a');
      final cA = alphabet.classOf(0x61);
      // Start state is at index 2; state 0 is unreachable garbage;
      // duplicate tag commands [1] and [2] are identical SetPos(0).
      final tdfa = Tdfa(
        unicode: true,
        unicodeIgnoreCaseWordBoundary: false,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alphabet,
        rules: <TdfaRule>[
          TdfaRule(
            id: 0,
            name: 'r0',
            captures: <TdfaCapture>[
              TdfaCapture(group: 1, name: null, startReg: 0, endReg: 1),
            ],
          ),
        ],
        startStates: TdfaStartStates.uniform(2),
        registerCount: 2,
        outputRegisterCount: 2,
        needsMarker: false,
        fallbackAnalyzed: true,
        fallthru: <bool>[true, false, false],
        tagCommands: <List<IrTagOp>>[
          const <IrTagOp>[],
          const <IrTagOp>[IrTagOp.setPos(0)],
          const <IrTagOp>[IrTagOp.setPos(0)], // duplicate of 1
          const <IrTagOp>[IrTagOp.setPos(1)],
        ],
        states: <TdfaState>[
          TdfaState(id: 0, acceptRule: 0, finalTagCmd: 2, eofAcceptRule: 0),
          TdfaState(
            id: 1,
            acceptRule: 0,
            finalTagCmd: 3,
            eofAcceptRule: 0,
            eofTagCmd: 3,
          ),
          TdfaState(
            id: 2,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cA, to: 1, tagCmd: 2),
            ],
          ),
        ],
      );

      final min = minimizeTdfa(tdfa);
      expect(min.states.length, 2); // unreachable state 0 pruned
      expect(min.startStates.startOfInput, 0); // canonical BFS start == 0
      expect(min.states[0].transitionFor(cA)!.to, 1);
      expect(min.tagCommands[0], isEmpty);
      expect(min.tagCommands.length, 3); // [], [SetPos(0)], [SetPos(1)]
      expect(min.fallbackAnalyzed, isTrue);
      expect(min.fallthru, <bool>[false, false]);

      final ir = min.toScannerIr()..validate();
      expect(
        interpretScannerIr(ir, 'a', 0),
        IrMatch(
          ruleId: 0,
          start: 0,
          end: 1,
          captures: const <(int, int)?>[(0, 1)],
        ),
      );
    });

    test('input TDFA is strictly non-mutated by minimizeTdfa', () {
      final compiled = _compileWithFallback(const <_RuleInput>[
        _RuleInput('r0', r'aa|ba|ca'),
      ]);
      final raw = compiled.tdfa;
      final beforeJson = jsonEncode(raw.toScannerIr().toJson());
      final beforeStates = raw.states.length;
      final beforeFallthru = List<bool>.from(raw.fallthru!);
      final beforeNeedsMarker = raw.needsMarker;
      final beforeAnalyzed = raw.fallbackAnalyzed;

      final min = minimizeTdfa(raw);
      expect(min.states.length, lessThan(beforeStates));
      expect(raw.states.length, beforeStates);
      expect(raw.fallthru, beforeFallthru);
      expect(raw.needsMarker, beforeNeedsMarker);
      expect(raw.fallbackAnalyzed, beforeAnalyzed);
      expect(jsonEncode(raw.toScannerIr().toJson()), beforeJson);
    });

    test('O((n+m) log n) scale sanity on 600-state reducible TDFA', () {
      // Build a 600-state periodic mod-3 cyclic TDFA that collapses cleanly
      // to 3 states under Valmari-Lehtinen minimization.
      final alphabet = _makeSimpleAlphabet(r'ab');
      final cA = alphabet.classOf(0x61);
      final cB = alphabet.classOf(0x62);
      const n = 600;
      final states = <TdfaState>[];
      // State 0..599: periodic mod-3 cycle where i % 3 == 2 accepts on EOF/state
      // and transitions on 'a' -> (i + 1) % n, on 'b' -> (i + 2) % n.
      for (var i = 0; i < n; i++) {
        final accepts = (i % 3) == 2;
        states.add(
          TdfaState(
            id: i,
            acceptRule: accepts ? 0 : null,
            eofAcceptRule: accepts ? 0 : null,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cA, to: (i + 1) % n),
              TdfaTransition(classId: cB, to: (i + 2) % n),
            ]..sort((a, b) => a.classId.compareTo(b.classId)),
          ),
        );
      }
      final tdfa = Tdfa(
        unicode: true,
        unicodeIgnoreCaseWordBoundary: false,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alphabet,
        rules: <TdfaRule>[
          TdfaRule(id: 0, name: 'r0', captures: <TdfaCapture>[]),
        ],
        startStates: TdfaStartStates.uniform(0),
        registerCount: 0,
        outputRegisterCount: 0,
        needsMarker: false,
        tagCommands: <List<IrTagOp>>[const <IrTagOp>[]],
        states: states,
      );
      analyzeFallbacksAndDiagnostics(tdfa);
      final origIr = tdfa.toScannerIr()..validate();
      final min = minimizeTdfa(tdfa);
      expect(min.states.length, 3);
      final minIr = min.toScannerIr()..validate();
      for (final s in const <String>['a', 'aa', 'aaa', 'ab', 'aab', 'baab']) {
        expect(
          interpretScannerIr(minIr, s, 0),
          interpretScannerIr(origIr, s, 0),
          reason: 'input=$s',
        );
      }
    });
  });

  group('regalloc.dart — 5-block CFG liveness, DCE, fallback protection, '
      'coalescing & coloring', () {
    test('(\\w+)\\b and (\\d+) coalesce to 2 registers with 0 Copy ops', () {
      for (final pattern in const <String>[r'(\w+)\b', r'(\d+)']) {
        final compiled = _compileWithFallback(<_RuleInput>[
          _RuleInput('r0', pattern),
        ]);
        final alloc = allocateRegisters(compiled.tdfa, minimizeAfter: false);
        expect(alloc.registerCount, 2, reason: pattern);
        for (final cmd in alloc.tagCommands) {
          for (final op in cmd) {
            expect(
              op.op,
              isNot(IrTagOpKind.copy),
              reason: 'expected 0 Copy ops for $pattern',
            );
          }
        }
        final ir = alloc.toScannerIr()..validate();
        expect(
          interpretScannerIr(ir, '12345 ', 0),
          interpretScannerIr(compiled.ir, '12345 ', 0),
        );
      }
    });

    test('(a|\\s\\s)+\\b retains >= 3 registers via fallback protection', () {
      final compiled = _compileWithFallback(const <_RuleInput>[
        _RuleInput('r0', r'(a|\s\s)+\b'),
      ]);
      final alloc = allocateRegisters(compiled.tdfa, minimizeAfter: false);
      expect(alloc.registerCount, greaterThanOrEqualTo(3));
      final ir = alloc.toScannerIr()..validate();
      for (final input in const <String>[
        'a ',
        'a  ',
        'a   ',
        'a  a ',
        'a  a',
      ]) {
        expect(
          interpretScannerIr(ir, input, 0),
          interpretScannerIr(compiled.ir, input, 0),
          reason: 'input="$input"',
        );
      }
    });

    test('multi-rule disjoint captures share 2 physical registers', () {
      final compiled = _compileWithFallback(const <_RuleInput>[
        _RuleInput('r0', r'(a)'),
        _RuleInput('r1', r'(b)'),
        _RuleInput('r2', r'(c)'),
        _RuleInput('r3', r'(d)'),
      ]);
      expect(compiled.tdfa.registerCount, greaterThanOrEqualTo(8));
      final alloc = allocateRegisters(compiled.tdfa, minimizeAfter: false);
      expect(alloc.registerCount, 2);
      final ir = alloc.toScannerIr()..validate();
      for (final input in const <String>['a', 'b', 'c', 'd']) {
        expect(
          interpretScannerIr(ir, input, 0),
          interpretScannerIr(compiled.ir, input, 0),
        );
      }
    });

    test('registerCount == 0 stays 0 with tagCommands == [[]]', () {
      final compiled = _compileWithFallback(const <_RuleInput>[
        _RuleInput('r0', r'[a-z]+'),
      ]);
      expect(compiled.tdfa.registerCount, 0);
      final alloc = allocateRegisters(compiled.tdfa, minimizeAfter: true);
      expect(alloc.registerCount, 0);
      expect(alloc.tagCommands, <List<IrTagOp>>[const <IrTagOp>[]]);
      alloc.toScannerIr().validate();
    });

    test('synthetic iterative DCE kills multi-step dead SetPos/Copy chains', () {
      final alphabet = _makeSimpleAlphabet(r'a');
      final cA = alphabet.classOf(0x61);
      // Output registers: r0, r1 (rule 0 capture). Dead chain: r2 -> r3 -> r4.
      final tdfa = Tdfa(
        unicode: true,
        unicodeIgnoreCaseWordBoundary: false,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alphabet,
        rules: <TdfaRule>[
          TdfaRule(
            id: 0,
            name: 'r0',
            captures: <TdfaCapture>[
              TdfaCapture(group: 1, name: null, startReg: 0, endReg: 1),
            ],
          ),
        ],
        startStates: TdfaStartStates.uniform(0),
        registerCount: 5,
        outputRegisterCount: 2,
        needsMarker: false,
        fallbackAnalyzed: true,
        fallthru: <bool>[false, false],
        tagCommands: <List<IrTagOp>>[
          const <IrTagOp>[],
          const <IrTagOp>[
            IrTagOp.setPos(0),
            IrTagOp.setPos(2),
            IrTagOp.copy(dst: 3, src: 2),
            IrTagOp.copy(dst: 4, src: 3),
          ],
          const <IrTagOp>[
            IrTagOp.setPos(1),
            IrTagOp.copy(dst: 4, src: 2),
          ],
        ],
        states: <TdfaState>[
          TdfaState(
            id: 0,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cA, to: 1, tagCmd: 1),
            ],
          ),
          TdfaState(
            id: 1,
            acceptRule: 0,
            finalTagCmd: 2,
            eofAcceptRule: 0,
            eofTagCmd: 2,
          ),
        ],
      );
      final origIr = tdfa.toScannerIr()..validate();
      final alloc = allocateRegisters(tdfa, minimizeAfter: false);
      expect(alloc.registerCount, 2);
      for (final cmd in alloc.tagCommands) {
        for (final op in cmd) {
          expect(op.op, isNot(IrTagOpKind.copy));
        }
      }
      final allocIr = alloc.toScannerIr()..validate();
      expect(
        interpretScannerIr(allocIr, 'a', 0),
        interpretScannerIr(origIr, 'a', 0),
      );
    });

    test('synthetic sequential copy chain and swap cycle preserve exact '
        'semantics', () {
      final alphabet = _makeSimpleAlphabet(r'ab');
      final cA = alphabet.classOf(0x61);
      final cB = alphabet.classOf(0x62);

      // Sequential copy chain: s0 --a[SetPos(0)]--> s1 --b[SetPos(1)]-->
      // s2 --a[Copy(2,1), Copy(1,0)]--> s3 (accepts reading (r1, r2) = (0, 1)).
      // If r2 and r1 were incorrectly coalesced, Copy(1,0) would overwrite r2!
      final seqTdfa = Tdfa(
        unicode: true,
        unicodeIgnoreCaseWordBoundary: false,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alphabet,
        rules: <TdfaRule>[
          TdfaRule(
            id: 0,
            name: 'seq',
            captures: <TdfaCapture>[
              TdfaCapture(group: 1, name: null, startReg: 1, endReg: 2),
            ],
          ),
        ],
        startStates: TdfaStartStates.uniform(0),
        registerCount: 3,
        outputRegisterCount: 3,
        needsMarker: false,
        fallbackAnalyzed: true,
        fallthru: <bool>[false, false, false, false],
        tagCommands: <List<IrTagOp>>[
          const <IrTagOp>[],
          const <IrTagOp>[IrTagOp.setPos(0)],
          const <IrTagOp>[IrTagOp.setPos(1)],
          const <IrTagOp>[
            IrTagOp.copy(dst: 2, src: 1),
            IrTagOp.copy(dst: 1, src: 0),
          ],
        ],
        states: <TdfaState>[
          TdfaState(
            id: 0,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cA, to: 1, tagCmd: 1),
            ],
          ),
          TdfaState(
            id: 1,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cB, to: 2, tagCmd: 2),
            ],
          ),
          TdfaState(
            id: 2,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cA, to: 3, tagCmd: 3),
            ],
          ),
          TdfaState(id: 3, acceptRule: 0, eofAcceptRule: 0),
        ],
      );
      final seqOrigIr = seqTdfa.toScannerIr()..validate();
      final seqAlloc = allocateRegisters(seqTdfa, minimizeAfter: false);
      final seqAllocIr = seqAlloc.toScannerIr()..validate();
      expect(
        interpretScannerIr(seqAllocIr, 'aba', 0),
        interpretScannerIr(seqOrigIr, 'aba', 0),
      );
      expect(
        interpretScannerIr(seqAllocIr, 'aba', 0),
        IrMatch(
          ruleId: 0,
          start: 0,
          end: 3,
          captures: const <(int, int)?>[(0, 1)],
        ),
      );

      // Swap cycle: s0 --a[SetPos(0)]--> s1 --b[SetPos(1)]-->
      // s2 --a[Copy(2,0), Copy(0,1), Copy(1,2)]--> s3 (accepts reading (r1, r0)
      // which after swap holds (0, 1)!).
      final swapTdfa = Tdfa(
        unicode: true,
        unicodeIgnoreCaseWordBoundary: false,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alphabet,
        rules: <TdfaRule>[
          TdfaRule(
            id: 0,
            name: 'swap',
            captures: <TdfaCapture>[
              TdfaCapture(group: 1, name: null, startReg: 1, endReg: 0),
            ],
          ),
        ],
        startStates: TdfaStartStates.uniform(0),
        registerCount: 3,
        outputRegisterCount: 2,
        needsMarker: false,
        fallbackAnalyzed: true,
        fallthru: <bool>[false, false, false, false],
        tagCommands: <List<IrTagOp>>[
          const <IrTagOp>[],
          const <IrTagOp>[IrTagOp.setPos(0)],
          const <IrTagOp>[IrTagOp.setPos(1)],
          const <IrTagOp>[
            IrTagOp.copy(dst: 2, src: 0),
            IrTagOp.copy(dst: 0, src: 1),
            IrTagOp.copy(dst: 1, src: 2),
          ],
        ],
        states: <TdfaState>[
          TdfaState(
            id: 0,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cA, to: 1, tagCmd: 1),
            ],
          ),
          TdfaState(
            id: 1,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cB, to: 2, tagCmd: 2),
            ],
          ),
          TdfaState(
            id: 2,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cA, to: 3, tagCmd: 3),
            ],
          ),
          TdfaState(id: 3, acceptRule: 0, eofAcceptRule: 0),
        ],
      );
      final swapOrigIr = swapTdfa.toScannerIr()..validate();
      final swapAlloc = allocateRegisters(swapTdfa, minimizeAfter: false);
      expect(swapAlloc.registerCount, 3);
      final swapAllocIr = swapAlloc.toScannerIr()..validate();
      expect(
        interpretScannerIr(swapAllocIr, 'aba', 0),
        interpretScannerIr(swapOrigIr, 'aba', 0),
      );
      expect(
        interpretScannerIr(swapAllocIr, 'aba', 0),
        IrMatch(
          ruleId: 0,
          start: 0,
          end: 3,
          captures: const <(int, int)?>[(0, 1)],
        ),
      );
    });

    test('Decision #4 saveMarker EOF sync & Decision #5 single-rule '
        'longestMatch lookahead', () {
      // Decision #4: state with saveMarker == true must keep eofTagCmd ==
      // finalTagCmd after register allocation.
      final d4 = _compileWithFallback(
        const <_RuleInput>[
          _RuleInput('a', r'(a)'),
          _RuleInput('ab', r'(a)bc'),
        ],
      );
      final d4Alloc = allocateRegisters(d4.tdfa, minimizeAfter: false);
      for (final s in d4Alloc.states) {
        if (s.acceptRule != null) {
          expect(s.eofTagCmd, s.finalTagCmd);
        }
      }
      final d4Ir = d4Alloc.toScannerIr()..validate();
      for (final input in const <String>['a', 'ab', 'abc']) {
        expect(
          interpretScannerIr(d4Ir, input, 0),
          interpretScannerIr(d4.ir, input, 0),
          reason: 'd4 input=$input',
        );
      }

      // Decision #5: single-rule longestMatch trailing lookahead.
      final d5 = _compileWithFallback(
        const <_RuleInput>[_RuleInput('r0', r'(a)(?=bcd)|(ab)(?=c)')],
        matchPolicy: MatchPolicy.longestMatch,
      );
      final d5Alloc = allocateRegisters(d5.tdfa, minimizeAfter: true);
      final d5Ir = d5Alloc.toScannerIr()..validate();
      expect(
        interpretScannerIr(d5Ir, 'abcd', 0),
        IrMatch(
          ruleId: 0,
          start: 0,
          end: 2,
          captures: const <(int, int)?>[null, (0, 2)],
        ),
      );
      expect(
        interpretScannerIr(d5Ir, 'abx', 0),
        isNull,
      );
    });

    test('minimizeAfter: true strictly merges states made equivalent by '
        'coalescing', () {
      final alphabet = _makeSimpleAlphabet(r'abc');
      final cA = alphabet.classOf(0x61);
      final cB = alphabet.classOf(0x62);
      final cC = alphabet.classOf(0x63);

      // Path A: s0 --a--> s1 --c[SetPos(2)]--> s3 (final: Copy(0,2), SetPos(1))
      // Path B: s0 --b--> s2 --c[SetPos(3)]--> s4 (final: Copy(0,3), SetPos(1))
      // Before regalloc, s1 != s2 and s3 != s4 because they touch distinct
      // working registers r2 vs r3. After regalloc, both r2 and r3 coalesce to
      // r0, making s1 == s2 and s3 == s4 so minimizeAfter: true merges 5 -> 3!
      final tdfa = Tdfa(
        unicode: true,
        unicodeIgnoreCaseWordBoundary: false,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alphabet,
        rules: <TdfaRule>[
          TdfaRule(
            id: 0,
            name: 'r0',
            captures: <TdfaCapture>[
              TdfaCapture(group: 1, name: null, startReg: 0, endReg: 1),
            ],
          ),
        ],
        startStates: TdfaStartStates.uniform(0),
        registerCount: 4,
        outputRegisterCount: 2,
        needsMarker: false,
        fallbackAnalyzed: true,
        fallthru: <bool>[false, false, false, false, false],
        tagCommands: <List<IrTagOp>>[
          const <IrTagOp>[],
          const <IrTagOp>[IrTagOp.setPos(2)],
          const <IrTagOp>[IrTagOp.setPos(3)],
          const <IrTagOp>[IrTagOp.copy(dst: 0, src: 2), IrTagOp.setPos(1)],
          const <IrTagOp>[IrTagOp.copy(dst: 0, src: 3), IrTagOp.setPos(1)],
        ],
        states: <TdfaState>[
          TdfaState(
            id: 0,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cA, to: 1),
              TdfaTransition(classId: cB, to: 2),
            ]..sort((a, b) => a.classId.compareTo(b.classId)),
          ),
          TdfaState(
            id: 1,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cC, to: 3, tagCmd: 1),
            ],
          ),
          TdfaState(
            id: 2,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cC, to: 4, tagCmd: 2),
            ],
          ),
          TdfaState(
            id: 3,
            acceptRule: 0,
            finalTagCmd: 3,
            eofAcceptRule: 0,
            eofTagCmd: 3,
          ),
          TdfaState(
            id: 4,
            acceptRule: 0,
            finalTagCmd: 4,
            eofAcceptRule: 0,
            eofTagCmd: 4,
          ),
        ],
      );
      final origIr = tdfa.toScannerIr()..validate();
      final minOnly = minimizeTdfa(tdfa);
      expect(minOnly.states.length, 5); // cannot merge before regalloc!

      final noMinAfter = allocateRegisters(tdfa, minimizeAfter: false);
      final minAfter = allocateRegisters(tdfa, minimizeAfter: true);
      expect(noMinAfter.states.length, 5);
      expect(minAfter.states.length, lessThan(noMinAfter.states.length));
      expect(minAfter.states.length, 3);

      final ir = minAfter.toScannerIr()..validate();
      for (final input in const <String>['ac', 'bc', 'cc']) {
        expect(
          interpretScannerIr(ir, input, 0),
          interpretScannerIr(origIr, input, 0),
          reason: 'input=$input',
        );
      }
    });

    test('shadowed rule captures stay in-bounds after regalloc', () {
      final compiled = _compileWithFallback(
        const <_RuleInput>[
          _RuleInput('r0', r'a'),
          _RuleInput('shadowed', r'(a)(b)?'),
        ],
        checkShadowing: false,
      );
      final alloc = allocateRegisters(compiled.tdfa, minimizeAfter: true);
      final ir = alloc.toScannerIr()..validate();
      for (final r in alloc.rules) {
        for (final reg in r.outputRegisters) {
          expect(reg, inInclusiveRange(0, alloc.registerCount - 1));
        }
      }
      expect(
        interpretScannerIr(ir, 'a', 0),
        IrMatch(ruleId: 0, start: 0, end: 1),
      );
    });

    test('synthetic uninitialized -1 live-in register soundness', () {
      final alphabet = _makeSimpleAlphabet(r'a');
      final cA = alphabet.classOf(0x61);
      // Rule 0 has two capture groups:
      //   group 1: (r0, r1) -> never written (must remain -1!)
      //   group 2: (r2, r3) -> written on 'a' and finalTagCmd -> (0, 1).
      // Because r0/r1 are live-in at start state 0 (uninitialized -1), they
      // MUST NOT share physical registers with r2/r3!
      final tdfa = Tdfa(
        unicode: true,
        unicodeIgnoreCaseWordBoundary: false,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alphabet,
        rules: <TdfaRule>[
          TdfaRule(
            id: 0,
            name: 'r0',
            captures: <TdfaCapture>[
              TdfaCapture(group: 1, name: null, startReg: 0, endReg: 1),
              TdfaCapture(group: 2, name: null, startReg: 2, endReg: 3),
            ],
          ),
        ],
        startStates: TdfaStartStates.uniform(0),
        registerCount: 4,
        outputRegisterCount: 4,
        needsMarker: false,
        fallbackAnalyzed: true,
        fallthru: <bool>[false, false],
        tagCommands: <List<IrTagOp>>[
          const <IrTagOp>[],
          const <IrTagOp>[IrTagOp.setPos(2)],
          const <IrTagOp>[IrTagOp.setPos(3)],
        ],
        states: <TdfaState>[
          TdfaState(
            id: 0,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cA, to: 1, tagCmd: 1),
            ],
          ),
          TdfaState(
            id: 1,
            acceptRule: 0,
            finalTagCmd: 2,
            eofAcceptRule: 0,
            eofTagCmd: 2,
          ),
        ],
      );
      final origIr = tdfa.toScannerIr()..validate();
      final alloc = allocateRegisters(tdfa, minimizeAfter: false);
      final allocIr = alloc.toScannerIr()..validate();

      // group 1 MUST remain null, group 2 MUST be (0, 1).
      expect(
        interpretScannerIr(allocIr, 'a', 0),
        IrMatch(
          ruleId: 0,
          start: 0,
          end: 1,
          captures: const <(int, int)?>[null, (0, 1)],
        ),
      );
      expect(
        interpretScannerIr(allocIr, 'a', 0),
        interpretScannerIr(origIr, 'a', 0),
      );
    });

    test('pre-fallback direct allocateRegisters call does not mutate input '
        'and preserves exact fallback semantics', () {
      for (final pattern in const <String>[
        r'(a|\s\s)+\b',
        r'(a)(?=bcd)|(ab)(?=c)',
      ]) {
        final raw = _compileRules(
          <_RuleInput>[_RuleInput('r0', pattern)],
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(raw.tdfa.fallbackAnalyzed, isFalse);
        expect(raw.tdfa.fallthru, isNull);
        final rawJson = jsonEncode(raw.tdfa.toScannerIr().toJson());

        final alloc = allocateRegisters(raw.tdfa, minimizeAfter: true);
        // Input TDFA must remain strictly unmutated.
        expect(raw.tdfa.fallbackAnalyzed, isFalse);
        expect(raw.tdfa.fallthru, isNull);
        expect(jsonEncode(raw.tdfa.toScannerIr().toJson()), rawJson);

        final allocIr = alloc.toScannerIr()..validate();
        for (final input in const <String>['a  ', 'a  a ', 'abcd', 'abc']) {
          expect(
            interpretScannerIr(allocIr, input, 0),
            interpretScannerIr(raw.ir, input, 0),
            reason: 'pattern=$pattern input="$input"',
          );
        }
      }
    });

    test('protectedBlock protects eofBB and deadExitBB on [(a)(b), a(?=b(c))] '
        'under longestMatch (Challenger 1 Challenge 1)', () {
      final compiled = _compileRules(
        const <_RuleInput>[
          _RuleInput('r0', r'(a)(b)'),
          _RuleInput('r1', r'a(?=b(c))'),
        ],
        matchPolicy: MatchPolicy.longestMatch,
      );
      final fb = analyzeFallbacksAndDiagnostics(
        compiled.tdfa,
        allowEmptyMatch: false,
        checkShadowing: false,
      );
      final alloc = allocateRegisters(fb.tdfa, minimizeAfter: false);

      final r0OutRegs = alloc.rules[0].outputRegisters.toSet();
      expect(r0OutRegs, hasLength(4));

      // Walk 'a' -> 'b' -> 'c' from startOfInput to locate s3 (acceptRule == 1).
      final s0 = alloc.startStates.startOfInput;
      final cA = alloc.alphabet.classOf(0x61);
      final cB = alloc.alphabet.classOf(0x62);
      final cC = alloc.alphabet.classOf(0x63);
      final s1 = alloc.states[s0].transitionFor(cA)!.to!;
      final s2 = alloc.states[s1].transitionFor(cB)!.to!;
      final s3 = alloc.states[s2].transitionFor(cC)!.to!;
      expect(alloc.states[s2].acceptRule, 0);
      expect(alloc.states[s2].saveMarker, isTrue);
      expect(alloc.states[s3].acceptRule, 1);
      expect(alloc.states[s3].saveMarker, isFalse);

      // Every register written by s3's finalTagCmd / eofTagCmd (and s2->s3's
      // tagCmd) MUST be strictly disjoint from r0's OutRegs.
      final s3Written = <int>{
        for (final op in alloc.tagCommands[alloc.states[s3].finalTagCmd])
          op.dst,
        for (final op in alloc.tagCommands[alloc.states[s3].eofTagCmd]) op.dst,
        for (final op
            in alloc.tagCommands[alloc.states[s2].transitionFor(cC)!.tagCmd])
          op.dst,
      };
      expect(s3Written.intersection(r0OutRegs), isEmpty);

      final allocIr = alloc.toScannerIr()..validate();
      final expected = IrMatch(
        ruleId: 0,
        start: 0,
        end: 2,
        captures: const <(int, int)?>[(0, 1), (1, 2)],
      );
      for (final input in const <String>['ab', 'abc', 'abcd']) {
        expect(
          interpretScannerIr(allocIr, input, 0),
          expected,
          reason: 'input="$input"',
        );
      }
    });

    test('protectedBlock protects dead lookahead arcs and seeding-state '
        'lookahead arcs under longestMatch', () {
      final alphabet = _makeSimpleAlphabet(r'abc');
      final cA = alphabet.classOf(0x61);
      final cB = alphabet.classOf(0x62);
      final cC = alphabet.classOf(0x63);

      // Part A (valid ScannerIr): dead lookahead arc at fallthru state s2.
      final validDeadLa = Tdfa(
        unicode: true,
        unicodeIgnoreCaseWordBoundary: false,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alphabet,
        rules: <TdfaRule>[
          TdfaRule(
            id: 0,
            name: 'r0',
            captures: <TdfaCapture>[
              TdfaCapture(group: 1, name: null, startReg: 0, endReg: 1),
            ],
          ),
          TdfaRule(
            id: 1,
            name: 'r1',
            matchEndReg: 4,
            captures: <TdfaCapture>[
              TdfaCapture(group: 1, name: null, startReg: 2, endReg: 3),
            ],
          ),
        ],
        startStates: TdfaStartStates.uniform(0),
        registerCount: 5,
        outputRegisterCount: 5,
        needsMarker: true,
        fallbackAnalyzed: true,
        fallthru: <bool>[true, false, true],
        tagCommands: <List<IrTagOp>>[
          const <IrTagOp>[],
          const <IrTagOp>[IrTagOp.setPos(0), IrTagOp.setPos(4)],
          const <IrTagOp>[IrTagOp.setPos(1)],
          const <IrTagOp>[IrTagOp.setPos(2)],
          const <IrTagOp>[IrTagOp.setPos(3)],
        ],
        states: <TdfaState>[
          TdfaState(
            id: 0,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cA, to: 1, tagCmd: 1),
            ],
          ),
          TdfaState(
            id: 1,
            acceptRule: 0,
            finalTagCmd: 2,
            eofAcceptRule: 0,
            eofTagCmd: 2,
            saveMarker: true,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cB, to: 2, tagCmd: 3),
            ],
          ),
          TdfaState(
            id: 2,
            transitions: <TdfaTransition>[
              TdfaTransition(
                classId: cC,
                to: null,
                lookaheadAcceptRule: 1,
                lookaheadTagCmd: 4,
              ),
            ],
          ),
        ],
      );

      final allocValid = allocateRegisters(validDeadLa, minimizeAfter: false);
      final r0OutValid = allocValid.rules[0].outputRegisters.toSet();
      final s2LaWritten = <int>{
        for (final op
            in allocValid.tagCommands[allocValid.states[2]
                .transitionFor(cC)!
                .lookaheadTagCmd])
          op.dst,
      };
      expect(s2LaWritten.intersection(r0OutValid), isEmpty);

      final origValidIr = validDeadLa.toScannerIr()..validate();
      final allocValidIr = allocValid.toScannerIr()..validate();
      for (final input in const <String>['a', 'ab', 'abc']) {
        expect(
          interpretScannerIr(allocValidIr, input, 0),
          interpretScannerIr(origValidIr, input, 0),
          reason: 'validDeadLa input="$input"',
        );
      }

      // Part B (direct synthetic TDFA): seeding-state s1 carries both
      // saveMarker=true and a lookaheadAcceptRule transition.
      final synthSeedLa = Tdfa(
        unicode: true,
        unicodeIgnoreCaseWordBoundary: false,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alphabet,
        rules: <TdfaRule>[
          TdfaRule(
            id: 0,
            name: 'r0',
            captures: <TdfaCapture>[
              TdfaCapture(group: 1, name: null, startReg: 0, endReg: 1),
            ],
          ),
          TdfaRule(
            id: 1,
            name: 'r1',
            matchEndReg: 4,
            captures: <TdfaCapture>[
              TdfaCapture(group: 1, name: null, startReg: 2, endReg: 3),
            ],
          ),
        ],
        startStates: TdfaStartStates.uniform(0),
        registerCount: 5,
        outputRegisterCount: 5,
        needsMarker: true,
        fallbackAnalyzed: true,
        fallthru: <bool>[true, false, true],
        tagCommands: <List<IrTagOp>>[
          const <IrTagOp>[],
          const <IrTagOp>[IrTagOp.setPos(0), IrTagOp.setPos(4)],
          const <IrTagOp>[IrTagOp.setPos(1)],
          const <IrTagOp>[IrTagOp.setPos(2)],
          const <IrTagOp>[IrTagOp.setPos(3)],
        ],
        states: <TdfaState>[
          TdfaState(
            id: 0,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cA, to: 1, tagCmd: 1),
            ],
          ),
          TdfaState(
            id: 1,
            acceptRule: 0,
            finalTagCmd: 2,
            eofAcceptRule: 0,
            eofTagCmd: 2,
            saveMarker: true,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cB, to: 2, tagCmd: 3),
              TdfaTransition(
                classId: cC,
                to: null,
                lookaheadAcceptRule: 1,
                lookaheadTagCmd: 4,
              ),
            ]..sort((a, b) => a.classId.compareTo(b.classId)),
          ),
          TdfaState(id: 2),
        ],
      );

      final allocSeed = allocateRegisters(synthSeedLa, minimizeAfter: false);
      final r0OutSeed = allocSeed.rules[0].outputRegisters.toSet();
      final s1LaWritten = <int>{
        for (final op
            in allocSeed.tagCommands[allocSeed.states[1]
                .transitionFor(cC)!
                .lookaheadTagCmd])
          op.dst,
      };
      expect(s1LaWritten.intersection(r0OutSeed), isEmpty);

      final origSeedIr = synthSeedLa.toScannerIr();
      final allocSeedIr = allocSeed.toScannerIr();
      for (final input in const <String>['a', 'ab', 'ac']) {
        expect(
          interpretScannerIr(allocSeedIr, input, 0),
          interpretScannerIr(origSeedIr, input, 0),
          reason: 'synthSeedLa input="$input"',
        );
      }
    });

    test('synthetic clobbering fallthru transition preserves fallback '
        'side-effect under !useEffectiveEnd (Challenger 1 Challenge 2)', () {
      final alphabet = _makeSimpleAlphabet(r'a');
      final cA = alphabet.classOf(0x61);

      // Minimal 2-state reproducer: s0 saves r0 (caps=[(0, 0)]), then
      // fallthru transition s0 --'a'--> s1 writes SetNeg(1), clearing cap end
      // before EOF fallback at s1. DCE must NOT drop SetNeg(1).
      final tdfa = Tdfa(
        unicode: true,
        unicodeIgnoreCaseWordBoundary: false,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alphabet,
        rules: <TdfaRule>[
          TdfaRule(
            id: 0,
            name: 'r0',
            captures: <TdfaCapture>[
              TdfaCapture(group: 1, name: null, startReg: 0, endReg: 1),
            ],
          ),
        ],
        startStates: TdfaStartStates.uniform(0),
        registerCount: 2,
        outputRegisterCount: 2,
        needsMarker: true,
        fallbackAnalyzed: true,
        fallthru: <bool>[false, true],
        tagCommands: <List<IrTagOp>>[
          const <IrTagOp>[],
          const <IrTagOp>[IrTagOp.setPos(0), IrTagOp.setPos(1)],
          const <IrTagOp>[IrTagOp.setNeg(1)],
        ],
        states: <TdfaState>[
          TdfaState(
            id: 0,
            acceptRule: 0,
            finalTagCmd: 1,
            eofAcceptRule: 0,
            eofTagCmd: 1,
            saveMarker: true,
            transitions: <TdfaTransition>[
              TdfaTransition(classId: cA, to: 1, tagCmd: 2),
            ],
          ),
          TdfaState(id: 1),
        ],
      );

      final origIr = tdfa.toScannerIr()..validate();
      final alloc = allocateRegisters(tdfa, minimizeAfter: false);
      final allocIr = alloc.toScannerIr()..validate();

      expect(
        interpretScannerIr(origIr, 'a', 0),
        IrMatch(
          ruleId: 0,
          start: 0,
          end: 0,
          captures: const <(int, int)?>[null],
        ),
      );
      expect(
        interpretScannerIr(allocIr, 'a', 0),
        interpretScannerIr(origIr, 'a', 0),
      );
      expect(
        interpretScannerIr(allocIr, '', 0),
        interpretScannerIr(origIr, '', 0),
      );
    });
  });
}

// ---------------------------------------------------------------------------
// Part 2 Helpers
// ---------------------------------------------------------------------------

final class _CompiledWithFallback {
  _CompiledWithFallback({
    required this.alphabet,
    required this.tdfa,
    required this.fallback,
    required this.ir,
  });

  final AlphabetPartition alphabet;
  final Tdfa tdfa;
  final FallbackAnalysisResult fallback;
  final ScannerIr ir;
}

_CompiledWithFallback _compileWithFallback(
  List<_RuleInput> specs, {
  bool unicode = true,
  MatchPolicy matchPolicy = MatchPolicy.longestMatch,
  bool allowEmptyMatch = false,
  bool checkShadowing = true,
}) {
  final compiled = _compileRules(
    specs,
    unicode: unicode,
    matchPolicy: matchPolicy,
  );
  final fb = analyzeFallbacksAndDiagnostics(
    compiled.tdfa,
    allowEmptyMatch: allowEmptyMatch,
    checkShadowing: checkShadowing,
  );
  final ir = compiled.tdfa.toScannerIr()..validate();
  return _CompiledWithFallback(
    alphabet: compiled.alphabet,
    tdfa: compiled.tdfa,
    fallback: fb,
    ir: ir,
  );
}

AlphabetPartition _makeSimpleAlphabet(String chars) {
  final ast = parseRegex(chars, unicode: true);
  final node = lowerRegexToUtf16(
    ast,
    unicode: true,
    caseSensitive: true,
    dotAll: false,
  );
  return partitionAlphabet(<LoweredNode>[node], unicode: true);
}
