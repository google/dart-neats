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
import 'package:test/test.dart';

typedef _PatternProbe = ({
  String name,
  RulePattern pattern,
  bool unicode,
  List<String> inputs,
});

String _dartSingleQuoted(String raw) {
  final buf = StringBuffer("'");
  for (var i = 0; i < raw.length; i++) {
    final u = raw.codeUnitAt(i);
    switch (u) {
      case 0x08:
        buf.write(r'\b');
      case 0x09:
        buf.write(r'\t');
      case 0x0A:
        buf.write(r'\n');
      case 0x0B:
        buf.write(r'\v');
      case 0x0C:
        buf.write(r'\f');
      case 0x0D:
        buf.write(r'\r');
      case 0x24:
        buf.write(r'\$');
      case 0x27:
        buf.write(r'\x27');
      case 0x5C:
        buf.write(r'\\');
      default:
        if (u >= 0x20 && u <= 0x7E) {
          buf.writeCharCode(u);
        } else if (u <= 0xFF) {
          buf.write('\\x${u.toRadixString(16).padLeft(2, '0')}');
        } else {
          buf.write('\\u${u.toRadixString(16).padLeft(4, '0')}');
        }
    }
  }
  buf.write("'");
  return buf.toString();
}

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

void _assertAnalyzeClean(Directory tempDir) {
  final res = Process.runSync(
    Platform.resolvedExecutable,
    <String>['analyze', '--fatal-infos', tempDir.path],
  );
  expect(
    res.exitCode,
    equals(0),
    reason:
        'dart analyze --fatal-infos failed:\n'
        'STDOUT:\n${res.stdout}\nSTDERR:\n${res.stderr}',
  );
}

void _assertRunClean(Directory tempDir, String entryFile) {
  final res = Process.runSync(
    Platform.resolvedExecutable,
    <String>[
      '--enable-asserts',
      '--packages=${tempDir.path}/.dart_tool/package_config.json',
      '${tempDir.path}/$entryFile',
    ],
  );
  expect(
    res.exitCode,
    equals(0),
    reason:
        'Generated Dart runner failed:\n'
        'STDOUT:\n${res.stdout}\nSTDERR:\n${res.stderr}',
  );
}

final RegExp _decodeTableCallRe = RegExp(
  r"decodeScannerTable\(\s*((?:'[^']*'\s*)+)\)",
);
final RegExp _singleQuotedChunkRe = RegExp(r"'([^']*)'");
final RegExp _base64CharsRe = RegExp(r'^[A-Za-z0-9+/=]*$');

void _assertStringLiterals15BitSafe(
  String dartSource, {
  required String label,
}) {
  // Check raw source is pure printable ASCII with zero `\u` escapes and valid
  // Base64 `decodeScannerTable('...')` chunks.
  for (var i = 0; i < dartSource.length; i++) {
    final u = dartSource.codeUnitAt(i);
    expect(
      u <= 0x7F,
      isTrue,
      reason:
          '$label emitted non-ASCII code unit 0x${u.toRadixString(16)} at $i',
    );
  }
  expect(
    dartSource,
    isNot(contains(r'\u')),
    reason: '$label emitted \\u escape instead of Base64 ASCII',
  );
  for (final call in _decodeTableCallRe.allMatches(dartSource)) {
    final buf = StringBuffer();
    for (final chunk in _singleQuotedChunkRe.allMatches(call.group(1)!)) {
      final s = chunk.group(1)!;
      expect(
        _base64CharsRe.hasMatch(s),
        isTrue,
        reason: '$label emitted non-Base64 table chunk "$s"',
      );
      buf.write(s);
    }
    decodeScannerTable(buf.toString());
  }
}

