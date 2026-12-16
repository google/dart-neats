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
import 'package:test/test.dart';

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

void _assertAnalyzeAndRun(Directory tempDir, String entryFile) {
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
      '${tempDir.path}/$entryFile',
    ],
  );
  expect(
    runRes.exitCode,
    equals(0),
    reason:
        'Generated cross-mode equivalence runner failed:\n'
        'STDOUT:\n${runRes.stdout}\nSTDERR:\n${runRes.stderr}',
  );
}

const List<(String label, String suffix)> _modeVariants = <(String, String)>[
  ('loopSwitch', 'LoopSwitch'),
  ('nestedIfs', 'NestedIfs'),
  ('classSwitch', 'ClassSwitch'),
  ('stateFunctions', 'StateFunctions'),
  ('tableEq', 'TableEq'),
  ('tableRd', 'TableRd'),
  ('regexp', 'Regexp'),
];

/// Emits 7 concrete `part` implementations (`code` x 4, `table` x 2, `regexp`)
/// for [compiled] using [makeBinding] (`generatedClassName` = `_$<Name><Suffix>`).
List<(String modeLabel, String genClassName, String code)> _emitAll7BoundModes(
  CompiledScanner compiled,
  String baseGenName,
  ScannerBindingSpec Function(String genClassName) makeBinding,
) {
  final emitters = <String, String Function(ScannerBindingSpec)>{
    'loopSwitch': (b) => compiled.toDartCode(
      strategy: CodeStrategy.loopSwitch,
      binding: b,
    ),
    'nestedIfs': (b) => compiled.toDartCode(
      strategy: CodeStrategy.nestedIfs,
      binding: b,
    ),
    'classSwitch': (b) => compiled.toDartCode(
      strategy: CodeStrategy.classSwitch,
      binding: b,
    ),
    'stateFunctions': (b) => compiled.toDartCode(
      strategy: CodeStrategy.stateFunctions,
      binding: b,
    ),
    'tableEq': (b) => compiled.toDartTable(
      layout: TableLayout.equivalenceStride,
      binding: b,
    ),
    'tableRd': (b) => compiled.toDartTable(
      layout: TableLayout.rowDisplacement,
      binding: b,
    ),
    'regexp': (b) => compiled.toDartRegExp(binding: b),
  };

  final results = <(String, String, String)>[];
  for (final (label, suffix) in _modeVariants) {
    final genName = '$baseGenName$suffix';
    final code = emitters[label]!(makeBinding(genName));
    expect(code, isNot(contains('import ')));
    expect(code, isNot(contains('part of ')));
    results.add((label, genName, code));
  }
  return results;
}

String _buildFactories(
  String className,
  String baseGenName, {
  required String paramList,
}) {
  final buf = StringBuffer();
  for (final (label, suffix) in _modeVariants) {
    buf.writeln(
      '  factory $className.$label($paramList) = $baseGenName$suffix;',
    );
  }
  return buf.toString();
}

