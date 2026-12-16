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

import 'package:re2dart/compiler.dart';
import 'package:re2dart/re2dart.dart';
import 'package:re2dart/src/dfa/subset_check.dart';
import 'package:re2dart/src/runtime/lazy_source_span.dart';
import 'package:source_span/source_span.dart';
import 'package:test/test.dart';

void _writeTempWorkspaceConfig(Directory tempDir) {
  final configUri = Isolate.packageConfigSync!;
  final raw =
      jsonDecode(File.fromUri(configUri).readAsStringSync())
          as Map<String, Object?>;
  final packages = (raw['packages']! as List<Object?>)
      .cast<Map<String, Object?>>();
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

void _assertTableAndIrParity(
  ScannerIr ir,
  String input,
  int start, {
  required bool sticky,
}) {
  final expected = interpretScannerIr(
    ir,
    input,
    start,
    stickySurrogateStepBack: sticky,
  );
  final jsonIr = ScannerIr.fromJson(
    jsonDecode(emitJson(ir)) as Map<String, Object?>,
  );
  expect(
    interpretScannerIr(
      jsonIr,
      input,
      start,
      stickySurrogateStepBack: sticky,
    ),
    equals(expected),
  );

  for (final layout in <TableLayout>[
    TableLayout.equivalenceStride,
    TableLayout.rowDisplacement,
  ]) {
    final table = buildScannerTable(ir, layout: layout);
    final regs = createTableRegisters(table);
    final matchOut = createTableMatchOut();
    final ruleId = sticky
        ? runTableMatch(table, input, start, regs, matchOut)
        : runTableMatchAt(table, input, start, regs, matchOut);
    if (expected == null) {
      expect(ruleId, equals(-1), reason: 'layout=$layout');
    } else {
      expect(ruleId, equals(expected.ruleId), reason: 'layout=$layout');
      expect(
        (matchOut[0], matchOut[1]),
        equals((expected.start, expected.end)),
        reason: 'layout=$layout',
      );
      final irRule = ir.rules[ruleId];
      final caps = <(int, int)?>[
        for (final c in irRule.captures)
          regs != null && regs[c.startReg] >= 0 && regs[c.endReg] >= 0
              ? (regs[c.startReg], regs[c.endReg])
              : null,
      ];
      expect(caps, equals(expected.captures), reason: 'layout=$layout');
    }
  }
}

void main() {
  // =========================================================================
  // 1. LA-TDFA Shared-Lookahead Pruning, Tie-Breaking & Shadowing (M1-M3 #1)
  // =========================================================================
  group('LA-TDFA shared-lookahead longestMatch dominance & diagnostics', () {
    test(
      'single-rule longestMatch preserves longer @matchEnd across shared '
      'trailing-lookahead TNFA states and 4-way invariance',
      () {
        final cases =
            <
              ({
                String pattern,
                String r1,
                String r2,
                List<String> inputs,
                bool allowEmpty,
                List<(int, int)?>? expectedFirstInputCaptures,
              })
            >[
              (
                pattern: r'(a|ab)(?=b?c)',
                r1: r'a|ab',
                r2: r'b?c',
                inputs: <String>['abc', 'ac', 'abbc', 'ab', 'a'],
                allowEmpty: false,
                expectedFirstInputCaptures: <(int, int)?>[(0, 2)],
              ),
              (
                pattern: r'(a|ab)(?=(b?c))',
                r1: r'a|ab',
                r2: r'b?c',
                inputs: <String>['abc', 'ac', 'abbc'],
                allowEmpty: false,
                expectedFirstInputCaptures: <(int, int)?>[(0, 2), (2, 3)],
              ),
              (
                pattern: r'(?<p>a|ab)(?=b+)',
                r1: r'a|ab',
                r2: r'b+',
                inputs: <String>['abbb', 'abb', 'ab', 'a'],
                allowEmpty: false,
                expectedFirstInputCaptures: <(int, int)?>[(0, 2)],
              ),
              (
                pattern: r'a+?(?=a+b)',
                r1: r'a+?',
                r2: r'a+b',
                inputs: <String>['aaab', 'aab', 'ab', 'aaa'],
                allowEmpty: false,
                expectedFirstInputCaptures: const <(int, int)?>[],
              ),
              (
                pattern: r'(?:|a)(?=a*)',
                r1: r'(?:|a)',
                r2: r'a*',
                inputs: <String>['a', 'aa', '', 'b'],
                allowEmpty: true,
                expectedFirstInputCaptures: const <(int, int)?>[],
              ),
              (
                pattern: r'(?:[ab]|a){1,2}?(?=([bc]+))',
                r1: r'(?:[ab]|a){1,2}?',
                r2: r'[bc]+',
                inputs: <String>['abc', 'abbc', 'ac', 'bbc'],
                allowEmpty: false,
                expectedFirstInputCaptures: <(int, int)?>[(2, 3)],
              ),
              (
                pattern: r'[ab]+(?=a[ab]{2}b)',
                r1: r'[ab]+',
                r2: r'a[ab]{2}b',
                inputs: <String>[
                  'aaabaaab',
                  'abaabb',
                  'baaaab',
                  'aaab',
                  'aaaaab',
                ],
                allowEmpty: false,
                expectedFirstInputCaptures: const <(int, int)?>[],
              ),
            ];

        for (final tc in cases) {
          final re1Exact = RegExp('^(?:${tc.r1})\$', unicode: true);
          final re2Prefix = RegExp(tc.r2, unicode: true);

          ScannerIr? baselineIr;
          for (final minimize in const <bool>[false, true]) {
            for (final alloc in const <bool>[false, true]) {
              final compiled = compileScanner(
                <RuleSpec>[RuleSpec('r0', RulePattern.regexp(tc.pattern))],
                matchPolicy: MatchPolicy.longestMatch,
                allowEmptyMatch: tc.allowEmpty,
                minimize: minimize,
                allocateRegisters: alloc,
              );
              final ir = compiled.toIr();
              baselineIr ??= ir;

              for (var idx = 0; idx < tc.inputs.length; idx++) {
                final inp = tc.inputs[idx];
                int? oracleEnd;
                for (var end = inp.length; end >= 0; end--) {
                  if (re1Exact.hasMatch(inp.substring(0, end)) &&
                      re2Prefix.matchAsPrefix(inp, end) != null) {
                    oracleEnd = end;
                    break;
                  }
                }
                final actual = interpretScannerIr(ir, inp, 0);
                expect(
                  actual?.end,
                  equals(oracleEnd),
                  reason:
                      'pattern=${tc.pattern} inp="$inp" '
                      'min=$minimize alloc=$alloc',
                );
                expect(
                  actual,
                  equals(interpretScannerIr(baselineIr, inp, 0)),
                  reason:
                      '4-way invariance mismatch on ${tc.pattern} inp="$inp"',
                );
                if (idx == 0 && tc.expectedFirstInputCaptures != null) {
                  expect(
                    actual?.captures,
                    equals(tc.expectedFirstInputCaptures),
                    reason: 'captures on ${tc.pattern} inp="$inp"',
                  );
                }
                _assertTableAndIrParity(ir, inp, 0, sticky: true);
              }
            }
          }
        }
      },
    );

    test(
      'multi-rule longestMatch tie-breaking selects highest-priority longest '
      'rule on shared-lookahead rules',
      () {
        final c1 = compileScanner(
          const <RuleSpec>[
            RuleSpec('r0', RulePattern.regexp(r'(?:a|ab)(?=b?c)')),
            RuleSpec('r1', RulePattern.regexp(r'ab')),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          interpretScannerIr(c1.toIr(), 'abc', 0),
          equals(IrMatch(ruleId: 0, start: 0, end: 2)),
        );
        _assertTableAndIrParity(c1.toIr(), 'abc', 0, sticky: false);

        final c2 = compileScanner(
          const <RuleSpec>[
            RuleSpec('r0', RulePattern.regexp(r'a(?=b[cd])')),
            RuleSpec('r1', RulePattern.regexp(r'ab(?=c)')),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          interpretScannerIr(c2.toIr(), 'abc', 0),
          equals(IrMatch(ruleId: 1, start: 0, end: 2)),
        );
        expect(
          interpretScannerIr(c2.toIr(), 'abd', 0),
          equals(IrMatch(ruleId: 0, start: 0, end: 1)),
        );
        _assertTableAndIrParity(c2.toIr(), 'abc', 0, sticky: false);
        _assertTableAndIrParity(c2.toIr(), 'abd', 0, sticky: false);
      },
    );

    test(
      'unshadowed shared-lookahead rule compiles cleanly under checkShadowing',
      () {
        final compiled = compileScanner(
          const <RuleSpec>[
            RuleSpec('r0', RulePattern.regexp(r'a')),
            RuleSpec('r1', RulePattern.regexp(r'(?:a|ab)(?=b*)')),
          ],
          matchPolicy: MatchPolicy.longestMatch,
          checkShadowing: true,
        );
        expect(
          interpretScannerIr(compiled.toIr(), 'ab', 0),
          equals(IrMatch(ruleId: 1, start: 0, end: 2)),
        );
        expect(
          interpretScannerIr(compiled.toIr(), 'ac', 0),
          equals(IrMatch(ruleId: 0, start: 0, end: 1)),
        );
      },
    );

    test(
      'hasLeftmostLongestConflict detects shared-lookahead leftmost vs longest '
      'divergences and gates ScannerMode.regexp',
      () {
        for (final pat in const <String>[
          r'(?:a|ab)(?=b?c)',
          r'(?<p>a|ab)(?=b+)',
          r'(?:[ab]|a){1,2}?(?=([bc]+))',
          r'a+?(?=a+b)',
        ]) {
          expect(
            hasLeftmostLongestConflict(parseRegex(pat), unicode: true),
            isTrue,
            reason: 'Expected conflict on $pat',
          );
        }

        // Irreducible reluctant quantifier + shared lookahead must reject in
        // ScannerMode.regexp rather than silently emitting divergent RegExp!
        final irreducible = compileScanner(
          const <RuleSpec>[
            RuleSpec('r0', RulePattern.regexp(r'(?:[ab]|a){1,2}?(?=([bc]+))')),
          ],
          matchPolicy: MatchPolicy.longestMatch,
        );
        expect(
          irreducible.toDartRegExp,
          throwsA(isA<ScannerCompileException>()),
        );
      },
    );
  });

  // =========================================================================
  // 2. Annex B `\k<...>` & Parser Edge Cases (M1-M3 #3 / M5 Ported #1 / §2.3)
  // =========================================================================
  group('Annex B \\k escapes, surrogates & control escapes in parseRegex', () {
    test(
      'unicode: false without named captures treats \\k and \\k<...> as '
      'identity escape "k" matching dart:core RegExp',
      () {
        final cases = <(String pattern, List<String> probes)>[
          (r'\k', <String>['k', 'a']),
          (r'\k<', <String>['k<', 'k']),
          (r'\k<>', <String>['k<>', 'k<']),
          (r'\k<foo>', <String>['k<foo>', 'k<bar>', 'foo']),
          (r'\k<a>+', <String>['k<a>>>', 'k<a>', 'k<']),
          (r'\k<a>\{1,a}', <String>['k<a>{1,a}', 'k<a>']),
          (r'[\k<a>]+', <String>['ka<>', 'k', 'b']),
        ];

        for (final (pat, probes) in cases) {
          final dartRe = RegExp(pat, unicode: false);
          final compiled = compileScanner(
            <RuleSpec>[RuleSpec('r', RulePattern.regexp(pat))],
            unicode: false,
            matchPolicy: MatchPolicy.leftmostFirst,
            allowEmptyMatch: true,
          );
          final ir = compiled.toIr();
          for (final p in probes) {
            final expected = dartRe.matchAsPrefix(p, 0);
            final actual = interpretScannerIr(ir, p, 0);
            expect(
              actual == null ? null : (actual.start, actual.end),
              equals(expected == null ? null : (expected.start, expected.end)),
              reason: 'pat=$pat probe="$p"',
            );
          }
        }
      },
    );

    test(
      'unicode: false with preceding or forward named captures rejects \\k '
      'with exact error spans, and unicode: true always rejects \\k',
      () {
        final unicodeFalseRejects =
            <(String pattern, int start, int end, bool dartRegExpAlsoRejects)>[
              (r'(?<x>a)\k<x>', 7, 12, false),
              (r'\k<x>(?<x>a)', 0, 5, false),
              (r'\k<foo>(?<x>a)', 0, 7, true),
              (r'\k<(?<x>a)', 0, 8, true),
              (r'\k(?<x>a)', 0, 2, true),
              (r'[\k<x>](?<x>a)', 1, 3, true),
              (r'(?<x>a)[\k<x>]', 8, 10, true),
            ];

        for (final (pat, expStart, expEnd, dartRejects)
            in unicodeFalseRejects) {
          if (dartRejects) {
            expect(
              () => RegExp(pat, unicode: false),
              throwsFormatException,
              reason: 'dart:core RegExp must also reject $pat',
            );
          }
          try {
            parseRegex(pat, unicode: false);
            fail('Expected SourceSpanFormatException for $pat');
          } on SourceSpanFormatException catch (e) {
            expect(
              (e.span?.start.offset, e.span?.end.offset),
              equals((expStart, expEnd)),
              reason: 'Span mismatch for $pat: $e',
            );
          }
        }

        for (final pat in const <String>[r'\k', r'\k<foo>', r'[\k]']) {
          expect(
            () => parseRegex(pat, unicode: true),
            throwsA(isA<SourceSpanFormatException>()),
            reason: 'unicode: true must reject $pat',
          );
        }
      },
    );

    test(
      'Annex B \\u{12}, [\\c-a] vs [Z-\\c!], mixed surrogate escapes, and '
      'group-name surrogate escapes match dart:core RegExp',
      () {
        // unicode: false \u{12} is 'u' repeated 12 times outside [...] and
        // literal characters inside [\u{12}].
        final u12 = compileScanner(
          const <RuleSpec>[RuleSpec('r', RulePattern.regexp(r'\u{12}'))],
          unicode: false,
        );
        expect(
          interpretScannerIr(u12.toIr(), 'u' * 12, 0)?.end,
          equals(12),
        );
        expect(interpretScannerIr(u12.toIr(), '\u0012', 0), isNull);

        final u12Class = compileScanner(
          const <RuleSpec>[RuleSpec('r', RulePattern.regexp(r'[\u{12}]+'))],
          unicode: false,
        );
        expect(
          interpretScannerIr(u12Class.toIr(), 'u{12}', 0)?.end,
          equals(5),
        );

        // [\c-a] fails (range 'c'-'a' out of order after '\' emitted for \c),
        // while [Z-\c!] succeeds (range 'Z'..'\\' + 'c' + '!').
        expect(
          () => parseRegex(r'[\c-a]', unicode: false),
          throwsA(isA<SourceSpanFormatException>()),
        );
        final zToBs = compileScanner(
          const <RuleSpec>[RuleSpec('r', RulePattern.regexp(r'[Z-\c!]+'))],
          unicode: false,
        );
        expect(
          interpretScannerIr(zToBs.toIr(), r'Z[\c!', 0)?.end,
          equals(5),
        );

        // Mixed surrogate escapes in unicode: true must NOT fuse into U+1F600!
        for (final pat in <String>[
          '\uD83D'
              r'\uDE00',
          r'\uD83D'
              '\uDE00',
          r'\u{D83D}\u{DE00}',
        ]) {
          final dartRe = RegExp(pat, unicode: true);
          expect(dartRe.matchAsPrefix('😀', 0), isNull);
          final comp = compileScanner(
            <RuleSpec>[RuleSpec('r', RulePattern.regexp(pat))],
            unicode: true,
            checkShadowing: false,
          );
          expect(
            interpretScannerIr(comp.toIr(), '😀', 0),
            isNull,
            reason: 'Mixed surrogate pattern must not match 😀',
          );
        }

        // Capture group name surrogate escapes.
        expect(
          (parseRegex(r'(?<\uD800\uDC00>a)', unicode: true) as CaptureNode)
              .name,
          equals('\u{10000}'),
        );
        expect(
          (parseRegex(r'(?<\u{10000}>a)', unicode: true) as CaptureNode).name,
          equals('\u{10000}'),
        );
        for (final badGroup in <String>[
          r'(?<\uD800\u{DC00}>a)',
          '(?<\uD800\\uDC00>a)',
        ]) {
          expect(
            () => parseRegex(badGroup, unicode: true),
            throwsA(isA<SourceSpanFormatException>()),
          );
        }
      },
    );
  });

  // =========================================================================
  // 3. `ScannerIr` JSON Backwards Compatibility, DOT/Mermaid & Table 0x8000
  // =========================================================================
  group(
    'IrStartStates JSON v1 compatibility, visualization & classCount=0x8000',
    () {
      test(
        'IrStartStates omits afterUnicodeIgnoreCaseWord when equal to afterWord '
        'and round-trips when distinct',
        () {
          final singleMode = compileScanner(const <RuleSpec>[
            RuleSpec('iu', RulePattern.regexp(r'\bfoo', caseSensitive: false)),
          ]);
          final singleJson =
              jsonDecode(singleMode.toJson()) as Map<String, Object?>;
          final singleStarts =
              singleJson['startStates']! as Map<String, Object?>;
          expect(
            singleStarts.containsKey('afterUnicodeIgnoreCaseWord'),
            isFalse,
          );
          expect(
            ScannerIr.fromJson(singleJson),
            equals(singleMode.toIr()),
          );
          expect(
            singleMode.toDot().contains('afterUnicodeIgnoreCaseWord'),
            isFalse,
          );
          expect(
            singleMode.toMermaid().contains('afterUnicodeIgnoreCaseWord'),
            isFalse,
          );

          final mixed = compileScanner(const <RuleSpec>[
            RuleSpec('cs', RulePattern.regexp(r'\ba', caseSensitive: true)),
            RuleSpec('ci', RulePattern.regexp(r'\bb', caseSensitive: false)),
          ]);
          expect(
            mixed.toIr().startStates.afterUnicodeIgnoreCaseWord,
            isNot(equals(mixed.toIr().startStates.afterWord)),
          );
          final mixedJson = jsonDecode(mixed.toJson()) as Map<String, Object?>;
          final mixedStarts = mixedJson['startStates']! as Map<String, Object?>;
          expect(mixedStarts.containsKey('afterUnicodeIgnoreCaseWord'), isTrue);
          expect(ScannerIr.fromJson(mixedJson), equals(mixed.toIr()));
          expect(
            mixed.toDot().contains('afterUnicodeIgnoreCaseWord'),
            isTrue,
          );
          expect(
            mixed.toMermaid().contains('afterUnicodeIgnoreCaseWord'),
            isTrue,
          );
        },
      );

      test(
        'buildScannerTable and validateScannerTable accept classCount == 0x10000 '
        '(maxClassId == 0xFFFF) and reject 0x10001 (M4a-6)',
        () {
          final ranges = <IrAlphabetRange>[
            for (var i = 0; i < 0xFFFE; i++)
              IrAlphabetRange(start: i, end: i + 1, classId: i + 1),
            const IrAlphabetRange(
              start: 0xFFFE,
              end: 0x10000,
              classId: 0xFFFF,
            ),
          ];
          final ir = ScannerIr(
            unicode: true,
            matchPolicy: MatchPolicy.longestMatch,
            alphabet: IrAlphabet(classCount: 0x10000, ranges: ranges),
            registerCount: 0,
            needsMarker: false,
            rules: <IrRule>[IrRule(id: 0, name: 'r0')],
            startStates: const IrStartStates.uniform(0),
            tagCommands: const <List<IrTagOp>>[<IrTagOp>[]],
            states: <IrState>[
              IrState(
                id: 0,
                transitions: const <IrTransition>[
                  IrTransition(classId: 0xFFFF, to: 1),
                ],
              ),
              IrState(id: 1, acceptRule: 0, eofAcceptRule: 0),
            ],
          )..validate();

          final table = buildScannerTable(
            ir,
            layout: TableLayout.rowDisplacement,
          );
          expect(table.classCount, equals(0x10000));
          final out = createTableMatchOut();
          expect(runTableMatch(table, '\uFFFF', 0, null, out), equals(0));
          expect((out[0], out[1]), equals((0, 1)));
          expect(runTableMatch(table, '\u0000', 0, null, out), equals(-1));

          // classSwitch also supports maxClassId == 0xFFFF cleanly!
          final csCode = emitDartCode(ir, strategy: CodeStrategy.classSwitch);
          expect(csCode, contains('decodeScannerTable('));
          expect(csCode, isNot(contains(r'\u')));

          // classCount == 0x10001 (maxClassId == 0x10000) exceeds 16-bit limit.
          final tooManyRanges = <IrAlphabetRange>[
            for (var i = 0; i < 0x10000; i++)
              IrAlphabetRange(start: i, end: i + 1, classId: i + 1),
          ];
          final badIr = ScannerIr(
            unicode: true,
            matchPolicy: MatchPolicy.longestMatch,
            alphabet: IrAlphabet(classCount: 0x10001, ranges: tooManyRanges),
            registerCount: 0,
            needsMarker: false,
            rules: <IrRule>[IrRule(id: 0, name: 'r0')],
            startStates: const IrStartStates.uniform(0),
            tagCommands: const <List<IrTagOp>>[<IrTagOp>[]],
            states: <IrState>[
              IrState(id: 0, acceptRule: 0, eofAcceptRule: 0),
            ],
          )..validate();
          expect(
            () => buildScannerTable(badIr, layout: TableLayout.rowDisplacement),
            throwsA(isA<ScannerCompileException>()),
          );
          expect(
            () => emitDartCode(badIr, strategy: CodeStrategy.classSwitch),
            throwsA(isA<ScannerCompileException>()),
          );
        },
      );
    },
  );

  // =========================================================================
  // 4. Batched Live 8-Mode + `dart analyze --fatal-infos` Verification
  //    (M4a-1, M4a-2, M4a-3, M4a-4, M4a-5, M4a-7, Property-2)
  // =========================================================================
  group('Live dart analyze --fatal-infos & 8-mode emitter regressions', () {
    late Directory tempDir;
    late Map<String, Object?> runReport;
    late int loopSwitch66Len;
    late String classSwitchCaretDotCode;

    setUpAll(() {
      tempDir = Directory.systemTemp.createTempSync('re2dart_m6a_adv_');
      _writeTempWorkspaceConfig(tempDir);

      // --- Case A (M4a-1): 66-interval 4-state loopSwitch tunneling guard ---
      final aChars = List<String>.generate(
        66,
        (i) => '\\u${(0x0100 + i * 2).toRadixString(16).padLeft(4, '0')}',
      ).join();
      final bChars = List<String>.generate(
        66,
        (i) => '\\u${(0x0200 + i * 2).toRadixString(16).padLeft(4, '0')}',
      ).join();
      final compBst = compileScanner(<RuleSpec>[
        RuleSpec('r', RulePattern.regexp('((?:[$aChars])|[$bChars]){3}')),
      ]);
      expect(compBst.toIr().states.length, equals(4));
      final bstLoopSwitchSrc = compBst.toDartCode(
        strategy: CodeStrategy.loopSwitch,
        standaloneClassName: 'BstLoopSwitchMatcher',
      );
      loopSwitch66Len = bstLoopSwitchSrc.length;
      File('${tempDir.path}/bst_loop_switch.dart').writeAsStringSync(
        bstLoopSwitchSrc,
      );

      // --- Case B (Property-2): classSwitch `^.` unused classifier omission ---
      final compCaretDot = compileScanner(
        const <RuleSpec>[
          RuleSpec(
            'r',
            RulePattern.regexp(r'^.', multiLine: true, dotAll: true),
          ),
        ],
        unicode: false,
      );
      classSwitchCaretDotCode = compCaretDot.toDartCode(
        strategy: CodeStrategy.classSwitch,
        standaloneClassName: 'CaretDotClassSwitch',
      );
      File('${tempDir.path}/caret_dot_cs.dart').writeAsStringSync(
        classSwitchCaretDotCode,
      );

      // --- Case C (M4a-2): regexp wrapped prefix + inner capture & URI ---
      final compWrap = compileScanner(const <RuleSpec>[
        RuleSpec(
          'r0',
          RulePattern.regexp(r'(?:(?<p>a+)|b+)?(?<x>c+)(?:d+|e+)?'),
        ),
      ]);
      File('${tempDir.path}/wrap_re.dart').writeAsStringSync(
        compWrap.toDartRegExp(standaloneClassName: 'WrapReMatcher'),
      );
      File('${tempDir.path}/wrap_code.dart').writeAsStringSync(
        compWrap.toDartCode(standaloneClassName: 'WrapCodeMatcher'),
      );

      final compUri = compileScanner(const <RuleSpec>[
        RuleSpec(
          'uri',
          RulePattern.regexp(
            r'(?<s>[a-z]+)://(?:(?<u>[a-z]+)@)?(?<h>[a-z]+)'
            r'(?::(?<p>[0-9]+))?(?<path>(?:/[a-z]*)?)',
          ),
        ),
        RuleSpec('ws', RulePattern.regexp(r'\s+')),
      ]);
      ScannerBindingSpec makeUriBind(String genName) => ScannerBindingSpec(
        className: 'UriLex',
        generatedClassName: genName,
        tokenType: '(String, String?, String, int?, String)',
        isVoidScanner: false,
        rules: <RuleActionBinding>[
          RuleActionBinding(
            methodName: '_uri',
            returnKind: RuleReturnKind.value,
            params: const <CaptureParamBinding>[
              CaptureParamBinding(
                paramName: 's',
                captureGroup: 1,
                dartType: CaptureDartType.string,
                isNullable: false,
              ),
              CaptureParamBinding(
                paramName: 'u',
                captureGroup: 2,
                dartType: CaptureDartType.string,
                isNullable: true,
              ),
              CaptureParamBinding(
                paramName: 'h',
                captureGroup: 3,
                dartType: CaptureDartType.string,
                isNullable: false,
              ),
              CaptureParamBinding(
                paramName: 'p',
                captureGroup: 4,
                dartType: CaptureDartType.intType,
                isNullable: true,
                needsOverflowCheck: true,
              ),
              CaptureParamBinding(
                paramName: 'path',
                captureGroup: 5,
                dartType: CaptureDartType.string,
                isNullable: false,
              ),
            ],
          ),
          RuleActionBinding(
            methodName: '_ws',
            returnKind: RuleReturnKind.voidSkip,
          ),
        ],
      );
      File('${tempDir.path}/uri_lex.g.dart').writeAsStringSync(
        "part of 'uri_lex.dart';\n\n"
        '${compUri.toDartCode(binding: makeUriBind(r"_$UriLexCode"))}\n\n'
        '${compUri.toDartTable(binding: makeUriBind(r"_$UriLexTable"))}\n\n'
        '${compUri.toDartRegExp(binding: makeUriBind(r"_$UriLexRegexp"))}\n',
      );
      File('${tempDir.path}/uri_lex.dart').writeAsStringSync('''
import 'package:re2dart/re2dart.dart';

part 'uri_lex.g.dart';

abstract class UriLex extends Scanner<(String, String?, String, int?, String)> {
  UriLex._(super.source, {super.sourceUrl});
  factory UriLex.code(String s, {Uri? sourceUrl}) = _\$UriLexCode;
  factory UriLex.table(String s, {Uri? sourceUrl}) = _\$UriLexTable;
  factory UriLex.regexp(String s, {Uri? sourceUrl}) = _\$UriLexRegexp;

  (String, String?, String, int?, String) _uri(
    String s,
    String? u,
    String h,
    int? p,
    String path,
  ) => (s, u, h, p, path);

  void _ws() {}
}
''');

      // --- Case D (M4a-3): regexp mid-surrogate matchAt with captures ---
      final compMidSurr = compileScanner(
        const <RuleSpec>[
          RuleSpec('dot', RulePattern.regexp(r'.')),
          RuleSpec('capNwb', RulePattern.regexp(r'(a)?()\B')),
        ],
        unicode: true,
        matchPolicy: MatchPolicy.leftmostFirst,
        allowEmptyMatch: true,
      );
      File('${tempDir.path}/mid_surr_re.dart').writeAsStringSync(
        compMidSurr.toDartRegExp(standaloneClassName: 'MidSurrRe'),
      );
      File('${tempDir.path}/mid_surr_code.dart').writeAsStringSync(
        compMidSurr.toDartCode(standaloneClassName: 'MidSurrCode'),
      );
      File('${tempDir.path}/mid_surr_table.dart').writeAsStringSync(
        compMidSurr.toDartTable(standaloneClassName: 'MidSurrTable'),
      );

      // --- Case E (M1-M3 #2 / M4a-4): Mixed /u + /iu \b & \B across 7 modes ---
      final compMixedWb = compileScanner(const <RuleSpec>[
        RuleSpec('csWordB', RulePattern.regexp(r'\ba', caseSensitive: true)),
        RuleSpec('csNonWordB', RulePattern.regexp(r'\Be', caseSensitive: true)),
        RuleSpec('ciWordB', RulePattern.regexp(r'\bb', caseSensitive: false)),
        RuleSpec('longS', RulePattern.regexp(r'\u{017F}')),
        RuleSpec('kelvin', RulePattern.regexp(r'\u{212A}')),
        RuleSpec('any', RulePattern.regexp(r'.')),
      ]);
      ScannerBindingSpec makeMixedBind(String genName) => ScannerBindingSpec(
        className: 'MixedWbLex',
        generatedClassName: genName,
        tokenType: 'String',
        isVoidScanner: false,
        hasSourceUrlParam: false,
        rules: <RuleActionBinding>[
          for (final name in const <String>[
            'onCsWordB',
            'onCsNonWordB',
            'onCiWordB',
            'onLongS',
            'onKelvin',
            'onAny',
          ])
            RuleActionBinding(
              methodName: name,
              returnKind: RuleReturnKind.value,
            ),
        ],
      );
      File('${tempDir.path}/mixed_wb.g.dart').writeAsStringSync(
        "part of 'mixed_wb.dart';\n\n"
        '${compMixedWb.toDartCode(strategy: CodeStrategy.loopSwitch, binding: makeMixedBind(r"_$MixedLs"))}\n\n'
        '${compMixedWb.toDartCode(strategy: CodeStrategy.nestedIfs, binding: makeMixedBind(r"_$MixedNi"))}\n\n'
        '${compMixedWb.toDartCode(strategy: CodeStrategy.classSwitch, binding: makeMixedBind(r"_$MixedCs"))}\n\n'
        '${compMixedWb.toDartCode(strategy: CodeStrategy.stateFunctions, binding: makeMixedBind(r"_$MixedSf"))}\n\n'
        '${compMixedWb.toDartTable(layout: TableLayout.equivalenceStride, binding: makeMixedBind(r"_$MixedTeq"))}\n\n'
        '${compMixedWb.toDartTable(layout: TableLayout.rowDisplacement, binding: makeMixedBind(r"_$MixedTrd"))}\n\n'
        '${compMixedWb.toDartRegExp(binding: makeMixedBind(r"_$MixedRe"))}\n',
      );
      File('${tempDir.path}/mixed_wb.dart').writeAsStringSync('''
import 'package:re2dart/re2dart.dart';

part 'mixed_wb.g.dart';

abstract class MixedWbLex extends Scanner<String> {
  MixedWbLex._(super.source);
  factory MixedWbLex.ls(String s) = _\$MixedLs;
  factory MixedWbLex.ni(String s) = _\$MixedNi;
  factory MixedWbLex.cs(String s) = _\$MixedCs;
  factory MixedWbLex.sf(String s) = _\$MixedSf;
  factory MixedWbLex.teq(String s) = _\$MixedTeq;
  factory MixedWbLex.trd(String s) = _\$MixedTrd;
  factory MixedWbLex.re(String s) = _\$MixedRe;

  String onCsWordB() => 'csWordB:\$matchStart..\$matchEnd';
  String onCsNonWordB() => 'csNonWordB:\$matchStart..\$matchEnd';
  String onCiWordB() => 'ciWordB:\$matchStart..\$matchEnd';
  String onLongS() => 'longS:\$matchStart..\$matchEnd';
  String onKelvin() => 'kelvin:\$matchStart..\$matchEnd';
  String onAny() => 'any:\$matchStart..\$matchEnd';
}
''');

      // --- Case F (M4a-5 & M4a-7): Bound hygiene (class Match, BigInt, String,
      //     _re2*, Scanner<Null>, isTokenTypeNullable, nested c/c0/c1) ---
      final compHygiene = compileScanner(const <RuleSpec>[
        RuleSpec('rBigInt', RulePattern.regexp(r'(?<v>[0-9]+)')),
        RuleSpec(
          'rString',
          RulePattern.regexp(r'(?<s>[a-z]+)', caseSensitive: false),
        ),
        RuleSpec('rChain', RulePattern.regexp(r'@[0-9][a-z][0-9]')),
        RuleSpec('rTableCollide', RulePattern.string('+')),
        RuleSpec('rBucketCollide', RulePattern.string('-')),
        RuleSpec('rC', RulePattern.string('*')),
        RuleSpec('rC0', RulePattern.string('/')),
        RuleSpec('rC1', RulePattern.string('=')),
      ]);
      ScannerBindingSpec makeHygieneBind(String genName) => ScannerBindingSpec(
        className: 'HygieneLex',
        generatedClassName: genName,
        tokenType: 'Match',
        isVoidScanner: false,
        hasSourceUrlParam: false,
        rules: <RuleActionBinding>[
          RuleActionBinding(
            methodName: 'BigInt',
            returnKind: RuleReturnKind.value,
            params: const <CaptureParamBinding>[
              CaptureParamBinding(
                paramName: 'v',
                captureGroup: 1,
                dartType: CaptureDartType.bigIntType,
                isNullable: false,
              ),
            ],
          ),
          RuleActionBinding(
            methodName: 'String',
            returnKind: RuleReturnKind.value,
            params: const <CaptureParamBinding>[
              CaptureParamBinding(
                paramName: 's',
                captureGroup: 1,
                dartType: CaptureDartType.string,
                isNullable: false,
              ),
            ],
          ),
          RuleActionBinding(
            methodName: '_re2St0',
            returnKind: RuleReturnKind.value,
          ),
          RuleActionBinding(
            methodName: '_re2Table',
            returnKind: RuleReturnKind.value,
          ),
          RuleActionBinding(
            methodName: '_re2Bucket0',
            returnKind: RuleReturnKind.value,
          ),
          RuleActionBinding(
            methodName: 'c',
            returnKind: RuleReturnKind.value,
          ),
          RuleActionBinding(
            methodName: 'c0',
            returnKind: RuleReturnKind.value,
          ),
          RuleActionBinding(
            methodName: 'c1',
            returnKind: RuleReturnKind.value,
          ),
        ],
      );

      final compNullTok = compileScanner(const <RuleSpec>[
        RuleSpec('r0', RulePattern.regexp(r'[a-z]+')),
      ]);
      final nullBind = ScannerBindingSpec(
        className: 'NullTokLex',
        generatedClassName: r'_$NullTokLex',
        tokenType: 'Null',
        isVoidScanner: false,
        hasSourceUrlParam: false,
        rules: <RuleActionBinding>[
          RuleActionBinding(
            methodName: 'onWord',
            returnKind: RuleReturnKind.nullableValue,
          ),
        ],
      );
      final aliasNullableBind = ScannerBindingSpec(
        className: 'AliasTokLex',
        generatedClassName: r'_$AliasTokLex',
        tokenType: 'MaybeInt',
        isVoidScanner: false,
        isTokenTypeNullable: true,
        hasSourceUrlParam: false,
        rules: <RuleActionBinding>[
          RuleActionBinding(
            methodName: 'onWord',
            returnKind: RuleReturnKind.nullableValue,
          ),
        ],
      );

      File('${tempDir.path}/hygiene.g.dart').writeAsStringSync(
        "part of 'hygiene.dart';\n\n"
        '${compHygiene.toDartCode(strategy: CodeStrategy.loopSwitch, binding: makeHygieneBind(r"_$HygieneLs"))}\n\n'
        '${compHygiene.toDartCode(strategy: CodeStrategy.classSwitch, binding: makeHygieneBind(r"_$HygieneCs"))}\n\n'
        '${compHygiene.toDartCode(strategy: CodeStrategy.stateFunctions, binding: makeHygieneBind(r"_$HygieneSf"))}\n\n'
        '${compHygiene.toDartTable(binding: makeHygieneBind(r"_$HygieneTbl"))}\n\n'
        '${compHygiene.toDartRegExp(binding: makeHygieneBind(r"_$HygieneRe"))}\n\n'
        '${compNullTok.toDartCode(binding: nullBind)}\n\n'
        '${compNullTok.toDartTable(binding: aliasNullableBind)}\n',
      );
      File('${tempDir.path}/hygiene.dart').writeAsStringSync('''
import 'dart:core';
import 'dart:core' as core;
import 'package:re2dart/re2dart.dart';

part 'hygiene.g.dart';

typedef MaybeInt = core.int?;

final class Match {
  const Match(this.tag);
  final core.String tag;

  @core.override
  core.bool operator ==(core.Object other) =>
      other is Match && other.tag == tag;

  @core.override
  core.int get hashCode => tag.hashCode;
}

abstract class HygieneLex extends Scanner<Match> {
  HygieneLex._(super.source);
  factory HygieneLex.ls(core.String s) = _\$HygieneLs;
  factory HygieneLex.cs(core.String s) = _\$HygieneCs;
  factory HygieneLex.sf(core.String s) = _\$HygieneSf;
  factory HygieneLex.tbl(core.String s) = _\$HygieneTbl;
  factory HygieneLex.re(core.String s) = _\$HygieneRe;

  // ignore: non_constant_identifier_names
  Match BigInt(core.BigInt v) => Match('num:\$v');
  // ignore: non_constant_identifier_names
  Match String(core.String s) => Match('str:\$s');
  Match _re2St0() => const Match('chain');
  Match _re2Table() => const Match('plus');
  Match _re2Bucket0() => const Match('minus');
  Match c() => const Match('mul');
  Match c0() => const Match('div');
  Match c1() => const Match('eq');
}

abstract class NullTokLex extends Scanner<core.Null> {
  NullTokLex._(super.source);
  factory NullTokLex(core.String s) = _\$NullTokLex;
  core.Null onWord() => null;
}

abstract class AliasTokLex extends Scanner<MaybeInt> {
  AliasTokLex._(super.source);
  factory AliasTokLex(core.String s) = _\$AliasTokLex;
  MaybeInt onWord() => matchEnd - matchStart;
}
''');

      File('${tempDir.path}/runner.dart').writeAsStringSync('''
import 'dart:convert';
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

import 'bst_loop_switch.dart';
import 'caret_dot_cs.dart';
import 'hygiene.dart' as hyg;
import 'mid_surr_code.dart';
import 'mid_surr_re.dart';
import 'mid_surr_table.dart';
import 'mixed_wb.dart';
import 'uri_lex.dart';
import 'wrap_code.dart';
import 'wrap_re.dart';

List<String> _drainString(Scanner<String> s) {
  final out = <String>[];
  while (true) {
    final t = s.scan();
    if (t == null) return out;
    out.add(t);
  }
}

List<String> _drainHygiene(hyg.HygieneLex s) {
  final out = <String>[];
  while (true) {
    final t = s.scan();
    if (t == null) return out;
    out.add(t.tag);
  }
}

void main() {
  // 1. BST loopSwitch matcher
  final bstM = BstLoopSwitchMatcher();
  final bstHit = bstM.matchAsPrefix('\\u0100\\u0202\\u0104x', 0);
  final bstMiss = bstM.matchAsPrefix('\\u0101\\u0202\\u0104', 0);

  // 2. CaretDot classSwitch
  final cdM = CaretDotClassSwitch();
  final cdHit0 = cdM.matchAt('a\\nb', 0)?.end;
  final cdMiss1 = cdM.matchAt('a\\nb', 1);
  final cdHit2 = cdM.matchAt('a\\nb', 2)?.end;

  // 3. WrapRe vs WrapCode + UriLex across 3 modes
  final wRe = WrapReMatcher();
  final wCd = WrapCodeMatcher();
  var wrapAllEqual = true;
  for (final s in const <String>['bbcccee', 'aacccee', 'ccc', 'aacccdd']) {
    final r1 = wRe.matchAsPrefix(s, 0);
    final r2 = wCd.matchAsPrefix(s, 0);
    if (r1?.end != r2?.end ||
        r1?.captures.toString() != r2?.captures.toString()) {
      wrapAllEqual = false;
    }
  }

  List<Object?> drainUri(UriLex lex) {
    final items = <Object?>[];
    while (true) {
      final tok = lex.scan();
      if (tok == null) return items;
      items.add(<Object?>[tok.\$1, tok.\$2, tok.\$3, tok.\$4, tok.\$5]);
    }
  }

  const uriInput =
      'ftp://files:21 https://alice@host:80/app http://ok/';
  final uriCode = drainUri(UriLex.code(uriInput));
  final uriTable = drainUri(UriLex.table(uriInput));
  final uriRegexp = drainUri(UriLex.regexp(uriInput));

  const ovUri = 'https://alice@host:99999999999999999999999999/x';
  List<int?> overflowSpan(UriLex lex) {
    try {
      lex.scan();
      return <int?>[-1, -1];
    } on SourceSpanFormatException catch (e) {
      return <int?>[e.span?.start.offset, e.span?.end.offset];
    }
  }
  final ovCode = overflowSpan(UriLex.code(ovUri));
  final ovTable = overflowSpan(UriLex.table(ovUri));
  final ovRegexp = overflowSpan(UriLex.regexp(ovUri));

  // 4. Mid-surrogate matchAt & matchAsPrefix parity
  final msRe = MidSurrRe();
  final msCd = MidSurrCode();
  final msTb = MidSurrTable();
  var midSurrEqual = true;
  for (final (inp, off) in const <(String, int)>[
    ('😀', 0),
    ('😀', 1),
    ('😀', 2),
    ('x😀y', 1),
    ('x😀y', 2),
    ('a😀', 2),
  ]) {
    final a1 = msRe.matchAt(inp, off);
    final a2 = msCd.matchAt(inp, off);
    final a3 = msTb.matchAt(inp, off);
    final p1 = msRe.matchAsPrefix(inp, off);
    final p2 = msCd.matchAsPrefix(inp, off);
    final p3 = msTb.matchAsPrefix(inp, off);
    if (a1.toString() != a2.toString() ||
        a1.toString() != a3.toString() ||
        p1.toString() != p2.toString() ||
        p1.toString() != p3.toString()) {
      midSurrEqual = false;
    }
  }

  // 5. Mixed /u + /iu word boundaries across all 7 bound modes
  const mixedInput = '\\u017Fa\\u212Aa\\u017Fb\\u212Ab\\u017Fe\\u212Aesaesb';
  final mixedBaseline = _drainString(MixedWbLex.ls(mixedInput));
  final mixedAllEqual = <List<String>>[
    _drainString(MixedWbLex.ni(mixedInput)),
    _drainString(MixedWbLex.cs(mixedInput)),
    _drainString(MixedWbLex.sf(mixedInput)),
    _drainString(MixedWbLex.teq(mixedInput)),
    _drainString(MixedWbLex.trd(mixedInput)),
    _drainString(MixedWbLex.re(mixedInput)),
  ].every((r) => r.join('|') == mixedBaseline.join('|'));

  // 6. Hygiene + nested c/c0/c1 + NullTokLex + AliasTokLex
  const hygInput = '42Abc@7z9+-*/=';
  final hygBaseline = _drainHygiene(hyg.HygieneLex.ls(hygInput));
  final hygAllEqual = <List<String>>[
    _drainHygiene(hyg.HygieneLex.cs(hygInput)),
    _drainHygiene(hyg.HygieneLex.sf(hygInput)),
    _drainHygiene(hyg.HygieneLex.tbl(hygInput)),
    _drainHygiene(hyg.HygieneLex.re(hygInput)),
  ].every((r) => r.join('|') == hygBaseline.join('|'));

  final nullScanner = hyg.NullTokLex('abc');
  final nullRes = nullScanner.scan();
  final aliasScanner = hyg.AliasTokLex('hello');
  final aliasRes = aliasScanner.scan();

  print(jsonEncode(<String, Object?>{
    'bstHitEnd': bstHit?.end,
    'bstMissIsNull': bstMiss == null,
    'cd': <Object?>[cdHit0, cdMiss1 == null, cdHit2],
    'wrapAllEqual': wrapAllEqual,
    'uriCode': uriCode,
    'uriTable': uriTable,
    'uriRegexp': uriRegexp,
    'ovCode': ovCode,
    'ovTable': ovTable,
    'ovRegexp': ovRegexp,
    'midSurrEqual': midSurrEqual,
    'mixedBaseline': mixedBaseline,
    'mixedAllEqual': mixedAllEqual,
    'hygBaseline': hygBaseline,
    'hygAllEqual': hygAllEqual,
    'nullResIsNull': nullRes == null && nullScanner.position == 3,
    'aliasRes': aliasRes,
  }));
}
''');

      final analyzeRes = Process.runSync(
        Platform.resolvedExecutable,
        <String>['analyze', '--fatal-infos', tempDir.path],
      );
      expect(
        analyzeRes.exitCode,
        equals(0),
        reason:
            'dart analyze --fatal-infos failed:\n'
            'STDOUT:\n${analyzeRes.stdout}\nSTDERR:\n${analyzeRes.stderr}',
      );

      final runRes = Process.runSync(
        Platform.resolvedExecutable,
        <String>[
          '--enable-asserts',
          '--packages=${tempDir.path}/.dart_tool/package_config.json',
          '${tempDir.path}/runner.dart',
        ],
      );
      expect(
        runRes.exitCode,
        equals(0),
        reason:
            'Adversarial runner failed:\n'
            'STDOUT:\n${runRes.stdout}\nSTDERR:\n${runRes.stderr}',
      );
      runReport =
          jsonDecode((runRes.stdout as String).trim()) as Map<String, Object?>;
    });

    tearDownAll(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test(
      'CodeStrategy.loopSwitch 66-interval 4-state DFA avoids exponential '
      'BST tunneling explosion (< 250 KB) and matches accurately (M4a-1)',
      () {
        expect(loopSwitch66Len, lessThan(250 * 1024));
        expect(runReport['bstHitEnd'], equals(3));
        expect(runReport['bstMissIsNull'], isTrue);
      },
    );

    test(
      'CodeStrategy.classSwitch on ^. (multiLine + dotAll, unicode: false) '
      'omits unused classifier statics under --fatal-infos (Property-2)',
      () {
        expect(classSwitchCaretDotCode, isNot(contains('_re2AsciiEc')));
        expect(classSwitchCaretDotCode, isNot(contains('_re2UnicodeEc')));
        expect(runReport['cd'], equals(<Object?>[1, true, 3]));
      },
    );

    test(
      'ScannerMode.regexp pre-order wrapped prefix groups + inner captures '
      'and RFC 3986 URI authority match code & table modes (M4a-2 / T4-03)',
      () {
        expect(runReport['wrapAllEqual'], isTrue);
        final expectedUris = <Object?>[
          <Object?>['ftp', null, 'files', 21, ''],
          <Object?>['https', 'alice', 'host', 80, '/app'],
          <Object?>['http', null, 'ok', null, '/'],
        ];
        expect(runReport['uriCode'], equals(expectedUris));
        expect(runReport['uriTable'], equals(expectedUris));
        expect(runReport['uriRegexp'], equals(expectedUris));

        // Exact 64-bit overflow span offsets for `99999999999999999999999999`
        // inside `https://alice@host:99999999999999999999999999/x` (`19..45`).
        expect(runReport['ovCode'], equals(<Object?>[19, 45]));
        expect(runReport['ovTable'], equals(<Object?>[19, 45]));
        expect(runReport['ovRegexp'], equals(<Object?>[19, 45]));
      },
    );

    test(
      'ScannerMode.regexp standalone matchAt & matchAsPrefix match code and '
      'table at mid-surrogate UTF-16 offsets (M4a-3)',
      () {
        expect(runReport['midSurrEqual'], isTrue);
      },
    );

    test(
      'mixed /u + /iu \\b and \\B rules preserve exact lookbehind after '
      'U+017F (ſ) and U+212A (K) across all 8 modes (M1-M3 #2 / M4a-4)',
      () {
        expect(runReport['mixedAllEqual'], isTrue);
        expect(
          runReport['mixedBaseline'],
          equals(<String>[
            'longS:0..1',
            'csWordB:1..2', // \ba matches 'a' after U+017F!
            'kelvin:2..3',
            'csWordB:3..4', // \ba matches 'a' after U+212A!
            'longS:4..5',
            'any:5..6', // /iu \bb does NOT match 'b' after U+017F!
            'kelvin:6..7',
            'any:7..8', // /iu \bb does NOT match 'b' after U+212A!
            'longS:8..9',
            'any:9..10', // CS \Be MUST NOT match 'e' after U+017F -> onAny!
            'kelvin:10..11',
            'any:11..12', // CS \Be MUST NOT match 'e' after U+212A -> onAny!
            'any:12..13', // 's'
            'any:13..14', // 'a' after 's' (word->word: \ba fails -> onAny)
            'csNonWordB:14..15', // 'e' after 'a' (word->word: \Be matches!)
            'any:15..16', // 's'
            'any:16..17', // 'b' after 's' (word->word: /iu \bb fails -> onAny)
          ]),
        );
      },
    );

    test(
      'bound part scanners survive class Match, BigInt/String/_re2* method '
      'collisions, Scanner<Null>, nullable aliases, and nested c/c0/c1 locals '
      '(M4a-5 & M4a-7)',
      () {
        expect(runReport['hygAllEqual'], isTrue);
        expect(
          runReport['hygBaseline'],
          equals(<String>[
            'num:42',
            'str:Abc',
            'chain',
            'plus',
            'minus',
            'mul',
            'div',
            'eq',
          ]),
        );
        expect(runReport['nullResIsNull'], isTrue);
        expect(runReport['aliasRes'], equals(5));
      },
    );
  });

  // =========================================================================
  // 5. Additional M1–M3 §2 White-Box Adversarial Regression Cases
  // =========================================================================
  group('M1-M3 §2 white-box adversarial regressions', () {
    test(
      'sticky surrogate step-back and multiline ^ inside CRLF match dart:core '
      'RegExp (§2.2)',
      () {
        final dotComp = compileScanner(const <RuleSpec>[
          RuleSpec('dot', RulePattern.regexp(r'.')),
        ]);
        // Sticky matchAsPrefix at mid-surrogate offset 1 of '😀' steps back to 0..2.
        expect(
          interpretScannerIr(dotComp.toIr(), '😀', 1),
          equals(IrMatch(ruleId: 0, start: 0, end: 2)),
        );
        // Non-sticky matchAt at mid-surrogate offset 1 returns null.
        expect(
          interpretScannerIr(
            dotComp.toIr(),
            '😀',
            1,
            stickySurrogateStepBack: false,
          ),
          isNull,
        );

        final nwbComp = compileScanner(
          const <RuleSpec>[RuleSpec('nwb', RulePattern.regexp(r'\B'))],
          allowEmptyMatch: true,
        );
        // On 'a😀' at offset 2: step-back at 1 fails (\B between 'a' and '😀'),
        // falls back to offset 2 -> (2, 2)!
        expect(
          interpretScannerIr(nwbComp.toIr(), 'a😀', 2),
          equals(IrMatch(ruleId: 0, start: 2, end: 2)),
        );

        // Multiline ^ after \r inside \r\n matches \n at offset 1..2.
        final crlfComp = compileScanner(const <RuleSpec>[
          RuleSpec('lf', RulePattern.regexp(r'^\n', multiLine: true)),
        ]);
        expect(
          interpretScannerIr(crlfComp.toIr(), '\r\n', 1),
          equals(IrMatch(ruleId: 0, start: 1, end: 2)),
        );
      },
    );

    test(
      'ECMA-262 /iu complement-then-fold algebra, nullable capturing loops, '
      'and register swap/3-cycle bijections (§2.4)',
      () {
        final foldPatterns = <String>[
          r'\P{Ll}',
          r'[\P{Ll}]',
          r'[^\P{Ll}]',
          r'[^\p{Ll}]',
          r'\W',
          r'[\W]',
          r'[^\W]',
        ];
        const probes = <String>[
          'a',
          'A',
          's',
          'S',
          'ſ',
          'k',
          'K',
          'K',
          '\u{10400}',
          '\u{10428}',
          '\u{1E900}',
          '\u{1E922}',
        ];
        for (final pat in foldPatterns) {
          final re = RegExp(pat, unicode: true, caseSensitive: false);
          final comp = compileScanner(
            <RuleSpec>[
              RuleSpec('r', RulePattern.regexp(pat, caseSensitive: false)),
            ],
            unicode: true,
            matchPolicy: MatchPolicy.leftmostFirst,
          );
          final ir = comp.toIr();
          for (final ch in probes) {
            final exp = re.matchAsPrefix(ch, 0);
            final act = interpretScannerIr(ir, ch, 0);
            expect(
              act?.end,
              equals(exp?.end),
              reason: 'pat=$pat probe=U+${ch.runes.single.toRadixString(16)}',
            );
          }
        }

        final quantCases =
            <(String pat, String inp, List<String?> expectedGroups)>[
              (r'()?', '', <String?>[null]),
              (r'()*', '', <String?>[null]),
              (r'()??', '', <String?>[null]),
              (r'(){0,2}', '', <String?>[null]),
              (r'(){1,2}', '', <String?>['']),
              (r'((a)?){2}', 'a', <String?>['', null]),
              (r'((a)?){1,2}', 'a', <String?>['a', 'a']),
              (r'(?:(?:(a)|b){0,2}){2}', 'ab', <String?>[null]),
              (r'((a)??(a)?)?', 'a', <String?>['a', null, 'a']),
            ];
        for (final (pat, inp, expGroups) in quantCases) {
          final comp = compileScanner(
            <RuleSpec>[RuleSpec('r', RulePattern.regexp(pat))],
            matchPolicy: MatchPolicy.leftmostFirst,
            allowEmptyMatch: true,
          );
          final m = interpretScannerIr(comp.toIr(), inp, 0)!;
          final got = <String?>[
            for (final c in m.captures)
              c == null ? null : inp.substring(c.$1, c.$2),
          ];
          expect(got, equals(expGroups), reason: 'pat=$pat inp="$inp"');
        }

        // Working-register swap/3-cycle bijections + fallback protection.
        for (final pat in const <String>[
          r'[ab]*(a)[ab]{3}(?:xyz)?',
          r'(?:[ab]*(a)[ab]{2})\b(?:xyz)?',
        ]) {
          final raw = compileScanner(
            <RuleSpec>[RuleSpec('r', RulePattern.regexp(pat))],
            minimize: false,
            allocateRegisters: false,
          ).toIr();
          final opt = compileScanner(
            <RuleSpec>[RuleSpec('r', RulePattern.regexp(pat))],
            minimize: true,
            allocateRegisters: true,
          ).toIr();
          for (final inp in const <String>[
            'abaa! ',
            'abaab! ',
            'abaaabxyz',
            'abaaabxy!',
            'baababab!',
          ]) {
            expect(
              interpretScannerIr(opt, inp, 0),
              equals(interpretScannerIr(raw, inp, 0)),
              reason: 'pat=$pat inp="$inp"',
            );
          }
        }
      },
    );

    test(
      'checkCaptureSubset exact signed 64-bit decimal/hex & double boundaries (§2.5)',
      () {
        final int64Cases = <(String pat, bool valid, bool guaranteed64)>[
          (r'-9223372036854775808', true, true),
          (r'\+9223372036854775808', true, false),
          (r'9223372036854775807', true, true),
          (r'9223372036854775808', true, false),
          (r'-0x8000000000000000', true, true),
          (r'0x7fffffffffffffff', true, true),
          (r'0x8000000000000000', true, false),
          (r'-000000000000000000000009223372036854775808', true, true),
          (r'(?:99999999999999999999999[]|123)', true, true),
          (r'00x10', false, false),
        ];
        for (final (pat, valid, g64) in int64Cases) {
          final res = checkCaptureSubset(
            parseRegex(pat),
            CaptureTargetType.intType,
          );
          expect(res.isValid, equals(valid), reason: 'isValid on $pat');
          if (valid) {
            expect(
              res.isGuaranteed64BitInt,
              equals(g64),
              reason: 'isGuaranteed64BitInt on $pat',
            );
          } else {
            expect(res.counterexample, isNotNull);
          }
        }

        expect(
          checkCaptureSubset(
            parseRegex(r'[+-]?(?:Infinity|NaN)'),
            CaptureTargetType.doubleType,
          ).isValid,
          isTrue,
        );
        for (final badDouble in const <String>[
          r'infinity',
          r'nan',
          r'0x1.0p0',
          r' [0-9]+',
          r'\p{Nd}+',
        ]) {
          final res = checkCaptureSubset(
            parseRegex(badDouble),
            CaptureTargetType.doubleType,
          );
          expect(res.isValid, isFalse, reason: 'Expected invalid: $badDouble');
          expect(res.counterexample, isNotNull);
        }
      },
    );

    test(
      '_LazySourceFile exhaustive CRLF/boundary parity & DOT/Mermaid injection '
      'resistance (§2.6)',
      () {
        const inputs = <String>[
          '',
          '\r',
          '\n',
          '\r\n',
          '\r\r\n',
          'a\r\nb\rc\nd\r',
        ];
        final url = Uri.parse('file:///test.txt');

        for (final src in inputs) {
          final lazy = createLazySourceFile(src, url: url);
          final eager = SourceFile.fromString(src, url: url);
          expect(debugHasComputedLineStarts(lazy), isFalse);

          // Span slicing/comparison operations must NOT materialize line table!
          for (var s = 0; s <= src.length; s++) {
            for (var e = s; e <= src.length; e++) {
              final ls = lazy.span(s, e);
              final es = eager.span(s, e);
              expect(ls.text, equals(es.text));
              expect(ls == es, isTrue);
              expect(ls.hashCode, equals(es.hashCode));
            }
          }
          expect(debugHasComputedLineStarts(lazy), isFalse);

          expect(lazy.lines, equals(eager.lines));
          // Forward, backward, and jumping getLine / getColumn queries.
          final offsets = <int>[
            for (var i = 0; i <= src.length; i++) i,
            for (var i = src.length; i >= 0; i--) i,
            0,
            src.length,
            src.length ~/ 2,
          ];
          for (final off in offsets) {
            expect(lazy.getLine(off), equals(eager.getLine(off)));
            expect(lazy.getColumn(off), equals(eager.getColumn(off)));
          }
          for (var line = 0; line < eager.lines; line++) {
            expect(lazy.getOffset(line), equals(eager.getOffset(line)));
          }
          bool splitsCrlf(int p) =>
              p > 0 &&
              p < src.length &&
              src.codeUnitAt(p - 1) == 0x0D &&
              src.codeUnitAt(p) == 0x0A;

          final hasLoneCr = RegExp(r'\r(?!\n)').hasMatch(src);
          for (var s = 0; s <= src.length; s++) {
            for (var e = s; e <= src.length; e++) {
              expect(lazy.span(s, e).context, equals(eager.span(s, e).context));
              if (!hasLoneCr && !splitsCrlf(s) && !splitsCrlf(e)) {
                expect(
                  lazy.span(s, e).highlight(),
                  equals(eager.span(s, e).highlight()),
                );
              }
            }
          }
        }

        // Adversarial DOT & Mermaid injection payloads.
        const payloads = <String>[
          'quote"inject];',
          r'trailing\',
          '\r\n\t\x00\x1B\x7F\x80\u2028\u2029',
          'lone\uD800lead\uDE00trail',
          'direction LR',
          'direction\u00A0TB',
          's0 --> [*] : x %% y',
          '#34;entity',
        ];
        final advScanner = compileScanner(<RuleSpec>[
          for (var i = 0; i < payloads.length; i++)
            RuleSpec(payloads[i], RulePattern.string('tok$i')),
        ]);
        for (final gName in payloads) {
          final dot = advScanner.toDot(graphName: gName);
          expect(dot, startsWith('digraph "'));
          expect(dot.trimRight(), endsWith('}'));
        }
        final mermaid = advScanner.toMermaid();
        expect(mermaid, startsWith('stateDiagram-v2\n'));
        // Ensure no unescaped raw `direction LR` or `direction\u00A0TB` survives
        // on any state/transition line, and no raw lone surrogates survive!
        for (var i = 0; i < mermaid.length; i++) {
          final u = mermaid.codeUnitAt(i);
          expect(u >= 0xD800 && u <= 0xDFFF, isFalse);
        }
        expect(
          RegExp(
            r'direction[\s\u00A0]+(?:TB|BT|RL|LR)',
            caseSensitive: false,
          ).hasMatch(mermaid),
          isFalse,
        );
      },
    );
  });
}
