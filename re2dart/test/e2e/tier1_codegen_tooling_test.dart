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

@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:re2dart/builder.dart' show re2dartBuilder;
import 'package:re2dart/compiler.dart';
import 'package:test/test.dart';

import 'e2e_helpers.dart';

// ---------------------------------------------------------------------------
// Shared opaque-box verification & fixture helpers (SDK ^3.11.0 compliant)
// ---------------------------------------------------------------------------

void _expectTempBuildSucceeded(E2eTempPackageResult result, String label) {
  expect(
    result.pubGetResult.succeeded,
    isTrue,
    reason:
        '$label: dart pub get failed:\n'
        'stdout:\n${result.pubGetResult.stdout}\n'
        'stderr:\n${result.pubGetResult.stderr}',
  );
  expect(
    result.buildResult.succeeded,
    isTrue,
    reason:
        '$label: build_runner build failed:\n'
        'stdout:\n${result.buildResult.stdout}\n'
        'stderr:\n${result.buildResult.stderr}',
  );
  expect(
    result.runResult,
    isNotNull,
    reason: '$label: expected bin/main.dart to execute after successful build',
  );
  expect(
    result.runResult!.succeeded,
    isTrue,
    reason:
        '$label: bin/main.dart failed:\n'
        'stdout:\n${result.runResult!.stdout}\n'
        'stderr:\n${result.runResult!.stderr}',
  );
}

Map<String, Object?> _decodeRunJson(
  E2eTempPackageResult result,
  String label,
) {
  _expectTempBuildSucceeded(result, label);
  final raw = result.runResult!.stdout.trim();
  expect(
    raw,
    isNotEmpty,
    reason: '$label: expected JSON payload on stdout',
  );
  final decoded = jsonDecode(raw);
  expect(decoded, isA<Map<String, Object?>>());
  return decoded as Map<String, Object?>;
}

Map<String, Object?> _asMap(Object? value) => value! as Map<String, Object?>;

List<String> _asStringList(Object? value) =>
    (value! as List<Object?>).cast<String>();

/// Validates that [dartCode] parses and formats cleanly under `dart format`.
Future<String> _expectDartSyntaxValid(
  String dartCode, {
  String stdinName = 'standalone.dart',
}) async {
  expect(dartCode.trim(), isNotEmpty, reason: '$stdinName must be non-empty');
  final process = await Process.start(
    Platform.resolvedExecutable,
    ['format', '--output=show', '--stdin-name=$stdinName'],
    workingDirectory: E2eWorkspacePaths.re2dartPackageDir,
  );
  final stdoutFuture = utf8.decodeStream(process.stdout);
  final stderrFuture = utf8.decodeStream(process.stderr);
  process.stdin.write(dartCode);
  await process.stdin.close();
  final exitCode = await process.exitCode;
  final stdout = await stdoutFuture;
  final stderr = await stderrFuture;
  expect(
    exitCode,
    0,
    reason:
        'dart format syntax check failed for $stdinName:\n'
        'stderr:\n$stderr\n'
        'code:\n$dartCode',
  );
  expect(stdout.trim(), isNotEmpty);
  return stdout;
}

/// Validates LF-only line endings and exact `dart format --set-exit-if-changed`
/// parity under `sdk: ^3.11.0`.
Future<void> _expectDartFormatted(
  String dartCode, {
  String fileName = 'generated.g.dart',
}) async {
  expect(dartCode.trim(), isNotEmpty, reason: '$fileName must be non-empty');
  expect(
    dartCode.contains('\r\n'),
    isFalse,
    reason: '$fileName must use LF line endings (zero CRLF)',
  );
  final tempDir = await Directory.systemTemp.createTemp('re2dart_e2e_fmt_');
  try {
    await File(p.join(tempDir.path, 'pubspec.yaml')).writeAsString('''
name: re2dart_e2e_fmt_check
publish_to: none

environment:
  sdk: ^3.11.0
''');
    final target = File(p.join(tempDir.path, 'lib', fileName));
    await target.parent.create(recursive: true);
    await target.writeAsString(dartCode);
    final result = await Process.run(
      Platform.resolvedExecutable,
      ['format', '--output=none', '--set-exit-if-changed', 'lib/$fileName'],
      workingDirectory: tempDir.path,
    );
    expect(
      result.exitCode,
      0,
      reason:
          'Generated $fileName failed dart format --set-exit-if-changed:\n'
          'stdout:\n${result.stdout}\n'
          'stderr:\n${result.stderr}',
    );
  } finally {
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  }
}

/// Normalizes comments, `part of` directives, class/file identifiers, and
/// formatter line-wrapping/trailing commas so two generated `code`-mode files
/// compare equal iff their emitted scanner logic is genuinely identical.
String _normalizeGeneratedStrategyCode(
  String source, {
  required String className,
  required String fileStem,
}) {
  bool isIdentChar(int c) =>
      (c >= 0x30 && c <= 0x39) || // 0-9
      (c >= 0x41 && c <= 0x5A) || // A-Z
      (c >= 0x61 && c <= 0x7A) || // a-z
      c == 0x5F || // _
      c == 0x24; // $

  final out = StringBuffer();
  final len = source.length;
  var i = 0;

  void scanSegment({required bool stopAtBrace}) {
    var braceDepth = 0;
    while (i < len) {
      final c = source.codeUnitAt(i);
      if (stopAtBrace) {
        if (c == 0x7B) {
          braceDepth++;
          out.writeCharCode(c);
          i++;
          continue;
        }
        if (c == 0x7D) {
          if (braceDepth == 0) return;
          braceDepth--;
          out.writeCharCode(c);
          i++;
          continue;
        }
      }

      // Single-line comment (`//...`): strip and emit single space separator.
      if (c == 0x2F && i + 1 < len && source.codeUnitAt(i + 1) == 0x2F) {
        out.writeCharCode(0x20);
        i += 2;
        while (i < len &&
            source.codeUnitAt(i) != 0x0A &&
            source.codeUnitAt(i) != 0x0D) {
          i++;
        }
        continue;
      }

      // Nested block comment (`/* ... */`): strip and emit single space separator.
      if (c == 0x2F && i + 1 < len && source.codeUnitAt(i + 1) == 0x2A) {
        out.writeCharCode(0x20);
        i += 2;
        var depth = 1;
        while (i < len && depth > 0) {
          final ch = source.codeUnitAt(i);
          if (ch == 0x2F && i + 1 < len && source.codeUnitAt(i + 1) == 0x2A) {
            depth++;
            i += 2;
          } else if (ch == 0x2A &&
              i + 1 < len &&
              source.codeUnitAt(i + 1) == 0x2F) {
            depth--;
            i += 2;
          } else {
            i++;
          }
        }
        continue;
      }

      // All 8 Dart string forms: r'''...''', r"""...""", '''...''', """...""",
      // r'...', r"...", '...', "..." (verbatim; strips comments inside `${...}`).
      final isRaw =
          c == 0x72 &&
          (i == 0 || !isIdentChar(source.codeUnitAt(i - 1))) &&
          i + 1 < len &&
          (source.codeUnitAt(i + 1) == 0x27 ||
              source.codeUnitAt(i + 1) == 0x22);
      if (isRaw || c == 0x27 || c == 0x22) {
        final qStart = isRaw ? i + 1 : i;
        final q = source.codeUnitAt(qStart);
        final isTriple =
            qStart + 2 < len &&
            source.codeUnitAt(qStart + 1) == q &&
            source.codeUnitAt(qStart + 2) == q;
        final openEnd = qStart + (isTriple ? 3 : 1);
        out.write(source.substring(i, openEnd));
        i = openEnd;

        while (i < len) {
          final ch = source.codeUnitAt(i);
          if (!isTriple && (ch == 0x0A || ch == 0x0D)) break;
          if (!isRaw && ch == 0x5C) {
            final escEnd =
                i + 1 < len &&
                    (isTriple ||
                        (source.codeUnitAt(i + 1) != 0x0A &&
                            source.codeUnitAt(i + 1) != 0x0D))
                ? i + 2
                : i + 1;
            out.write(source.substring(i, escEnd));
            i = escEnd;
            continue;
          }
          if (!isRaw &&
              ch == 0x24 &&
              i + 1 < len &&
              source.codeUnitAt(i + 1) == 0x7B) {
            out.write(r'${');
            i += 2;
            scanSegment(stopAtBrace: true);
            if (i < len && source.codeUnitAt(i) == 0x7D) {
              out.writeCharCode(0x7D);
              i++;
            }
            continue;
          }
          if (isTriple) {
            if (i + 2 < len &&
                ch == q &&
                source.codeUnitAt(i + 1) == q &&
                source.codeUnitAt(i + 2) == q) {
              out.write(source.substring(i, i + 3));
              i += 3;
              break;
            }
            out.writeCharCode(ch);
            i++;
          } else {
            out.writeCharCode(ch);
            i++;
            if (ch == q) break;
          }
        }
        continue;
      }

      out.writeCharCode(c);
      i++;
    }
  }

  scanSegment(stopAtBrace: false);
  var normalized = out.toString().replaceAll(
    RegExp(r'part\s+of\s+[^;]+;'),
    'part of __LIB__;',
  );
  if (className.isNotEmpty) {
    normalized = normalized.replaceAll(
      RegExp(RegExp.escape(className), caseSensitive: false),
      '__SCANNER__',
    );
  }
  if (fileStem.isNotEmpty) {
    normalized = normalized.replaceAll(
      RegExp(RegExp.escape(fileStem), caseSensitive: false),
      '__FILE__',
    );
  }
  return normalized
      .replaceAll(RegExp(r'\s+'), ' ')
      .replaceAllMapped(RegExp(r'\s*([(){}\[\],;])\s*'), (m) => m[1]!)
      .replaceAllMapped(RegExp(r',([)\]}])'), (m) => m[1]!)
      .replaceAllMapped(
        RegExp(r'''(?<=[)\]\w!'"])\s+(\?\.|\.\.|\.)'''),
        (m) => m[1]!,
      )
      .trim();
}