void main() {
  group('Multi-rule longestMatch & Scanner<T>/Scanner<void> 8-engine equivalence', () {
    test(
      'full language lexer, typed captures, 64-bit overflow, lookahead, push/sink, unmatched spans & multi-scanner part hygiene',
      () {
        final tempDir = Directory.systemTemp.createTempSync(
          're2dart_cross_mode_',
        );
        addTearDown(() => tempDir.deleteSync(recursive: true));
        _writeTempWorkspaceConfig(tempDir);

        // 1. Rich Language Lexer (`LangScanner`)
        final langCompiled = compileScanner(const <RuleSpec>[
          RuleSpec('kwReturn', RulePattern.string('return')),
          RuleSpec('kwElseIf', RulePattern.string('elseif')),
          RuleSpec('kwElse', RulePattern.string('else')),
          RuleSpec('kwIn', RulePattern.string('in')),
          RuleSpec('kwInt', RulePattern.string('int')),
          RuleSpec('kwIf', RulePattern.string('if')),
          RuleSpec(
            'op',
            RulePattern.regexp(
              r'>>>=|>>>|>>=|>>|>=|>|===|==|=|\+\+|\+=|\+',
            ),
          ),
          RuleSpec(
            'floatLit',
            RulePattern.regexp(
              r'(?<fval>[0-9]+\.[0-9]+(?:[eE][+-]?[0-9]+)?)',
            ),
          ),
          RuleSpec(
            'bigLit',
            RulePattern.regexp(r'0b(?<big>[0-9]+)n'),
          ),
          RuleSpec(
            'shortPort',
            RulePattern.regexp(r'#(?<port>[0-9]{1,4})'),
          ),
          RuleSpec(
            'intLit',
            RulePattern.regexp(r'(?<ival>-?[0-9]+)(?<unit>[a-z]+)?'),
          ),
          RuleSpec(
            'taggedIdent',
            RulePattern.regexp(
              r'@(?<ns>[a-z]+:)?(?<id>[a-zA-Z_][a-zA-Z0-9_]*)',
            ),
          ),
          RuleSpec(
            'ident',
            RulePattern.regexp(r'[a-zA-Z_][a-zA-Z0-9_]*'),
          ),
          RuleSpec(
            'ws',
            RulePattern.regexp(r'[ \t\r\n]+'),
          ),
          RuleSpec(
            'comment',
            RulePattern.regexp(r'//[^\r\n]*'),
          ),
        ]);

        final langModes = _emitAll7BoundModes(
          langCompiled,
          r'_$LangScanner',
          (genName) => ScannerBindingSpec(
            className: 'LangScanner',
            generatedClassName: genName,
            tokenType: 'String',
            isVoidScanner: false,
            rules: <RuleActionBinding>[
              RuleActionBinding(
                methodName: 'onKwReturn',
                returnKind: RuleReturnKind.value,
              ),
              RuleActionBinding(
                methodName: 'onKwElseIf',
                returnKind: RuleReturnKind.value,
              ),
              RuleActionBinding(
                methodName: 'onKwElse',
                returnKind: RuleReturnKind.value,
              ),
              RuleActionBinding(
                methodName: 'onKwIn',
                returnKind: RuleReturnKind.value,
              ),
              RuleActionBinding(
                methodName: 'onKwInt',
                returnKind: RuleReturnKind.value,
              ),
              RuleActionBinding(
                methodName: 'onKwIf',
                returnKind: RuleReturnKind.value,
              ),
              RuleActionBinding(
                methodName: 'onOp',
                returnKind: RuleReturnKind.value,
              ),
              RuleActionBinding(
                methodName: 'onFloat',
                returnKind: RuleReturnKind.value,
                params: const <CaptureParamBinding>[
                  CaptureParamBinding(
                    paramName: 'fval',
                    captureGroup: 1,
                    dartType: CaptureDartType.doubleType,
                    isNullable: false,
                  ),
                ],
              ),
              RuleActionBinding(
                methodName: 'onBig',
                returnKind: RuleReturnKind.value,
                params: const <CaptureParamBinding>[
                  CaptureParamBinding(
                    paramName: 'big',
                    captureGroup: 1,
                    dartType: CaptureDartType.bigIntType,
                    isNullable: false,
                  ),
                ],
              ),
              RuleActionBinding(
                methodName: 'onShortPort',
                returnKind: RuleReturnKind.value,
                params: const <CaptureParamBinding>[
                  CaptureParamBinding(
                    paramName: 'port',
                    captureGroup: 1,
                    dartType: CaptureDartType.intType,
                    isNullable: false,
                    needsOverflowCheck: false,
                  ),
                ],
              ),
              RuleActionBinding(
                methodName: 'onInt',
                returnKind: RuleReturnKind.value,
                params: const <CaptureParamBinding>[
                  CaptureParamBinding(
                    paramName: 'ival',
                    captureGroup: 1,
                    dartType: CaptureDartType.intType,
                    isNullable: false,
                    needsOverflowCheck: true,
                  ),
                  CaptureParamBinding(
                    paramName: 'unit',
                    captureGroup: 2,
                    dartType: CaptureDartType.string,
                    isNullable: true,
                    isNamed: true,
                  ),
                ],
              ),
              RuleActionBinding(
                methodName: 'onTaggedIdent',
                returnKind: RuleReturnKind.value,
                params: const <CaptureParamBinding>[
                  CaptureParamBinding(
                    paramName: 'ns',
                    captureGroup: 1,
                    dartType: CaptureDartType.fileSpan,
                    isNullable: true,
                  ),
                  CaptureParamBinding(
                    paramName: 'id',
                    captureGroup: 2,
                    dartType: CaptureDartType.sourceSpan,
                    isNullable: false,
                    isNamed: true,
                  ),
                ],
              ),
              RuleActionBinding(
                methodName: 'onIdent',
                returnKind: RuleReturnKind.value,
              ),
              RuleActionBinding(
                methodName: 'onWs',
                returnKind: RuleReturnKind.voidSkip,
              ),
              RuleActionBinding(
                methodName: 'onComment',
                returnKind: RuleReturnKind.nullableValue,
              ),
            ],
          ),
        );

        // 2. Multi-rule Trailing Lookahead (`LookScanner`)
        final lookCompiled = compileScanner(const <RuleSpec>[
          RuleSpec('aLookBxe', RulePattern.regexp(r'a(?=b[cx]e)')),
          RuleSpec('abLookC', RulePattern.regexp(r'ab(?=c)')),
          RuleSpec('colonLook', RulePattern.regexp(r':(?=(?<la>[a-z]+))')),
          RuleSpec('letter', RulePattern.regexp(r'[b-z]')),
        ]);

        final lookModes = _emitAll7BoundModes(
          lookCompiled,
          r'_$LookScanner',
          (genName) => ScannerBindingSpec(
            className: 'LookScanner',
            generatedClassName: genName,
            tokenType: 'String',
            isVoidScanner: false,
            rules: <RuleActionBinding>[
              RuleActionBinding(
                methodName: 'a1',
                returnKind: RuleReturnKind.value,
              ),
              RuleActionBinding(
                methodName: 'ab2',
                returnKind: RuleReturnKind.value,
              ),
              RuleActionBinding(
                methodName: 'colonLa',
                returnKind: RuleReturnKind.value,
                params: const <CaptureParamBinding>[
                  CaptureParamBinding(
                    paramName: 'la',
                    captureGroup: 1,
                    dartType: CaptureDartType.string,
                    isNullable: false,
                  ),
                ],
              ),
              RuleActionBinding(
                methodName: 'word',
                returnKind: RuleReturnKind.value,
              ),
            ],
          ),
        );

        // 3. Single-rule `MatchPolicy.longestMatch` trailing lookahead (`SingleLookScanner`)
        final singleLookCompiled = compileScanner(const <RuleSpec>[
          RuleSpec('singleLa', RulePattern.regexp(r'a(?=bcde)|ab(?=c)')),
        ]);
        final singleLookModes = _emitAll7BoundModes(
          singleLookCompiled,
          r'_$SingleLookScanner',
          (genName) => ScannerBindingSpec(
            className: 'SingleLookScanner',
            generatedClassName: genName,
            tokenType: 'String',
            isVoidScanner: false,
            constructorName: '',
            hasSourceUrlParam: false,
            rules: <RuleActionBinding>[
              RuleActionBinding(
                methodName: 'pos',
                returnKind: RuleReturnKind.value,
              ),
            ],
          ),
        );

        // 4. `Scanner<void>` Push/Sink + custom `constructorParams` + 3-cycle + Greek
        final sinkCompiled = compileScanner(const <RuleSpec>[
          RuleSpec('c0', RulePattern.regexp('a|bc')),
          RuleSpec('c1', RulePattern.regexp('b|cd')),
          RuleSpec('c2', RulePattern.regexp('c|ab')),
          RuleSpec(
            'ciTag',
            RulePattern.regexp(r'<(?<val>[a-z]+)>', caseSensitive: false),
          ),
          RuleSpec(
            'numTag',
            RulePattern.regexp(r'\[(?<val>[0-9]+)\]'),
          ),
          RuleSpec(
            'uniWord',
            RulePattern.regexp(r'\p{Script=Greek}+'),
          ),
          RuleSpec('ws', RulePattern.regexp(r'\s+')),
        ]);

        final sinkModes = _emitAll7BoundModes(
          sinkCompiled,
          r'_$SinkScanner',
          (genName) => ScannerBindingSpec(
            className: 'SinkScanner',
            generatedClassName: genName,
            tokenType: 'void',
            isVoidScanner: true,
            constructorName: '_',
            constructorParams: const <ConstructorParamBinding>[
              ConstructorParamBinding(
                name: 'source',
                kind: ConstructorParamKind.requiredPositional,
              ),
              ConstructorParamBinding(
                name: 'events',
                kind: ConstructorParamKind.requiredPositional,
              ),
              ConstructorParamBinding(
                name: 'sourceUrl',
                kind: ConstructorParamKind.optionalNamed,
              ),
            ],
            rules: <RuleActionBinding>[
              RuleActionBinding(
                methodName: 'end',
                returnKind: RuleReturnKind.voidSkip,
              ),
              RuleActionBinding(
                methodName: 'start',
                returnKind: RuleReturnKind.voidSkip,
              ),
              RuleActionBinding(
                methodName: 'state',
                returnKind: RuleReturnKind.voidSkip,
              ),
              RuleActionBinding(
                methodName: 'onCiTag',
                returnKind: RuleReturnKind.voidSkip,
                params: const <CaptureParamBinding>[
                  CaptureParamBinding(
                    paramName: 'val',
                    captureGroup: 1,
                    dartType: CaptureDartType.string,
                    isNullable: false,
                  ),
                ],
              ),
              RuleActionBinding(
                methodName: 'onNumTag',
                returnKind: RuleReturnKind.voidSkip,
                params: const <CaptureParamBinding>[
                  CaptureParamBinding(
                    paramName: 'val',
                    captureGroup: 1,
                    dartType: CaptureDartType.intType,
                    isNullable: false,
                    needsOverflowCheck: true,
                  ),
                ],
              ),
              RuleActionBinding(
                methodName: 'onGreek',
                returnKind: RuleReturnKind.voidSkip,
              ),
              RuleActionBinding(
                methodName: 'onWs',
                returnKind: RuleReturnKind.voidSkip,
              ),
            ],
          ),
        );

        // 5. Legacy `unicode: false` Unmatched Surrogate Span Width (`LegacyScanner`)
        final legacyCompiled = compileScanner(
          const <RuleSpec>[
            RuleSpec('ascii', RulePattern.regexp(r'[a-z]+')),
          ],
          unicode: false,
        );
        final legacyModes = _emitAll7BoundModes(
          legacyCompiled,
          r'_$LegacyScanner',
          (genName) => ScannerBindingSpec(
            className: 'LegacyScanner',
            generatedClassName: genName,
            tokenType: 'String',
            isVoidScanner: false,
            constructorName: '',
            hasSourceUrlParam: true,
            rules: <RuleActionBinding>[
              RuleActionBinding(
                methodName: 'onAscii',
                returnKind: RuleReturnKind.value,
              ),
            ],
          ),
        );

        // 6. Multi-rule `MatchPolicy.leftmostFirst` (`LeftmostScanner`)
        final leftmostCompiled = compileScanner(
          const <RuleSpec>[
            RuleSpec('exactIf', RulePattern.string('if')),
            RuleSpec(
              'ciWord',
              RulePattern.regexp(r'[a-z]+', caseSensitive: false),
            ),
            RuleSpec('digits', RulePattern.regexp(r'[0-9]+')),
          ],
          matchPolicy: MatchPolicy.leftmostFirst,
        );
        final leftmostModes = _emitAll7BoundModes(
          leftmostCompiled,
          r'_$LeftmostScanner',
          (genName) => ScannerBindingSpec(
            className: 'LeftmostScanner',
            generatedClassName: genName,
            tokenType: 'String',
            isVoidScanner: false,
            rules: <RuleActionBinding>[
              RuleActionBinding(
                methodName: 'onIf',
                returnKind: RuleReturnKind.value,
              ),
              RuleActionBinding(
                methodName: 'onCiWord',
                returnKind: RuleReturnKind.value,
              ),
              RuleActionBinding(
                methodName: 'onDigits',
                returnKind: RuleReturnKind.value,
              ),
            ],
          ),
        );

        // Write `hygiene_scanners.dart` importing ONLY `package:re2dart/re2dart.dart`!
        File('${tempDir.path}/hygiene_scanners.dart').writeAsStringSync('''
import 'package:re2dart/re2dart.dart';

part 'hygiene_scanners.g.dart';

abstract class LangScanner extends Scanner<String> {
${_buildFactories('LangScanner', r'_$LangScanner', paramList: 'String source, {Uri? sourceUrl}')}
  LangScanner._(super.source, {super.sourceUrl});

  int wsCount = 0;

  String onKwReturn() => 'KW_RETURN@\$matchStart..\$matchEnd';
  String onKwElseIf() => 'KW_ELSEIF@\$matchStart..\$matchEnd';
  String onKwElse() => 'KW_ELSE@\$matchStart..\$matchEnd';
  String onKwIn() => 'KW_IN@\$matchStart..\$matchEnd';
  String onKwInt() => 'KW_INT@\$matchStart..\$matchEnd';
  String onKwIf() => 'KW_IF@\$matchStart..\$matchEnd';
  String onOp() => 'OP(\${source.substring(matchStart, matchEnd)})@\$matchStart..\$matchEnd';
  String onFloat(double fval) => 'FLOAT(\$fval)@\$matchStart..\$matchEnd';
  String onBig(BigInt big) => 'BIG(\$big)@\$matchStart..\$matchEnd';
  String onShortPort(int port) => 'PORT(\$port)@\$matchStart..\$matchEnd';
  String onInt(int ival, {String? unit}) =>
      'INT(\$ival,\${unit ?? "-"})@\$matchStart..\$matchEnd';
  String onTaggedIdent(Object? ns, {required Object id}) =>
      'TAG(\${ns != null},\$id)@\$matchStart..\$matchEnd';
  String onIdent() =>
      'ID(\${source.substring(matchStart, matchEnd)})@\$matchStart..\$matchEnd';
  void onWs() {
    wsCount++;
  }

  String? onComment() {
    final text = source.substring(matchStart, matchEnd);
    return text.startsWith('//!doc') ? 'DOC(\$text)@\$matchStart..\$matchEnd' : null;
  }
}

abstract class LookScanner extends Scanner<String> {
${_buildFactories('LookScanner', r'_$LookScanner', paramList: 'String source, {Uri? sourceUrl}')}
  LookScanner._(super.source, {super.sourceUrl});

  String a1() => 'A1@\$matchStart..\$matchEnd';
  String ab2() => 'AB2@\$matchStart..\$matchEnd';
  String colonLa(String la) => 'COLON(\$la)@\$matchStart..\$matchEnd';
  String word() =>
      'W(\${source.substring(matchStart, matchEnd)})@\$matchStart..\$matchEnd';
}

abstract class SingleLookScanner extends Scanner<String> {
${_buildFactories('SingleLookScanner', r'_$SingleLookScanner', paramList: 'String source')}
  SingleLookScanner(super.source);

  String pos() => 'SLA@\$matchStart..\$matchEnd';
}

abstract class SinkScanner extends Scanner<void> {
${_buildFactories('SinkScanner', r'_$SinkScanner', paramList: 'String source, List<String> events, {Uri? sourceUrl}')}
  SinkScanner._(super.source, this.events, {super.sourceUrl});

  final List<String> events;

  void end() => events.add('C0(\${source.substring(matchStart, matchEnd)})');
  void start() => events.add('C1(\${source.substring(matchStart, matchEnd)})');
  void state() => events.add('C2(\${source.substring(matchStart, matchEnd)})');
  void onCiTag(String val) => events.add('CI(\$val)@\$matchStart..\$matchEnd');
  void onNumTag(int val) => events.add('NUM(\$val)@\$matchStart..\$matchEnd');
  void onGreek() =>
      events.add('GR(\${source.substring(matchStart, matchEnd)})');
  void onWs() {}
}

abstract class LegacyScanner extends Scanner<String> {
${_buildFactories('LegacyScanner', r'_$LegacyScanner', paramList: 'String source, {Uri? sourceUrl}')}
  LegacyScanner(super.source, {super.sourceUrl});

  String onAscii() =>
      'ASC(\${source.substring(matchStart, matchEnd)})@\$matchStart..\$matchEnd';
}

abstract class LeftmostScanner extends Scanner<String> {
${_buildFactories('LeftmostScanner', r'_$LeftmostScanner', paramList: 'String source, {Uri? sourceUrl}')}
  LeftmostScanner._(super.source, {super.sourceUrl});

  String onIf() => 'EXACT_IF@\$matchStart..\$matchEnd';
  String onCiWord() =>
      'CI_W(\${source.substring(matchStart, matchEnd)})@\$matchStart..\$matchEnd';
  String onDigits() =>
      'DIG(\${source.substring(matchStart, matchEnd)})@\$matchStart..\$matchEnd';
}
''');

        final partBuf = StringBuffer()
          ..writeln("part of 'hygiene_scanners.dart';")
          ..writeln();
        for (final list in <List<(String, String, String)>>[
          langModes,
          lookModes,
          singleLookModes,
          sinkModes,
          legacyModes,
          leftmostModes,
        ]) {
          for (final (_, _, code) in list) {
            partBuf
              ..writeln(code)
              ..writeln();
          }
        }
        File('${tempDir.path}/hygiene_scanners.g.dart').writeAsStringSync(
          partBuf.toString(),
        );

        // 7. Explicit `FileSpan` and `SourceSpan` typed signatures + co-import
        //    of `package:re2dart/compiler.dart` and `package:re2dart/re2dart.dart`!
        final spanCompiled = compileScanner(const <RuleSpec>[
          RuleSpec(
            'pair',
            RulePattern.regexp(r'(?<aSpan>[a-z]+)=(?<bSpan>[0-9]+)?'),
          ),
          RuleSpec('ws', RulePattern.regexp(r'\s+')),
        ]);
        final spanModes = _emitAll7BoundModes(
          spanCompiled,
          r'_$TypedSpanScanner',
          (genName) => ScannerBindingSpec(
            className: 'TypedSpanScanner',
            generatedClassName: genName,
            tokenType: '(FileSpan, SourceSpan?)',
            isVoidScanner: false,
            rules: <RuleActionBinding>[
              RuleActionBinding(
                methodName: 'onPair',
                returnKind: RuleReturnKind.value,
                params: const <CaptureParamBinding>[
                  CaptureParamBinding(
                    paramName: 'aSpan',
                    captureGroup: 1,
                    dartType: CaptureDartType.fileSpan,
                    isNullable: false,
                  ),
                  CaptureParamBinding(
                    paramName: 'bSpan',
                    captureGroup: 2,
                    dartType: CaptureDartType.sourceSpan,
                    isNullable: true,
                  ),
                ],
              ),
              RuleActionBinding(
                methodName: 'onWs',
                returnKind: RuleReturnKind.voidSkip,
              ),
            ],
          ),
        );

        File('${tempDir.path}/typed_span_scanners.dart').writeAsStringSync('''
import 'package:re2dart/compiler.dart';
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

part 'typed_span_scanners.g.dart';

// Reference both `RuleSpec` (compiler.dart) and `CodeStrategy` (shared enum)
// to verify zero symbol collisions on co-import!
const RuleSpec coImportRuleCheck = RuleSpec('x', RulePattern.string('x'));
const CodeStrategy coImportEnumCheck = CodeStrategy.loopSwitch;

abstract class TypedSpanScanner extends Scanner<(FileSpan, SourceSpan?)> {
${_buildFactories('TypedSpanScanner', r'_$TypedSpanScanner', paramList: 'String source, {Uri? sourceUrl}')}
  TypedSpanScanner._(super.source, {super.sourceUrl});

  (FileSpan, SourceSpan?) onPair(FileSpan aSpan, SourceSpan? bSpan) =>
      (aSpan, bSpan);
  void onWs() {}
}
''');
        final spanPartBuf = StringBuffer()
          ..writeln("part of 'typed_span_scanners.dart';")
          ..writeln();
        for (final (_, _, code) in spanModes) {
          spanPartBuf
            ..writeln(code)
            ..writeln();
        }
        File('${tempDir.path}/typed_span_scanners.g.dart').writeAsStringSync(
          spanPartBuf.toString(),
        );

        // Write `cross_runner.dart` comparing ALL 7 generated Dart modes + 8th
        // JSON `ScannerIr` reference engine!
        final langIrJsonLit = _dartSingleQuoted(
          langCompiled.toJson(pretty: false),
        );
        File('${tempDir.path}/cross_runner.dart').writeAsStringSync('''
import 'dart:convert';

import 'package:re2dart/compiler.dart';
import 'package:re2dart/re2dart.dart';
import 'package:re2dart/src/runtime/lazy_source_span.dart'
    // ignore: invalid_use_of_visible_for_testing_member
    show debugHasComputedLineStarts;
import 'package:source_span/source_span.dart';

import 'hygiene_scanners.dart';
import 'typed_span_scanners.dart';

List<T> _drainPull<T extends Object>(Scanner<T> s) {
  final out = <T>[];
  while (true) {
    final tok = s.scan();
    if (tok == null) break;
    out.add(tok);
  }
  return out;
}

(List<String>, String?) _runOrCatch(Scanner<String> s) {
  final out = <String>[];
  try {
    while (true) {
      final tok = s.scan();
      if (tok == null) break;
      out.add(tok);
    }
    return (out, null);
  } on SourceSpanFormatException catch (e) {
    final sp = e.span!;
    return (out, 'SSFE(\${sp.start.offset}..\${sp.end.offset}:\${sp.text})');
  }
}

(List<String>, String?) _runIrLangOracle(ScannerIr ir, String src) {
  final out = <String>[];
  final file = createLazySourceFile(src);
  var pos = 0;
  while (pos < src.length) {
    final m = interpretScannerIr(
      ir,
      src,
      pos,
      stickySurrogateStepBack: false,
    );
    if (m == null) {
      final c = src.codeUnitAt(pos);
      final uEnd = ir.unicode &&
              pos + 1 < src.length &&
              (c & 0xFC00) == 0xD800 &&
              (src.codeUnitAt(pos + 1) & 0xFC00) == 0xDC00
          ? pos + 2
          : pos + 1;
      final sp = file.span(pos, uEnd);
      return (out, 'SSFE(\${sp.start.offset}..\${sp.end.offset}:\${sp.text})');
    }
    final s = m.start;
    final e = m.end;
    pos = e;
    switch (m.ruleId) {
      case 0:
        out.add('KW_RETURN@\$s..\$e');
      case 1:
        out.add('KW_ELSEIF@\$s..\$e');
      case 2:
        out.add('KW_ELSE@\$s..\$e');
      case 3:
        out.add('KW_IN@\$s..\$e');
      case 4:
        out.add('KW_INT@\$s..\$e');
      case 5:
        out.add('KW_IF@\$s..\$e');
      case 6:
        out.add('OP(\${src.substring(s, e)})@\$s..\$e');
      case 7:
        final c0 = m.captures[0]!;
        final fval = double.parse(src.substring(c0.\$1, c0.\$2));
        out.add('FLOAT(\$fval)@\$s..\$e');
      case 8:
        final c0 = m.captures[0]!;
        final big = BigInt.parse(src.substring(c0.\$1, c0.\$2));
        out.add('BIG(\$big)@\$s..\$e');
      case 9:
        final c0 = m.captures[0]!;
        final port = int.parse(src.substring(c0.\$1, c0.\$2));
        out.add('PORT(\$port)@\$s..\$e');
      case 10:
        final c0 = m.captures[0]!;
        final text0 = src.substring(c0.\$1, c0.\$2);
        final int ival;
        try {
          ival = int.parse(text0);
        } on FormatException {
          final sp = file.span(c0.\$1, c0.\$2);
          return (
            out,
            'SSFE(\${sp.start.offset}..\${sp.end.offset}:\${sp.text})',
          );
        }
        final c1 = m.captures[1];
        final unit = c1 == null ? null : src.substring(c1.\$1, c1.\$2);
        out.add('INT(\$ival,\${unit ?? "-"})@\$s..\$e');
      case 11:
        final c0 = m.captures[0];
        final c1 = m.captures[1]!;
        final ns = c0 == null ? null : file.span(c0.\$1, c0.\$2);
        final id = file.span(c1.\$1, c1.\$2);
        out.add('TAG(\${ns != null},\$id)@\$s..\$e');
      case 12:
        out.add('ID(\${src.substring(s, e)})@\$s..\$e');
      case 13:
        break;
      case 14:
        final text = src.substring(s, e);
        if (text.startsWith('//!doc')) {
          out.add('DOC(\$text)@\$s..\$e');
        }
    }
  }
  return (out, null);
}

void _expectAllEqual<T>(String suite, Map<String, T> byMode) {
  final entries = byMode.entries.toList();
  final first = entries.first;
  for (var i = 1; i < entries.length; i++) {
    if (entries[i].value.toString() != first.value.toString()) {
      throw StateError(
        '\$suite mismatch between \${first.key} and \${entries[i].key}:\\n'
        '  \${first.key}: \${first.value}\\n'
        '  \${entries[i].key}: \${entries[i].value}',
      );
    }
  }
}

void main() {
  final langIr = ScannerIr.fromJson(
    jsonDecode($langIrJsonLit) as Map<String, Object?>,
  );

  final langFactories = <String, LangScanner Function(String)>{
    'loopSwitch': LangScanner.loopSwitch,
    'nestedIfs': LangScanner.nestedIfs,
    'classSwitch': LangScanner.classSwitch,
    'stateFunctions': LangScanner.stateFunctions,
    'tableEq': LangScanner.tableEq,
    'tableRd': LangScanner.tableRd,
    'regexp': LangScanner.regexp,
  };

  const langInputs = <String>[
    'return returns in int integer if ifelse else elseif elseiff\\n'
        '>>>= >>> >>= >> >= > === == = ++ += +\\n'
        '// skipped comment\\n'
        '//!doc kept comment\\n'
        '3.14159 2.5e-3 0b999999999999999999999999999999999999n #8080\\n'
        '9223372036854775807 -9223372036854775808 42ms @core:Widget @ Plain',
    'return 99999999999999999999999999ms + 1',
    'int x = ~1',
    'if 😀 return',
    'if \\uD83D return',
    'if \\uDE00 return',
    '',
  ];

  for (final input in langInputs) {
    final results = <String, (List<String>, String?)>{
      'jsonIr': _runIrLangOracle(langIr, input),
      for (final e in langFactories.entries) e.key: _runOrCatch(e.value(input)),
    };
    _expectAllEqual('LangScanner(\${jsonEncode(input)})', results);
  }

  final overflowRes = _runOrCatch(
    LangScanner.loopSwitch('return 99999999999999999999999999ms'),
  );
  if (overflowRes.\$2 != 'SSFE(7..33:99999999999999999999999999)') {
    throw StateError('Unexpected overflow span: \$overflowRes');
  }
  final astralUnmatched = _runOrCatch(LangScanner.loopSwitch('if 😀'));
  if (astralUnmatched.\$2 != 'SSFE(3..5:😀)') {
    throw StateError(
      'Expected width-2 astral unmatched span, got \$astralUnmatched',
    );
  }
  final loneLeadUnmatched = _runOrCatch(LangScanner.loopSwitch('if \\uD83Dx'));
  if (loneLeadUnmatched.\$2 != 'SSFE(3..4:\\uD83D)') {
    throw StateError('Expected width-1 lone lead span, got \$loneLeadUnmatched');
  }

  final spanFactories = <String, TypedSpanScanner Function(String)>{
    'loopSwitch': TypedSpanScanner.loopSwitch,
    'nestedIfs': TypedSpanScanner.nestedIfs,
    'classSwitch': TypedSpanScanner.classSwitch,
    'stateFunctions': TypedSpanScanner.stateFunctions,
    'tableEq': TypedSpanScanner.tableEq,
    'tableRd': TypedSpanScanner.tableRd,
    'regexp': TypedSpanScanner.regexp,
  };
  const multiLinePairs = 'alpha=123\\nbeta=\\r\\ngamma=456\\ndelta=789';
  final spanResults = <String, String>{};
  for (final entry in spanFactories.entries) {
    final scanner = entry.value(multiLinePairs);
    final pairs = _drainPull(scanner);
    // ignore: invalid_use_of_visible_for_testing_member
    if (debugHasComputedLineStarts(scanner.file)) {
      throw StateError(
        '\${entry.key} eagerly computed line starts during FileSpan scanning!',
      );
    }
    spanResults[entry.key] = pairs
        .map(
          (p) =>
              '(\${p.\$1.start.offset}..\${p.\$1.end.offset}:\${p.\$1.text},'
              '\${p.\$2 == null ? "null" : "\${p.\$2!.start.offset}..\${p.\$2!.end.offset}:\${p.\$2!.text}"})',
        )
        .join(',');
  }
  _expectAllEqual('TypedSpanScanner', spanResults);

  final lookFactories = <String, LookScanner Function(String)>{
    'loopSwitch': LookScanner.loopSwitch,
    'nestedIfs': LookScanner.nestedIfs,
    'classSwitch': LookScanner.classSwitch,
    'stateFunctions': LookScanner.stateFunctions,
    'tableEq': LookScanner.tableEq,
    'tableRd': LookScanner.tableRd,
    'regexp': LookScanner.regexp,
  };
  for (final input in const <String>[
    'abce',
    'abxe',
    'abc',
    'ab',
    ':hello',
  ]) {
    final byMode = <String, (List<String>, String?)>{
      for (final e in lookFactories.entries) e.key: _runOrCatch(e.value(input)),
    };
    _expectAllEqual('LookScanner(\$input)', byMode);
  }
  final abceRes = _runOrCatch(LookScanner.loopSwitch('abce'));
  if (abceRes.\$1.join(',') != 'AB2@0..2,W(c)@2..3,W(e)@3..4') {
    throw StateError('Unexpected LookScanner result on abce: \$abceRes');
  }
  final abxeRes = _runOrCatch(LookScanner.loopSwitch('abxe'));
  if (abxeRes.\$1.join(',') != 'A1@0..1,W(b)@1..2,W(x)@2..3,W(e)@3..4') {
    throw StateError('Unexpected LookScanner result on abxe: \$abxeRes');
  }

  final singleLookFactories = <String, SingleLookScanner Function(String)>{
    'loopSwitch': SingleLookScanner.loopSwitch,
    'nestedIfs': SingleLookScanner.nestedIfs,
    'classSwitch': SingleLookScanner.classSwitch,
    'stateFunctions': SingleLookScanner.stateFunctions,
    'tableEq': SingleLookScanner.tableEq,
    'tableRd': SingleLookScanner.tableRd,
    'regexp': SingleLookScanner.regexp,
  };
  for (final input in const <String>['abcde', 'abcdx', 'abc', 'ab']) {
    final byMode = <String, (List<String>, String?)>{
      for (final e in singleLookFactories.entries)
        e.key: _runOrCatch(e.value(input)),
    };
    _expectAllEqual('SingleLookScanner(\$input)', byMode);
  }
  final singleAbcde = _runOrCatch(SingleLookScanner.loopSwitch('abcde'));
  if (singleAbcde.\$1.join(',') != 'SLA@0..2' ||
      singleAbcde.\$2 != 'SSFE(2..3:c)') {
    throw StateError('SingleLookScanner Decision #5 failure: \$singleAbcde');
  }

  final sinkFactories = <String, SinkScanner Function(String, List<String>)>{
    'loopSwitch': SinkScanner.loopSwitch,
    'nestedIfs': SinkScanner.nestedIfs,
    'classSwitch': SinkScanner.classSwitch,
    'stateFunctions': SinkScanner.stateFunctions,
    'tableEq': SinkScanner.tableEq,
    'tableRd': SinkScanner.tableRd,
    'regexp': SinkScanner.regexp,
  };
  const sinkInput = 'a ab b bc c cd <HeLLo> [12345] αλφα';
  final sinkByMode = <String, List<String>>{};
  for (final e in sinkFactories.entries) {
    final ev = <String>[];
    e.value(sinkInput, ev).scan();
    sinkByMode[e.key] = ev;
  }
  _expectAllEqual('SinkScanner', sinkByMode);
  if (sinkByMode['loopSwitch']!.join(',') !=
      'C0(a),C2(ab),C1(b),C0(bc),C2(c),C1(cd),CI(HeLLo)@15..22,NUM(12345)@23..30,GR(αλφα)') {
    throw StateError(
      'Unexpected SinkScanner events: \${sinkByMode['loopSwitch']}',
    );
  }

  final legacyFactories = <String, LegacyScanner Function(String)>{
    'loopSwitch': LegacyScanner.loopSwitch,
    'nestedIfs': LegacyScanner.nestedIfs,
    'classSwitch': LegacyScanner.classSwitch,
    'stateFunctions': LegacyScanner.stateFunctions,
    'tableEq': LegacyScanner.tableEq,
    'tableRd': LegacyScanner.tableRd,
    'regexp': LegacyScanner.regexp,
  };
  final legacyByMode = <String, (List<String>, String?)>{
    for (final e in legacyFactories.entries) e.key: _runOrCatch(e.value('hi😀')),
  };
  _expectAllEqual('LegacyScanner(hi😀)', legacyByMode);
  if (legacyByMode['loopSwitch']!.\$2 != 'SSFE(2..3:\\uD83D)') {
    throw StateError(
      'Expected width-1 span under unicode:false, got \$legacyByMode',
    );
  }

  final leftmostFactories = <String, LeftmostScanner Function(String)>{
    'loopSwitch': LeftmostScanner.loopSwitch,
    'nestedIfs': LeftmostScanner.nestedIfs,
    'classSwitch': LeftmostScanner.classSwitch,
    'stateFunctions': LeftmostScanner.stateFunctions,
    'tableEq': LeftmostScanner.tableEq,
    'tableRd': LeftmostScanner.tableRd,
    'regexp': LeftmostScanner.regexp,
  };
  final leftmostByMode = <String, (List<String>, String?)>{
    for (final e in leftmostFactories.entries)
      e.key: _runOrCatch(e.value('iffIF123')),
  };
  _expectAllEqual('LeftmostScanner', leftmostByMode);
  if (leftmostByMode['loopSwitch']!.\$1.join(',') !=
      'EXACT_IF@0..2,CI_W(fIF)@2..5,DIG(123)@5..8') {
    throw StateError('Unexpected LeftmostScanner output: \$leftmostByMode');
  }
}
''');

        _assertAnalyzeAndRun(tempDir, 'cross_runner.dart');
      },
    );
  });
}