void main() {
  group('Single-rule leftmostFirst live parity across all 8 Dart variants', () {
    test(
      'matches dart:core RegExp.matchAsPrefix & interpretScannerIr and analyzes cleanly',
      () {
        final probes = <_PatternProbe>[
          (
            name: 'ascii_literal',
            pattern: const RulePattern.regexp('hello'),
            unicode: true,
            inputs: const <String>[
              'hello',
              'hello world',
              'hell',
              '',
              'xhello',
            ],
          ),
          (
            name: 'string_metachars',
            pattern: const RulePattern.string(
              r'.*+?[](){}|^$\'
              "'"
              '\x00',
            ),
            unicode: true,
            inputs: const <String>[
              r'.*+?[](){}|^$\'
                  "'"
                  '\x00!',
              r'.*+?[](){}|^$\',
              'abc',
            ],
          ),
          (
            name: 'string_case_insensitive',
            pattern: const RulePattern.string('Return', caseSensitive: false),
            unicode: true,
            inputs: const <String>['return', 'RETURN', 'ReTuRnS', 'ret'],
          ),
          (
            name: 'bmp_and_astral_emoji',
            pattern: const RulePattern.regexp('café|😀+|[😀-🙏]{2}'),
            unicode: true,
            inputs: const <String>[
              'café!',
              '😀😀x',
              '😁🙏',
              '😀',
              '\uD83D',
              '\uDE00',
            ],
          ),
          (
            name: 'lone_surrogates_unicode',
            pattern: const RulePattern.regexp(
              r'\u{d83d}|\u{de00}|\u{d83d}\u{de00}',
            ),
            unicode: true,
            inputs: const <String>[
              '\uD83D',
              '\uDE00',
              '\uD83Dx',
              'a\uDE00',
              '😀',
            ],
          ),
          (
            name: 'lone_surrogates_legacy',
            pattern: const RulePattern.regexp(r'\ud83d|\ude00'),
            unicode: false,
            inputs: const <String>['\uD83D', '\uDE00', '😀', 'a😀'],
          ),
          (
            name: 'unicode_properties',
            pattern: const RulePattern.regexp(
              r'(\p{Script=Greek}+)|(\P{ASCII}+)',
            ),
            unicode: true,
            inputs: const <String>['αλφα123', '😀🎉a', 'abc', 'Ωmega'],
          ),
          (
            name: 'high_fanout_unicode_bst',
            pattern: const RulePattern.regexp(r'[\p{Lu}\p{Nd}]+'),
            unicode: true,
            inputs: const <String>['ABC123xyz', 'ΩΣ٩', 'lower', ''],
          ),
          (
            name: 'case_fold_iu_kelvin_long_s',
            pattern: const RulePattern.regexp(
              r'\b[ks]+\b',
              caseSensitive: false,
            ),
            unicode: true,
            inputs: const <String>[
              'k',
              's',
              '\u017F',
              '\u212A',
              '\u017F\u212A!',
              'a\u017F',
              '\u212Aa',
            ],
          ),
          (
            name: 'case_fold_legacy_non_unicode',
            pattern: const RulePattern.regexp(
              r'\b[ks]+\b',
              caseSensitive: false,
            ),
            unicode: false,
            inputs: const <String>[
              'kKsS!',
              '\u017F',
              '\u212A',
              '\u017Fk',
              '\u212As',
            ],
          ),
          (
            name: 'reluctant_and_greedy_quantifiers',
            pattern: const RulePattern.regexp(r'(a+?)b|(c{2,4}?)d|e*?f'),
            unicode: true,
            inputs: const <String>['aaab', 'cccd', 'ccccd', 'eef', 'f', 'aaa'],
          ),
          (
            name: 'nullable_quantifiers_ecma_repeat',
            pattern: const RulePattern.regexp(r'(?:a|b?){1,3}(?<tail>c)?'),
            unicode: true,
            inputs: const <String>['', 'a', 'ab', 'bac', 'aab', 'bbbc'],
          ),
          (
            name: 'nested_nullable_star',
            pattern: const RulePattern.regexp(r'(?:a*)*(?<cap>b)'),
            unicode: true,
            inputs: const <String>['b', 'ab', 'aaab', 'aaa'],
          ),
          (
            name: 'dot_all_vs_default',
            pattern: const RulePattern.regexp(r'.+', dotAll: true),
            unicode: true,
            inputs: const <String>['a\nb\r\nc😀', '\n', ''],
          ),
          (
            name: 'char_classes_empty_and_all',
            pattern: const RulePattern.regexp(r'[]|[^]{1,2}'),
            unicode: true,
            inputs: const <String>['', 'a', '\n\r', '😀b'],
          ),
          (
            name: 'assertions_multiline',
            pattern: const RulePattern.regexp(
              r'^[a-z]+$',
              multiLine: true,
            ),
            unicode: true,
            inputs: const <String>[
              'abc',
              'abc\ndef',
              '\r\nabc\r\n',
              '\u2028hi\u2029',
              '123',
            ],
          ),
          (
            name: 'assertions_singleline_and_non_word_boundary',
            pattern: const RulePattern.regexp(r'\B|\^[a-z]+$'),
            unicode: true,
            inputs: const <String>['a😀', '😀', 'ab', '!', ''],
          ),
          (
            name: 'captures_fixed_prefix_and_suffix',
            pattern: const RulePattern.regexp(
              r'0x(?<hex>[0-9a-f]+)|a+(?<suf>[0-9]+)end',
            ),
            unicode: true,
            inputs: const <String>['0xdeadbeef!', 'aaa42end!', '0x', 'a42en'],
          ),
          (
            name: 'captures_var_prefix_and_var_suffix_nested',
            pattern: const RulePattern.regexp(
              r'a+(?:b+|c+(?<inner>d+))e+(?<tail>f+)?',
            ),
            unicode: true,
            inputs: const <String>[
              'aaacccdddeefff!',
              'aaacdde',
              'aaabbbef',
              'acde',
            ],
          ),
          (
            name: 'captures_astral_dot_prefix_and_fixed_repeat',
            pattern: const RulePattern.regexp(
              r'.(?<afterDot>b)|(?:x(?<rep>[0-9])){3}',
            ),
            unicode: true,
            inputs: const <String>['😀b', 'ab', '\nb', 'x1x2x3!', 'x1x2'],
          ),
          (
            name: 'trailing_lookahead_and_lookahead_capture',
            pattern: const RulePattern.regexp(
              r'(?<a>a)(?=bcde)|(?<ab>ab)(?=(?<la>c+))',
            ),
            unicode: true,
            inputs: const <String>['abcde', 'abcdx', 'abccc', 'ab', 'a'],
          ),
          (
            name: 'deep_60_char_literal_trampoline_and_tunnel',
            pattern: RulePattern.string('abcdefghij' * 6),
            unicode: true,
            inputs: <String>[
              'abcdefghij' * 6,
              '${'abcdefghij' * 5}abcdefghiX',
              'short',
            ],
          ),
        ];

        final tempDir = Directory.systemTemp.createTempSync(
          're2dart_emit_modes_',
        );
        addTearDown(() => tempDir.deleteSync(recursive: true));
        _writeTempWorkspaceConfig(tempDir);

        final relativeImports = <String>[];
        final bodyBuf = StringBuffer()..writeln('void main() {');

        for (var i = 0; i < probes.length; i++) {
          final p = probes[i];
          final pad = i.toString().padLeft(2, '0');
          final compiled = compileScanner(
            <RuleSpec>[RuleSpec(p.name, p.pattern)],
            unicode: p.unicode,
            matchPolicy: MatchPolicy.leftmostFirst,
            allowEmptyMatch: true,
          );
          final ir = compiled.toIr();

          // Validate 15-bit safety on both table layouts and classSwitch!
          final tableEqSrc = compiled.toDartTable(
            layout: TableLayout.equivalenceStride,
          );
          final tableRdSrc = compiled.toDartTable(
            layout: TableLayout.rowDisplacement,
          );
          final tableAutoSrc = compiled.toDartTable(layout: TableLayout.auto);
          final codeClassSrc = compiled.toDartCode(
            strategy: CodeStrategy.classSwitch,
          );
          _assertStringLiterals15BitSafe(
            tableEqSrc,
            label: '${p.name}:equivalenceStride',
          );
          _assertStringLiterals15BitSafe(
            tableRdSrc,
            label: '${p.name}:rowDisplacement',
          );
          _assertStringLiterals15BitSafe(
            codeClassSrc,
            label: '${p.name}:classSwitch',
          );
          validateScannerTable(
            buildScannerTable(ir, layout: TableLayout.equivalenceStride),
          );
          validateScannerTable(
            buildScannerTable(ir, layout: TableLayout.rowDisplacement),
          );

          final files = <(String, String)>[
            (
              'p_${pad}_0_ls.dart',
              compiled.toDartCode(strategy: CodeStrategy.loopSwitch),
            ),
            (
              'p_${pad}_1_ni.dart',
              compiled.toDartCode(strategy: CodeStrategy.nestedIfs),
            ),
            ('p_${pad}_2_cs.dart', codeClassSrc),
            (
              'p_${pad}_3_sf.dart',
              compiled.toDartCode(strategy: CodeStrategy.stateFunctions),
            ),
            ('p_${pad}_4_teq.dart', tableEqSrc),
            ('p_${pad}_5_trd.dart', tableRdSrc),
            ('p_${pad}_6_tau.dart', tableAutoSrc),
            ('p_${pad}_7_re.dart', compiled.toDartRegExp()),
          ];

          for (var mIdx = 0; mIdx < files.length; mIdx++) {
            final (fname, content) = files[mIdx];
            File('${tempDir.path}/$fname').writeAsStringSync(content);
            relativeImports.add("import '$fname' as p_${pad}_$mIdx;");
          }

          final String coreRegExpExpr;
          switch (p.pattern) {
            case RegexpRulePattern(
              :final pattern,
              :final caseSensitive,
              :final multiLine,
              :final dotAll,
            ):
              coreRegExpExpr =
                  'RegExp(${_dartSingleQuoted(pattern)}, '
                  'unicode: ${p.unicode}, '
                  'caseSensitive: $caseSensitive, '
                  'multiLine: $multiLine, '
                  'dotAll: $dotAll)';
            case StringRulePattern(:final value, :final caseSensitive):
              coreRegExpExpr =
                  'RegExp(RegExp.escape(${_dartSingleQuoted(value)}), '
                  'unicode: ${p.unicode}, '
                  'caseSensitive: $caseSensitive)';
          }

          bodyBuf
            ..writeln('  {')
            ..writeln(
              '    final ir = ScannerIr.fromJson('
              'jsonDecode(${_dartSingleQuoted(compiled.toJson(pretty: false))}) '
              'as Map<String, Object?>);',
            )
            ..writeln('    final coreRe = $coreRegExpExpr;')
            ..writeln('    final matchers = <String, _MatcherFn>{')
            ..writeln(
              "      'loopSwitch': p_${pad}_0.GeneratedScanner().matchAsPrefix,",
            )
            ..writeln(
              "      'nestedIfs': p_${pad}_1.GeneratedScanner().matchAsPrefix,",
            )
            ..writeln(
              "      'classSwitch': p_${pad}_2.GeneratedScanner().matchAsPrefix,",
            )
            ..writeln(
              "      'stateFunctions': p_${pad}_3.GeneratedScanner().matchAsPrefix,",
            )
            ..writeln(
              "      'tableEq': p_${pad}_4.GeneratedScanner().matchAsPrefix,",
            )
            ..writeln(
              "      'tableRd': p_${pad}_5.GeneratedScanner().matchAsPrefix,",
            )
            ..writeln(
              "      'tableAuto': p_${pad}_6.GeneratedScanner().matchAsPrefix,",
            )
            ..writeln(
              "      'regexp': p_${pad}_7.GeneratedScanner().matchAsPrefix,",
            )
            ..writeln('    };')
            ..writeln('    final exactMatchers = <String, _MatcherFn>{')
            ..writeln(
              "      'loopSwitch': p_${pad}_0.GeneratedScanner().matchAt,",
            )
            ..writeln(
              "      'nestedIfs': p_${pad}_1.GeneratedScanner().matchAt,",
            )
            ..writeln(
              "      'classSwitch': p_${pad}_2.GeneratedScanner().matchAt,",
            )
            ..writeln(
              "      'stateFunctions': p_${pad}_3.GeneratedScanner().matchAt,",
            )
            ..writeln(
              "      'tableEq': p_${pad}_4.GeneratedScanner().matchAt,",
            )
            ..writeln(
              "      'tableRd': p_${pad}_5.GeneratedScanner().matchAt,",
            )
            ..writeln('    };')
            ..writeln(
              '    final inputs = <String>'
              '[${p.inputs.map(_dartSingleQuoted).join(', ')}];',
            )
            ..writeln(
              '    _verifyProbe(${_dartSingleQuoted(p.name)}, ir, coreRe, '
              'matchers, exactMatchers, inputs);',
            )
            ..writeln('  }');
        }

        relativeImports.sort();
        final importsBuf = StringBuffer()
          ..writeln("import 'dart:convert';")
          ..writeln()
          ..writeln("import 'package:re2dart/compiler.dart';")
          ..writeln()
          ..writeln(relativeImports.join('\n'));

        bodyBuf
          ..writeln('}')
          ..writeln()
          ..writeln(
            'typedef _MatchRec = '
            '({int ruleId, int start, int end, List<(int, int)?> captures});',
          )
          ..writeln(
            'typedef _MatcherFn = _MatchRec? Function(String, [int]);',
          )
          ..writeln()
          ..writeln('void _verifyProbe(')
          ..writeln('  String label,')
          ..writeln('  ScannerIr ir,')
          ..writeln('  RegExp coreRe,')
          ..writeln('  Map<String, _MatcherFn> matchers,')
          ..writeln('  Map<String, _MatcherFn> exactMatchers,')
          ..writeln('  List<String> inputs,')
          ..writeln(') {')
          ..writeln('  for (final input in inputs) {')
          ..writeln('    for (var pos = 0; pos <= input.length; pos++) {')
          ..writeln(
            '      final irMatch = interpretScannerIr('
            'ir, input, pos, stickySurrogateStepBack: true);',
          )
          ..writeln('      final coreMatch = coreRe.matchAsPrefix(input, pos);')
          ..writeln('      if ((irMatch == null) != (coreMatch == null)) {')
          ..writeln(
            r"        throw StateError('$label IR vs RegExp null mismatch on '",
          )
          ..writeln(
            r"            '${jsonEncode(input)}@$pos: ir=$irMatch re=$coreMatch');",
          )
          ..writeln('      }')
          ..writeln('      if (irMatch != null && coreMatch != null) {')
          ..writeln(
            '        if (irMatch.start != coreMatch.start || '
            'irMatch.end != coreMatch.end) {',
          )
          ..writeln(
            r"          throw StateError('$label span mismatch: '",
          )
          ..writeln(
            r"              'ir=(${irMatch.start},${irMatch.end}) '",
          )
          ..writeln(
            r"              're=(${coreMatch.start},${coreMatch.end})');",
          )
          ..writeln('        }')
          ..writeln('        for (var g = 1; g <= coreMatch.groupCount; g++) {')
          ..writeln('          final cap = irMatch.captures[g - 1];')
          ..writeln(
            '          final capText = '
            'cap == null ? null : input.substring(cap.\$1, cap.\$2);',
          )
          ..writeln('          if (capText != coreMatch.group(g)) {')
          ..writeln(
            r"            throw StateError('$label group $g mismatch: '",
          )
          ..writeln(
            r"                'ir=$capText re=${coreMatch.group(g)}');",
          )
          ..writeln('          }')
          ..writeln('        }')
          ..writeln('      }')
          ..writeln('      for (final entry in matchers.entries) {')
          ..writeln('        final actual = entry.value(input, pos);')
          ..writeln('        if ((actual == null) != (irMatch == null)) {')
          ..writeln(
            r"          throw StateError('$label [${entry.key}] null mismatch '",
          )
          ..writeln(
            r"              'on ${jsonEncode(input)}@$pos: '",
          )
          ..writeln(
            r"              'actual=$actual expected=$irMatch');",
          )
          ..writeln('        }')
          ..writeln('        if (actual != null && irMatch != null) {')
          ..writeln(
            '          if (actual.ruleId != irMatch.ruleId || '
            'actual.start != irMatch.start || '
            'actual.end != irMatch.end || '
            '!_sameCaps(actual.captures, irMatch.captures)) {',
          )
          ..writeln(
            r"            throw StateError('$label [${entry.key}] mismatch on '",
          )
          ..writeln(
            r"                '${jsonEncode(input)}@$pos: '",
          )
          ..writeln(
            r"                'actual=$actual expected=$irMatch');",
          )
          ..writeln('          }')
          ..writeln('        }')
          ..writeln('      }')
          ..writeln(
            '      final exactIr = interpretScannerIr('
            'ir, input, pos, stickySurrogateStepBack: false);',
          )
          ..writeln('      for (final entry in exactMatchers.entries) {')
          ..writeln('        final actual = entry.value(input, pos);')
          ..writeln('        if ((actual == null) != (exactIr == null)) {')
          ..writeln(
            r"          throw StateError('$label exact [${entry.key}] null '",
          )
          ..writeln(
            r"              'mismatch on ${jsonEncode(input)}@$pos: '",
          )
          ..writeln(
            r"              'actual=$actual expected=$exactIr');",
          )
          ..writeln('        }')
          ..writeln('        if (actual != null && exactIr != null) {')
          ..writeln(
            '          if (actual.ruleId != exactIr.ruleId || '
            'actual.start != exactIr.start || '
            'actual.end != exactIr.end || '
            '!_sameCaps(actual.captures, exactIr.captures)) {',
          )
          ..writeln(
            r"            throw StateError('$label exact [${entry.key}] '",
          )
          ..writeln(
            r"                'mismatch on ${jsonEncode(input)}@$pos: '",
          )
          ..writeln(
            r"                'actual=$actual expected=$exactIr');",
          )
          ..writeln('          }')
          ..writeln('        }')
          ..writeln('      }')
          ..writeln('    }')
          ..writeln('  }')
          ..writeln('}')
          ..writeln()
          ..writeln(
            'bool _sameCaps(List<(int, int)?> a, List<(int, int)?> b) {',
          )
          ..writeln('  if (a.length != b.length) return false;')
          ..writeln('  for (var i = 0; i < a.length; i++) {')
          ..writeln('    if (a[i] != b[i]) return false;')
          ..writeln('  }')
          ..writeln('  return true;')
          ..writeln('}');

        File('${tempDir.path}/runner.dart').writeAsStringSync(
          '$importsBuf\n$bodyBuf',
        );

        _assertAnalyzeClean(tempDir);
        _assertRunClean(tempDir, 'runner.dart');
      },
    );

    test(
      'loop-variable captures execute identically across 7 DFA modes and reject offset recovery in standalone regexp',
      () {
        final compiled = compileScanner(
          const <RuleSpec>[
            RuleSpec('loopCap', RulePattern.regexp(r'(?:a|(?<x>b+))+')),
          ],
          matchPolicy: MatchPolicy.leftmostFirst,
        );

        expect(
          compiled.toDartRegExp,
          throwsA(
            isA<ScannerCompileException>().having(
              (e) => e.ruleName,
              'ruleName',
              'loopCap',
            ),
          ),
        );

        final tempDir = Directory.systemTemp.createTempSync(
          're2dart_loop_cap_',
        );
        addTearDown(() => tempDir.deleteSync(recursive: true));
        _writeTempWorkspaceConfig(tempDir);

        final files = <(String, String)>[
          (
            'ls.dart',
            compiled.toDartCode(strategy: CodeStrategy.loopSwitch),
          ),
          (
            'ni.dart',
            compiled.toDartCode(strategy: CodeStrategy.nestedIfs),
          ),
          (
            'cs.dart',
            compiled.toDartCode(strategy: CodeStrategy.classSwitch),
          ),
          (
            'sf.dart',
            compiled.toDartCode(strategy: CodeStrategy.stateFunctions),
          ),
          (
            'teq.dart',
            compiled.toDartTable(layout: TableLayout.equivalenceStride),
          ),
          (
            'trd.dart',
            compiled.toDartTable(layout: TableLayout.rowDisplacement),
          ),
        ];
        for (final (f, src) in files) {
          File('${tempDir.path}/$f').writeAsStringSync(src);
        }

        File('${tempDir.path}/main.dart').writeAsStringSync('''
import 'cs.dart' as cs;
import 'ls.dart' as ls;
import 'ni.dart' as ni;
import 'sf.dart' as sf;
import 'teq.dart' as teq;
import 'trd.dart' as trd;

void main() {
  final re = RegExp(r'(?:a|(?<x>b+))+', unicode: true);
  final matchers = [
    ls.GeneratedScanner().matchAsPrefix,
    ni.GeneratedScanner().matchAsPrefix,
    cs.GeneratedScanner().matchAsPrefix,
    sf.GeneratedScanner().matchAsPrefix,
    teq.GeneratedScanner().matchAsPrefix,
    trd.GeneratedScanner().matchAsPrefix,
  ];
  // On 'abba': last iteration matches 'a', so ECMA RepeatMatcher resets `x` to null!
  // On 'aabb': last iteration matches 'bb' at (2, 4)!
  for (final (input, expectedCap) in [
    ('abba', null),
    ('aabb', (2, 4)),
    ('bbabb', (3, 5)),
    ('aaa', null),
  ]) {
    final reMatch = re.matchAsPrefix(input)!;
    final expectedText = expectedCap == null
        ? null
        : input.substring(expectedCap.\$1, expectedCap.\$2);
    if (reMatch.group(1) != expectedText) {
      throw StateError('Unexpected RegExp result on \$input');
    }
    for (final fn in matchers) {
      final m = fn(input)!;
      if (m.end != input.length || m.captures.single != expectedCap) {
        throw StateError('Mismatch on \$input: \$m vs \$expectedCap');
      }
    }
  }
}
''');

        _assertAnalyzeClean(tempDir);
        _assertRunClean(tempDir, 'main.dart');
      },
    );
  });

  group('Table mode 15-bit invariants, auto threshold & overflow guards', () {
    test('omits unused optional tables and selects auto layout at 16384 cells', () {
      // Tag-free, lookahead-free scanner -> all optional tables must be null!
      final simple = compileScanner(const <RuleSpec>[
        RuleSpec('num', RulePattern.regexp(r'[0-9]+')),
      ]);
      final eqTable = buildScannerTable(
        simple.toIr(),
        layout: TableLayout.equivalenceStride,
      );
      expect(eqTable.isRowDisplacement, isFalse);
      expect(eqTable.stateAcceptTag, isNull);
      expect(eqTable.stateEofAcceptTag, isNull);
      expect(eqTable.transTag, isNull);
      expect(eqTable.transLookaheadRule, isNull);
      expect(eqTable.transLookaheadTag, isNull);
      expect(eqTable.tagCmdOffsets, isNull);
      expect(eqTable.tagCmdOps, isNull);
      expect(eqTable.ruleMatchEndReg, isNull);

      final autoSmall = buildScannerTable(
        simple.toIr(),
        layout: TableLayout.auto,
      );
      expect(autoSmall.isRowDisplacement, isFalse);
      expect(
        simple.toDartTable(layout: TableLayout.auto),
        contains('ScannerTable.equivalenceStride('),
      );
      expect(
        simple.toDartTable(layout: TableLayout.auto),
        isNot(contains('ruleMatchEndReg:')),
      );

      // Synthesize a valid IR with `(stateCount + 1) * stride > 16384` AND
      // `stateCount << strideShift > 0xFFFF`:
      // 33 equivalence classes -> `strideShift = 6`, `stride = 64`.
      // `stateCount = 1025` -> `1025 << 6 = 65600 > 65535`, `(1026 * 64) = 65664 > 16384`.
      final ranges = <IrAlphabetRange>[
        for (var c = 0; c < 31; c++)
          IrAlphabetRange(start: c, end: c + 1, classId: c + 1),
        const IrAlphabetRange(start: 31, end: 65536, classId: 32),
      ];
      final alphabet = IrAlphabet(classCount: 33, ranges: ranges);
      final states = <IrState>[
        for (var s = 0; s < 1024; s++)
          IrState(
            id: s,
            transitions: <IrTransition>[
              IrTransition(classId: 1, to: s + 1),
            ],
          ),
        IrState(id: 1024, acceptRule: 0, eofAcceptRule: 0),
      ];
      final largeIr = ScannerIr(
        unicode: false,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alphabet,
        registerCount: 0,
        needsMarker: false,
        rules: <IrRule>[IrRule(id: 0, name: 'r0')],
        startStates: const IrStartStates.uniform(0),
        tagCommands: const <List<IrTagOp>>[<IrTagOp>[]],
        states: states,
      )..validate();

      // Forced equivalenceStride MUST throw ScannerCompileException!
      expect(
        () => emitDartTable(largeIr, layout: TableLayout.equivalenceStride),
        throwsA(isA<ScannerCompileException>()),
      );

      // `auto` and `rowDisplacement` MUST succeed and produce valid Base64 tables!
      final autoLarge = buildScannerTable(largeIr, layout: TableLayout.auto);
      expect(autoLarge.isRowDisplacement, isTrue);
      validateScannerTable(autoLarge);
      final largeSrc = emitDartTable(largeIr, layout: TableLayout.auto);
      expect(largeSrc, contains('ScannerTable.rowDisplacement('));
      _assertStringLiterals15BitSafe(largeSrc, label: 'largeIr:auto');

      // Also test `32768 < eqCellCount <= 65536` (`520 << 6 = 33280 <= 65535`),
      // verifying `auto` picks `rowDisplacement` (> 16384) while forced
      // `equivalenceStride` succeeds under the full 16-bit `Uint16List` ceiling!
      final mediumStates = <IrState>[
        for (var s = 0; s < 519; s++)
          IrState(
            id: s,
            transitions: <IrTransition>[
              IrTransition(classId: 1, to: s + 1),
            ],
          ),
        IrState(id: 519, acceptRule: 0, eofAcceptRule: 0),
      ];
      final mediumIr = ScannerIr(
        unicode: false,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alphabet,
        registerCount: 0,
        needsMarker: false,
        rules: <IrRule>[IrRule(id: 0, name: 'r0')],
        startStates: const IrStartStates.uniform(0),
        tagCommands: const <List<IrTagOp>>[<IrTagOp>[]],
        states: mediumStates,
      )..validate();
      expect(
        buildScannerTable(mediumIr, layout: TableLayout.auto).isRowDisplacement,
        isTrue,
      );
      expect(
        buildScannerTable(
          mediumIr,
          layout: TableLayout.equivalenceStride,
        ).isRowDisplacement,
        isFalse,
      );
    });

    test(
      'rowDisplacement keeps lookaheadAcceptRule transitions out of defaultState',
      () {
        // Construct a state where EVERY class 1..3 has `to: null` and
        // `lookaheadAcceptRule: 0` (dead lookahead accept). Even though all
        // classes share `(target=0, tag=0)`, NONE may be folded into default!
        final ir = ScannerIr(
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
          alphabet: IrAlphabet(
            classCount: 4,
            ranges: const <IrAlphabetRange>[
              IrAlphabetRange(start: 0, end: 0x61, classId: 1),
              IrAlphabetRange(start: 0x61, end: 0x62, classId: 2),
              IrAlphabetRange(start: 0x62, end: 0x10000, classId: 3),
            ],
          ),
          registerCount: 0,
          needsMarker: false,
          rules: <IrRule>[IrRule(id: 0, name: 'la')],
          startStates: const IrStartStates.uniform(0),
          tagCommands: const <List<IrTagOp>>[<IrTagOp>[]],
          states: <IrState>[
            IrState(
              id: 0,
              transitions: const <IrTransition>[
                IrTransition(classId: 2, to: 1),
              ],
            ),
            IrState(
              id: 1,
              transitions: const <IrTransition>[
                IrTransition(classId: 1, to: null, lookaheadAcceptRule: 0),
                IrTransition(classId: 2, to: null, lookaheadAcceptRule: 0),
                IrTransition(classId: 3, to: null, lookaheadAcceptRule: 0),
              ],
            ),
          ],
        )..validate();

        final rdTable = buildScannerTable(
          ir,
          layout: TableLayout.rowDisplacement,
        );
        expect(rdTable.nextLookaheadRule, isNotNull);
        final out = createTableMatchOut();
        expect(runTableMatchAt(rdTable, 'aa', 0, null, out), equals(0));
        expect(out[1], equals(1));
        expect(runTableMatchAt(rdTable, 'a!', 0, null, out), equals(0));
        expect(out[1], equals(1));
        expect(runTableMatchAt(rdTable, 'az', 0, null, out), equals(0));
        expect(out[1], equals(1));
        // At EOF on 'a', lookahead does NOT fire:
        expect(runTableMatchAt(rdTable, 'a', 0, null, out), equals(-1));
      },
    );
  });

  group('RegExp mode conflict-graph buckets & compile-time diagnostics', () {
    int countBuckets(String dartSrc) => RegExp(
      r'static final RegExp _re2Bucket\d+ = RegExp\(',
    ).allMatches(dartSrc).length;

    test(
      'packs acyclic rules into 1 bucket, keywords+ident into 2, and 3-cycle into 2',
      () {
        final acyclic = compileScanner(const <RuleSpec>[
          RuleSpec('num', RulePattern.regexp(r'[0-9]+')),
          RuleSpec('id', RulePattern.regexp(r'[a-z]+')),
          RuleSpec('ws', RulePattern.regexp(r'[ \t]+')),
        ]);
        expect(countBuckets(acyclic.toDartRegExp()), equals(1));

        final kwAndIdent = compileScanner(const <RuleSpec>[
          RuleSpec('kwReturn', RulePattern.string('return')),
          RuleSpec('kwIf', RulePattern.string('if')),
          RuleSpec('kwElse', RulePattern.string('else')),
          RuleSpec('kwWhile', RulePattern.string('while')),
          RuleSpec('ident', RulePattern.regexp(r'[a-zA-Z_]\w*')),
          RuleSpec('num', RulePattern.regexp(r'[0-9]+')),
        ]);
        expect(countBuckets(kwAndIdent.toDartRegExp()), equals(2));

        // Pure directed 3-cycle (`a|bc`, `b|cd`, `c|ab`) has zero 2-cycles!
        final threeCycle = compileScanner(const <RuleSpec>[
          RuleSpec('r0', RulePattern.regexp('a|bc')),
          RuleSpec('r1', RulePattern.regexp('b|cd')),
          RuleSpec('r2', RulePattern.regexp('c|ab')),
        ]);
        expect(countBuckets(threeCycle.toDartRegExp()), equals(2));

        // Duplicate capture names across rules in same bucket are de-named cleanly!
        final dupCapNames = compileScanner(const <RuleSpec>[
          RuleSpec('num', RulePattern.regexp(r'(?<val>[0-9]+)')),
          RuleSpec('word', RulePattern.regexp(r'(?<val>[a-z]+)')),
        ]);
        final dupSrc = dupCapNames.toDartRegExp();
        expect(countBuckets(dupSrc), equals(1));
        expect(dupSrc, isNot(contains('(?<val>')));
      },
    );

    test(
      'splits splittable single-rule longestMatch conflicts and rejects irreducible ones',
      () {
        // Splittable top-level / outer-capture / sequence alternations succeed:
        for (final pat in const <String>[
          'a|ab',
          r'(?<op>\+|\+\+)',
          r'^(a|ab)$',
          'a(b|bc)',
          r'a(?=bcde)|ab(?=c)',
        ]) {
          final c = compileScanner(<RuleSpec>[
            RuleSpec('r', RulePattern.regexp(pat)),
          ]);
          expect(c.toDartRegExp(), contains('class GeneratedScanner'));
        }

        // Irreducible reluctant / multi-alternation / loop-alternation /
        // overlapping-lookahead-capture rules throw ScannerCompileException under
        // longestMatch, succeed under leftmostFirst!
        for (final pat in const <String>[
          'a+?',
          '.*?b',
          '(?:a|ab)+',
          '(a|ab)(c|cd)',
          '(a)|a(?=b)',
        ]) {
          final longest = compileScanner(<RuleSpec>[
            RuleSpec('bad', RulePattern.regexp(pat)),
          ]);
          expect(
            longest.toDartRegExp,
            throwsA(
              isA<ScannerCompileException>().having(
                (e) => e.ruleName,
                'ruleName',
                'bad',
              ),
            ),
            reason: 'Expected $pat to be rejected under longestMatch',
          );

          final leftmost = compileScanner(
            <RuleSpec>[RuleSpec('ok', RulePattern.regexp(pat))],
            matchPolicy: MatchPolicy.leftmostFirst,
          );
          expect(leftmost.toDartRegExp(), contains('class GeneratedScanner'));
        }
      },
    );

    test(
      'loop-variable capture binding rejects FileSpan/SourceSpan/overflow-int but allows String/double/BigInt/bounded-int',
      () {
        final compiled = compileScanner(const <RuleSpec>[
          RuleSpec('loopNum', RulePattern.regexp(r'(?:,(?<v>[0-9]{1,3}))+')),
        ]);

        ScannerBindingSpec bindWith(
          CaptureDartType type, {
          bool overflow = false,
        }) => ScannerBindingSpec(
          className: 'MyScanner',
          generatedClassName: r'_$MyScanner',
          tokenType: 'Object',
          isVoidScanner: false,
          rules: <RuleActionBinding>[
            RuleActionBinding(
              methodName: 'onLoop',
              returnKind: RuleReturnKind.value,
              params: <CaptureParamBinding>[
                CaptureParamBinding(
                  paramName: 'v',
                  captureGroup: 1,
                  dartType: type,
                  isNullable: false,
                  needsOverflowCheck: overflow,
                ),
              ],
            ),
          ],
        );

        for (final bad in <ScannerBindingSpec>[
          bindWith(CaptureDartType.fileSpan),
          bindWith(CaptureDartType.sourceSpan),
          bindWith(CaptureDartType.intType, overflow: true),
        ]) {
          expect(
            () => compiled.toDartRegExp(binding: bad),
            throwsA(isA<ScannerCompileException>()),
          );
        }

        for (final good in <ScannerBindingSpec>[
          bindWith(CaptureDartType.string),
          bindWith(CaptureDartType.doubleType),
          bindWith(CaptureDartType.bigIntType),
          bindWith(CaptureDartType.intType, overflow: false),
        ]) {
          expect(
            compiled.toDartRegExp(binding: good),
            contains(r'final class _$MyScanner extends MyScanner'),
          );
        }
      },
    );
  });

  group('Compiler exports, binding validation & degenerate hand-crafted IRs', () {
    test(
      'top-level emitDart* helpers match CompiledScanner.toDart* and validate bindings',
      () {
        final compiled = compileScanner(const <RuleSpec>[
          RuleSpec('id', RulePattern.regexp(r'(?<name>[a-z]+)')),
        ]);
        expect(emitDartCode(compiled.toIr()), equals(compiled.toDartCode()));
        expect(emitDartTable(compiled.toIr()), equals(compiled.toDartTable()));
        expect(emitDartRegExp(compiled), equals(compiled.toDartRegExp()));

        // Out-of-range capture group -> ScannerCompileException across all 3 emitters.
        final badGroupBind = ScannerBindingSpec(
          className: 'S',
          generatedClassName: r'_$S',
          tokenType: 'String',
          isVoidScanner: false,
          rules: <RuleActionBinding>[
            RuleActionBinding(
              methodName: 'id',
              returnKind: RuleReturnKind.value,
              params: const <CaptureParamBinding>[
                CaptureParamBinding(
                  paramName: 'missing',
                  captureGroup: 2,
                  dartType: CaptureDartType.string,
                  isNullable: false,
                ),
              ],
            ),
          ],
        );
        expect(
          () => compiled.toDartCode(binding: badGroupBind),
          throwsA(isA<ScannerCompileException>()),
        );
        expect(
          () => compiled.toDartTable(binding: badGroupBind),
          throwsA(isA<ScannerCompileException>()),
        );
        expect(
          () => compiled.toDartRegExp(binding: badGroupBind),
          throwsA(isA<ScannerCompileException>()),
        );
      },
    );

    test(
      'hand-crafted empty-rules & EOF-only leaf IRs analyze and execute cleanly across code & table',
      () {
        final alpha = IrAlphabet(
          classCount: 2,
          ranges: const <IrAlphabetRange>[
            IrAlphabetRange(start: 0, end: 65536, classId: 1),
          ],
        );
        final emptyIr = ScannerIr(
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
          alphabet: alpha,
          registerCount: 0,
          needsMarker: false,
          rules: const <IrRule>[],
          startStates: const IrStartStates.uniform(0),
          tagCommands: const <List<IrTagOp>>[<IrTagOp>[]],
          states: <IrState>[IrState(id: 0)],
        )..validate();

        final eofLeafIr = ScannerIr(
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
          alphabet: alpha,
          registerCount: 0,
          needsMarker: false,
          rules: <IrRule>[IrRule(id: 0, name: 'eofOnly')],
          startStates: const IrStartStates.uniform(0),
          tagCommands: const <List<IrTagOp>>[<IrTagOp>[]],
          states: <IrState>[IrState(id: 0, eofAcceptRule: 0)],
        )..validate();

        final tempDir = Directory.systemTemp.createTempSync('re2dart_edge_ir_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        _writeTempWorkspaceConfig(tempDir);

        var idx = 0;
        for (final ir in <ScannerIr>[emptyIr, eofLeafIr]) {
          for (final s in CodeStrategy.values) {
            File('${tempDir.path}/edge_${idx++}.dart').writeAsStringSync(
              emitDartCode(ir, strategy: s),
            );
          }
          for (final l in const <TableLayout>[
            TableLayout.equivalenceStride,
            TableLayout.rowDisplacement,
          ]) {
            File('${tempDir.path}/edge_${idx++}.dart').writeAsStringSync(
              emitDartTable(ir, layout: l),
            );
          }
        }
        File('${tempDir.path}/check_edge.dart').writeAsStringSync('''
import 'edge_0.dart' as e0;
import 'edge_6.dart' as e6;

void main() {
  if (e0.GeneratedScanner().matchAsPrefix('abc') != null) {
    throw StateError('Expected null on emptyIr');
  }
  if (e6.GeneratedScanner().matchAsPrefix('')?.ruleId != 0) {
    throw StateError('Expected rule 0 at EOF on eofLeafIr');
  }
  if (e6.GeneratedScanner().matchAsPrefix('a') != null) {
    throw StateError('Expected null on non-EOF input for eofLeafIr');
  }
}
''');

        _assertAnalyzeClean(tempDir);
        _assertRunClean(tempDir, 'check_edge.dart');
      },
    );

    test(
      'multi-bucket single-entry longestMatch regexp scanners omit unused bestEntry and analyze cleanly',
      () {
        final compiled = compileScanner(
          const <RuleSpec>[
            RuleSpec('save', RulePattern.regexp(r'.*AB|ab.*')),
          ],
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
        );
        final standaloneSrc = compiled.toDartRegExp();
        // The two branches must land in separate single-entry buckets.
        expect(standaloneSrc, contains('Bucket1'));
        expect(standaloneSrc, isNot(contains('bestEntry')));

        final binding = ScannerBindingSpec(
          className: 'SaveScanner',
          generatedClassName: r'_$SaveScanner',
          tokenType: 'String',
          isVoidScanner: false,
          rules: <RuleActionBinding>[
            RuleActionBinding(
              methodName: 'onSave',
              returnKind: RuleReturnKind.value,
              params: const <CaptureParamBinding>[],
            ),
          ],
        );
        final boundPartSrc = compiled.toDartRegExp(binding: binding);
        expect(boundPartSrc, isNot(contains('bestEntry')));

        final tempDir = Directory.systemTemp.createTempSync(
          're2dart_single_entry_buckets_',
        );
        addTearDown(() => tempDir.deleteSync(recursive: true));
        _writeTempWorkspaceConfig(tempDir);

        File(
          '${tempDir.path}/standalone.dart',
        ).writeAsStringSync(standaloneSrc);
        File('${tempDir.path}/bound.dart').writeAsStringSync('''
import 'package:re2dart/re2dart.dart';

part 'bound.g.dart';

abstract class SaveScanner extends Scanner<String> {
  factory SaveScanner(String source, {Uri? sourceUrl}) = _\$SaveScanner;
  SaveScanner._(super.source, {super.sourceUrl});

  String onSave() => match.text;
}
''');
        File('${tempDir.path}/bound.g.dart').writeAsStringSync(
          "part of 'bound.dart';\n\n$boundPartSrc",
        );
        File('${tempDir.path}/check.dart').writeAsStringSync(r'''
import 'bound.dart';
import 'standalone.dart';

void main() {
  final m = GeneratedScanner().matchAsPrefix(r'abAB!');
  if (m == null || m.end != 5) {
    throw StateError('Expected longestMatch end=5, got $m');
  }
  final s = SaveScanner(r'abAB!', sourceUrl: Uri.parse('mem:test'));
  if (s.scan() != r'abAB!') {
    throw StateError('Bound SaveScanner mismatch');
  }
}
''');

        _assertAnalyzeClean(tempDir);
        _assertRunClean(tempDir, 'check.dart');
      },
    );
  });
}