/// Creates a resolved mini Dart package depending on `package:re2dart` so
/// CLI commands invoking `package:analyzer` resolve `package:re2dart/...`.
Future<T> _withTempRe2dartPackage<T>({
  required Map<String, String> files,
  required Future<T> Function(Directory packageDir) body,
}) async {
  final tempDir = await Directory.systemTemp.createTemp('re2dart_e2e_cli_');
  try {
    final re2dartPath = jsonEncode(E2eWorkspacePaths.re2dartPackageDir);
    await File(p.join(tempDir.path, 'pubspec.yaml')).writeAsString('''
name: re2dart_e2e_cli_temp
publish_to: none

environment:
  sdk: ^3.11.0

dependencies:
  re2dart:
    path: $re2dartPath
  source_span: ^1.10.2
''');
    for (final entry in files.entries) {
      final file = File(p.join(tempDir.path, entry.key));
      await file.parent.create(recursive: true);
      await file.writeAsString(entry.value);
    }
    var pubGet = await Process.run(
      Platform.resolvedExecutable,
      ['pub', 'get', '--offline'],
      workingDirectory: tempDir.path,
    );
    if (pubGet.exitCode != 0) {
      pubGet = await Process.run(
        Platform.resolvedExecutable,
        ['pub', 'get'],
        workingDirectory: tempDir.path,
      );
    }
    expect(
      pubGet.exitCode,
      0,
      reason:
          'Mini temp package dart pub get failed:\n'
          'stdout:\n${pubGet.stdout}\n'
          'stderr:\n${pubGet.stderr}',
    );
    return await body(tempDir);
  } finally {
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  }
}

String _multiRuleScannerSource({
  required String className,
  required String partFileName,
  required String configAnnotation,
}) =>
    '''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

part '$partFileName';

$configAnnotation
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  final List<String> matchUrls = <String>[];
  final List<String> idUrls = <String>[];

  @ScanRule.string('return')
  String _kwReturn() {
    matchUrls.add('\${match.sourceUrl}');
    return 'KW:return@\$matchStart..\$matchEnd';
  }

  @ScanRule.string('++')
  String _inc() {
    matchUrls.add('\${match.sourceUrl}');
    return 'OP:++@\$matchStart..\$matchEnd';
  }

  @ScanRule.string('+')
  String _plus() {
    matchUrls.add('\${match.sourceUrl}');
    return 'OP:+@\$matchStart..\$matchEnd';
  }

  @ScanRule(r'(?<num>[0-9]+)')
  String _number(int num) {
    matchUrls.add('\${match.sourceUrl}');
    return 'INT:\$num@\$matchStart..\$matchEnd';
  }

  @ScanRule(r'(?<id>[a-zA-Z_]\\w*)')
  String _identifier(FileSpan id) {
    matchUrls.add('\${match.sourceUrl}');
    idUrls.add('\${id.sourceUrl}');
    return 'ID:\${id.text}@\${id.start.offset}..\${id.end.offset}';
  }

  @ScanRule(r'\\s+')
  void _ws() {}
}
''';

String _skipControlScannerSource({
  required String className,
  required String partFileName,
  required String configAnnotation,
}) =>
    '''
import 'package:re2dart/re2dart.dart';

part '$partFileName';

$configAnnotation
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  int commentCount = 0;

  @ScanRule.string(r'\$[a+b]*')
  String _literal() => 'LIT:\${match.text}@\$matchStart..\$matchEnd';

  @ScanRule(r'//[^\\r\\n]*')
  void _comment() {
    commentCount++;
  }

  @ScanRule(r'\\s+')
  void _ws() {}

  @ScanRule(r'(?<word>[a-z]+)')
  String? _word(String word) =>
      word == 'skip' ? null : 'W:\$word@\$matchStart..\$matchEnd';
}
''';

String _pushSinkScannerSource({
  required String className,
  required String partFileName,
  required String configAnnotation,
}) =>
    '''
import 'package:re2dart/re2dart.dart';

part '$partFileName';

$configAnnotation
abstract class $className extends Scanner<void> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  final List<String> log = <String>[];

  @ScanRule(r'(?<k>[a-z]+)=(?<v>[0-9]+)')
  void _kv(String k, int v) {
    log.add('\$k:\$v@\$matchStart..\$matchEnd');
  }

  @ScanRule(r'\\s+')
  void _ws() {}
}
''';

const _expectedMultiRuleTokens = <String>[
  'KW:return@0..6',
  'ID:returnValue@7..18',
  'OP:++@19..21',
  'OP:+@22..23',
  'INT:42@24..26',
  'ID:foo_1@27..32',
];

const _expectedBuildOverrideTokens = <String>[
  'KW:return@0..6',
  'ID:returnValue@7..18',
  'OP:++@19..21',
  'OP:+@22..23',
  'INT:42@24..26',
];

String _buildOverrideScannerSource() => _multiRuleScannerSource(
  className: 'OverrideTargetScanner',
  partFileName: 'override_target_scanner.g.dart',
  configAnnotation: '@ScannerConfig(mode: ScannerMode.code)',
);

const _buildOverrideEntryMain = r'''
import 'dart:convert';

import 'package:re2dart_e2e_temp/override_target_scanner.dart';

void main() {
  final scanner = OverrideTargetScanner('return returnValue ++ + 42');
  final tokens = <String>[];
  String? token;
  while ((token = scanner.scan()) != null) {
    tokens.add(token!);
  }
  print(jsonEncode(<String, Object?>{
    'tokens': tokens,
    'eofNull': scanner.scan() == null,
    'position': scanner.position,
  }));
}
''';

void main() {
  // =========================================================================
  // Feature #20 — `code` Mode Dart Emitter (All 4 Strategies) [7 Tier 1 tests]
  // =========================================================================
  group('Feature #20: code mode Dart emitter (all 4 strategies)', () {
    late E2eTempPackageResult bundle;
    late Map<String, Object?> runData;

    setUpAll(() async {
      bundle = await E2eWorkspacePaths.runTempBuildAndExecute(
        libFiles: {
          'loop_switch_scanner.dart': _multiRuleScannerSource(
            className: 'LoopSwitchScanner',
            partFileName: 'loop_switch_scanner.g.dart',
            configAnnotation:
                '@ScannerConfig(mode: ScannerMode.code, codeStrategy: CodeStrategy.loopSwitch)',
          ),
          'nested_ifs_scanner.dart': _multiRuleScannerSource(
            className: 'NestedIfsScanner',
            partFileName: 'nested_ifs_scanner.g.dart',
            configAnnotation:
                '@ScannerConfig(mode: ScannerMode.code, codeStrategy: CodeStrategy.nestedIfs)',
          ),
          'class_switch_scanner.dart': _multiRuleScannerSource(
            className: 'ClassSwitchScanner',
            partFileName: 'class_switch_scanner.g.dart',
            configAnnotation:
                '@ScannerConfig(mode: ScannerMode.code, codeStrategy: CodeStrategy.classSwitch)',
          ),
          'state_functions_scanner.dart': _multiRuleScannerSource(
            className: 'StateFunctionsScanner',
            partFileName: 'state_functions_scanner.g.dart',
            configAnnotation:
                '@ScannerConfig(mode: ScannerMode.code, codeStrategy: CodeStrategy.stateFunctions)',
          ),
          'skip_control_scanner.dart': _skipControlScannerSource(
            className: 'SkipControlScanner',
            partFileName: 'skip_control_scanner.g.dart',
            configAnnotation: '@ScannerConfig(mode: ScannerMode.code)',
          ),
          'push_code_scanner.dart': _pushSinkScannerSource(
            className: 'PushCodeScanner',
            partFileName: 'push_code_scanner.g.dart',
            configAnnotation: '@ScannerConfig(mode: ScannerMode.code)',
          ),
        },
        entryMainDart: r'''
import 'dart:convert';

import 'package:re2dart/re2dart.dart';
import 'package:re2dart_e2e_temp/class_switch_scanner.dart';
import 'package:re2dart_e2e_temp/loop_switch_scanner.dart';
import 'package:re2dart_e2e_temp/nested_ifs_scanner.dart';
import 'package:re2dart_e2e_temp/push_code_scanner.dart';
import 'package:re2dart_e2e_temp/skip_control_scanner.dart';
import 'package:re2dart_e2e_temp/state_functions_scanner.dart';
import 'package:source_span/source_span.dart';

Map<String, Object?> _drain(
  Scanner<String> scanner,
  List<String> matchUrls,
  List<String> idUrls,
) {
  final tokens = <String>[];
  String? token;
  while ((token = scanner.scan()) != null) {
    tokens.add(token!);
  }
  return <String, Object?>{
    'tokens': tokens,
    'eofNull': scanner.scan() == null,
    'position': scanner.position,
    'fileUrl': '${scanner.file.url}',
    'matchUrls': matchUrls,
    'idUrls': idUrls,
  };
}

void main() {
  const input = 'return returnValue ++ + 42 foo_1';
  final url = Uri.parse('memory:test.src');

  final loopScanner = LoopSwitchScanner(input, sourceUrl: url);
  final nestedScanner = NestedIfsScanner(input, sourceUrl: url);
  final classScanner = ClassSwitchScanner(input, sourceUrl: url);
  final fnScanner = StateFunctionsScanner(input, sourceUrl: url);

  const skipInput1 = r'$[a+b]* // c1' '\n skip keep // c2';
  final skip1 = SkipControlScanner(skipInput1);
  final skip1Tokens = <String>[];
  String? tok;
  while ((tok = skip1.scan()) != null) {
    skip1Tokens.add(tok!);
  }

  final skip2 = SkipControlScanner('keep @bad');
  final firstTok = skip2.scan();
  Map<String, Object?>? unmatchedErr;
  try {
    skip2.scan();
  } on SourceSpanFormatException catch (e) {
    unmatchedErr = <String, Object?>{
      'message': e.message,
      'start': e.span?.start.offset,
      'end': e.span?.end.offset,
      'length': e.span?.length,
      'text': e.span?.text,
    };
  }

  final pushScanner = PushCodeScanner('a=1 b=20 c=300');
  pushScanner.scan();

  print(jsonEncode(<String, Object?>{
    'loopSwitch': _drain(loopScanner, loopScanner.matchUrls, loopScanner.idUrls),
    'nestedIfs':
        _drain(nestedScanner, nestedScanner.matchUrls, nestedScanner.idUrls),
    'classSwitch':
        _drain(classScanner, classScanner.matchUrls, classScanner.idUrls),
    'stateFunctions': _drain(fnScanner, fnScanner.matchUrls, fnScanner.idUrls),
    'skipControl': <String, Object?>{
      'input1Tokens': skip1Tokens,
      'commentCount': skip1.commentCount,
      'input1EofNull': skip1.scan() == null,
      'input2First': firstTok,
      'unmatchedErr': unmatchedErr,
    },
    'pushSink': <String, Object?>{
      'log': pushScanner.log,
      'position': pushScanner.position,
    },
  }));
}
''',
      );
      runData = _decodeRunJson(bundle, 'F20 Tier 1 bundle');
    });

    String normGenerated(String gPath, String className, String fileStem) {
      final gDart = bundle.generatedFiles[gPath];
      expect(gDart, isNotNull, reason: 'Missing generated $gPath');
      expect(
        gDart,
        isNot(contains('ScannerTable.')),
        reason: '$gPath must emit code mode, not ScannerTable',
      );
      expect(
        gDart,
        isNot(contains('RegExp(')),
        reason: '$gPath must emit code mode, not RegExp(',
      );
      return _normalizeGeneratedStrategyCode(
        gDart!,
        className: className,
        fileStem: fileStem,
      );
    }

    test(
      'T1-F20-01: loopSwitch executes multi-rule scanner with keywords, operators, captures, spans & sourceUrl',
      () {
        final data = _asMap(runData['loopSwitch']);
        expect(_asStringList(data['tokens']), _expectedMultiRuleTokens);
        expect(data['eofNull'], isTrue);
        expect(data['position'], 32);
        expect(data['fileUrl'], 'memory:test.src');
        expect(
          _asStringList(data['matchUrls']),
          List.filled(6, 'memory:test.src'),
        );
        expect(
          _asStringList(data['idUrls']),
          List.filled(2, 'memory:test.src'),
        );
        normGenerated(
          'lib/loop_switch_scanner.g.dart',
          'LoopSwitchScanner',
          'loop_switch_scanner',
        );
      },
    );

    test(
      'T1-F20-02: nestedIfs produces 100% identical token stream, spans & sourceUrl',
      () {
        final data = _asMap(runData['nestedIfs']);
        expect(data, _asMap(runData['loopSwitch']));
        final nestedNorm = normGenerated(
          'lib/nested_ifs_scanner.g.dart',
          'NestedIfsScanner',
          'nested_ifs_scanner',
        );
        final loopNorm = normGenerated(
          'lib/loop_switch_scanner.g.dart',
          'LoopSwitchScanner',
          'loop_switch_scanner',
        );
        expect(
          nestedNorm,
          isNot(loopNorm),
          reason:
              'nestedIfs *.g.dart must differ from loopSwitch after '
              'comment/identifier/format normalization',
        );
      },
    );

    test(
      'T1-F20-03: classSwitch produces 100% identical token stream, spans & sourceUrl',
      () {
        final data = _asMap(runData['classSwitch']);
        expect(data, _asMap(runData['loopSwitch']));
        final classNorm = normGenerated(
          'lib/class_switch_scanner.g.dart',
          'ClassSwitchScanner',
          'class_switch_scanner',
        );
        expect(
          classNorm,
          isNot(
            anyOf(
              normGenerated(
                'lib/loop_switch_scanner.g.dart',
                'LoopSwitchScanner',
                'loop_switch_scanner',
              ),
              normGenerated(
                'lib/nested_ifs_scanner.g.dart',
                'NestedIfsScanner',
                'nested_ifs_scanner',
              ),
            ),
          ),
          reason:
              'classSwitch *.g.dart must differ from loopSwitch and nestedIfs',
        );
      },
    );

    test(
      'T1-F20-04: stateFunctions produces 100% identical token stream, spans & sourceUrl',
      () {
        final data = _asMap(runData['stateFunctions']);
        expect(data, _asMap(runData['loopSwitch']));
        final gDart =
            bundle.generatedFiles['lib/state_functions_scanner.g.dart'];
        expect(gDart, isNotNull);
        expect(
          gDart,
          matches(RegExp(r'''@pragma\(['"]vm:prefer-inline['"]\)''')),
        );
        final normalizedAll = <String>{
          normGenerated(
            'lib/loop_switch_scanner.g.dart',
            'LoopSwitchScanner',
            'loop_switch_scanner',
          ),
          normGenerated(
            'lib/nested_ifs_scanner.g.dart',
            'NestedIfsScanner',
            'nested_ifs_scanner',
          ),
          normGenerated(
            'lib/class_switch_scanner.g.dart',
            'ClassSwitchScanner',
            'class_switch_scanner',
          ),
          normGenerated(
            'lib/state_functions_scanner.g.dart',
            'StateFunctionsScanner',
            'state_functions_scanner',
          ),
        };
        expect(
          normalizedAll,
          hasLength(4),
          reason:
              'All 4 build_runner codeStrategy *.g.dart files must be pairwise '
              'distinct after comment/identifier/format normalization',
        );
      },
    );

    test(
      'T1-F20-05: programmatic compileScanner().toDartCode(strategy: ...) emits valid distinct Dart for all 4 strategies',
      () async {
        final compiled = compileScanner(const [
          RuleSpec('kw', RulePattern.string('return')),
          RuleSpec('num', RulePattern.regexp(r'(?<n>[0-9]+)')),
          RuleSpec('id', RulePattern.regexp(r'(?<id>[a-zA-Z_]\w*)')),
          RuleSpec('greek', RulePattern.regexp(r'\p{Script=Greek}+')),
          RuleSpec('ws', RulePattern.regexp(r'\s+')),
        ]);

        final defaultCode = compiled.toDartCode();
        final byStrategy = <CodeStrategy, String>{};
        for (final strategy in CodeStrategy.values) {
          final code = compiled.toDartCode(strategy: strategy);
          expect(
            code.trim(),
            isNotEmpty,
            reason: 'toDartCode(strategy: $strategy) must be non-empty',
          );
          expect(code, isNot(contains('ScannerTable.')));
          expect(code, isNot(contains('RegExp(')));
          await _expectDartSyntaxValid(
            code,
            stdinName: 'standalone_${strategy.name}.dart',
          );
          byStrategy[strategy] = code;
        }

        expect(
          defaultCode,
          byStrategy[CodeStrategy.loopSwitch],
          reason: 'Default toDartCode() strategy must equal loopSwitch',
        );
        expect(
          byStrategy.values
              .map(
                (c) => _normalizeGeneratedStrategyCode(
                  c,
                  className: '',
                  fileStem: '',
                ),
              )
              .toSet(),
          hasLength(4),
          reason:
              'All 4 CodeStrategy values must emit genuinely distinct Dart '
              'code (beyond comments/formatting)',
        );
        expect(
          byStrategy[CodeStrategy.stateFunctions],
          matches(RegExp(r'''@pragma\(['"]vm:prefer-inline['"]\)''')),
        );
      },
    );

    test(
      'T1-F20-06: code mode void trivia skip, nullable T? skip, @ScanRule.string metacharacters & default onUnmatched',
      () {
        final data = _asMap(runData['skipControl']);
        expect(_asStringList(data['input1Tokens']), [
          r'LIT:$[a+b]*@0..7',
          'W:keep@20..24',
        ]);
        expect(data['commentCount'], 2);
        expect(data['input1EofNull'], isTrue);
        expect(data['input2First'], 'W:keep@0..4');
        final err = _asMap(data['unmatchedErr']);
        expect(err['message'], 'Unexpected character');
        expect(err['start'], 5);
        expect(err['end'], 6);
        expect(err['length'], 1);
        expect(err['text'], '@');
      },
    );

    test(
      'T1-F20-07: code mode Scanner<void> push/sink scanner runs to EOF in a single scan() call',
      () {
        final data = _asMap(runData['pushSink']);
        expect(_asStringList(data['log']), [
          'a:1@0..3',
          'b:20@4..8',
          'c:300@9..14',
        ]);
        expect(data['position'], 14);
      },
    );
  });

  // =========================================================================
  // Feature #21 — `table` Mode Dart Emitter (Both Layouts & 15-Bit Safety) [6]
  // =========================================================================
  group('Feature #21: table mode Dart emitter (both layouts & 15-bit safety)', () {
    late E2eTempPackageResult bundle;
    late Map<String, Object?> runData;

    setUpAll(() async {
      bundle = await E2eWorkspacePaths.runTempBuildAndExecute(
        libFiles: {
          'eq_stride_scanner.dart': _multiRuleScannerSource(
            className: 'EqStrideScanner',
            partFileName: 'eq_stride_scanner.g.dart',
            configAnnotation:
                '@ScannerConfig(mode: ScannerMode.table, tableLayout: TableLayout.equivalenceStride)',
          ),
          'row_disp_scanner.dart': _multiRuleScannerSource(
            className: 'RowDispScanner',
            partFileName: 'row_disp_scanner.g.dart',
            configAnnotation:
                '@ScannerConfig(mode: ScannerMode.table, tableLayout: TableLayout.rowDisplacement)',
          ),
          'auto_omitted_scanner.dart': _multiRuleScannerSource(
            className: 'AutoOmittedScanner',
            partFileName: 'auto_omitted_scanner.g.dart',
            configAnnotation: '@ScannerConfig(mode: ScannerMode.table)',
          ),
          'auto_explicit_scanner.dart': _multiRuleScannerSource(
            className: 'AutoExplicitScanner',
            partFileName: 'auto_explicit_scanner.g.dart',
            configAnnotation:
                '@ScannerConfig(mode: ScannerMode.table, tableLayout: TableLayout.auto)',
          ),
          'alias_row_disp_scanner.dart': _multiRuleScannerSource(
            className: 'AliasRowDispScanner',
            partFileName: 'alias_row_disp_scanner.g.dart',
            configAnnotation:
                '@ScannerConfig(mode: ScannerMode.table, tableLayout: TableCompression.rowDisplacement)',
          ),
          'alias_eq_stride_scanner.dart': _multiRuleScannerSource(
            className: 'AliasEqStrideScanner',
            partFileName: 'alias_eq_stride_scanner.g.dart',
            configAnnotation:
                '@ScannerConfig(mode: ScannerMode.table, tableLayout: TableCompression.equivalenceStride)',
          ),
          'table_skip_control_scanner.dart': _skipControlScannerSource(
            className: 'TableSkipControlScanner',
            partFileName: 'table_skip_control_scanner.g.dart',
            configAnnotation:
                '@ScannerConfig(mode: ScannerMode.table, tableLayout: TableLayout.rowDisplacement)',
          ),
          'table_push_scanner.dart': _pushSinkScannerSource(
            className: 'TablePushScanner',
            partFileName: 'table_push_scanner.g.dart',
            configAnnotation:
                '@ScannerConfig(mode: ScannerMode.table, tableLayout: TableLayout.rowDisplacement)',
          ),
        },
        entryMainDart: r'''
import 'dart:convert';

import 'package:re2dart/re2dart.dart';
import 'package:re2dart_e2e_temp/alias_eq_stride_scanner.dart';
import 'package:re2dart_e2e_temp/alias_row_disp_scanner.dart';
import 'package:re2dart_e2e_temp/auto_explicit_scanner.dart';
import 'package:re2dart_e2e_temp/auto_omitted_scanner.dart';
import 'package:re2dart_e2e_temp/eq_stride_scanner.dart';
import 'package:re2dart_e2e_temp/row_disp_scanner.dart';
import 'package:re2dart_e2e_temp/table_push_scanner.dart';
import 'package:re2dart_e2e_temp/table_skip_control_scanner.dart';
import 'package:source_span/source_span.dart';

Map<String, Object?> _drain(Scanner<String> scanner) {
  final tokens = <String>[];
  String? token;
  while ((token = scanner.scan()) != null) {
    tokens.add(token!);
  }
  return <String, Object?>{
    'tokens': tokens,
    'eofNull': scanner.scan() == null,
    'position': scanner.position,
  };
}

void main() {
  const input = 'return returnValue ++ + 42 foo_1';
  const skipInput1 = r'$[a+b]* // c1' '\n skip keep // c2';

  final skip1 = TableSkipControlScanner(skipInput1);
  final skip1Tokens = <String>[];
  String? tok;
  while ((tok = skip1.scan()) != null) {
    skip1Tokens.add(tok!);
  }

  final skip2 = TableSkipControlScanner('keep @bad');
  final firstTok = skip2.scan();
  Map<String, Object?>? unmatchedErr;
  try {
    skip2.scan();
  } on SourceSpanFormatException catch (e) {
    unmatchedErr = <String, Object?>{
      'message': e.message,
      'start': e.span?.start.offset,
      'end': e.span?.end.offset,
      'length': e.span?.length,
      'text': e.span?.text,
    };
  }

  final pushScanner = TablePushScanner('a=1 b=20 c=300');
  pushScanner.scan();

  print(jsonEncode(<String, Object?>{
    'eqStride': _drain(EqStrideScanner(input)),
    'rowDisp': _drain(RowDispScanner(input)),
    'autoOmitted': _drain(AutoOmittedScanner(input)),
    'autoExplicit': _drain(AutoExplicitScanner(input)),
    'aliasRowDisp': _drain(AliasRowDispScanner(input)),
    'aliasEqStride': _drain(AliasEqStrideScanner(input)),
    'skipControl': <String, Object?>{
      'input1Tokens': skip1Tokens,
      'commentCount': skip1.commentCount,
      'input1EofNull': skip1.scan() == null,
      'input2First': firstTok,
      'unmatchedErr': unmatchedErr,
    },
    'pushSink': <String, Object?>{
      'log': pushScanner.log,
      'position': pushScanner.position,
    },
  }));
}
''',
      );
      runData = _decodeRunJson(bundle, 'F21 Tier 1 bundle');
    });

    test(
      'T1-F21-01: TableLayout.equivalenceStride executes identically, emits trans/strideShift & passes 15-bit safety',
      () {
        final data = _asMap(runData['eqStride']);
        expect(_asStringList(data['tokens']), _expectedMultiRuleTokens);
        expect(data['eofNull'], isTrue);
        expect(data['position'], 32);

        final gDart = bundle.generatedFiles['lib/eq_stride_scanner.g.dart']!;
        expect(gDart, contains('ScannerTable.equivalenceStride('));
        expectSurrogateSafe15BitDartTables(gDart);
        expect(gDart, contains('trans:'));
        expect(gDart, contains('strideShift:'));
        expect(gDart, isNot(contains('ScannerTable.rowDisplacement(')));
      },
    );

    test(
      'T1-F21-02: TableLayout.rowDisplacement executes identically, emits row-displacement fields & passes 15-bit safety',
      () {
        final data = _asMap(runData['rowDisp']);
        expect(_asStringList(data['tokens']), _expectedMultiRuleTokens);
        expect(data['eofNull'], isTrue);
        expect(data['position'], 32);

        final gDart = bundle.generatedFiles['lib/row_disp_scanner.g.dart']!;
        expect(gDart, contains('ScannerTable.rowDisplacement('));
        expectSurrogateSafe15BitDartTables(gDart);
        expect(gDart, isNot(contains('ScannerTable.equivalenceStride(')));
        expect(gDart, contains('base:'));
        expect(gDart, contains('check:'));
        expect(gDart, contains('nextState:'));
        expect(gDart, contains('defaultState:'));
      },
    );

    test(
      'T1-F21-03: TableLayout.auto (explicit & omitted default) selects equivalenceStride on small DFA & passes 15-bit safety',
      () {
        for (final entry in const [
          ('autoOmitted', 'lib/auto_omitted_scanner.g.dart'),
          ('autoExplicit', 'lib/auto_explicit_scanner.g.dart'),
        ]) {
          final data = _asMap(runData[entry.$1]);
          expect(_asStringList(data['tokens']), _expectedMultiRuleTokens);
          expect(data['eofNull'], isTrue);
          expect(data['position'], 32);

          final gDart = bundle.generatedFiles[entry.$2]!;
          expect(gDart, contains('ScannerTable.equivalenceStride('));
          expectSurrogateSafe15BitDartTables(gDart);
          expect(gDart, contains('trans:'));
          expect(gDart, contains('strideShift:'));
          expect(gDart, isNot(contains('ScannerTable.rowDisplacement(')));
        }
      },
    );

    test(
      'T1-F21-04: TableCompression typedef alias works identically to TableLayout in @ScannerConfig and Dart runtime',
      () {
        expect(identical(TableCompression.auto, TableLayout.auto), isTrue);
        expect(
          identical(
            TableCompression.equivalenceStride,
            TableLayout.equivalenceStride,
          ),
          isTrue,
        );
        expect(
          identical(
            TableCompression.rowDisplacement,
            TableLayout.rowDisplacement,
          ),
          isTrue,
        );

        expect(
          _asStringList(_asMap(runData['aliasRowDisp'])['tokens']),
          _expectedMultiRuleTokens,
        );
        expect(
          _asStringList(_asMap(runData['aliasEqStride'])['tokens']),
          _expectedMultiRuleTokens,
        );

        final rdDart =
            bundle.generatedFiles['lib/alias_row_disp_scanner.g.dart']!;
        expect(rdDart, contains('ScannerTable.rowDisplacement('));
        expectSurrogateSafe15BitDartTables(rdDart);
        expect(rdDart, isNot(contains('ScannerTable.equivalenceStride(')));
        expect(rdDart, contains('base:'));

        final eqDart =
            bundle.generatedFiles['lib/alias_eq_stride_scanner.g.dart']!;
        expect(eqDart, contains('ScannerTable.equivalenceStride('));
        expectSurrogateSafe15BitDartTables(eqDart);
        expect(eqDart, contains('trans:'));
        expect(eqDart, contains('strideShift:'));
        expect(eqDart, isNot(contains('ScannerTable.rowDisplacement(')));
      },
    );

    test(
      'T1-F21-05: programmatic compileScanner().toDartTable(layout: ...) emits valid 15-bit-safe Dart for all layouts',
      () async {
        final compiled = compileScanner(const [
          RuleSpec('kw', RulePattern.string('return')),
          RuleSpec('num', RulePattern.regexp(r'(?<n>[0-9]+)')),
          RuleSpec('greek', RulePattern.regexp(r'\p{Script=Greek}+')),
          RuleSpec('id', RulePattern.regexp(r'(?<id>[a-zA-Z_]\w*)')),
          RuleSpec('ws', RulePattern.regexp(r'\s+')),
        ]);

        final defaultTable = compiled.toDartTable();
        final autoTable = compiled.toDartTable(layout: TableLayout.auto);
        final eqTable = compiled.toDartTable(
          layout: TableLayout.equivalenceStride,
        );
        final rdTable = compiled.toDartTable(
          layout: TableLayout.rowDisplacement,
        );

        for (final entry in <String, String>{
          'default': defaultTable,
          'auto': autoTable,
          'equivalenceStride': eqTable,
          'rowDisplacement': rdTable,
        }.entries) {
          await _expectDartSyntaxValid(
            entry.value,
            stdinName: 'standalone_table_${entry.key}.dart',
          );
          expect(entry.value, contains('ScannerTable'));
          expectBase64DartTables(entry.value);
        }

        expect(
          defaultTable,
          autoTable,
          reason: 'Default toDartTable() layout must equal TableLayout.auto',
        );
        expect(autoTable, contains('ScannerTable.equivalenceStride('));
        expect(autoTable, contains('trans:'));
        expect(autoTable, contains('strideShift:'));
        expect(autoTable, isNot(contains('ScannerTable.rowDisplacement(')));

        expect(eqTable, contains('ScannerTable.equivalenceStride('));
        expect(eqTable, contains('trans:'));
        expect(eqTable, contains('strideShift:'));
        expect(eqTable, isNot(contains('ScannerTable.rowDisplacement(')));

        expect(rdTable, contains('ScannerTable.rowDisplacement('));
        expect(rdTable, isNot(contains('ScannerTable.equivalenceStride(')));
        expect(rdTable, contains('base:'));
        expect(rdTable, contains('check:'));
        expect(rdTable, contains('nextState:'));
        expect(rdTable, contains('defaultState:'));
      },
    );

    test(
      'T1-F21-06: table mode (rowDisplacement) void trivia, nullable T? skip, Scanner<void> push/sink & onUnmatched',
      () {
        final skip = _asMap(runData['skipControl']);
        expect(_asStringList(skip['input1Tokens']), [
          r'LIT:$[a+b]*@0..7',
          'W:keep@20..24',
        ]);
        expect(skip['commentCount'], 2);
        expect(skip['input1EofNull'], isTrue);
        expect(skip['input2First'], 'W:keep@0..4');

        final err = _asMap(skip['unmatchedErr']);
        expect(err['message'], 'Unexpected character');
        expect(err['start'], 5);
        expect(err['end'], 6);
        expect(err['length'], 1);
        expect(err['text'], '@');

        final push = _asMap(runData['pushSink']);
        expect(_asStringList(push['log']), [
          'a:1@0..3',
          'b:20@4..8',
          'c:300@9..14',
        ]);
        expect(push['position'], 14);

        for (final path in const [
          'lib/table_skip_control_scanner.g.dart',
          'lib/table_push_scanner.g.dart',
        ]) {
          final gDart = bundle.generatedFiles[path]!;
          expect(gDart, contains('ScannerTable.rowDisplacement('));
          expect(gDart, isNot(contains('ScannerTable.equivalenceStride(')));
          expectSurrogateSafe15BitDartTables(gDart);
        }
      },
    );
  });

  // =========================================================================
  // Feature #22 — `regexp` Mode Dart Emitter [6 Tier 1 tests]
  // =========================================================================
  group('Feature #22: regexp mode Dart emitter', () {
    late E2eTempPackageResult bundle;
    late Map<String, Object?> runData;

    String lookaheadScannerSource(
      String className,
      String partFileName,
      String modeExpr,
    ) =>
        '''
import 'package:re2dart/re2dart.dart';

part '$partFileName';

@ScannerConfig(mode: $modeExpr)
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  @ScanRule(r'a(?=[0-9][a-z])')
  String _laA() => 'LA_A@\$matchStart..\$matchEnd';

  @ScanRule(r'a1')
  String _a1() => 'A1@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<pre>[b-z]+)(?=[0-9]+)')
  String _pre(String pre) => 'PRE:\$pre@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<word>[a-z]+)')
  String _word(String word) => 'WORD:\$word@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<num>[0-9]+)')
  String _num(String num) => 'NUM:\$num@\$matchStart..\$matchEnd';

  @ScanRule.string(' ')
  void _sp() {}
}
''';

    setUpAll(() async {
      bundle = await E2eWorkspacePaths.runTempBuildAndExecute(
        libFiles: {
          'kw_conflict_scanner.dart': r'''
import 'package:re2dart/re2dart.dart';

part 'kw_conflict_scanner.g.dart';

@ScannerConfig(mode: ScannerMode.regexp)
abstract class KwConflictScanner extends Scanner<String> {
  factory KwConflictScanner(String source, {Uri? sourceUrl}) =
      _$KwConflictScanner;
  KwConflictScanner._(super.source, {super.sourceUrl});

  @ScanRule.string('return')
  String _kwReturn() => 'KW:return';

  @ScanRule.string('if')
  String _kwIf() => 'KW:if';

  @ScanRule.string('else')
  String _kwElse() => 'KW:else';

  @ScanRule.string('for')
  String _kwFor() => 'KW:for';

  @ScanRule(r'(?<id>[a-zA-Z_]\w*)')
  String _ident(String id) => 'ID:$id';

  @ScanRule(r'\s+')
  void _ws() {}
}
''',
          'op_ladder_scanner.dart': r'''
import 'package:re2dart/re2dart.dart';

part 'op_ladder_scanner.g.dart';

@ScannerConfig(mode: ScannerMode.regexp)
abstract class OpLadderScanner extends Scanner<String> {
  factory OpLadderScanner(String source, {Uri? sourceUrl}) = _$OpLadderScanner;
  OpLadderScanner._(super.source, {super.sourceUrl});

  @ScanRule.string('=')
  String _eq1() => '=';

  @ScanRule.string('==')
  String _eq2() => '==';

  @ScanRule.string('===')
  String _eq3() => '===';

  @ScanRule(r'[a-z]+')
  String _id() => match.text;

  @ScanRule(r'\s+')
  void _ws() {}
}
''',
          'captures_scanner.dart': r'''
import 'package:re2dart/re2dart.dart';

part 'captures_scanner.g.dart';

@ScannerConfig(mode: ScannerMode.regexp)
abstract class RegexpCapturesScanner extends Scanner<String> {
  factory RegexpCapturesScanner(String source, {Uri? sourceUrl}) =
      _$RegexpCapturesScanner;
  RegexpCapturesScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<val>[0-9]+\.[0-9]+)')
  String _dbl(double val) => 'DBL:$val';

  @ScanRule(r'B(?<val>[0-9]+)')
  String _big(BigInt val) => 'BIG:$val';

  @ScanRule(r'(foo|bar)-(?<val>[0-9]+)')
  String _tagged(int val) => 'TAG:$val';

  @ScanRule(r'(?<val>[0-9]+)')
  String _int(int val) => 'INT:$val';

  @ScanRule(r'(?<val>[a-z]+)')
  String _str(String val) => 'STR:$val';

  @ScanRule(r'\s+')
  void _ws() {}
}
''',
          'fixed_span_scanner.dart': r'''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

part 'fixed_span_scanner.g.dart';

@ScannerConfig(mode: ScannerMode.regexp)
abstract class FixedSpanScanner extends Scanner<String> {
  factory FixedSpanScanner(String source, {Uri? sourceUrl}) =
      _$FixedSpanScanner;
  FixedSpanScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<id>[a-zA-Z_]\w*)')
  String _ident(FileSpan id) =>
      'id=${id.text}@${id.start.offset}..${id.end.offset}($matchStart..$matchEnd)';

  @ScanRule(r'0x(?<hex>[0-9a-fA-F]+)')
  String _hex(SourceSpan hex) =>
      'hex=${hex.text}@${hex.start.offset}..${hex.end.offset}($matchStart..$matchEnd)';

  @ScanRule(r'"(?<bodySpan>[^"]*)"')
  String _quoted(FileSpan bodySpan) =>
      'bodySpan=${bodySpan.text}@${bodySpan.start.offset}..${bodySpan.end.offset}($matchStart..$matchEnd)';

  @ScanRule(r'\s+')
  void _ws() {}
}
''',
          'la_regexp_scanner.dart': lookaheadScannerSource(
            'LaRegexpScanner',
            'la_regexp_scanner.g.dart',
            'ScannerMode.regexp',
          ),
          'la_code_scanner.dart': lookaheadScannerSource(
            'LaCodeScanner',
            'la_code_scanner.g.dart',
            'ScannerMode.code',
          ),
          'la_table_scanner.dart': lookaheadScannerSource(
            'LaTableScanner',
            'la_table_scanner.g.dart',
            'ScannerMode.table',
          ),
        },
        entryMainDart: r'''
import 'dart:convert';

import 'package:re2dart/re2dart.dart';
import 'package:re2dart_e2e_temp/captures_scanner.dart';
import 'package:re2dart_e2e_temp/fixed_span_scanner.dart';
import 'package:re2dart_e2e_temp/kw_conflict_scanner.dart';
import 'package:re2dart_e2e_temp/la_code_scanner.dart';
import 'package:re2dart_e2e_temp/la_regexp_scanner.dart';
import 'package:re2dart_e2e_temp/la_table_scanner.dart';
import 'package:re2dart_e2e_temp/op_ladder_scanner.dart';

List<String> _drain(Scanner<String> scanner) {
  final tokens = <String>[];
  String? token;
  while ((token = scanner.scan()) != null) {
    tokens.add(token!);
  }
  return tokens;
}

void main() {
  const laInput = 'a2y a1x foo123 bar';
  print(jsonEncode(<String, Object?>{
    'kwConflict': _drain(
      KwConflictScanner(
        'return returnValue if iffy else elsewhere for format',
      ),
    ),
    'opLadder': _drain(OpLadderScanner('=== == = ==== ==a =a')),
    'captures': _drain(
      RegexpCapturesScanner(
        '3.14 B123456789012345678901234567890 foo-7 bar-42 99 hello',
      ),
    ),
    'fixedSpan': _drain(FixedSpanScanner('abc 0xFF "hi there" z')),
    'laRegexp': _drain(LaRegexpScanner(laInput)),
    'laCode': _drain(LaCodeScanner(laInput)),
    'laTable': _drain(LaTableScanner(laInput)),
  }));
}
''',
      );
      runData = _decodeRunJson(bundle, 'F22 Tier 1 bundle');
    });

    test(
      'T1-F22-01: regexp mode resolves keyword vs identifier conflict cycle via longestMatch',
      () {
        expect(_asStringList(runData['kwConflict']), [
          'KW:return',
          'ID:returnValue',
          'KW:if',
          'ID:iffy',
          'KW:else',
          'ID:elsewhere',
          'KW:for',
          'ID:format',
        ]);
        final gDart = bundle.generatedFiles['lib/kw_conflict_scanner.g.dart']!;
        expect(gDart, contains('RegExp('));
        expect(gDart, isNot(contains('ScannerTable')));
      },
    );

    test(
      'T1-F22-02: regexp mode topologically orders operator ladder (= declared before == before ===)',
      () {
        expect(_asStringList(runData['opLadder']), [
          '===',
          '==',
          '=',
          '===',
          '=',
          '==',
          'a',
          '=',
          'a',
        ]);
        final opDart = bundle.generatedFiles['lib/op_ladder_scanner.g.dart']!;
        expect(opDart, contains('RegExp('));
        expect(opDart, isNot(contains('ScannerTable')));
      },
    );

    test(
      'T1-F22-03: regexp mode binds named captures (String, int, double, BigInt), duplicate cross-rule names & strips unbound groups',
      () {
        expect(_asStringList(runData['captures']), [
          'DBL:3.14',
          'BIG:123456789012345678901234567890',
          'TAG:7',
          'TAG:42',
          'INT:99',
          'STR:hello',
        ]);
        final gDart = bundle.generatedFiles['lib/captures_scanner.g.dart']!;
        expect(gDart, contains('RegExp('));
        expect(gDart, isNot(contains('ScannerTable')));
      },
    );

    test(
      'T1-F22-04: regexp mode reconstructs fixed-offset FileSpan and SourceSpan captures accurately',
      () {
        expect(_asStringList(runData['fixedSpan']), [
          'id=abc@0..3(0..3)',
          'hex=FF@6..8(4..8)',
          'bodySpan=hi there@10..18(9..19)',
          'id=z@20..21(20..21)',
        ]);
        final gDart = bundle.generatedFiles['lib/fixed_span_scanner.g.dart']!;
        expect(gDart, contains('RegExp('));
        expect(gDart, isNot(contains('ScannerTable')));
      },
    );

    test(
      'T1-F22-05: regexp mode trailing lookahead r1(?=r2) matches code and table modes 100% identically',
      () {
        const expected = <String>[
          'LA_A@0..1',
          'NUM:2@1..2',
          'WORD:y@2..3',
          'A1@4..6',
          'WORD:x@6..7',
          'PRE:foo@8..11',
          'NUM:123@11..14',
          'WORD:bar@15..18',
        ];
        final reTokens = _asStringList(runData['laRegexp']);
        final codeTokens = _asStringList(runData['laCode']);
        final tableTokens = _asStringList(runData['laTable']);

        expect(reTokens, expected);
        expect(codeTokens, expected);
        expect(tableTokens, expected);

        final reDart = bundle.generatedFiles['lib/la_regexp_scanner.g.dart']!;
        expect(reDart, contains('RegExp('));
        expect(reDart, isNot(contains('ScannerTable')));

        final tableDart = bundle.generatedFiles['lib/la_table_scanner.g.dart']!;
        expect(tableDart, contains('ScannerTable'));
        expectSurrogateSafe15BitDartTables(tableDart);
      },
    );

    test(
      'T1-F22-06: programmatic compileScanner().toDartRegExp() emits non-empty valid Dart containing RegExp(',
      () async {
        final compiled = compileScanner(const [
          RuleSpec('kw', RulePattern.string('return')),
          RuleSpec('meta', RulePattern.string(r'++[$]')),
          RuleSpec('num', RulePattern.regexp(r'(?<n>[0-9]+)')),
          RuleSpec('id', RulePattern.regexp(r'(?<id>[a-zA-Z_]\w*)')),
          RuleSpec('ws', RulePattern.regexp(r'\s+')),
        ]);
        final code = compiled.toDartRegExp();
        expect(code.trim(), isNotEmpty);
        expect(code, contains('RegExp('));
        expect(code, isNot(contains('ScannerTable')));
        await _expectDartSyntaxValid(code, stdinName: 'standalone_regexp.dart');
      },
    );
  });

  // =========================================================================
  // Feature #23 — Typed Capture Binding [7 Tier 1 tests]
  // =========================================================================
  group('Feature #23: typed capture binding', () {
    late E2eTempPackageResult bundle;
    late Map<String, Object?> runData;

    String typedLookaheadScanner(
      String className,
      String partFileName,
      String modeExpr,
    ) =>
        '''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

part '$partFileName';

@ScannerConfig(mode: $modeExpr)
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<val>[0-9]+)(?=px)')
  String _px(int val) => 'PX:\$val@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<unit>px)')
  String _unit(FileSpan unit) =>
      'UNIT:\${unit.text}@\${unit.start.offset}..\${unit.end.offset}';

  @ScanRule(r'(?<k>[a-z]+)=(?<v>[0-9]+\\.[0-9]+)')
  String _kv(String k, double v) => 'KV:\$k=\$v@\$matchStart..\$matchEnd';

  @ScanRule(r'\\s+')
  void _ws() {}
}
''';

    setUpAll(() async {
      bundle = await E2eWorkspacePaths.runTempBuildAndExecute(
        libFiles: {
          'all_six_types_scanner.dart': r'''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

part 'all_six_types_scanner.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class AllSixTypesScanner extends Scanner<String> {
  factory AllSixTypesScanner(String source, {Uri? sourceUrl}) =
      _$AllSixTypesScanner;
  AllSixTypesScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'fs:(?<s1>[a-z]+)')
  String _fs(FileSpan s1) =>
      'fs:${s1.text}@${s1.start.offset}..${s1.end.offset}'
      '($matchStart..$matchEnd):url=${s1.file.url}'
      ':isFileSpan=${(s1 as Object) is FileSpan}';

  @ScanRule(r'ss:(?<s2>[a-z]+)')
  String _ss(SourceSpan s2) =>
      'ss:${s2.text}@${s2.start.offset}..${s2.end.offset}'
      '($matchStart..$matchEnd):url=${s2.sourceUrl}'
      ':isSourceSpan=${(s2 as Object) is SourceSpan}';

  @ScanRule(r'str:(?<s3>[a-z]+)')
  String _str(String s3) => 'str:$s3($matchStart..$matchEnd)';

  @ScanRule(r'int:(?<n>[+-]?[0-9]+)')
  String _int(int n) => 'int:$n($matchStart..$matchEnd)';

  @ScanRule(r'dbl:(?<d>[+-]?[0-9]+\.[0-9]+)')
  String _dbl(double d) => 'dbl:$d($matchStart..$matchEnd)';

  @ScanRule(r'big:(?<b>[0-9]+)')
  String _big(BigInt b) => 'big:$b($matchStart..$matchEnd)';

  @ScanRule(r'\s+')
  void _ws() {}
}
''',
          'nullable_six_types_scanner.dart': r'''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

part 'nullable_six_types_scanner.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class NullableSixTypesScanner extends Scanner<String> {
  factory NullableSixTypesScanner(String source, {Uri? sourceUrl}) =
      _$NullableSixTypesScanner;
  NullableSixTypesScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'ofs(?::(?<fs>[a-z]+))?;')
  String _ofs(FileSpan? fs) =>
      fs == null ? 'ofs:null' : 'ofs:${fs.text}@${fs.start.offset}..${fs.end.offset}';

  @ScanRule(r'oss(?::(?<ss>[a-z]+))?;')
  String _oss(SourceSpan? ss) =>
      ss == null ? 'oss:null' : 'oss:${ss.text}@${ss.start.offset}..${ss.end.offset}';

  @ScanRule(r'ostr(?::(?<s3>[a-z]+))?;')
  String _ostr(String? s3) => 'ostr:$s3';

  @ScanRule(r'oint(?::(?<n>[+-]?[0-9]+))?;')
  String _oint(int? n) => 'oint:$n';

  @ScanRule(r'odbl(?::(?<d>[0-9]+\.[0-9]+))?;')
  String _odbl(double? d) => 'odbl:$d';

  @ScanRule(r'obig(?::(?<b>[0-9]+))?;')
  String _obig(BigInt? b) => 'obig:$b';

  @ScanRule(r'alt:(?:(?<v>[0-9]+)|none);')
  String _alt(int? v) => 'alt:$v';

  @ScanRule(r'\s+')
  void _ws() {}
}
''',
          'multi_order_scanner.dart': r'''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

part 'multi_order_scanner.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class MultiOrderScanner extends Scanner<String> {
  factory MultiOrderScanner(String source, {Uri? sourceUrl}) =
      _$MultiOrderScanner;
  MultiOrderScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<host>[a-z]+):(?<port>[0-9]+)/(?<ratio>[0-9]+\.[0-9]+)(?:#(?<tag>[a-z0-9]+))?')
  String _endpoint(String? tag, double ratio, int port, FileSpan host) =>
      'ep:${host.text}@${host.start.offset}..${host.end.offset}|port=$port|ratio=$ratio|tag=$tag';

  @ScanRule(r'(?<ignored>[a-z]+)=(?<val>[0-9]+)')
  String _partial(int val) => 'partial:$val';

  @ScanRule(r'\s+')
  void _ws() {}
}
''',
          'int_variants_scanner.dart': r'''
import 'package:re2dart/re2dart.dart';

part 'int_variants_scanner.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class IntVariantsScanner extends Scanner<String> {
  factory IntVariantsScanner(String source, {Uri? sourceUrl}) =
      _$IntVariantsScanner;
  IntVariantsScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'b:(?<n>[0-9]{1,9})')
  String _bounded(int n) => 'b:$n';

  @ScanRule(r'u:(?<n>[+-]?[0-9]+)')
  String _unbounded(int n) => 'u:$n';

  @ScanRule(r'h:(?<hx>[+-]?0[xX][0-9a-fA-F]+)')
  String _hex(int hx) => 'h:$hx';

  @ScanRule(r'ci:(?<hx>0x[0-9a-f]+)', caseSensitive: false)
  String _ciHex(int hx) => 'ci:$hx';

  @ScanRule(r'\s+')
  void _ws() {}
}
''',
          'double_variants_scanner.dart': r'''
import 'package:re2dart/re2dart.dart';

part 'double_variants_scanner.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class DoubleVariantsScanner extends Scanner<String> {
  factory DoubleVariantsScanner(String source, {Uri? sourceUrl}) =
      _$DoubleVariantsScanner;
  DoubleVariantsScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'f:(?<d>[+-]?(?:(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?|Infinity|NaN))')
  String _dbl(double d) {
    if (d.isNaN) return 'NaN';
    if (d == double.infinity) return 'Infinity';
    if (d == double.negativeInfinity) return '-Infinity';
    return '$d';
  }

  @ScanRule(r'\s+')
  void _ws() {}
}
''',
          'bigint_variants_scanner.dart': r'''
import 'package:re2dart/re2dart.dart';

part 'bigint_variants_scanner.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class BigIntVariantsScanner extends Scanner<BigInt> {
  factory BigIntVariantsScanner(String source, {Uri? sourceUrl}) =
      _$BigIntVariantsScanner;
  BigIntVariantsScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<b>[+-]?(?:[0-9]+|0[xX][0-9a-fA-F]+))')
  BigInt _big(BigInt b) => b;

  @ScanRule(r'\s+')
  void _ws() {}
}
''',
          'la_typed_code_scanner.dart': typedLookaheadScanner(
            'LaTypedCodeScanner',
            'la_typed_code_scanner.g.dart',
            'ScannerMode.code',
          ),
          'la_typed_table_scanner.dart': typedLookaheadScanner(
            'LaTypedTableScanner',
            'la_typed_table_scanner.g.dart',
            'ScannerMode.table',
          ),
          'la_typed_regexp_scanner.dart': typedLookaheadScanner(
            'LaTypedRegexpScanner',
            'la_typed_regexp_scanner.g.dart',
            'ScannerMode.regexp',
          ),
        },
        entryMainDart: r'''
import 'dart:convert';

import 'package:re2dart/re2dart.dart';
import 'package:re2dart_e2e_temp/all_six_types_scanner.dart';
import 'package:re2dart_e2e_temp/bigint_variants_scanner.dart';
import 'package:re2dart_e2e_temp/double_variants_scanner.dart';
import 'package:re2dart_e2e_temp/int_variants_scanner.dart';
import 'package:re2dart_e2e_temp/la_typed_code_scanner.dart';
import 'package:re2dart_e2e_temp/la_typed_regexp_scanner.dart';
import 'package:re2dart_e2e_temp/la_typed_table_scanner.dart';
import 'package:re2dart_e2e_temp/multi_order_scanner.dart';
import 'package:re2dart_e2e_temp/nullable_six_types_scanner.dart';

List<String> _drainStrings(Scanner<String> scanner) {
  final tokens = <String>[];
  String? token;
  while ((token = scanner.scan()) != null) {
    tokens.add(token!);
  }
  return tokens;
}

List<String> _drainBigInts(Scanner<BigInt> scanner) {
  final tokens = <String>[];
  BigInt? token;
  while ((token = scanner.scan()) != null) {
    tokens.add(token!.toString());
  }
  return tokens;
}

void main() {
  final pos120 = '9' * 120;
  final hex64 = 'deadbeef' * 8;
  final bigInput = '$pos120 -$pos120 0x$hex64 -0X$hex64 +0x10000000000000000';
  const laInput = '16px ratio=12.5 0px';

  print(jsonEncode(<String, Object?>{
    'allSix': _drainStrings(
      AllSixTypesScanner(
        'fs:abc ss:xyz str:hi int:-42 int:+7 dbl:3.14 big:1234567890123456789012345',
        sourceUrl: Uri.parse('memory:six.src'),
      ),
    ),
    'nullableMatched': _drainStrings(
      NullableSixTypesScanner(
        'ofs:ab; oss:cd; ostr:ef; oint:42; odbl:1.5; obig:99999999999999999999; alt:7;',
      ),
    ),
    'nullableUnmatched': _drainStrings(
      NullableSixTypesScanner(
        'ofs; oss; ostr; oint; odbl; obig; alt:none;',
      ),
    ),
    'multiOrder': _drainStrings(
      MultiOrderScanner('api:8080/0.75#v2 db:5432/1.5 foo=99'),
    ),
    'intVariants': _drainStrings(
      IntVariantsScanner(
        'b:123456789 u:0 u:+42 u:-9223372036854775808 u:9223372036854775807 '
        'h:0x0 h:0x1a h:0XFF h:+0x10 h:-0x10 ci:0XAbCd',
      ),
    ),
    'doubleVariants': _drainStrings(
      DoubleVariantsScanner(
        'f:0 f:-42 f:.5 f:5. f:3.14e-2 f:1e99999 f:-1e99999 f:1e-99999 '
        'f:Infinity f:+Infinity f:-Infinity f:NaN f:-NaN',
      ),
    ),
    'bigIntVariants': _drainBigInts(BigIntVariantsScanner(bigInput)),
    'laCode': _drainStrings(LaTypedCodeScanner(laInput)),
    'laTable': _drainStrings(LaTypedTableScanner(laInput)),
    'laRegexp': _drainStrings(LaTypedRegexpScanner(laInput)),
  }));
}
''',
      );
      runData = _decodeRunJson(bundle, 'F23 Tier 1 bundle');
    });

    test(
      'T1-23.1: binds all 6 non-nullable capture types (FileSpan, SourceSpan, String, int, double, BigInt) excluding prefixes',
      () {
        expect(_asStringList(runData['allSix']), [
          'fs:abc@3..6(0..6):url=memory:six.src:isFileSpan=true',
          'ss:xyz@10..13(7..13):url=memory:six.src:isSourceSpan=true',
          'str:hi(14..20)',
          'int:-42(21..28)',
          'int:7(29..35)',
          'dbl:3.14(36..44)',
          'big:1234567890123456789012345(45..74)',
        ]);
      },
    );

    test(
      'T1-23.2: binds all 6 nullable capture types (?) and alternation optionality in matched & null states',
      () {
        expect(_asStringList(runData['nullableMatched']), [
          'ofs:ab@4..6',
          'oss:cd@12..14',
          'ostr:ef',
          'oint:42',
          'odbl:1.5',
          'obig:99999999999999999999',
          'alt:7',
        ]);
        expect(_asStringList(runData['nullableUnmatched']), [
          'ofs:null',
          'oss:null',
          'ostr:null',
          'oint:null',
          'odbl:null',
          'obig:null',
          'alt:null',
        ]);
      },
    );

    test(
      'T1-23.3: binds multiple typed captures strictly by parameter name in reverse order & strips unused captures',
      () {
        expect(_asStringList(runData['multiOrder']), [
          'ep:api@0..3|port=8080|ratio=0.75|tag=v2',
          'ep:db@17..19|port=5432|ratio=1.5|tag=null',
          'partial:99',
        ]);
      },
    );

    test(
      'T1-23.4: parses int captures across bounded decimal, unbounded signed decimal (max64/min64), hex & case-insensitive hex',
      () {
        expect(_asStringList(runData['intVariants']), [
          'b:123456789',
          'u:0',
          'u:42',
          'u:-9223372036854775808',
          'u:9223372036854775807',
          'h:0',
          'h:26',
          'h:255',
          'h:16',
          'h:-16',
          'ci:43981',
        ]);
      },
    );

    test(
      'T1-23.5: parses double captures including .5, 5., scientific overflow to ±Infinity, underflow to 0.0, Infinity & NaN',
      () {
        expect(_asStringList(runData['doubleVariants']), [
          '0.0',
          '-42.0',
          '0.5',
          '5.0',
          '0.0314',
          'Infinity',
          '-Infinity',
          '0.0',
          'Infinity',
          'Infinity',
          '-Infinity',
          'NaN',
          'NaN',
        ]);
      },
    );

    test(
      'T1-23.6: parses BigInt captures with 120-digit decimals, 64-hex-digit values & >64-bit hex without overflow',
      () {
        final pos120 = '9' * 120;
        final hex64 = 'deadbeef' * 8;
        expect(_asStringList(runData['bigIntVariants']), [
          BigInt.parse(pos120).toString(),
          BigInt.parse('-$pos120').toString(),
          BigInt.parse('0x$hex64').toString(),
          BigInt.parse('-0x$hex64').toString(),
          BigInt.parse('+0x10000000000000000').toString(),
        ]);
      },
    );

    test(
      'T1-23.7: typed captures combined with trailing lookahead r1(?=r2) produce identical results across code, table & regexp',
      () {
        const expected = <String>[
          'PX:16@0..2',
          'UNIT:px@2..4',
          'KV:ratio=12.5@5..15',
          'PX:0@16..17',
          'UNIT:px@17..19',
        ];
        expect(_asStringList(runData['laCode']), expected);
        expect(_asStringList(runData['laTable']), expected);
        expect(_asStringList(runData['laRegexp']), expected);

        final tableDart =
            bundle.generatedFiles['lib/la_typed_table_scanner.g.dart']!;
        expect(tableDart, contains('ScannerTable'));
        expectSurrogateSafe15BitDartTables(tableDart);

        final reDart =
            bundle.generatedFiles['lib/la_typed_regexp_scanner.g.dart']!;
        expect(reDart, contains('RegExp('));
        expect(reDart, isNot(contains('ScannerTable')));
      },
    );
  });

  // =========================================================================
  // Feature #24 — `build_runner` Builder, CLI & Runnable Examples [7 Tier 1]
  // =========================================================================
  group('Feature #24: build_runner builder, CLI & runnable examples', () {
    test(
      'T1-24.1: build_runner generates formatted *.g.dart (LF-only, sdk ^3.11.0) for explicit & default @ScannerConfig',
      () async {
        final result = await E2eWorkspacePaths.runTempBuildAndExecute(
          libFiles: {
            'explicit_code_scanner.dart': _multiRuleScannerSource(
              className: 'ExplicitCodeScanner',
              partFileName: 'explicit_code_scanner.g.dart',
              configAnnotation: '@ScannerConfig(mode: ScannerMode.code)',
            ),
            'default_config_scanner.dart': _multiRuleScannerSource(
              className: 'DefaultConfigScanner',
              partFileName: 'default_config_scanner.g.dart',
              configAnnotation: '',
            ),
          },
          entryMainDart: r'''
import 'dart:convert';

import 'package:re2dart/re2dart.dart';
import 'package:re2dart_e2e_temp/default_config_scanner.dart';
import 'package:re2dart_e2e_temp/explicit_code_scanner.dart';

List<String> _drain(Scanner<String> scanner) {
  final tokens = <String>[];
  String? token;
  while ((token = scanner.scan()) != null) {
    tokens.add(token!);
  }
  return tokens;
}

void main() {
  const input = 'return returnValue ++ + 42 foo_1';
  print(jsonEncode(<String, Object?>{
    'explicit': _drain(ExplicitCodeScanner(input)),
    'defaultConfig': _drain(DefaultConfigScanner(input)),
  }));
}
''',
        );
        final data = _decodeRunJson(result, 'T1-24.1');
        expect(_asStringList(data['explicit']), _expectedMultiRuleTokens);
        expect(_asStringList(data['defaultConfig']), _expectedMultiRuleTokens);

        final explicitDart =
            result.generatedFiles['lib/explicit_code_scanner.g.dart']!;
        final defaultDart =
            result.generatedFiles['lib/default_config_scanner.g.dart']!;
        expect(explicitDart, contains('part of'));
        expect(explicitDart, contains(r'_$ExplicitCodeScanner'));
        expect(explicitDart, isNot(contains('ScannerTable')));
        expect(explicitDart, isNot(contains('RegExp(')));
        expect(defaultDart, contains('part of'));
        expect(defaultDart, contains(r'_$DefaultConfigScanner'));
        expect(defaultDart, isNot(contains('ScannerTable')));
        expect(defaultDart, isNot(contains('RegExp(')));

        await _expectDartFormatted(
          explicitDart,
          fileName: 'explicit_code_scanner.g.dart',
        );
        await _expectDartFormatted(
          defaultDart,
          fileName: 'default_config_scanner.g.dart',
        );
      },
    );

    test(
      'T1-24.2: build.yaml global mode: table overrides @ScannerConfig(mode: ScannerMode.code)',
      () async {
        final result = await E2eWorkspacePaths.runTempBuildAndExecute(
          libFiles: {
            'override_target_scanner.dart': _buildOverrideScannerSource(),
          },
          buildYamlContent: '''
targets:
  \$default:
    builders:
      re2dart:
        options:
          mode: table
''',
          entryMainDart: _buildOverrideEntryMain,
        );
        final data = _decodeRunJson(result, 'T1-24.2');
        expect(_asStringList(data['tokens']), _expectedBuildOverrideTokens);
        expect(data['eofNull'], isTrue);
        expect(data['position'], 26);

        final gDart =
            result.generatedFiles['lib/override_target_scanner.g.dart']!;
        expect(gDart, contains('ScannerTable'));
        expectSurrogateSafe15BitDartTables(gDart);
        await _expectDartFormatted(
          gDart,
          fileName: 'override_target_scanner.g.dart',
        );
      },
    );

    test(
      'T1-24.3: build.yaml global mode: regexp overrides @ScannerConfig(mode: ScannerMode.code)',
      () async {
        final result = await E2eWorkspacePaths.runTempBuildAndExecute(
          libFiles: {
            'override_target_scanner.dart': _buildOverrideScannerSource(),
          },
          buildYamlContent: '''
targets:
  \$default:
    builders:
      re2dart:
        options:
          mode: regexp
''',
          entryMainDart: _buildOverrideEntryMain,
        );
        final data = _decodeRunJson(result, 'T1-24.3');
        expect(_asStringList(data['tokens']), _expectedBuildOverrideTokens);
        expect(data['eofNull'], isTrue);
        expect(data['position'], 26);

        final gDart =
            result.generatedFiles['lib/override_target_scanner.g.dart']!;
        expect(gDart, contains('RegExp('));
        expect(gDart, isNot(contains('ScannerTable')));
        await _expectDartFormatted(
          gDart,
          fileName: 'override_target_scanner.g.dart',
        );
      },
    );

    test(
      'T1-24.4: dart run re2dart compile <scanner.dart> succeeds for all 6 modes (code, table, regexp, json, dot, mermaid)',
      () async {
        await _withTempRe2dartPackage(
          files: {
            'lib/cli_scanner.dart': r'''
import 'package:re2dart/re2dart.dart';

part 'cli_scanner.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class CliScanner extends Scanner<String> {
  factory CliScanner(String source, {Uri? sourceUrl}) = _$CliScanner;
  CliScanner._(super.source, {super.sourceUrl});

  @ScanRule.string('if')
  String _kwIf() => 'IF';

  @ScanRule(r'[a-z]+')
  String _ident() => 'ID:${match.text}';

  @ScanRule(r'(?<n>[0-9]+)')
  String _num(int n) => 'NUM:$n';

  @ScanRule(r'\s+')
  void _ws() {}
}
''',
          },
          body: (packageDir) async {
            const scannerRelPath = 'lib/cli_scanner.dart';
            for (final mode in const [
              'code',
              'table',
              'regexp',
              'json',
              'dot',
              'mermaid',
            ]) {
              final res = await E2eWorkspacePaths.runRe2dartCli(
                ['compile', scannerRelPath, '--mode=$mode'],
                workingDirectory: packageDir.path,
              );
              expect(
                res.succeeded,
                isTrue,
                reason:
                    'CLI compile --mode=$mode failed:\n'
                    'stdout:\n${res.stdout}\nstderr:\n${res.stderr}',
              );
              expect(
                res.stdout.trim(),
                isNotEmpty,
                reason: 'CLI compile --mode=$mode emitted empty stdout',
              );

              switch (mode) {
                case 'code':
                  expect(res.stdout, contains(r'_$CliScanner'));
                  expect(res.stdout, isNot(contains('ScannerTable')));
                  expect(res.stdout, isNot(contains('RegExp(')));
                  await _expectDartFormatted(
                    res.stdout,
                    fileName: 'cli_code.g.dart',
                  );
                case 'table':
                  expect(res.stdout, contains('ScannerTable'));
                  expectSurrogateSafe15BitDartTables(res.stdout);
                  await _expectDartFormatted(
                    res.stdout,
                    fileName: 'cli_table.g.dart',
                  );
                case 'regexp':
                  expect(res.stdout, contains('RegExp('));
                  expect(res.stdout, isNot(contains('ScannerTable')));
                  await _expectDartFormatted(
                    res.stdout,
                    fileName: 'cli_regexp.g.dart',
                  );
                case 'json':
                  expectValidScannerIrJson(
                    res.stdout,
                    expectedRuleCount: 4,
                    expectedUnicode: true,
                    expectedMatchPolicy: 'longestMatch',
                  );
                  final mIdent = interpretJsonIrString(
                    res.stdout,
                    'iffy 42',
                    0,
                  );
                  expect(mIdent, isNotNull);
                  expect(mIdent!.ruleId, 1);
                  expect(mIdent.start, 0);
                  expect(mIdent.end, 4);

                  final mKw = interpretJsonIrString(res.stdout, 'if 42', 0);
                  expect(mKw, isNotNull);
                  expect(mKw!.ruleId, 0);
                  expect(mKw.start, 0);
                  expect(mKw.end, 2);

                  final mNum = interpretJsonIrString(res.stdout, '42', 0);
                  expect(mNum, isNotNull);
                  expect(mNum!.ruleId, 2);
                  expect(mNum.namedCaptures['n'], (0, 2));
                case 'dot':
                  expectValidDotGraph(res.stdout);
                case 'mermaid':
                  expectValidMermaidDiagram(res.stdout);
              }
            }
          },
        );
      },
    );

    test(
      'T1-24.5: dart run re2dart --check example exits 0',
      () async {
        final exampleDir = Directory(
          p.join(E2eWorkspacePaths.re2dartPackageDir, 'example'),
        );
        expect(
          exampleDir.existsSync(),
          isTrue,
          reason: 'Expected re2dart/example/ directory to exist before --check',
        );
        final generatedExampleParts = exampleDir
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.g.dart'))
            .toList();
        expect(
          generatedExampleParts,
          isNotEmpty,
          reason:
              'Expected at least one generated *.g.dart file under '
              're2dart/example/ so --check example cannot pass vacuously',
        );

        final res = await E2eWorkspacePaths.runRe2dartCli(
          ['--check', 'example'],
          workingDirectory: E2eWorkspacePaths.re2dartPackageDir,
        );
        expect(
          res.exitCode,
          0,
          reason:
              'dart run re2dart --check example failed:\n'
              'stdout:\n${res.stdout}\nstderr:\n${res.stderr}',
        );
      },
    );

    test(
      'T1-24.6: discovers and executes all runnable re2dart/example/*.dart entrypoints with exit code 0',
      () async {
        final exampleDir = Directory(
          p.join(E2eWorkspacePaths.re2dartPackageDir, 'example'),
        );
        expect(
          exampleDir.existsSync(),
          isTrue,
          reason: 'Expected re2dart/example/ directory to exist',
        );

        final partOfPattern = RegExp(r'^\s*part\s+of\b', multiLine: true);
        final mainPattern = RegExp(
          r'(?:^|\n)\s*(?:Future\s*<\s*void\s*>|void)?\s*main\s*\(',
        );
        final partDeclPattern = RegExp(
          r'''^\s*part\s+['"]([^'"]+\.g\.dart)['"]\s*;''',
          multiLine: true,
        );

        final dartFiles =
            exampleDir
                .listSync(recursive: true)
                .whereType<File>()
                .where((f) => f.path.endsWith('.dart'))
                .toList()
              ..sort((a, b) => a.path.compareTo(b.path));

        final generatedExampleParts = dartFiles
            .where((f) => f.path.endsWith('.g.dart'))
            .toList();
        expect(
          generatedExampleParts,
          isNotEmpty,
          reason:
              'Expected at least one generated *.g.dart file under '
              're2dart/example/ so runnable examples exercise generated scanners',
        );

        final runnableExamples = <File>[];
        for (final file in dartFiles) {
          if (file.path.endsWith('.g.dart')) continue;
          final content = await file.readAsString();
          if (partOfPattern.hasMatch(content)) continue;

          for (final match in partDeclPattern.allMatches(content)) {
            final partRel = match.group(1)!;
            final partFile = File(p.join(file.parent.path, partRel));
            expect(
              partFile.existsSync(),
              isTrue,
              reason:
                  'Example ${file.path} declares part "$partRel", which is missing on disk',
            );
          }

          if (!mainPattern.hasMatch(content)) continue;
          runnableExamples.add(file);
        }

        expect(
          runnableExamples,
          isNotEmpty,
          reason: 'Expected at least one runnable Dart entrypoint in example/',
        );

        for (final exampleFile in runnableExamples) {
          final run = await Process.run(
            Platform.resolvedExecutable,
            ['run', exampleFile.path],
            workingDirectory: E2eWorkspacePaths.re2dartPackageDir,
          );
          expect(
            run.exitCode,
            0,
            reason:
                'Example ${exampleFile.path} exited with ${run.exitCode}:\n'
                'stdout:\n${run.stdout}\nstderr:\n${run.stderr}',
          );
        }
      },
    );

    test(
      'T1-24.7: package:re2dart/builder.dart public entrypoint constructs valid Builder for default & overridden modes',
      () async {
        // Static public-API export check without importing transitive `package:build`.
        expect(re2dartBuilder, isA<Function>());

        final scriptRes = await E2eWorkspacePaths.runDartScript(r'''
import 'dart:convert';

import 'package:build/build.dart';
import 'package:re2dart/builder.dart';

void main() {
  final results = <String, List<String>>{};

  final defaultBuilder = re2dartBuilder(BuilderOptions.empty);
  results['default'] = defaultBuilder.buildExtensions['.dart'] ?? const [];

  for (final mode in const ['code', 'table', 'regexp']) {
    final builder = re2dartBuilder(BuilderOptions(<String, Object?>{'mode': mode}));
    results[mode] = builder.buildExtensions['.dart'] ?? const [];
  }

  print(jsonEncode(results));
}
''');
        expect(
          scriptRes.succeeded,
          isTrue,
          reason:
              're2dartBuilder smoke script failed:\n'
              'stdout:\n${scriptRes.stdout}\nstderr:\n${scriptRes.stderr}',
        );

        final parsed =
            jsonDecode(scriptRes.stdout.trim()) as Map<String, Object?>;
        for (final key in const ['default', 'code', 'table', 'regexp']) {
          final exts = _asStringList(parsed[key]);
          expect(
            exts,
            isNotEmpty,
            reason: 're2dartBuilder($key) must declare .dart buildExtensions',
          );
          expect(
            exts.every(
              (ext) => ext.endsWith('.part') || ext.endsWith('.g.dart'),
            ),
            isTrue,
            reason: 'Unexpected buildExtensions for $key: $exts',
          );
        }
      },
    );
  });
}
