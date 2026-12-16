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
import 'dart:math' as math;

import 'package:path/path.dart' as p;
import 'package:re2dart/compiler.dart';
import 'package:test/test.dart';

import 'e2e_helpers.dart';

// ---------------------------------------------------------------------------
// Shared opaque-box helpers & reusable Dart ^3.11.0 fixture builders
// ---------------------------------------------------------------------------

const _uniqueAlphabet66 =
    '0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ!@#%';

List<String> _rotated66Rules(int count) => <String>[
  for (var i = 0; i < count; i++)
    _uniqueAlphabet66.substring(i) + _uniqueAlphabet66.substring(0, i),
];

const _codeStrategies = <(String, String, String)>[
  ('loopSwitch', 'loop_switch', 'CodeStrategy.loopSwitch'),
  ('nestedIfs', 'nested_ifs', 'CodeStrategy.nestedIfs'),
  ('classSwitch', 'class_switch', 'CodeStrategy.classSwitch'),
  ('stateFunctions', 'state_functions', 'CodeStrategy.stateFunctions'),
];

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

/// Matches Dart VM, pub, or `build_runner` infrastructure/missing-artifact
/// failures that MUST NEVER satisfy a negative CLI or builder diagnostic test.
final RegExp _dartInfraErrorPattern = RegExp(
  r'''Could not find [`'"]?bin[/\\]re2dart\.dart|'''
  r'''(?:^|\n)(?:(?!Could not find )[^\n])*'''
  r'''Could not find [^\n]* in package [`'"]?re2dart\b|'''
  r'(?:^|\n)(?:(?!Error when reading )[^\n])*'
  r'Error when reading [^\n]*bin[/\\]re2dart\.dart|'
  r'Unable to spawn isolate|'
  r'Failed to (?:build|precompile) build script|'
  r'Could not find builder\b(?!\s+(?:options?|modes?|configs?|configurations?|settings?)\b)|'
  r'Unknown builder\b(?!\s+(?:options?|modes?|configs?|configurations?|settings?)\b)|'
  r'Invalid builder key\b|'
  r'Null check operator used on a null value|'
  r"type '[^']+' is not a subtype of type|"
  r'Unsupported operation:|'
  r'Bad state:',
  caseSensitive: false,
);

/// Case-sensitive match for uncaught Dart runtime crash classes that indicate
/// a compiler/builder/CLI bug rather than a deliberate compile-time diagnostic.
final RegExp _dartCrashClassPattern = RegExp(
  r'\b(?:UnimplementedError|NoSuchMethodError|RangeError|TypeError|'
  r'LateInitializationError|StackOverflowError|AssertionError|'
  r'ConcurrentModificationError|OutOfMemoryError|'
  r'IntegerDivisionByZeroException)\b|'
  r'Stack Overflow|'
  r'Out of Memory|'
  r'Concurrent modification during iteration|'
  r'\bFailed assertion:|'
  r'\bAssertion failed(?::|[ \t]*(?:$|\r|\n))',
);

/// Asserts that [combinedOutput] from a negative CLI or `build_runner` test
/// is NOT a missing-binary, missing-builder, isolate-compile, or runtime-crash
/// failure.
void _expectNoDartVmOrCrashFailure(String combinedOutput, String label) {
  expect(
    combinedOutput,
    isNot(matches(_dartInfraErrorPattern)),
    reason:
        '$label: failed due to Dart VM / missing-artifact / builder-config '
        'infrastructure error rather than the target diagnostic:\n'
        '$combinedOutput',
  );
  expect(
    combinedOutput,
    isNot(matches(_dartCrashClassPattern)),
    reason:
        '$label: failed due to an uncaught Dart runtime crash rather than a '
        'deliberate diagnostic:\n$combinedOutput',
  );
}

/// Anti-bypass preflight for negative CLI tests (`T2-24.5`, `T2-24.6`):
/// 1. Proves `re2dart/bin/re2dart.dart` exists on disk.
/// 2. Runs a minimal positive control (`compile --pattern=[a-z]+ --mode=json`),
///    asserting exit code 0 AND valid canonical `ScannerIr` JSON output.
Future<void> _expectCliOperationalPreflight({
  String? workingDirectory,
}) async {
  final cliFile = File(
    p.join(E2eWorkspacePaths.re2dartPackageDir, 'bin', 're2dart.dart'),
  );
  expect(
    cliFile.existsSync(),
    isTrue,
    reason:
        'CLI preflight failed: expected ${cliFile.path} to exist before '
        'running negative CLI tests (prevents missing-binary vacuous pass)',
  );

  final preflight = await E2eWorkspacePaths.runRe2dartCli(
    const ['compile', '--pattern=[a-z]+', '--mode=json'],
    workingDirectory: workingDirectory,
  );
  expect(
    preflight.succeeded,
    isTrue,
    reason:
        'CLI preflight failed: positive control '
        '`re2dart compile --pattern=[a-z]+ --mode=json` must succeed before '
        'negative CLI assertions (exit=${preflight.exitCode}):\n'
        'stdout:\n${preflight.stdout}\nstderr:\n${preflight.stderr}',
  );
  expectValidScannerIrJson(preflight.stdout, expectedRuleCount: 1);
}

/// Asserts that a negative CLI invocation exited non-zero with non-empty,
/// non-crash diagnostic output, and returns combined `stdout + stderr`.
String _expectCliFailed(E2eProcessResult res, String label) {
  expect(
    res.succeeded,
    isFalse,
    reason:
        '$label: expected non-zero CLI exit code, got 0\n'
        'stdout:\n${res.stdout}\nstderr:\n${res.stderr}',
  );
  final combined = '${res.stdout}\n${res.stderr}';
  expect(
    combined.trim(),
    isNotEmpty,
    reason: '$label: expected non-empty diagnostic output from CLI',
  );
  _expectNoDartVmOrCrashFailure(combined, label);
  return combined;
}

/// Asserts that `re2dart/build.yaml` and `re2dart/lib/builder.dart` exist,
/// `dart pub get` succeeded, `build_runner` rejected the invalid scanner at
/// compile time without crashing, and returns combined `stdout + stderr`.
String _expectTempBuildFailed(E2eTempPackageResult result, String label) {
  expect(
    File(
      p.join(E2eWorkspacePaths.re2dartPackageDir, 'build.yaml'),
    ).existsSync(),
    isTrue,
    reason:
        '$label: re2dart/build.yaml must exist before asserting negative '
        'build_runner diagnostics',
  );
  expect(
    File(
      p.join(E2eWorkspacePaths.re2dartPackageDir, 'lib', 'builder.dart'),
    ).existsSync(),
    isTrue,
    reason:
        '$label: re2dart/lib/builder.dart must exist before asserting negative '
        'build_runner diagnostics',
  );
  expect(
    result.pubGetResult.succeeded,
    isTrue,
    reason:
        '$label: dart pub get failed (must not cause false positive):\n'
        'stdout:\n${result.pubGetResult.stdout}\n'
        'stderr:\n${result.pubGetResult.stderr}',
  );
  expect(
    result.buildResult.succeeded,
    isFalse,
    reason:
        '$label: expected build_runner to fail at compile time, but it '
        'succeeded!\nstdout:\n${result.buildResult.stdout}\n'
        'stderr:\n${result.buildResult.stderr}',
  );
  expect(
    result.runResult,
    isNull,
    reason: '$label: entryMainDart must not run when build_runner fails',
  );
  final combined = '${result.buildResult.stdout}\n${result.buildResult.stderr}';
  expect(
    combined.trim(),
    isNotEmpty,
    reason: '$label: expected non-empty diagnostic output from build_runner',
  );
  _expectNoDartVmOrCrashFailure(combined, label);
  return combined;
}

/// Returns a case-insensitive matcher requiring counterexample [witnessRe] to
/// appear in a counterexample/parse-failure diagnostic context on the same line,
/// preventing generic quoted-token or URI parse errors from passing vacuously.
RegExp _counterexamplePattern(String witnessRe) {
  const kwSingle =
      r'\b(?:counterexample|example|witness|subset|'
      r'fail(?:s|ed)?\s+(?:subset\s+)?validation|'
      r'(?=empty)(?<!non[- ])empty|invalid\s+(?:string|literal)|'
      r'non[- ]?(?:int(?:eger)?|double|BigInt|numeric))\b';
  const kw1 =
      r'\b(?:capture|int|double|BigInt|shortest|failing|bad|unparseable|'
      r'rejected)\b';
  const kw2 = r'\b(?:string|value|input)\b';
  const kwParse1 = r'\b(?:capture|group|int|double|BigInt)\b';
  const kwParse2 =
      r'\b(?:parse|allows|'
      r'(?=allow)(?<=\b(?:can|may|might|could|will|would)\s)allow|'
      r'(?=match)(?<!\bcannot\s)(?<!\bcan\s+not\s)(?<!\bmust\s+not\s)'
      r'match(?:es|ing|ed)?|accept(?:s|ed|ing)?|produc(?:e|es|ing))\b';
  final guardedWitness =
      '(?=(?:$witnessRe))'
      r'(?<!\b(?:unexpected\s+(?:token|character|char|symbol)|'
      r'part\s+file|key|option\s+value|property|field)\s+)'
      '(?:$witnessRe)';
  return RegExp(
    '(?:^|\\n)(?=[^\\n]*(?:$witnessRe))(?:'
    '(?:(?!$kwSingle)[^\\n])*$kwSingle[^\\n]*'
    '(?:$witnessRe)(?!\\s+(?:is\\s+(?:not\\s+valid|invalid)\\s+)?in\\s+json\\b)|'
    '(?:(?!$kw1)[^\\n])*$kw1(?:(?!$kw2)[^\\n])*$kw2[^\\n]*'
    '(?:$witnessRe)|'
    '(?:(?!$kwParse1)[^\\n])*$kwParse1'
    '(?:(?!$kwParse2)[^\\n])*$kwParse2[^\\n]*(?:$witnessRe)|'
    '(?:(?!$guardedWitness)[^\\n])*$guardedWitness'
    r'[^\n]*(?:'
    r'\bis\s+not\s+(?:an?\s+)?(?:valid\s+)?'
    r'(?:int|double|BigInt|integer|number|numeric|parseable)\b|'
    r'\bnot\s+an?\s+(?:valid\s+)?'
    r'(?:int|double|BigInt|integer|number|numeric)\b|'
    r'\binvalid\b(?!\s+in\s+json\b)|'
    r'\bcannot\s+be\s+parsed\b|'
    r'\bfails?\s+(?:to\s+parse|(?:int|double|BigInt)\.parse)\b|'
    r'\bdoes\s+not\s+(?:parse\b|'
    r'match\s+(?:an?\s+)?(?:valid\s+)?'
    r'(?:int|double|BigInt|integer|number|numeric)\b)|'
    r'\bas\s+(?:an?\s+)?(?:int|double|BigInt)\b|'
    r'\brejected\b|'
    r'(?=empty\b)(?<!non[- ])\bempty\s+(?:string|capture|match|value)\b))|'
    r'(?:\b(?:int|double|BigInt)\.parse\s*\(|'
    r'(?=input\b)(?<!unexpected\s(?:end\s+of\s+)?)\binput\s*:\s*|'
    r'\be\.g\.,?\s*)'
    '(?:$witnessRe)',
    caseSensitive: false,
  );
}

/// Case-insensitive matcher for shadowed/unreachable/dead-rule diagnostics,
/// shared by `T2-23.7a` and `T2-24.6` while excluding internal DFA state/code
/// error phrasings.
final RegExp _shadowedRulePattern = RegExp(
  r'shadow|'
  r'(?<!\b(?:host|network|address|server|endpoint)\s)'
  r'\bunreachable\b(?!\s+(?:code|branch(?:es)?|states?|(?:switch\s+)?cases?)\b)|'
  r'\bdead\b(?!\s+(?:state|transition|edge|arc|block|exit|code|register|node|'
  r'worker|isolate|null[- ]?aware|expression)s?\b)|'
  r'\b(?:never|cannot)\s+be\s+(?:matched|reached)\b|'
  r'\bnever\s+(?:match|reach)|'
  r'''(?:^|\n)(?:(?!\b(?:rule|pattern)\b)[^\n])*\b(?:rule|pattern)\b[^\n]*'''
  r'''\bcannot\s+(?:ever\s+)?match\b(?!\s+(?:(?:the\s+)?empty\b|""|''|``))|'''
  r'\b(?:subsum(?:ed|es|ing)|(?:masked|dominated|eclipsed)\s+by)\b',
  caseSensitive: false,
);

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

Map<String, Object?> _decodeRunJson(
  E2eTempPackageResult result,
  String label,
) {
  _expectTempBuildSucceeded(result, label);
  final raw = result.runResult!.stdout.trim();
  expect(raw, isNotEmpty, reason: '$label: expected JSON payload on stdout');
  final decoded = jsonDecode(raw);
  expect(decoded, isA<Map<String, Object?>>());
  return decoded as Map<String, Object?>;
}

Map<String, Object?> _asMap(Object? value) => value! as Map<String, Object?>;

List<String> _asStringList(Object? value) =>
    (value! as List<Object?>).cast<String>();

List<int> _asIntList(Object? value) => (value! as List<Object?>).cast<int>();

Future<void> _expectDartSyntaxValid(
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
        'stderr:\n$stderr\ncode:\n$dartCode',
  );
  expect(stdout.trim(), isNotEmpty);
}

Future<void> _expectFileDartFormatted(
  Directory packageDir,
  String relativeFilePath,
) async {
  final file = File(p.join(packageDir.path, relativeFilePath));
  expect(
    file.existsSync(),
    isTrue,
    reason: 'Expected formatted file to exist: $relativeFilePath',
  );
  final content = await file.readAsString();
  expect(content.trim(), isNotEmpty);
  expect(
    content.contains('\r\n'),
    isFalse,
    reason: '$relativeFilePath must use LF line endings (zero CRLF)',
  );
  final res = await Process.run(
    Platform.resolvedExecutable,
    ['format', '--output=none', '--set-exit-if-changed', relativeFilePath],
    workingDirectory: packageDir.path,
  );
  expect(
    res.exitCode,
    0,
    reason:
        '$relativeFilePath failed dart format --set-exit-if-changed:\n'
        'stdout:\n${res.stdout}\nstderr:\n${res.stderr}',
  );
}

Future<T> _withTempRe2dartPackage<T>({
  required Map<String, String> files,
  required Future<T> Function(Directory packageDir) body,
}) async {
  final tempDir = await Directory.systemTemp.createTemp('re2dart_e2e_cli2_');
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
          'stdout:\n${pubGet.stdout}\nstderr:\n${pubGet.stderr}',
    );
    return await body(tempDir);
  } finally {
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  }
}

Future<E2eTempPackageResult> _runNegativeScannerBuild(
  String scannerSource, {
  String fileName = 'neg_case.dart',
  String? buildYamlContent,
}) => E2eWorkspacePaths.runTempBuildAndExecute(
  libFiles: {fileName: scannerSource},
  buildYamlContent: buildYamlContent,
  entryMainDart: 'void main() {}\n',
);

String _unicodeCodeScannerSource(
  String className,
  String partName,
  String strategyExpr,
) =>
    '''
import 'package:re2dart/re2dart.dart';

part '$partName';

@ScannerConfig(mode: ScannerMode.code, unicode: true, codeStrategy: $strategyExpr)
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<emj>\\p{Emoji_Presentation}+)')
  String _emj(String emj) => 'EMJ:\$emj@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<sur>[\\uD800-\\uDFFF])')
  String _sur(String sur) => 'SUR:\${sur.codeUnits}@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<pair>..)')
  String _pair(String pair) =>
      'PAIR:\${pair.codeUnits}@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<one>.)')
  String _one(String one) => 'ONE:\${one.codeUnits}@\$matchStart..\$matchEnd';

  @ScanRule(r'\\n+')
  void _nl() {}
}
''';

String _fallbackCodeScannerSource(
  String className,
  String partName,
  String strategyExpr,
) =>
    '''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

part '$partName';

@ScannerConfig(mode: ScannerMode.code, codeStrategy: $strategyExpr)
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<short>a)')
  String _short(String short) => 'S:\$short@\$matchStart..\$matchEnd';

  @ScanRule(r'a(?<x>b+c)')
  String _long(FileSpan x) =>
      'L:\${x.text}@\${x.start.offset}..\${x.end.offset}(\$matchStart..\$matchEnd)';

  @ScanRule(r'(?<laCap>d|\\s\\s)+\\b')
  String _la(String laCap) => 'LA:\$laCap@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<rest>[b-z])')
  String _rest(String rest) => 'R:\$rest@\$matchStart..\$matchEnd';

  @ScanRule.string('!')
  void _bang() {}

  @ScanRule.string(' ')
  void _sp() {}
}
''';

String _lookaheadScannerSource(
  String className,
  String partName,
  String configAnnotation,
) =>
    '''
import 'package:re2dart/re2dart.dart';

part '$partName';

$configAnnotation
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

String _anchorsAndIuScannerSource(
  String className,
  String partName,
  String strategyExpr,
) =>
    '''
import 'package:re2dart/re2dart.dart';

part '$partName';

@ScannerConfig(mode: ScannerMode.code, unicode: true, codeStrategy: $strategyExpr)
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  @ScanRule(r'^(?<hdr>[a-z]+)\$', multiLine: true)
  String _line(String hdr) => 'LINE:\$hdr@\$matchStart..\$matchEnd';

  @ScanRule(r'^(?<start>[a-z]+)', multiLine: true)
  String _bol(String start) => 'BOL:\$start@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<end>[a-z]+)\$', multiLine: true)
  String _eol(String end) => 'EOL:\$end@\$matchStart..\$matchEnd';

  @ScanRule(r'\\b(?<iu>[a-z]+)\\b', caseSensitive: false)
  String _iu(String iu) => 'IU:\$iu@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<mid>[a-z]+)\\B', caseSensitive: false)
  String _nonBound(String mid) => 'NONBOUND:\$mid@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<raw>[a-z]+)', caseSensitive: false)
  String _raw(String raw) => 'RAW:\$raw@\$matchStart..\$matchEnd';

  @ScanRule(r'0\\b', caseSensitive: false)
  String _zBound() => 'Z_BOUND@\$matchStart..\$matchEnd';

  @ScanRule(r'0\\B', caseSensitive: false)
  String _zNonBound() => 'Z_NONBOUND@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<num>[1-9][0-9]*)')
  String _num(String num) => 'NUM:\$num@\$matchStart..\$matchEnd';

  @ScanRule(r'^\\n', multiLine: true)
  String _bolLf() => 'BOL_LF@\$matchStart..\$matchEnd';

  @ScanRule.string('\\n')
  String _lf() => 'LF@\$matchStart..\$matchEnd';

  @ScanRule.string('\\r')
  void _cr() {}

  @ScanRule(r'[ !]+')
  void _sep() {}
}
''';

String _singleRuleSubmatchScanner({
  required String className,
  required String partName,
  required String strategyExpr,
  required String patternRaw,
  required String paramsDecl,
  required String mapEntriesExpr,
}) =>
    '''
import 'package:re2dart/re2dart.dart';

part '$partName';

@ScannerConfig(mode: ScannerMode.code, unicode: true, codeStrategy: $strategyExpr)
abstract class $className extends Scanner<Map<String, Object?>> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  @ScanRule(r'$patternRaw')
  Map<String, Object?> _match($paramsDecl) => <String, Object?>{
        'start': matchStart,
        'end': matchEnd,
        'text': match.text,
        'named': <String, String?>{$mapEntriesExpr},
      };
}
''';

String _tableUnicodeScannerSource(
  String className,
  String partName,
  String layoutExpr,
) =>
    '''
import 'package:re2dart/re2dart.dart';

part '$partName';

@ScannerConfig(mode: ScannerMode.table, unicode: true, tableLayout: $layoutExpr)
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<han>\\p{Script=Han}+)')
  String _han(String han) => 'HAN:\$han@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<grk>\\p{Script=Greek}+)')
  String _grk(String grk) => 'GRK:\$grk@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<emj>\\p{Emoji_Presentation}+)')
  String _emj(String emj) => 'EMJ:\$emj@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<sur>[\\uD800-\\uDFFF])')
  String _sur(String sur) => 'SUR:\${sur.codeUnits}@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<pair>..)')
  String _pair(String pair) =>
      'PAIR:\${pair.codeUnits}@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<one>.)')
  String _one(String one) => 'ONE:\${one.codeUnits}@\$matchStart..\$matchEnd';

  @ScanRule(r'\\n+')
  void _nl() {}
}
''';

String _tableTagsScannerSource(
  String className,
  String partName,
  String layoutExpr,
) =>
    '''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

part '$partName';

@ScannerConfig(mode: ScannerMode.table, tableLayout: $layoutExpr)
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<short>a)')
  String _short(String short) => 'S:\$short@\$matchStart..\$matchEnd';

  @ScanRule(r'a(?<mid>b+)c')
  String _long(FileSpan mid) =>
      'L:\${mid.text}@\${mid.start.offset}..\${mid.end.offset}(\$matchStart..\$matchEnd)';

  @ScanRule(r'(?<key>[e-z]+)(?:=(?<val>[0-9]+))?')
  String _kv(String key, int? val) => 'KV:\$key=\$val@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<laCap>d|\\s\\s)+\\b')
  String _la(String laCap) => 'LA:\$laCap@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<ch>[b-c])')
  String _ch(String ch) => 'CH:\$ch@\$matchStart..\$matchEnd';

  @ScanRule.string('!')
  void _bang() {}

  @ScanRule.string(' ')
  void _sp() {}
}
''';

String _tableDeadLookaheadScannerSource(
  String className,
  String partName,
  String layoutExpr,
) =>
    '''
import 'package:re2dart/re2dart.dart';

part '$partName';

@ScannerConfig(mode: ScannerMode.table, tableLayout: $layoutExpr)
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<laFb>BAZ\\b(?:\\s+\\d+)?)')
  String _laFb(String laFb) => 'LA_FB:\$laFb@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<word>[a-z]+)\\b')
  String _word(String word) => 'WORD:\$word@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<eol>[0-9]+)\$', multiLine: true)
  String _eol(String eol) => 'EOL:\$eol@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<num>[0-9]+)')
  String _num(String num) => 'NUM:\$num@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<pre>foo)(?=[0-9])')
  String _pre(String pre) => 'PRE:\$pre@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<other>[^\\x00-\\x7F])')
  String _other(String other) => 'OTHER:\$other@\$matchStart..\$matchEnd';

  @ScanRule(r'[\\s,!]+')
  void _ws() {}
}
''';

String _large66ScannerSource(
  String className,
  String partName,
  String layoutExpr,
  List<String> rules,
) {
  final methods = StringBuffer();
  for (var i = 0; i < rules.length; i++) {
    methods.writeln("  @ScanRule.string('${rules[i]}')");
    methods.writeln("  String _r$i() => 'R$i@\$matchStart..\$matchEnd';\n");
  }
  return '''
import 'package:re2dart/re2dart.dart';

part '$partName';

@ScannerConfig(mode: ScannerMode.table, tableLayout: $layoutExpr)
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

$methods
  @ScanRule(r'\\s+')
  void _ws() {}
}
''';
}

String _overflowScannerSource(
  String className,
  String partName,
  String modeExpr,
) =>
    '''
import 'package:re2dart/re2dart.dart';

part '$partName';

@ScannerConfig(mode: $modeExpr)
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  @ScanRule(r'id=(?<n>[+-]?[0-9]+);')
  String _id(int n) => 'id:\$n';

  @ScanRule(r'opt=(?<m>[0-9]+)?;')
  String _opt(int? m) => 'opt:\$m';

  @ScanRule(r'hx=(?<h>0[xX][0-9a-fA-F]+);')
  String _hx(int h) => 'hx:\$h';

  @ScanRule(r'\\s+')
  void _ws() {}
}
''';

void main() {
  // =========================================================================
  // Feature #20 — `code` Mode Edge & Boundary Cases [6 Tier 2 tests]
  // =========================================================================
  group('Feature #20: code mode edge & boundary cases', () {
    late E2eTempPackageResult coreBundle;
    late Map<String, Object?> coreData;

    setUpAll(() async {
      final libFiles = <String, String>{};
      for (final (name, snake, expr) in _codeStrategies) {
        final cap = name[0].toUpperCase() + name.substring(1);
        libFiles['u_$snake.dart'] = _unicodeCodeScannerSource(
          'Unicode${cap}Scanner',
          'u_$snake.g.dart',
          expr,
        );
        libFiles['fb_$snake.dart'] = _fallbackCodeScannerSource(
          'Fallback${cap}Scanner',
          'fb_$snake.g.dart',
          expr,
        );
        libFiles['la_$snake.dart'] = _lookaheadScannerSource(
          'Lookahead${cap}Scanner',
          'la_$snake.g.dart',
          '@ScannerConfig(mode: ScannerMode.code, codeStrategy: $expr)',
        );
        libFiles['anc_$snake.dart'] = _anchorsAndIuScannerSource(
          'Anchors${cap}Scanner',
          'anc_$snake.g.dart',
          expr,
        );
      }

      coreBundle = await E2eWorkspacePaths.runTempBuildAndExecute(
        libFiles: libFiles,
        entryMainDart: r'''
import 'dart:convert';

import 'package:re2dart/re2dart.dart';
import 'package:re2dart_e2e_temp/anc_class_switch.dart';
import 'package:re2dart_e2e_temp/anc_loop_switch.dart';
import 'package:re2dart_e2e_temp/anc_nested_ifs.dart';
import 'package:re2dart_e2e_temp/anc_state_functions.dart';
import 'package:re2dart_e2e_temp/fb_class_switch.dart';
import 'package:re2dart_e2e_temp/fb_loop_switch.dart';
import 'package:re2dart_e2e_temp/fb_nested_ifs.dart';
import 'package:re2dart_e2e_temp/fb_state_functions.dart';
import 'package:re2dart_e2e_temp/la_class_switch.dart';
import 'package:re2dart_e2e_temp/la_loop_switch.dart';
import 'package:re2dart_e2e_temp/la_nested_ifs.dart';
import 'package:re2dart_e2e_temp/la_state_functions.dart';
import 'package:re2dart_e2e_temp/u_class_switch.dart';
import 'package:re2dart_e2e_temp/u_loop_switch.dart';
import 'package:re2dart_e2e_temp/u_nested_ifs.dart';
import 'package:re2dart_e2e_temp/u_state_functions.dart';

List<String> _drain(Scanner<String> scanner) {
  final tokens = <String>[];
  String? token;
  while ((token = scanner.scan()) != null) {
    tokens.add(token!);
  }
  return tokens;
}

void main() {
  const unicodeInput = '😀🚀\n😀a\n\uD800\n\uDC00\n\uD800a\n\uDC00b\nx';
  const fallbackInput = 'abbbx!abbc!d x!d  d!';
  const lookaheadInput = 'a2y a1x foo123 bar';
  const anchorsInput = 'solo\r\nhead a\u017F b\u212A 0\u017F 0\u212A 0! foo9 tail\nend';

  print(jsonEncode(<String, Object?>{
    'unicode': <String, Object?>{
      'loopSwitch': _drain(UnicodeLoopSwitchScanner(unicodeInput)),
      'nestedIfs': _drain(UnicodeNestedIfsScanner(unicodeInput)),
      'classSwitch': _drain(UnicodeClassSwitchScanner(unicodeInput)),
      'stateFunctions': _drain(UnicodeStateFunctionsScanner(unicodeInput)),
    },
    'fallback': <String, Object?>{
      'loopSwitch': _drain(FallbackLoopSwitchScanner(fallbackInput)),
      'nestedIfs': _drain(FallbackNestedIfsScanner(fallbackInput)),
      'classSwitch': _drain(FallbackClassSwitchScanner(fallbackInput)),
      'stateFunctions': _drain(FallbackStateFunctionsScanner(fallbackInput)),
    },
    'lookahead': <String, Object?>{
      'loopSwitch': _drain(LookaheadLoopSwitchScanner(lookaheadInput)),
      'nestedIfs': _drain(LookaheadNestedIfsScanner(lookaheadInput)),
      'classSwitch': _drain(LookaheadClassSwitchScanner(lookaheadInput)),
      'stateFunctions': _drain(LookaheadStateFunctionsScanner(lookaheadInput)),
    },
    'anchors': <String, Object?>{
      'loopSwitch': _drain(AnchorsLoopSwitchScanner(anchorsInput)),
      'nestedIfs': _drain(AnchorsNestedIfsScanner(anchorsInput)),
      'classSwitch': _drain(AnchorsClassSwitchScanner(anchorsInput)),
      'stateFunctions': _drain(AnchorsStateFunctionsScanner(anchorsInput)),
    },
  }));
}
''',
      );
      coreData = _decodeRunJson(coreBundle, 'F20 Tier 2 core bundle');
    });

    test(
      'T2-F20-01: all 4 code strategies handle astral emoji and lone surrogates (unicode: true) identically',
      () {
        const expected = <String>[
          'EMJ:😀🚀@0..4',
          'PAIR:[55357, 56832, 97]@5..8',
          'SUR:[55296]@9..10',
          'SUR:[56320]@11..12',
          'PAIR:[55296, 97]@13..15',
          'PAIR:[56320, 98]@16..18',
          'ONE:[120]@19..20',
        ];
        final byStrategy = _asMap(coreData['unicode']);
        for (final (name, _, _) in _codeStrategies) {
          expect(
            _asStringList(byStrategy[name]),
            expected,
            reason: 'Strategy $name diverged on astral/lone-surrogate input',
          );
        }
      },
    );

    test(
      'T2-F20-02: all 4 code strategies preserve captures across multi-rule and lookahead fallback without clobbering',
      () {
        const expected = <String>[
          'S:a@0..1',
          'R:b@1..2',
          'R:b@2..3',
          'R:b@3..4',
          'R:x@4..5',
          'L:bbc@7..10(6..10)',
          'LA:d@11..12',
          'R:x@13..14',
          'LA:d@15..19',
        ];
        final byStrategy = _asMap(coreData['fallback']);
        for (final (name, _, _) in _codeStrategies) {
          expect(
            _asStringList(byStrategy[name]),
            expected,
            reason: 'Strategy $name diverged on fallback capture preservation',
          );
        }
      },
    );

    test(
      'T2-F20-03: all 4 code strategies resolve trailing lookahead r1(?=r2) & longestMatch effective-end tie-breaking',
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
        final byStrategy = _asMap(coreData['lookahead']);
        for (final (name, _, _) in _codeStrategies) {
          expect(
            _asStringList(byStrategy[name]),
            expected,
            reason: 'Strategy $name diverged on trailing lookahead tie-break',
          );
        }
      },
    );

    test(
      'T2-F20-04: all 4 code strategies match multiLine ^/\$ (incl. \\r\\n), \\b/\\B & /iu word boundaries (U+017F, U+212A)',
      () {
        const expected = <String>[
          'LINE:solo@0..4',
          'BOL_LF@5..6',
          'BOL:head@6..10',
          'IU:a\u017F@11..13',
          'IU:b\u212A@14..16',
          'Z_NONBOUND@17..18',
          'RAW:\u017F@18..19',
          'Z_NONBOUND@20..21',
          'RAW:\u212A@21..22',
          'Z_BOUND@23..24',
          'NONBOUND:foo@26..29',
          'NUM:9@29..30',
          'EOL:tail@31..35',
          'LF@35..36',
          'LINE:end@36..39',
        ];
        final byStrategy = _asMap(coreData['anchors']);
        for (final (name, _, _) in _codeStrategies) {
          expect(
            _asStringList(byStrategy[name]),
            expected,
            reason: 'Strategy $name diverged on multiLine / \\b / /iu anchors',
          );
        }
      },
    );

    test(
      'T2-F20-05: single-rule leftmostFirst & ECMAScript submatch parity vs Dart RegExp.matchAsPrefix across all 4 strategies',
      () async {
        // Part A: Non-empty ECMAScript submatch parity executed across all 4
        // `code` strategies and checked against RegExpOracleResult.matchAsPrefix.
        final partACases =
            <(String, String, String, String, String, List<String>)>[
              (
                'reluctant',
                'reluctant',
                r'(?<first>a+?)(?<rest>a+)',
                'String first, String rest',
                "'first': first, 'rest': rest",
                ['aaaa'],
              ),
              (
                'altOrder',
                'alt_order',
                r'(?<p>a|ab)(?<q>bc|c)',
                'String p, String q',
                "'p': p, 'q': q",
                ['abc'],
              ),
              (
                'rep12',
                'rep12',
                r'(?<g>a?){1,2};',
                'String g',
                "'g': g",
                ['a;', ';'],
              ),
              (
                'rep22',
                'rep22',
                r'(?<g>a?){2,2};',
                'String g',
                "'g': g",
                ['a;'],
              ),
              (
                'clearOnTake',
                'clear_on_take',
                r'(?:(?<g>a)|b?){1,2};',
                'String? g',
                "'g': g",
                ['a;', ';'],
              ),
              (
                'reluctantNull',
                'reluctant_null',
                r'(?<all>(?<r1>a)??(?<r2>a)?);',
                'String all, String? r1, String? r2',
                "'all': all, 'r1': r1, 'r2': r2",
                ['a;', ';'],
              ),
            ];

        final libFiles = <String, String>{};
        final imports = StringBuffer();
        final invokes = StringBuffer();

        for (final (stratName, stratSnake, stratExpr) in _codeStrategies) {
          final sCap = stratName[0].toUpperCase() + stratName.substring(1);
          invokes.writeln("  results['$stratName'] = <String, Object?>{");
          for (final (caseId, caseSnake, pat, params, mapExpr, inputs)
              in partACases) {
            final cCap = caseId[0].toUpperCase() + caseId.substring(1);
            final fileStem = 'sm_${caseSnake}_$stratSnake';
            final className = 'Sm$cCap${sCap}Scanner';
            libFiles['$fileStem.dart'] = _singleRuleSubmatchScanner(
              className: className,
              partName: '$fileStem.g.dart',
              strategyExpr: stratExpr,
              patternRaw: pat,
              paramsDecl: params,
              mapEntriesExpr: mapExpr,
            );
            imports.writeln(
              "import 'package:re2dart_e2e_temp/$fileStem.dart';",
            );
            invokes.writeln("    '$caseId': <String, Object?>{");
            for (final inp in inputs) {
              invokes.writeln(
                '      ${jsonEncode(inp)}: $className(${jsonEncode(inp)}).scan(),',
              );
            }
            invokes.writeln('    },');
          }
          invokes.writeln('  };');
        }

        final submatchBundle = await E2eWorkspacePaths.runTempBuildAndExecute(
          libFiles: libFiles,
          entryMainDart:
              '''
import 'dart:convert';

$imports
void main() {
  final results = <String, Object?>{};
$invokes
  print(jsonEncode(results));
}
''',
        );
        final submatchData = _decodeRunJson(
          submatchBundle,
          'T2-F20-05 Part A bundle',
        );

        for (final (stratName, _, _) in _codeStrategies) {
          final stratMap = _asMap(submatchData[stratName]);
          for (final (caseId, _, pat, _, _, inputs) in partACases) {
            final caseMap = _asMap(stratMap[caseId]);
            for (final inp in inputs) {
              final oracle = RegExpOracleResult.matchAsPrefix(pat, inp, 0);
              expect(oracle, isNotNull);
              final actual = _asMap(caseMap[inp]);
              expect(
                actual['start'],
                oracle!.start,
                reason: '$stratName/$caseId on "$inp" start mismatch',
              );
              expect(
                actual['end'],
                oracle.end,
                reason: '$stratName/$caseId on "$inp" end mismatch',
              );
              expect(
                actual['text'],
                oracle.text,
                reason: '$stratName/$caseId on "$inp" text mismatch',
              );
              expect(
                actual['named'],
                oracle.namedGroups,
                reason: '$stratName/$caseId on "$inp" named captures mismatch',
              );
            }
          }
        }

        // Part B: True top-level leftmostFirst & empty-match patterns verified
        // against RegExpOracle via ScannerIr JSON + dart format on all 4
        // programmatic toDartCode strategies.
        const partBCases = <(String, List<String>)>[
          ('a|ab', ['ab', 'a', 'b']),
          ('a+?', ['aaa', 'a', '']),
          ('(?:a?)*', ['aa', 'a', '']),
          ('((a)?)*', ['a', 'aa', '']),
        ];

        for (final (pattern, inputs) in partBCases) {
          final compiled = compileScanner(
            [RuleSpec('r0', RulePattern.regexp(pattern))],
            matchPolicy: MatchPolicy.leftmostFirst,
            allowEmptyMatch: true,
          );
          final irJson = compiled.toJson();
          expectValidScannerIrJson(
            irJson,
            expectedRuleCount: 1,
            expectedUnicode: true,
            expectedMatchPolicy: 'leftmostFirst',
          );
          for (final inp in inputs) {
            final actual = interpretJsonIrString(irJson, inp, 0);
            expectMatchesRegExpOracle(pattern, inp, 0, actual);
          }
          for (final strategy in CodeStrategy.values) {
            final dartCode = compiled.toDartCode(strategy: strategy);
            await _expectDartSyntaxValid(
              dartCode,
              stdinName: 'leftmost_${strategy.name}.dart',
            );
          }
        }
      },
    );

    test(
      'T2-F20-06: generated *.g.dart across all 4 code strategies passes dart format --set-exit-if-changed & dart analyze --fatal-infos',
      () async {
        String realisticScanner(
          String className,
          String partName,
          String strategyExpr,
        ) =>
            '''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

part '$partName';

@ScannerConfig(mode: ScannerMode.code, unicode: true, codeStrategy: $strategyExpr)
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  @ScanRule(r'a(?=[0-9][a-z])')
  String _la() => 'LA@\$matchStart..\$matchEnd';

  @ScanRule(r'a(?<x>b+c)')
  String _fb(FileSpan x) => 'FB:\${x.text}@\${x.start.offset}..\${x.end.offset}';

  @ScanRule(r'(?<grk>\\p{Script=Greek}+)')
  String _greek(String grk) => 'GRK:\$grk';

  @ScanRule(r'(?<num>[0-9]+)')
  String _num(int num) => 'NUM:\$num';

  @ScanRule(r'(?<id>[a-zA-Z_]+)')
  String _id(String id) => 'ID:\$id';

  @ScanRule(r'\\s+')
  void _ws() {}
}
''';

        final result = await E2eWorkspacePaths.runTempBuildAndExecute(
          libFiles: {
            'loop_switch_scanner.dart': realisticScanner(
              'CleanLoopSwitchScanner',
              'loop_switch_scanner.g.dart',
              'CodeStrategy.loopSwitch',
            ),
            'nested_ifs_scanner.dart': realisticScanner(
              'CleanNestedIfsScanner',
              'nested_ifs_scanner.g.dart',
              'CodeStrategy.nestedIfs',
            ),
            'class_switch_scanner.dart': realisticScanner(
              'CleanClassSwitchScanner',
              'class_switch_scanner.g.dart',
              'CodeStrategy.classSwitch',
            ),
            'state_functions_scanner.dart': realisticScanner(
              'CleanStateFunctionsScanner',
              'state_functions_scanner.g.dart',
              'CodeStrategy.stateFunctions',
            ),
          },
          entryMainDart: r'''
import 'dart:convert';
import 'dart:io';

import 'package:re2dart/re2dart.dart';
import 'package:re2dart_e2e_temp/class_switch_scanner.dart';
import 'package:re2dart_e2e_temp/loop_switch_scanner.dart';
import 'package:re2dart_e2e_temp/nested_ifs_scanner.dart';
import 'package:re2dart_e2e_temp/state_functions_scanner.dart';

List<String> _drain(Scanner<String> scanner) {
  final tokens = <String>[];
  String? token;
  while ((token = scanner.scan()) != null) {
    tokens.add(token!);
  }
  return tokens;
}

void main() {
  const sample = 'a2y abbc ΑΒΓ 42 foo';
  final generatedPaths = <String>[
    'lib/loop_switch_scanner.g.dart',
    'lib/nested_ifs_scanner.g.dart',
    'lib/class_switch_scanner.g.dart',
    'lib/state_functions_scanner.g.dart',
  ];

  final formatRes = Process.runSync(Platform.resolvedExecutable, <String>[
    'format',
    '--output=none',
    '--set-exit-if-changed',
    ...generatedPaths,
  ]);
  final analyzeRes = Process.runSync(Platform.resolvedExecutable, <String>[
    'analyze',
    '--fatal-infos',
  ]);

  print(jsonEncode(<String, Object?>{
    'formatExitCode': formatRes.exitCode,
    'formatStdout': '${formatRes.stdout}',
    'formatStderr': '${formatRes.stderr}',
    'analyzeExitCode': analyzeRes.exitCode,
    'analyzeStdout': '${analyzeRes.stdout}',
    'analyzeStderr': '${analyzeRes.stderr}',
    'loopSwitch': _drain(CleanLoopSwitchScanner(sample)),
    'nestedIfs': _drain(CleanNestedIfsScanner(sample)),
    'classSwitch': _drain(CleanClassSwitchScanner(sample)),
    'stateFunctions': _drain(CleanStateFunctionsScanner(sample)),
  }));
}
''',
        );

        final data = _decodeRunJson(result, 'T2-F20-06');
        for (final gPath in const [
          'lib/loop_switch_scanner.g.dart',
          'lib/nested_ifs_scanner.g.dart',
          'lib/class_switch_scanner.g.dart',
          'lib/state_functions_scanner.g.dart',
        ]) {
          expect(result.generatedFiles.containsKey(gPath), isTrue);
          final gDart = result.generatedFiles[gPath]!;
          expect(gDart.contains('\r\n'), isFalse);
          expect(gDart, isNot(contains('ScannerTable.')));
          expect(gDart, isNot(contains('RegExp(')));
        }
        expect(
          result.generatedFiles['lib/state_functions_scanner.g.dart'],
          matches(RegExp(r'''@pragma\(['"]vm:prefer-inline['"]\)''')),
        );
        expect(
          data['formatExitCode'],
          0,
          reason:
              'Generated *.g.dart failed dart format:\n'
              'stdout:\n${data['formatStdout']}\nstderr:\n${data['formatStderr']}',
        );
        expect(
          data['analyzeExitCode'],
          0,
          reason:
              'Temp package with generated *.g.dart failed dart analyze:\n'
              'stdout:\n${data['analyzeStdout']}\nstderr:\n${data['analyzeStderr']}',
        );
        const expected = <String>[
          'LA@0..1',
          'NUM:2',
          'ID:y',
          'FB:bbc@5..8',
          'GRK:ΑΒΓ',
          'NUM:42',
          'ID:foo',
        ];
        for (final (name, _, _) in _codeStrategies) {
          expect(_asStringList(data[name]), expected);
        }
      },
    );
  });

  // =========================================================================
  // Feature #21 — `table` Mode Edge & Boundary Cases [6 Tier 2 tests]
  // =========================================================================
  group('Feature #21: table mode edge & boundary cases', () {
    late E2eTempPackageResult bundle;
    late Map<String, Object?> runData;
    final largeRules3 = _rotated66Rules(3);

    setUpAll(() async {
      bundle = await E2eWorkspacePaths.runTempBuildAndExecute(
        libFiles: {
          't21_unicode_eq.dart': _tableUnicodeScannerSource(
            'T21UnicodeEqScanner',
            't21_unicode_eq.g.dart',
            'TableLayout.equivalenceStride',
          ),
          't21_unicode_rd.dart': _tableUnicodeScannerSource(
            'T21UnicodeRdScanner',
            't21_unicode_rd.g.dart',
            'TableLayout.rowDisplacement',
          ),
          't21_tags_eq.dart': _tableTagsScannerSource(
            'T21TagsEqScanner',
            't21_tags_eq.g.dart',
            'TableLayout.equivalenceStride',
          ),
          't21_tags_rd.dart': _tableTagsScannerSource(
            'T21TagsRdScanner',
            't21_tags_rd.g.dart',
            'TableLayout.rowDisplacement',
          ),
          't21_la_eq.dart': _lookaheadScannerSource(
            'T21LaEqScanner',
            't21_la_eq.g.dart',
            '@ScannerConfig(mode: ScannerMode.table, tableLayout: TableLayout.equivalenceStride)',
          ),
          't21_la_rd.dart': _lookaheadScannerSource(
            'T21LaRdScanner',
            't21_la_rd.g.dart',
            '@ScannerConfig(mode: ScannerMode.table, tableLayout: TableLayout.rowDisplacement)',
          ),
          't21_dead_eq.dart': _tableDeadLookaheadScannerSource(
            'T21DeadEqScanner',
            't21_dead_eq.g.dart',
            'TableLayout.equivalenceStride',
          ),
          't21_dead_rd.dart': _tableDeadLookaheadScannerSource(
            'T21DeadRdScanner',
            't21_dead_rd.g.dart',
            'TableLayout.rowDisplacement',
          ),
          't21_large_auto.dart': _large66ScannerSource(
            'T21LargeAutoScanner',
            't21_large_auto.g.dart',
            'TableLayout.auto',
            largeRules3,
          ),
          't21_large_eq.dart': _large66ScannerSource(
            'T21LargeEqScanner',
            't21_large_eq.g.dart',
            'TableLayout.equivalenceStride',
            largeRules3,
          ),
          't21_small_auto.dart': r'''
import 'package:re2dart/re2dart.dart';

part 't21_small_auto.g.dart';

@ScannerConfig(mode: ScannerMode.table, tableLayout: TableLayout.auto)
abstract class T21SmallAutoScanner extends Scanner<String> {
  factory T21SmallAutoScanner(String source, {Uri? sourceUrl}) =
      _$T21SmallAutoScanner;
  T21SmallAutoScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'[0-9]+')
  String _num() => 'NUM:${match.text}';

  @ScanRule(r'[a-z]+')
  String _id() => 'ID:${match.text}';

  @ScanRule(r'\s+')
  void _ws() {}
}
''',
        },
        entryMainDart:
            '''
import 'dart:convert';

import 'package:re2dart/re2dart.dart';
import 'package:re2dart_e2e_temp/t21_dead_eq.dart';
import 'package:re2dart_e2e_temp/t21_dead_rd.dart';
import 'package:re2dart_e2e_temp/t21_la_eq.dart';
import 'package:re2dart_e2e_temp/t21_la_rd.dart';
import 'package:re2dart_e2e_temp/t21_large_auto.dart';
import 'package:re2dart_e2e_temp/t21_large_eq.dart';
import 'package:re2dart_e2e_temp/t21_small_auto.dart';
import 'package:re2dart_e2e_temp/t21_tags_eq.dart';
import 'package:re2dart_e2e_temp/t21_tags_rd.dart';
import 'package:re2dart_e2e_temp/t21_unicode_eq.dart';
import 'package:re2dart_e2e_temp/t21_unicode_rd.dart';

List<String> _drain(Scanner<String> scanner) {
  final tokens = <String>[];
  String? token;
  while ((token = scanner.scan()) != null) {
    tokens.add(token!);
  }
  return tokens;
}

void main() {
  const unicodeInput = '漢字\\n😀🚀\\nΑΒΓ\\n😀a\\n\\uD800\\n\\uDC00\\n\\uD800a\\nx';
  const tagsInput = 'abbb!abbc!foo=42!qux!d x!d  d!';
  const laInput = 'a2y a1x foo123 bar';
  const deadIn1 = 'BAZ   99!BAZ   xyz!BAZ!foo9\\n42 77\\nhello!Ω!BAZ';
  const largeInput = ${jsonEncode(largeRules3.join(' '))};

  print(jsonEncode(<String, Object?>{
    'unicodeEq': _drain(T21UnicodeEqScanner(unicodeInput)),
    'unicodeRd': _drain(T21UnicodeRdScanner(unicodeInput)),
    'tagsEq': _drain(T21TagsEqScanner(tagsInput)),
    'tagsRd': _drain(T21TagsRdScanner(tagsInput)),
    'laEq': _drain(T21LaEqScanner(laInput)),
    'laRd': _drain(T21LaRdScanner(laInput)),
    'deadEq1': _drain(T21DeadEqScanner(deadIn1)),
    'deadRd1': _drain(T21DeadRdScanner(deadIn1)),
    'deadEq2': _drain(T21DeadEqScanner('world')),
    'deadRd2': _drain(T21DeadRdScanner('world')),
    'deadEq3': _drain(T21DeadEqScanner('88')),
    'deadRd3': _drain(T21DeadRdScanner('88')),
    'largeAuto': _drain(T21LargeAutoScanner(largeInput)),
    'largeEq': _drain(T21LargeEqScanner(largeInput)),
    'smallAuto': _drain(T21SmallAutoScanner('abc 123')),
  }));
}
''',
      );
      runData = _decodeRunJson(bundle, 'F21 Tier 2 bundle');
    });

    test(
      'T2-F21-01: astral Unicode + lone surrogates + 2-stage bmpHigh/bmpLow tables stay strictly <= 0x7FFF across both layouts',
      () {
        const expected = <String>[
          'HAN:漢字@0..2',
          'EMJ:😀🚀@3..7',
          'GRK:ΑΒΓ@8..11',
          'PAIR:[55357, 56832, 97]@12..15',
          'SUR:[55296]@16..17',
          'SUR:[56320]@18..19',
          'PAIR:[55296, 97]@20..22',
          'ONE:[120]@23..24',
        ];
        expect(_asStringList(runData['unicodeEq']), expected);
        expect(_asStringList(runData['unicodeRd']), expected);

        for (final path in const [
          'lib/t21_unicode_eq.g.dart',
          'lib/t21_unicode_rd.g.dart',
        ]) {
          final gDart = bundle.generatedFiles[path]!;
          expect(gDart, contains('ScannerTable'));
          expect(gDart, contains('bmpHigh:'));
          expect(gDart, contains('bmpLow:'));
          expectSurrogateSafe15BitDartTables(gDart);
        }
      },
    );

    test(
      'T2-F21-02: tag commands (setPos/setNeg/copy) & multi-capture fallback across both table layouts',
      () {
        const expected = <String>[
          'S:a@0..1',
          'CH:b@1..2',
          'CH:b@2..3',
          'CH:b@3..4',
          'L:bb@6..8(5..9)',
          'KV:foo=42@10..16',
          'KV:qux=null@17..20',
          'LA:d@21..22',
          'KV:x=null@23..24',
          'LA:d@25..29',
        ];
        expect(_asStringList(runData['tagsEq']), expected);
        expect(_asStringList(runData['tagsRd']), expected);

        for (final path in const [
          'lib/t21_tags_eq.g.dart',
          'lib/t21_tags_rd.g.dart',
        ]) {
          final gDart = bundle.generatedFiles[path]!;
          expect(gDart, contains('ScannerTable'));
          expect(gDart, contains('tagCmdOffsets:'));
          expect(gDart, isNot(contains('tagCmdOffsets: null')));
          expect(gDart, contains('tagCmdOps:'));
          expect(gDart, isNot(contains('tagCmdOps: null')));
          expectSurrogateSafe15BitDartTables(gDart);
        }
      },
    );

    test(
      'T2-F21-03: trailing lookahead r1(?=r2) exercises ruleMatchEndReg & longestMatch effective-end competition across both layouts',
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
        expect(_asStringList(runData['laEq']), expected);
        expect(_asStringList(runData['laRd']), expected);

        for (final path in const [
          'lib/t21_la_eq.g.dart',
          'lib/t21_la_rd.g.dart',
        ]) {
          final gDart = bundle.generatedFiles[path]!;
          expect(gDart, contains('ScannerTable'));
          expect(gDart, contains('ruleMatchEndReg:'));
          expect(gDart, isNot(contains('ruleMatchEndReg: null')));
          expectSurrogateSafe15BitDartTables(gDart);
        }
      },
    );

    test(
      'T2-F21-04: lookahead-only, dead-arc lookahead, EOF acceptance & K-padding OOB safety in rowDisplacement',
      () {
        const expected1 = <String>[
          'LA_FB:BAZ   99@0..8',
          'LA_FB:BAZ@9..12',
          'WORD:xyz@15..18',
          'LA_FB:BAZ@19..22',
          'PRE:foo@23..26',
          'EOL:9@26..27',
          'NUM:42@28..30',
          'EOL:77@31..33',
          'WORD:hello@34..39',
          'OTHER:Ω@40..41',
          'LA_FB:BAZ@42..45',
        ];
        expect(_asStringList(runData['deadRd1']), expected1);
        expect(_asStringList(runData['deadEq1']), expected1);
        expect(_asStringList(runData['deadRd2']), ['WORD:world@0..5']);
        expect(_asStringList(runData['deadEq2']), ['WORD:world@0..5']);
        expect(_asStringList(runData['deadRd3']), ['EOL:88@0..2']);
        expect(_asStringList(runData['deadEq3']), ['EOL:88@0..2']);

        final rdDart = bundle.generatedFiles['lib/t21_dead_rd.g.dart']!;
        expect(rdDart, contains('ScannerTable.rowDisplacement('));
        expect(rdDart, isNot(contains('ScannerTable.equivalenceStride(')));
        expect(rdDart, contains('nextLookaheadRule:'));
        expect(rdDart, isNot(contains('nextLookaheadRule: null')));
        expectSurrogateSafe15BitDartTables(rdDart);

        final eqDart = bundle.generatedFiles['lib/t21_dead_eq.g.dart']!;
        expect(eqDart, contains('ScannerTable.equivalenceStride('));
        expect(eqDart, isNot(contains('ScannerTable.rowDisplacement(')));
        expectSurrogateSafe15BitDartTables(eqDart);
      },
    );

    test(
      'T2-F21-05: TableLayout.auto chooses rowDisplacement for large DFA (>16384) and equivalenceStride for small DFA',
      () {
        // Verify exact DFA size threshold programmatically via ScannerIr JSON.
        final compiled = compileScanner([
          for (var i = 0; i < largeRules3.length; i++)
            RuleSpec('r$i', RulePattern.string(largeRules3[i])),
          const RuleSpec('ws', RulePattern.regexp(r'\s+')),
        ]);
        final irJson = jsonDecode(compiled.toJson()) as Map<String, Object?>;
        final states = irJson['states']! as List<Object?>;
        final alphabet = irJson['alphabet']! as Map<String, Object?>;
        final classCount = alphabet['classCount']! as int;
        final stride = 1 << math.max(1, (classCount - 1).bitLength);
        final tableCells = (states.length + 1) * stride;
        expect(
          tableCells,
          greaterThan(16384),
          reason: 'Expected 3x66-char DFA to exceed 16384 auto threshold',
        );
        expect(
          tableCells,
          lessThanOrEqualTo(0xFFFF),
          reason:
              'Expected 3x66-char DFA to stay within 16-bit forced eq limit',
        );

        final expectedLarge = <String>[
          'R0@0..66',
          'R1@67..133',
          'R2@134..200',
        ];
        expect(_asStringList(runData['largeAuto']), expectedLarge);
        expect(_asStringList(runData['largeEq']), expectedLarge);
        expect(_asStringList(runData['smallAuto']), ['ID:abc', 'NUM:123']);

        final largeAutoDart =
            bundle.generatedFiles['lib/t21_large_auto.g.dart']!;
        expect(largeAutoDart, contains('ScannerTable.rowDisplacement('));
        expect(
          largeAutoDart,
          isNot(contains('ScannerTable.equivalenceStride(')),
        );
        expect(largeAutoDart, contains('base:'));
        expect(largeAutoDart, contains('check:'));
        expect(largeAutoDart, contains('nextState:'));
        expect(largeAutoDart, contains('defaultState:'));
        expectSurrogateSafe15BitDartTables(largeAutoDart);

        final largeEqDart = bundle.generatedFiles['lib/t21_large_eq.g.dart']!;
        expect(largeEqDart, contains('ScannerTable.equivalenceStride('));
        expect(largeEqDart, contains('trans:'));
        expect(largeEqDart, contains('strideShift:'));
        expect(largeEqDart, isNot(contains('ScannerTable.rowDisplacement(')));
        expectSurrogateSafe15BitDartTables(largeEqDart);

        final smallAutoDart =
            bundle.generatedFiles['lib/t21_small_auto.g.dart']!;
        expect(smallAutoDart, contains('ScannerTable.equivalenceStride('));
        expect(smallAutoDart, contains('trans:'));
        expect(smallAutoDart, contains('strideShift:'));
        expect(smallAutoDart, isNot(contains('ScannerTable.rowDisplacement(')));
        expectSurrogateSafe15BitDartTables(smallAutoDart);
      },
    );

    test(
      'T2-F21-06: forced equivalenceStride fits >0x7FFF up to 0xFFFF and throws ScannerCompileException past 0xFFFF while rowDisplacement & auto succeed',
      () {
        // 5x66-char rules (~42k cells: > 0x7FFF, <= 0xFFFF) now succeed in forced equivalenceStride!
        final midRules5 = _rotated66Rules(5);
        final midCompiled = compileScanner([
          for (var i = 0; i < midRules5.length; i++)
            RuleSpec('r$i', RulePattern.string(midRules5[i])),
        ]);
        final midEqCode = midCompiled.toDartTable(
          layout: TableLayout.equivalenceStride,
        );
        expect(midEqCode, contains('ScannerTable.equivalenceStride('));
        expectBase64DartTables(midEqCode);

        // 9x66-char rules (> 0xFFFF) exceed 16-bit equivalenceStride limit!
        final overflowRules9 = _rotated66Rules(9);
        final compiled = compileScanner([
          for (var i = 0; i < overflowRules9.length; i++)
            RuleSpec('r$i', RulePattern.string(overflowRules9[i])),
        ]);

        expect(
          () => compiled.toDartTable(layout: TableLayout.equivalenceStride),
          throwsA(
            isA<ScannerCompileException>().having(
              (e) => e.message,
              'message',
              matches(
                RegExp(
                  r'0xffff|65535|16[- ]?bit|overflow|exceed|limit|too\s+large|cannot\s+fit|out\s+of\s+range',
                  caseSensitive: false,
                ),
              ),
            ),
          ),
        );

        final rdCode = compiled.toDartTable(
          layout: TableLayout.rowDisplacement,
        );
        expect(rdCode, contains('ScannerTable.rowDisplacement('));
        expect(rdCode, isNot(contains('ScannerTable.equivalenceStride(')));
        expectBase64DartTables(rdCode);

        final autoCode = compiled.toDartTable(layout: TableLayout.auto);
        expect(autoCode, contains('ScannerTable.rowDisplacement('));
        expect(autoCode, isNot(contains('ScannerTable.equivalenceStride(')));
        expectBase64DartTables(autoCode);
      },
    );
  });

  // =========================================================================
  // Feature #22 — `regexp` Mode Edge & Boundary Cases [6 Tier 2 tests]
  // =========================================================================
  group('Feature #22: regexp mode edge & boundary cases', () {
    late E2eTempPackageResult bundle;
    late Map<String, Object?> runData;

    String mixedFlagsScanner(
      String className,
      String partName,
      String modeExpr,
    ) =>
        '''
import 'package:re2dart/re2dart.dart';

part '$partName';

@ScannerConfig(mode: $modeExpr)
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  @ScanRule.string('END')
  String _exactEnd() => 'EXACT_END@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<kw>end)', caseSensitive: false)
  String _ciEnd(String kw) => 'CI_END:\$kw@\$matchStart..\$matchEnd';

  @ScanRule(r'^#(?<hdr>[^\\r\\n]*)\$', multiLine: true)
  String _hdr(String hdr) => 'HDR:\$hdr@\$matchStart..\$matchEnd';

  @ScanRule(r'@(?<pair>..)', dotAll: true)
  String _pair(String pair) =>
      'PAIR:\${pair.codeUnits}@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<id>[a-zA-Z_]\\w*)')
  String _id(String id) => 'ID:\$id@\$matchStart..\$matchEnd';

  @ScanRule(r'\\s+')
  void _ws() {}
}
''';

    String prefixSpanScanner(
      String className,
      String partName,
      String modeExpr,
    ) =>
        '''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

part '$partName';

@ScannerConfig(mode: $modeExpr)
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  @ScanRule(r'(?:foo|foobar)(?<val>[0-9]+)')
  String _pref(FileSpan val) =>
      'P:\${val.text}@\${val.start.offset}..\${val.end.offset}(\$matchStart..\$matchEnd)';

  @ScanRule(r'[a-z]+:(?<val>[0-9]+):[a-z]+')
  String _both(FileSpan val) =>
      'B:\${val.text}@\${val.start.offset}..\${val.end.offset}(\$matchStart..\$matchEnd)';

  @ScanRule(r'\\s+')
  void _ws() {}
}
''';

    String altScanner(String className, String partName, String modeExpr) =>
        '''
import 'package:re2dart/re2dart.dart';

part '$partName';

@ScannerConfig(mode: $modeExpr)
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  @ScanRule(r'a|ab')
  String _ruleBranch() => 'A:\$matchStart..\$matchEnd:\${match.text}';

  @ScanRule.string('b')
  String _b() => 'B:\$matchStart..\$matchEnd';

  @ScanRule(r'\\s+')
  void _ws() {}
}
''';

    String unicodeModeScanner(
      String className,
      String partName,
      String modeExpr, {
      required bool unicode,
    }) => unicode
        ? '''
import 'package:re2dart/re2dart.dart';

part '$partName';

@ScannerConfig(mode: $modeExpr, unicode: true)
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<han>\\p{Script=Han}+)')
  String _han(String han) => 'HAN:\$han@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<emj>\\p{Emoji_Presentation}+)')
  String _emj(String emj) => 'EMJ:\$emj@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<pair>..)')
  String _pair(String pair) =>
      'PAIR:\${pair.codeUnits}@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<one>.)')
  String _one(String one) => 'ONE:\${one.codeUnits}@\$matchStart..\$matchEnd';

  @ScanRule(r'\\n+')
  void _nl() {}
}
'''
        : '''
import 'package:re2dart/re2dart.dart';

part '$partName';

@ScannerConfig(mode: $modeExpr, unicode: false)
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<pair>..)')
  String _pair(String pair) =>
      'PAIR:\${pair.codeUnits}@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<one>.)')
  String _one(String one) => 'ONE:\${one.codeUnits}@\$matchStart..\$matchEnd';
}
''';

    String multiBucketScanner(
      String className,
      String partName,
      String modeExpr,
    ) =>
        '''
import 'package:re2dart/re2dart.dart';

part '$partName';

@ScannerConfig(mode: $modeExpr)
abstract class $className extends Scanner<String> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

  @ScanRule.string('SELECT')
  String _sel() => 'SELECT@\$matchStart..\$matchEnd';

  @ScanRule.string('FROM')
  String _from() => 'FROM@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<ci>select)', caseSensitive: false)
  String _ciSel(String ci) => 'CI:\$ci@\$matchStart..\$matchEnd';

  @ScanRule(r'^#(?<hdr>[^\\r\\n]*)', multiLine: true)
  String _hdr(String hdr) => 'HDR:\$hdr@\$matchStart..\$matchEnd';

  @ScanRule(r'(?<id>[a-zA-Z_]\\w*)')
  String _id(String id) => 'ID:\$id@\$matchStart..\$matchEnd';

  @ScanRule(r'\\s+')
  void _ws() {}
}
''';

    setUpAll(() async {
      bundle = await E2eWorkspacePaths.runTempBuildAndExecute(
        libFiles: {
          'f22_flags_re.dart': mixedFlagsScanner(
            'F22FlagsReScanner',
            'f22_flags_re.g.dart',
            'ScannerMode.regexp',
          ),
          'f22_flags_code.dart': mixedFlagsScanner(
            'F22FlagsCodeScanner',
            'f22_flags_code.g.dart',
            'ScannerMode.code',
          ),
          'f22_flags_table.dart': mixedFlagsScanner(
            'F22FlagsTableScanner',
            'f22_flags_table.g.dart',
            'ScannerMode.table',
          ),
          'f22_pref_re.dart': prefixSpanScanner(
            'F22PrefReScanner',
            'f22_pref_re.g.dart',
            'ScannerMode.regexp',
          ),
          'f22_pref_code.dart': prefixSpanScanner(
            'F22PrefCodeScanner',
            'f22_pref_code.g.dart',
            'ScannerMode.code',
          ),
          'f22_pref_table.dart': prefixSpanScanner(
            'F22PrefTableScanner',
            'f22_pref_table.g.dart',
            'ScannerMode.table',
          ),
          'f22_loop_str_re.dart': r'''
import 'package:re2dart/re2dart.dart';

part 'f22_loop_str_re.g.dart';

@ScannerConfig(mode: ScannerMode.regexp)
abstract class F22LoopStrReScanner extends Scanner<String> {
  factory F22LoopStrReScanner(String source, {Uri? sourceUrl}) =
      _$F22LoopStrReScanner;
  F22LoopStrReScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'(?:a|(?<x>b))+')
  String _loop(String? x) => '$x';

  @ScanRule(r'\s+')
  void _ws() {}
}
''',
          'f22_loop_span_table.dart': r'''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

part 'f22_loop_span_table.g.dart';

@ScannerConfig(mode: ScannerMode.table)
abstract class F22LoopSpanTableScanner extends Scanner<String> {
  factory F22LoopSpanTableScanner(String source, {Uri? sourceUrl}) =
      _$F22LoopSpanTableScanner;
  F22LoopSpanTableScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'(?:a|(?<x>b))+')
  String _loop(FileSpan? x) =>
      x == null ? 'null' : '${x.text}@${x.start.offset}..${x.end.offset}';

  @ScanRule(r'\s+')
  void _ws() {}
}
''',
          'f22_alt_code.dart': altScanner(
            'F22AltCodeScanner',
            'f22_alt_code.g.dart',
            'ScannerMode.code',
          ),
          'f22_alt_table.dart': altScanner(
            'F22AltTableScanner',
            'f22_alt_table.g.dart',
            'ScannerMode.table',
          ),
          'f22_ut_re.dart': unicodeModeScanner(
            'F22UtReScanner',
            'f22_ut_re.g.dart',
            'ScannerMode.regexp',
            unicode: true,
          ),
          'f22_ut_code.dart': unicodeModeScanner(
            'F22UtCodeScanner',
            'f22_ut_code.g.dart',
            'ScannerMode.code',
            unicode: true,
          ),
          'f22_ut_table.dart': unicodeModeScanner(
            'F22UtTableScanner',
            'f22_ut_table.g.dart',
            'ScannerMode.table',
            unicode: true,
          ),
          'f22_uf_re.dart': unicodeModeScanner(
            'F22UfReScanner',
            'f22_uf_re.g.dart',
            'ScannerMode.regexp',
            unicode: false,
          ),
          'f22_uf_code.dart': unicodeModeScanner(
            'F22UfCodeScanner',
            'f22_uf_code.g.dart',
            'ScannerMode.code',
            unicode: false,
          ),
          'f22_uf_table.dart': unicodeModeScanner(
            'F22UfTableScanner',
            'f22_uf_table.g.dart',
            'ScannerMode.table',
            unicode: false,
          ),
          'f22_mb_re.dart': multiBucketScanner(
            'F22MbReScanner',
            'f22_mb_re.g.dart',
            'ScannerMode.regexp',
          ),
          'f22_mb_code.dart': multiBucketScanner(
            'F22MbCodeScanner',
            'f22_mb_code.g.dart',
            'ScannerMode.code',
          ),
          'f22_mb_table.dart': multiBucketScanner(
            'F22MbTableScanner',
            'f22_mb_table.g.dart',
            'ScannerMode.table',
          ),
        },
        entryMainDart: r'''
import 'dart:convert';

import 'package:re2dart/re2dart.dart';
import 'package:re2dart_e2e_temp/f22_alt_code.dart';
import 'package:re2dart_e2e_temp/f22_alt_table.dart';
import 'package:re2dart_e2e_temp/f22_flags_code.dart';
import 'package:re2dart_e2e_temp/f22_flags_re.dart';
import 'package:re2dart_e2e_temp/f22_flags_table.dart';
import 'package:re2dart_e2e_temp/f22_loop_span_table.dart';
import 'package:re2dart_e2e_temp/f22_loop_str_re.dart';
import 'package:re2dart_e2e_temp/f22_mb_code.dart';
import 'package:re2dart_e2e_temp/f22_mb_re.dart';
import 'package:re2dart_e2e_temp/f22_mb_table.dart';
import 'package:re2dart_e2e_temp/f22_pref_code.dart';
import 'package:re2dart_e2e_temp/f22_pref_re.dart';
import 'package:re2dart_e2e_temp/f22_pref_table.dart';
import 'package:re2dart_e2e_temp/f22_uf_code.dart';
import 'package:re2dart_e2e_temp/f22_uf_re.dart';
import 'package:re2dart_e2e_temp/f22_uf_table.dart';
import 'package:re2dart_e2e_temp/f22_ut_code.dart';
import 'package:re2dart_e2e_temp/f22_ut_re.dart';
import 'package:re2dart_e2e_temp/f22_ut_table.dart';
import 'package:source_span/source_span.dart';

List<String> _drain(Scanner<String> scanner) {
  final tokens = <String>[];
  String? token;
  while ((token = scanner.scan()) != null) {
    tokens.add(token!);
  }
  return tokens;
}

Map<String, Object?> _captureUnmatched(Scanner<String> scanner) {
  final seen = <String>[];
  try {
    String? tok;
    while ((tok = scanner.scan()) != null) {
      seen.add(tok!);
    }
    return <String, Object?>{'seen': seen, 'error': null};
  } on SourceSpanFormatException catch (e) {
    return <String, Object?>{
      'seen': seen,
      'error': <String, Object?>{
        'message': e.message,
        'start': e.span?.start.offset,
        'end': e.span?.end.offset,
        'length': e.span?.length,
        'codeUnits': e.span?.text.codeUnits,
      },
    };
  }
}

void main() {
  const flagsIn = 'END end End ending\n#heading 1\n@\nx ok';
  const prefIn = 'foo123 foobar456 ab:78:xyz hello:9:z';
  const loopIn = 'aab ababa b';
  const altIn = 'ab a b aba';
  const utIn = '漢字\n😀🚀\n😀a\n\uD800\n\uDC00\nx';
  const ufIn = '😀a';
  const mbIn1 = 'SELECT FROM select Select SELECT_ALL\n#hdr';
  const mbIn2 = 'SELECT @bad';
  const mbIn3 = 'SELECT 😀x';

  print(jsonEncode(<String, Object?>{
    'flagsRe': _drain(F22FlagsReScanner(flagsIn)),
    'flagsCode': _drain(F22FlagsCodeScanner(flagsIn)),
    'flagsTable': _drain(F22FlagsTableScanner(flagsIn)),
    'prefRe': _drain(F22PrefReScanner(prefIn)),
    'prefCode': _drain(F22PrefCodeScanner(prefIn)),
    'prefTable': _drain(F22PrefTableScanner(prefIn)),
    'loopStrRe': _drain(F22LoopStrReScanner(loopIn)),
    'loopSpanTable': _drain(F22LoopSpanTableScanner(loopIn)),
    'altCode': _drain(F22AltCodeScanner(altIn)),
    'altTable': _drain(F22AltTableScanner(altIn)),
    'utRe': _drain(F22UtReScanner(utIn)),
    'utCode': _drain(F22UtCodeScanner(utIn)),
    'utTable': _drain(F22UtTableScanner(utIn)),
    'ufRe': _drain(F22UfReScanner(ufIn)),
    'ufCode': _drain(F22UfCodeScanner(ufIn)),
    'ufTable': _drain(F22UfTableScanner(ufIn)),
    'mb1Re': _drain(F22MbReScanner(mbIn1)),
    'mb1Code': _drain(F22MbCodeScanner(mbIn1)),
    'mb1Table': _drain(F22MbTableScanner(mbIn1)),
    'mb2Re': _captureUnmatched(F22MbReScanner(mbIn2)),
    'mb2Code': _captureUnmatched(F22MbCodeScanner(mbIn2)),
    'mb2Table': _captureUnmatched(F22MbTableScanner(mbIn2)),
    'mb3Re': _captureUnmatched(F22MbReScanner(mbIn3)),
    'mb3Code': _captureUnmatched(F22MbCodeScanner(mbIn3)),
    'mb3Table': _captureUnmatched(F22MbTableScanner(mbIn3)),
  }));
}
''',
      );
      runData = _decodeRunJson(bundle, 'F22 Tier 2 bundle');
    });

    test(
      'T2-F22-01: mixed per-rule flags (caseSensitive, multiLine, dotAll) in regexp mode match code and table identically',
      () {
        const expected = <String>[
          'EXACT_END@0..3',
          'CI_END:end@4..7',
          'CI_END:End@8..11',
          'ID:ending@12..18',
          'HDR:heading 1@19..29',
          'PAIR:[10, 120]@30..33',
          'ID:ok@34..36',
        ];
        expect(_asStringList(runData['flagsRe']), expected);
        expect(_asStringList(runData['flagsCode']), expected);
        expect(_asStringList(runData['flagsTable']), expected);
        expect(
          bundle.generatedFiles['lib/f22_flags_re.g.dart'],
          contains('RegExp('),
        );
      },
    );

    test(
      'T2-F22-02: prefix-group FileSpan offset reconstruction handles variable prefix & variable suffix at zero and non-zero offsets',
      () {
        const expected = <String>[
          'P:123@3..6(0..6)',
          'P:456@13..16(7..16)',
          'B:78@20..22(17..26)',
          'B:9@33..34(27..36)',
        ];
        expect(_asStringList(runData['prefRe']), expected);
        expect(_asStringList(runData['prefCode']), expected);
        expect(_asStringList(runData['prefTable']), expected);
      },
    );

    test(
      'T2-F22-03: variable-offset FileSpan? inside quantifier loop produces compile-time diagnostic in regexp mode while String? & table succeed',
      () async {
        // Positive controls already built & executed in shared bundle.
        expect(_asStringList(runData['loopStrRe']), ['b', 'null', 'b']);
        expect(_asStringList(runData['loopSpanTable']), [
          'b@2..3',
          'null',
          'b@10..11',
        ]);
        final tableDart =
            bundle.generatedFiles['lib/f22_loop_span_table.g.dart']!;
        expect(tableDart, contains('ScannerTable'));
        expectSurrogateSafe15BitDartTables(tableDart);

        // Negative case: nullable FileSpan? isolates loop-variable diagnostic
        // from optional-capture nullability diagnostic.
        final negResult = await _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.regexp)
abstract class CaseF2203Scanner extends Scanner<String> {
  factory CaseF2203Scanner(String source, {Uri? sourceUrl}) =
      _$CaseF2203Scanner;
  CaseF2203Scanner._(super.source, {super.sourceUrl});

  @ScanRule(r'(?:a|(?<loopCap>b))+')
  String _rule(FileSpan? loopCap) => '${loopCap?.text}';

  @ScanRule(r'\s+')
  void _ws() {}
}
''');
        final diag = _expectTempBuildFailed(
          negResult,
          'T2-F22-03 loop-var FileSpan?',
        );
        expect(
          diag,
          matches(
            RegExp(
              r'\bFileSpan\b|\bSourceSpan\b|\bspan\b',
              caseSensitive: false,
            ),
          ),
        );
        const f2203Obj =
            r'\b(?:FileSpan|SourceSpan|span|capture|(?<!\bat\s)offset|loopCap)\b';
        const f2203Loop =
            r'\b(?:quantif(?:ier|ied)|repeat(?:ed|ing|s)?|repetition|loop)\b';
        const f2203Metric = r'(?:offset|prefix|span|capture|length|position)';
        const f2203NonConst = r'non[- ]?constant';
        const f2203Cannot =
            r'\bcannot\s+(?:reconstruct|determine|compute|calculate)\b';
        expect(
          diag,
          matches(
            RegExp(
              r'variable[- ]?(?:start[- ]?)?offset|'
              '(?:^|\\n)(?:(?!$f2203NonConst)[^\\n])*$f2203NonConst[^\\n]*$f2203Metric|'
              '(?:^|\\n)(?:(?!$f2203Metric)[^\\n])*$f2203Metric[^\\n]*$f2203NonConst|'
              '(?:^|\\n)(?:(?!$f2203Obj)[^\\n])*$f2203Obj[^\\n]*$f2203Loop|'
              '(?:^|\\n)(?:(?!$f2203Loop)[^\\n])*$f2203Loop[^\\n]*$f2203Obj|'
              '(?:^|\\n)(?:(?!$f2203Cannot)[^\\n])*$f2203Cannot[^\\n]*(?:offset|span)|'
              r'cannot\s+reconstruct|non[- ]?fixed|'
              r'\b(?:not\s+(?:have\s+)?|no\s+)(?:a\s+)?fixed\s+(?:offset|prefix)\b|'
              r'dynamic\s+offset|'
              r'\b(?:use|switch\s+to|try|prefer)\s+'
              r'(?:String\??|ScannerMode\.(?:code|table)|(?:code|table)\s+mode)|'
              r'\b(?:ScannerMode\.(?:code|table)|(?:code|table)\s+mode)\s+instead\b',
              caseSensitive: false,
            ),
          ),
        );
      },
    );

    test(
      'T2-F22-04: single-rule internal alternation a|ab under longestMatch in regexp mode never silently diverges from code/table',
      () async {
        const expected = <String>[
          'A:0..2:ab',
          'A:3..4:a',
          'B:5..6',
          'A:7..9:ab',
          'A:9..10:a',
        ];
        expect(_asStringList(runData['altCode']), expected);
        expect(_asStringList(runData['altTable']), expected);

        final reResult = await E2eWorkspacePaths.runTempBuildAndExecute(
          libFiles: {
            'f22_case04_re.dart': altScanner(
              'F22Case04ReScanner',
              'f22_case04_re.g.dart',
              'ScannerMode.regexp',
            ),
          },
          entryMainDart: r'''
import 'dart:convert';

import 'package:re2dart_e2e_temp/f22_case04_re.dart';

void main() {
  final scanner = F22Case04ReScanner('ab a b aba');
  final tokens = <String>[];
  String? tok;
  while ((tok = scanner.scan()) != null) {
    tokens.add(tok!);
  }
  print(jsonEncode(<String, Object?>{'tokens': tokens}));
}
''',
        );

        expect(
          reResult.pubGetResult.succeeded,
          isTrue,
          reason: 'T2-F22-04 pub get failed:\n${reResult.pubGetResult.stderr}',
        );
        if (reResult.buildResult.succeeded) {
          // If rewritten/split by regexp emitter, it MUST match longestMatch
          // ('ab'), NEVER silently returning 'a'!
          final data = _decodeRunJson(reResult, 'T2-F22-04 regexp rewrite');
          expect(_asStringList(data['tokens']), expected);
        } else {
          // Per re2dart_design.md:361, clean compile-time diagnostic is also
          // valid when internal leftmostFirst != longestMatch.
          final diag = _expectTempBuildFailed(
            reResult,
            'T2-F22-04 regexp diagnostic',
          );
          expect(
            diag,
            matches(
              RegExp(
                r'longest[- ]?match|leftmost|first[- ]?match|alternat|ambig|'
                r'rewrite|diverg|match\s*policy|matchPolicy|prefix[- ]?order|'
                r'(?:branch|alternative)\s+order|'
                r'reorder\s+(?:the\s+)?(?:branch|alternative)|disambiguat|'
                r'cannot\s+represent',
                caseSensitive: false,
              ),
            ),
          );
        }
      },
    );

    test(
      'T2-F22-05: unicode: true vs unicode: false parity of regexp mode against code & table modes',
      () {
        const expectedUnicodeTrue = <String>[
          'HAN:漢字@0..2',
          'EMJ:😀🚀@3..7',
          'PAIR:[55357, 56832, 97]@8..11',
          'ONE:[55296]@12..13',
          'ONE:[56320]@14..15',
          'ONE:[120]@16..17',
        ];
        expect(_asStringList(runData['utRe']), expectedUnicodeTrue);
        expect(_asStringList(runData['utCode']), expectedUnicodeTrue);
        expect(_asStringList(runData['utTable']), expectedUnicodeTrue);

        // Under unicode: false, '😀' (2 UTF-16 code units) is split by `..`
        // so `..` consumes only '😀' (0..2) and `.` consumes 'a' (2..3).
        const expectedUnicodeFalse = <String>[
          'PAIR:[55357, 56832]@0..2',
          'ONE:[97]@2..3',
        ];
        expect(_asStringList(runData['ufRe']), expectedUnicodeFalse);
        expect(_asStringList(runData['ufCode']), expectedUnicodeFalse);
        expect(_asStringList(runData['ufTable']), expectedUnicodeFalse);
      },
    );

    test(
      'T2-F22-06: multi-bucket tie-breaking & unmatched span width consistency across code, table, and regexp modes',
      () {
        const expected1 = <String>[
          'SELECT@0..6',
          'FROM@7..11',
          'CI:select@12..18',
          'CI:Select@19..25',
          'ID:SELECT_ALL@26..36',
          'HDR:hdr@37..41',
        ];
        expect(_asStringList(runData['mb1Re']), expected1);
        expect(_asStringList(runData['mb1Code']), expected1);
        expect(_asStringList(runData['mb1Table']), expected1);

        // BMP unmatched '@' at offset 7..8 (length 1) across all 3 modes.
        for (final key in const ['mb2Code', 'mb2Table', 'mb2Re']) {
          final res = _asMap(runData[key]);
          expect(_asStringList(res['seen']), ['SELECT@0..6']);
          final err = _asMap(res['error']);
          expect(err['message'], 'Unexpected character');
          expect(err['start'], 7);
          expect(err['end'], 8);
          expect(err['length'], 1);
          expect(_asIntList(err['codeUnits']), [0x40]);
        }

        // Astral unmatched '😀' at offset 7 (followed by trailing 'x' so a
        // whole-tail bug has length 3 and fails): must be 1 code unit or 2
        // (surrogate pair) and strictly identical across code, table & regexp.
        for (final key in const ['mb3Code', 'mb3Table', 'mb3Re']) {
          expect(_asStringList(_asMap(runData[key])['seen']), ['SELECT@0..6']);
        }
        final astralCode = _asMap(_asMap(runData['mb3Code'])['error']);
        final astralTable = _asMap(_asMap(runData['mb3Table'])['error']);
        final astralRe = _asMap(_asMap(runData['mb3Re'])['error']);
        expect(astralCode['message'], 'Unexpected character');
        expect(astralCode['start'], 7);
        expect(astralCode['length'], anyOf(1, 2));
        final astralLen = astralCode['length']! as int;
        expect(astralCode['end'], 7 + astralLen);
        expect(
          _asIntList(astralCode['codeUnits']),
          astralLen == 2 ? const [0xD83D, 0xDE00] : const [0xD83D],
        );
        expect(astralTable, astralCode);
        expect(astralRe, astralCode);
      },
    );
  });

  // =========================================================================
  // Feature #23 — Typed Capture Diagnostics & Runtime Overflow [8 Tier 2]
  // =========================================================================
  group('Feature #23: typed capture diagnostics & runtime overflow', () {
    test(
      'T2-23.1: 64-bit int runtime overflow throws SourceSpanFormatException at exact capture FileSpan across code, table & regexp',
      () async {
        final result = await E2eWorkspacePaths.runTempBuildAndExecute(
          libFiles: {
            'ov_code.dart': _overflowScannerSource(
              'OvCodeScanner',
              'ov_code.g.dart',
              'ScannerMode.code',
            ),
            'ov_table.dart': _overflowScannerSource(
              'OvTableScanner',
              'ov_table.g.dart',
              'ScannerMode.table',
            ),
            'ov_regexp.dart': _overflowScannerSource(
              'OvRegexpScanner',
              'ov_regexp.g.dart',
              'ScannerMode.regexp',
            ),
          },
          entryMainDart: r'''
import 'dart:convert';

import 'package:re2dart/re2dart.dart';
import 'package:re2dart_e2e_temp/ov_code.dart';
import 'package:re2dart_e2e_temp/ov_regexp.dart';
import 'package:re2dart_e2e_temp/ov_table.dart';
import 'package:source_span/source_span.dart';

Map<String, Object?> _probeMode(Scanner<String> Function(String) make) {
  List<String> drainOk(String input) {
    final s = make(input);
    final out = <String>[];
    String? tok;
    while ((tok = s.scan()) != null) {
      out.add(tok!);
    }
    return out;
  }

  Map<String, Object?> captureOverflow(String input) {
    final s = make(input);
    final before = <String>[];
    try {
      String? tok;
      while ((tok = s.scan()) != null) {
        before.add(tok!);
      }
      return <String, Object?>{'before': before, 'error': null};
    } on SourceSpanFormatException catch (e) {
      return <String, Object?>{
        'before': before,
        'error': <String, Object?>{
          'message': e.message,
          'start': e.span?.start.offset,
          'end': e.span?.end.offset,
          'length': e.span?.length,
          'text': e.span?.text,
        },
      };
    }
  }

  return <String, Object?>{
    'boundsOk': drainOk('id=9223372036854775807; id=-9223372036854775808;'),
    'hugeAfterValid': captureOverflow('id=42; id=999999999999999999999999999;'),
    'maxPlusOne': captureOverflow('id=9223372036854775808;'),
    'minMinusOne': captureOverflow('id=-9223372036854775809;'),
    'hex17': captureOverflow('hx=0x10000000000000000;'),
    'nullableOverflow':
        captureOverflow('opt=; opt=999999999999999999999999999;'),
  };
}

void main() {
  print(jsonEncode(<String, Object?>{
    'code': _probeMode(OvCodeScanner.new),
    'table': _probeMode(OvTableScanner.new),
    'regexp': _probeMode(OvRegexpScanner.new),
  }));
}
''',
        );
        final data = _decodeRunJson(result, 'T2-23.1');
        final tableDart = result.generatedFiles['lib/ov_table.g.dart']!;
        expect(tableDart, contains('ScannerTable'));
        expectSurrogateSafe15BitDartTables(tableDart);

        for (final mode in const ['code', 'table', 'regexp']) {
          final m = _asMap(data[mode]);
          expect(
            _asStringList(m['boundsOk']),
            ['id:9223372036854775807', 'id:-9223372036854775808'],
            reason: '$mode failed exact 64-bit min/max bounds',
          );

          final huge = _asMap(m['hugeAfterValid']);
          expect(_asStringList(huge['before']), ['id:42']);
          final hugeErr = _asMap(huge['error']);
          expect(hugeErr['start'], 10, reason: '$mode huge capture span start');
          expect(hugeErr['end'], 37, reason: '$mode huge capture span end');
          expect(hugeErr['length'], 27);
          expect(hugeErr['text'], '999999999999999999999999999');

          final maxPlusOneErr = _asMap(_asMap(m['maxPlusOne'])['error']);
          expect(maxPlusOneErr['start'], 3);
          expect(maxPlusOneErr['end'], 22);
          expect(maxPlusOneErr['length'], 19);
          expect(maxPlusOneErr['text'], '9223372036854775808');

          final minMinusOneErr = _asMap(_asMap(m['minMinusOne'])['error']);
          expect(minMinusOneErr['start'], 3);
          expect(minMinusOneErr['end'], 23);
          expect(minMinusOneErr['length'], 20);
          expect(minMinusOneErr['text'], '-9223372036854775809');

          final hex17Err = _asMap(_asMap(m['hex17'])['error']);
          expect(hex17Err['start'], 3);
          expect(hex17Err['end'], 22);
          expect(hex17Err['length'], 19);
          expect(hex17Err['text'], '0x10000000000000000');

          final opt = _asMap(m['nullableOverflow']);
          expect(_asStringList(opt['before']), ['opt:null']);
          final optErr = _asMap(opt['error']);
          expect(optErr['start'], 10);
          expect(optErr['end'], 37);
          expect(optErr['length'], 27);
          expect(optErr['text'], '999999999999999999999999999');
        }
      },
    );

    test(
      'T2-23.2: compile-time rejection of DateTime and bool capture parameter types',
      () async {
        final results = await Future.wait([
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case232aScanner extends Scanner<String> {
  factory Case232aScanner(String source, {Uri? sourceUrl}) = _$Case232aScanner;
  Case232aScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<birthDate>[0-9]{4}-[0-9]{2}-[0-9]{2})')
  String _rule(DateTime birthDate) => '$birthDate';
}
'''),
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case232bScanner extends Scanner<String> {
  factory Case232bScanner(String source, {Uri? sourceUrl}) = _$Case232bScanner;
  Case232bScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<isEnabled>true|false)')
  String _rule(bool isEnabled) => '$isEnabled';
}
'''),
        ]);

        const typeLineExcl =
            r'@ScanRule\.string|\bliteral\s+rules?\b|'
            r'\bno\s+(?:(?:matching|corresponding)\s+)?(?:named\s+)?'
            r'(?:capture|group)s?\b|'
            r'\b(?:unbound|not\s+bound|not\s+found|does\s+not\s+exist)\b|'
            r'\bunknown\s+(?:named\s+)?(?:capture|group)s?\b|'
            r'\bcounterexample\b|\bshortest\b|\bsubset\b|'
            r'\bregexp\s+mode\b|\bloop[- ]?variable\b|\bquantif(?:ier|ied)\b';
        const typeLineGuard =
            '(?:^|\\n)(?![^\\n]*(?:$typeLineExcl))'
            r'(?!(?:(?!\bparsed?\b)[^\n])*\bparsed?\b[^\n]*'
            r'\bas\s+(?:an?\s+)?(?:int|double|BigInt)\b)'
            r'(?=[^\n]*\b(?:type|DateTime|bool)\b)';
        const kwTypeSubj = r'\b(?:type|capture|parameter)\b';
        const kwUnsup = r'\b(?:unsupported|not\s+(?:a\s+)?supported)\b';
        const kwBind =
            r'\b(?:cannot|can\s+not|could\s+not)\s+'
            r'(?:bind|parse|convert|be\s+(?:bound|parsed|converted))\b';
        const kwCapParam = r'\b(?:capture|parameter)\b';
        const kwOneOf = r'\b(?:must\s+be|expected|is\s+not)\s+one\s+of\b';
        const kwMustOneOf = r'\b(?:must\s+be|expected)\s+one\s+of\b';
        final unsupportedTypeRe = RegExp(
          r'\b(?:unsupported|invalid)\s+(?:capture\s+)?(?:parameter\s+)?types?\b|'
          '$typeLineGuard(?:'
          '(?:(?!$kwTypeSubj)[^\\n])*$kwTypeSubj[^\\n]*(?:$kwUnsup|$kwBind)|'
          '(?:(?!$kwUnsup)[^\\n])*$kwUnsup[^\\n]*$kwTypeSubj|'
          '(?:(?!$kwBind)[^\\n])*$kwBind[^\\n]*$kwTypeSubj)|'
          r'(?:^|\n)(?:(?!\btype\b)[^\n])*\btype\b[^\n]*'
          r'\b(?:invalid|not\s+(?:a\s+)?valid|not\s+(?:allowed|permitted))\b|'
          r'\bnot\s+(?:a\s+)?valid\s+(?:capture\s+)?(?:parameter\s+)?type\b|'
          '(?:^|\\n)(?:(?!$kwCapParam)[^\\n])*$kwCapParam[^\\n]*'
          r'\b(?:must|cannot|can\s+not)\s+(?:be\s+(?:of\s+)?|have\s+)type\b|'
          r'\b(?:cannot|can\s+not)\s+be\s+used\s+as\s+(?:a\s+)?'
          r'(?:capture\s+)?(?:parameter\s+)?type\b|'
          '(?:^|\\n)(?:(?!$kwTypeSubj)[^\\n])*$kwTypeSubj[^\\n]*$kwOneOf|'
          '(?:^|\\n)(?:(?!$kwMustOneOf)[^\\n])*$kwMustOneOf[^\\n]*$kwTypeSubj|'
          r'\b(?:allowed|supported)\s+(?:capture\s+)?(?:parameter\s+)?types?\b',
          caseSensitive: false,
        );

        final dateDiag = _expectTempBuildFailed(results[0], 'DateTime param');
        expect(dateDiag, matches(RegExp(r'\bDateTime\b')));
        expect(dateDiag, matches(RegExp(r'\bbirthDate\b')));
        expect(dateDiag, matches(unsupportedTypeRe));

        final boolDiag = _expectTempBuildFailed(results[1], 'bool param');
        expect(boolDiag, matches(RegExp(r'\bbool\b')));
        expect(boolDiag, matches(RegExp(r'\bisEnabled\b')));
        expect(boolDiag, matches(unsupportedTypeRe));
      },
    );

    test(
      'T2-23.3: compile-time rejection of unbound capture parameter names (wrong name, numbered-only, @ScanRule.string)',
      () async {
        final results = await Future.wait([
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case233aScanner extends Scanner<String> {
  factory Case233aScanner(String source, {Uri? sourceUrl}) = _$Case233aScanner;
  Case233aScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<digits>[0-9]+)')
  String _rule(String wrongName) => wrongName;
}
'''),
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case233bScanner extends Scanner<String> {
  factory Case233bScanner(String source, {Uri? sourceUrl}) = _$Case233bScanner;
  Case233bScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'([0-9]+)')
  String _rule(String unnamedDigits) => unnamedDigits;
}
'''),
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case233cScanner extends Scanner<String> {
  factory Case233cScanner(String source, {Uri? sourceUrl}) = _$Case233cScanner;
  Case233cScanner._(super.source, {super.sourceUrl});

  @ScanRule.string('hello')
  String _rule(String litPayload) => litPayload;
}
'''),
        ]);

        const kwUnboundObj = r'\b(?:capture|group|parameter)s?\b';
        const kwUnboundVerb1 =
            r'\b(?:(?:does|do)\s+not\s+'
            r'(?:match(?!\s+(?:an?\s+)?(?:valid\s+)?'
            r'(?:int|double|BigInt|integer|number|numeric)\b)|'
            r'exist|correspond)|not\s+found|'
            r'(?:cannot|can\s+not|could\s+not)\s+be\s+found)\b';
        const kwUnboundVerb2 =
            r'\b(?:(?:does|do)\s+not\s+'
            r'(?:match(?!\s+(?:an?\s+)?(?:valid\s+)?'
            r'(?:int|double|BigInt|integer|number|numeric)\b)|'
            r'exist|correspond)|not\s+found|'
            r'(?:cannot|can\s+not|could\s+not)\s+find)\b';
        const kwParamArg =
            r'(?<!FileSpan\?\s)(?<!SourceSpan\?\s)(?<!type\s)'
            r'\b(?:(?:capture\s+)?parameter|argument)s?\b(?!\s+type\b)';
        final unboundParamRe = RegExp(
          r'\bunbound\b|'
          r'\bnot\s+bound\b|'
          r'\bunknown\s+(?:named\s+)?'
          r'(?:capture(?:\s+(?:group|parameter))?|group|parameter)s?\b|'
          r'\bno\s+(?:(?:matching|corresponding)\s+)?'
          r'(?:named\s+)?(?:capture|group)s?\b|'
          '(?:^|\\n)(?:(?!$kwUnboundObj)[^\\n])*$kwUnboundObj[^\\n]*$kwUnboundVerb1|'
          '(?:^|\\n)(?:(?!$kwUnboundVerb2)[^\\n])*$kwUnboundVerb2[^\\n]*$kwUnboundObj|'
          r'\bmissing\s+(?:named\s+)?(?:capture|group)s?\b|'
          r'\bundefined\s+(?:named\s+)?(?:capture|group)s?\b|'
          r'\b(?:only\s+named\s+captures?|requires?\s+(?:a\s+)?named\s+captures?|'
          r'named\s+captures?\s+(?:are\s+)?required|not\s+a\s+named\s+capture)\b|'
          r'(?:^|\n)(?:(?!\bliteral\s+rules?\b)[^\n])*\bliteral\s+rules?\b[^\n]*'
          r'\bno\s+(?:named\s+)?(?:capture|group|parameter)s?\b|'
          r'\b(?:must\s+not|cannot|can\s+not|does\s+not|do\s+not)\s+'
          r'(?:have|contain|define|declare|support|allow|permit|accept|take)\s+'
          r'(?:a\s+|an\s+|any\s+)?(?:named\s+|positional\s+)?'
          r'(?:capture\s+)?(?:parameter|capture|group|argument)s?\b|'
          r'(?:^|\n)(?:(?!(?:@ScanRule\.string|\bliteral\s+rules?\b))[^\n])*'
          r'(?:@ScanRule\.string|\bliteral\s+rules?\b)[^\n]*'
          r'\b(?:must\s+not|cannot|can\s+not|does\s+not|do\s+not)\s+bind\b|'
          '(?:^|\\n)(?:(?!$kwParamArg)[^\\n])*$kwParamArg[^\\n]*'
          r'\b(?:are|is)\s+not\s+(?:allowed|permitted|supported|valid)\b'
          r'(?!\s+in\s+regexp\s+mode\b)',
          caseSensitive: false,
        );

        final d0 = _expectTempBuildFailed(results[0], 'wrong param name');
        expect(d0, matches(RegExp(r'\bwrongName\b')));
        expect(d0, matches(unboundParamRe));

        final d1 = _expectTempBuildFailed(results[1], 'numbered group param');
        expect(d1, matches(RegExp(r'\bunnamedDigits\b')));
        expect(d1, matches(unboundParamRe));

        final d2 = _expectTempBuildFailed(
          results[2],
          '@ScanRule.string param',
        );
        expect(d2, matches(RegExp(r'\blitPayload\b')));
        expect(d2, matches(unboundParamRe));
      },
    );

    test(
      'T2-23.4: compile-time rejection of optional capture bound to non-nullable parameter',
      () async {
        final results = await Future.wait([
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case234aScanner extends Scanner<String> {
  factory Case234aScanner(String source, {Uri? sourceUrl}) = _$Case234aScanner;
  Case234aScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'a(?<optB>b)?')
  String _rule(String optB) => optB;
}
'''),
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case234bScanner extends Scanner<String> {
  factory Case234bScanner(String source, {Uri? sourceUrl}) = _$Case234bScanner;
  Case234bScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<altA>x)|y')
  String _rule(String altA) => altA;
}
'''),
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case234cScanner extends Scanner<int> {
  factory Case234cScanner(String source, {Uri? sourceUrl}) = _$Case234cScanner;
  Case234cScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'v(?<optNum>[0-9]+)?')
  int _rule(int optNum) => optNum;
}
'''),
        ]);

        const kwNullSubj =
            r'\b(?:parameter|type|capture|group|make|(?:must|should)\s+be|requires?)\b';
        const kwCapGrp = r'\b(?:capture|group)\b';
        final nullabilityPattern = RegExp(
          r'\bnullability\b|'
          r'non[- ]?nullable|'
          r'(?<!\bor\s)\bnullable\s+(?:type|parameter|capture|group)\b|'
          '(?:^|\\n)(?:(?!$kwNullSubj)[^\\n])*$kwNullSubj[^\\n]*'
          r'(?<!\bor\s)\bnullable\b|'
          r'optional\s+(?:capture|group)|'
          '(?:^|\\n)(?:(?!$kwCapGrp)[^\\n])*$kwCapGrp[^\\n]*'
          r'\bis\s+optional\b|'
          r'\b(?:may|might|can|could)\s+'
          r'(?:not\s+(?:match|participate|be\s+(?:matched|captured|present))|'
          r'be\s+null)\b|'
          r'''(?:^|\n)(?:(?!\bchange\b)[^\n])*\bchange\b'''
          r'''(?:(?!\bto\s+['"`]?(?:String|int)\?)[^\n])*\bto\s+['"`]?(?:String|int)\?|'''
          r'''(?:^|\n)(?:(?!\bdeclare\b)[^\n])*\bdeclare\b'''
          r'''(?:(?!\bas\s+['"`]?(?:String|int)\?)[^\n])*\bas\s+['"`]?(?:String|int)\?|'''
          r'''(?:\b(?:must\s+be|should\s+be|expected)\b|->|=>)\s+['"`]?(?:String|int)\?''',
          caseSensitive: false,
        );
        final d0 = _expectTempBuildFailed(results[0], 'a(?<optB>b)?');
        expect(d0, matches(RegExp(r'\boptB\b')));
        expect(d0, matches(nullabilityPattern));

        final d1 = _expectTempBuildFailed(results[1], '(?<altA>x)|y');
        expect(d1, matches(RegExp(r'\baltA\b')));
        expect(d1, matches(nullabilityPattern));

        final d2 = _expectTempBuildFailed(results[2], 'v(?<optNum>[0-9]+)?');
        expect(d2, matches(RegExp(r'\boptNum\b')));
        expect(d2, matches(nullabilityPattern));
      },
    );

    test(
      'T2-23.5: compile-time rejection of invalid int capture patterns reporting shortest counterexample',
      () async {
        final results = await Future.wait([
          // Non-empty prefix `n=` isolates int subset check from empty-rule check.
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case235aScanner extends Scanner<String> {
  factory Case235aScanner(String source, {Uri? sourceUrl}) = _$Case235aScanner;
  Case235aScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'n=(?<emptyDigits>[0-9]*)')
  String _rule(int emptyDigits) => '$emptyDigits';
}
'''),
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case235bScanner extends Scanner<String> {
  factory Case235bScanner(String source, {Uri? sourceUrl}) = _$Case235bScanner;
  Case235bScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'0x(?<hexDigits>[0-9a-fA-F]+)')
  String _rule(int hexDigits) => '$hexDigits';
}
'''),
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case235cScanner extends Scanner<String> {
  factory Case235cScanner(String source, {Uri? sourceUrl}) = _$Case235cScanner;
  Case235cScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<spacedInt> [0-9]+)')
  String _rule(int spacedInt) => '$spacedInt';
}
'''),
        ]);

        final emptyDiag = _expectTempBuildFailed(
          results[0],
          'n=(?<emptyDigits>[0-9]*)',
        );
        expect(emptyDiag, matches(RegExp(r'\bemptyDigits\b')));
        expect(emptyDiag, matches(RegExp(r'\bint\b')));
        expect(emptyDiag, matches(_counterexamplePattern(r'''""|''|``''')));

        final hexDiag = _expectTempBuildFailed(
          results[1],
          '0x(?<hexDigits>[0-9a-fA-F]+)',
        );
        expect(hexDiag, matches(RegExp(r'\bhexDigits\b')));
        expect(hexDiag, matches(RegExp(r'\bint\b')));
        expect(
          hexDiag,
          matches(
            _counterexamplePattern(r'''"[a-fA-F]"|'[a-fA-F]'|`[a-fA-F]`'''),
          ),
        );

        final wsDiag = _expectTempBuildFailed(
          results[2],
          '(?<spacedInt> [0-9]+)',
        );
        expect(wsDiag, matches(RegExp(r'\bspacedInt\b')));
        expect(wsDiag, matches(RegExp(r'\bint\b')));
        expect(
          wsDiag,
          matches(_counterexamplePattern(r'''" [0-9]"|' [0-9]'|` [0-9]`''')),
        );
      },
    );

    test(
      'T2-23.6: compile-time rejection of invalid double & BigInt capture patterns reporting shortest counterexample',
      () async {
        final results = await Future.wait([
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case236aScanner extends Scanner<String> {
  factory Case236aScanner(String source, {Uri? sourceUrl}) = _$Case236aScanner;
  Case236aScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'f=(?<badFloat>[0-9.]+)')
  String _rule(double badFloat) => '$badFloat';
}
'''),
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case236bScanner extends Scanner<String> {
  factory Case236bScanner(String source, {Uri? sourceUrl}) = _$Case236bScanner;
  Case236bScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'f=(?<badDoubleDot>[0-9]+\.[0-9]*\.)')
  String _rule(double badDoubleDot) => '$badDoubleDot';
}
'''),
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case236cScanner extends Scanner<String> {
  factory Case236cScanner(String source, {Uri? sourceUrl}) = _$Case236cScanner;
  Case236cScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'b=(?<badBigInt>[+-]?[0-9a-f]+)')
  String _rule(BigInt badBigInt) => '$badBigInt';
}
'''),
        ]);

        final dotDiag = _expectTempBuildFailed(
          results[0],
          'f=(?<badFloat>[0-9.]+)',
        );
        expect(dotDiag, matches(RegExp(r'\bbadFloat\b')));
        expect(dotDiag, matches(RegExp(r'\bdouble\b')));
        expect(
          dotDiag,
          matches(_counterexamplePattern(r'''"\."|'\.'|`\.`''')),
        );

        final ddotDiag = _expectTempBuildFailed(
          results[1],
          r'f=(?<badDoubleDot>[0-9]+\.[0-9]*\.)',
        );
        expect(ddotDiag, matches(RegExp(r'\bbadDoubleDot\b')));
        expect(ddotDiag, matches(RegExp(r'\bdouble\b')));
        expect(
          ddotDiag,
          matches(
            _counterexamplePattern(r'''"[0-9]\.\."|'[0-9]\.\.'|`[0-9]\.\.`'''),
          ),
        );

        final biDiag = _expectTempBuildFailed(
          results[2],
          'b=(?<badBigInt>[+-]?[0-9a-f]+)',
        );
        expect(biDiag, matches(RegExp(r'\bbadBigInt\b')));
        expect(biDiag, matches(RegExp(r'\bBigInt\b')));
        expect(biDiag, matches(RegExp(r'''"[a-f]"|'[a-f]'|`[a-f]`''')));
        expect(
          biDiag,
          matches(_counterexamplePattern(r'''"[a-f]"|'[a-f]'|`[a-f]`''')),
        );
      },
    );

    test(
      'T2-23.7: compile-time rejection of shadowed rules and empty-string-matching rules',
      () async {
        final results = await Future.wait([
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case237aScanner extends Scanner<String> {
  factory Case237aScanner(String source, {Uri? sourceUrl}) = _$Case237aScanner;
  Case237aScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'[a-z]+')
  String _rule1() => match.text;

  @ScanRule.string('if')
  String _rule2() => 'IF';
}
'''),
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case237bScanner extends Scanner<String> {
  factory Case237bScanner(String source, {Uri? sourceUrl}) = _$Case237bScanner;
  Case237bScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'[0-9]*')
  String _rule1() => match.text;
}
'''),
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case237cScanner extends Scanner<String> {
  factory Case237cScanner(String source, {Uri? sourceUrl}) = _$Case237cScanner;
  Case237cScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'a?')
  String _rule1() => match.text;
}
'''),
        ]);

        final emptyRulePattern = RegExp(
          r'''(?<!non[- ])\bempty\s+(?:strings?|match(?:es)?|tokens?)\b|'''
          r'''(?<!non[- ])\bempty\s+(?:rule|pattern)\b(?![\s_-]+(?:lists?|sets?|collections?|tables?|arrays?)\b)|'''
          r'''\bzero[- ]?length\b|'''
          r'''\bnullable\s+(?:rule|pattern)\b|'''
          r'''(?:^|\n)(?:(?!\b(?:rule|pattern)\b)[^\n])*\b(?:rule|pattern)\b[^\n]*\bis\s+nullable\b|'''
          r'''\b(?:can\s+)?(?:match(?:es|ing)?|accepts?)\s+(?:the\s+)?(?:empty\b|""|''|``)''',
          caseSensitive: false,
        );

        expect(
          _expectTempBuildFailed(results[0], 'shadowed rule'),
          matches(_shadowedRulePattern),
        );
        expect(
          _expectTempBuildFailed(results[1], 'empty star rule'),
          matches(emptyRulePattern),
        );
        expect(
          _expectTempBuildFailed(results[2], 'empty opt rule'),
          matches(emptyRulePattern),
        );
      },
    );

    test(
      'T2-23.8: compile-time rejection of duplicate capture group names and non-regular constructs in @ScanRule',
      () async {
        final results = await Future.wait([
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case238aScanner extends Scanner<String> {
  factory Case238aScanner(String source, {Uri? sourceUrl}) = _$Case238aScanner;
  Case238aScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<dupVal>[0-9]+)|(?<dupVal>[a-z]+)')
  String _rule(String dupVal) => dupVal;
}
'''),
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case238bScanner extends Scanner<String> {
  factory Case238bScanner(String source, {Uri? sourceUrl}) = _$Case238bScanner;
  Case238bScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'([a-z]+)\1')
  String _rule() => match.text;
}
'''),
          _runNegativeScannerBuild(r'''
import 'package:re2dart/re2dart.dart';

part 'neg_case.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class Case238cScanner extends Scanner<String> {
  factory Case238cScanner(String source, {Uri? sourceUrl}) = _$Case238cScanner;
  Case238cScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<=a)b')
  String _rule() => match.text;
}
'''),
        ]);

        final dupDiag = _expectTempBuildFailed(
          results[0],
          'duplicate capture name',
        );
        expect(
          dupDiag,
          matches(
            RegExp(
              r'(?:^|\n)(?:(?!\b(?:capture|group|dupVal)\b)[^\n])*'
              r'\b(?:capture|group|dupVal)\b[^\n]*'
              r'(?:duplicat|already\s+(?:defined|declared|used|exists?|in\s+use)|'
              r'more\s+than\s+once|redefined|redeclar)|'
              r'(?:^|\n)(?:(?!(?:duplicat|redefined|redeclar))[^\n])*'
              r'(?:duplicat|redefined|redeclar)[^\n]*\b(?:capture|group|dupVal)\b',
              caseSensitive: false,
            ),
          ),
        );
        expect(dupDiag, matches(RegExp(r'\bdupVal\b')));

        expect(
          _expectTempBuildFailed(results[1], 'backreference'),
          matches(
            RegExp(
              r'back[- ]?ref|non[- ]?regular|regular\s+subset|'
              r'\bunsupported\s+(?:regex|pattern|syntax|construct|'
              r'escape(?!\s+in\s+(?:unicode|multiline|legacy)\s+mode\b)|'
              r'(?:zero[- ]?width\s+)?assertion)|'
              r'(?:^|\n)(?:(?!(?<!--)(?<!\bconstructor\s)'
              r'\b(?:regex|pattern(?!\s+capture\s+type\b)|syntax|construct|'
              r'escape|assertion)\b)[^\n])*'
              r'(?<!--)(?<!\bconstructor\s)'
              r'\b(?:regex|pattern(?!\s+capture\s+type\b)|syntax|construct|'
              r'escape|assertion)\b[^\n]*\bnot\s+supported\b',
              caseSensitive: false,
            ),
          ),
        );
        expect(
          _expectTempBuildFailed(results[2], 'lookbehind'),
          matches(
            RegExp(
              r'look[- ]?behind|non[- ]?regular|regular\s+subset|'
              r'\bunsupported\s+(?:regex|pattern|syntax|construct|'
              r'escape(?!\s+in\s+(?:unicode|multiline|legacy)\s+mode\b)|'
              r'(?:zero[- ]?width\s+)?assertion)|'
              r'(?:^|\n)(?:(?!(?<!--)(?<!\bconstructor\s)'
              r'\b(?:regex|pattern(?!\s+capture\s+type\b)|syntax|construct|'
              r'escape|assertion)\b)[^\n])*'
              r'(?<!--)(?<!\bconstructor\s)'
              r'\b(?:regex|pattern(?!\s+capture\s+type\b)|syntax|construct|'
              r'escape|assertion)\b[^\n]*\bnot\s+supported\b',
              caseSensitive: false,
            ),
          ),
        );
      },
    );
  });

  // =========================================================================
  // Feature #24 — CLI & Builder Edge / Error Cases [7 Tier 2 tests]
  // =========================================================================
  group('Feature #24: CLI & builder edge / error cases', () {
    const cliScannerSource = r'''
import 'package:re2dart/re2dart.dart';

part 's.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class TempCliScanner extends Scanner<String> {
  factory TempCliScanner(String source, {Uri? sourceUrl}) = _$TempCliScanner;
  TempCliScanner._(super.source, {super.sourceUrl});

  @ScanRule.string('if')
  String _kwIf() => 'IF';

  @ScanRule(r'[a-z]+')
  String _id() => 'ID:${match.text}';

  @ScanRule(r'(?<n>[0-9]+)')
  String _num(int n) => 'NUM:$n';

  @ScanRule(r'\s+')
  void _ws() {}
}
''';

    test(
      'T2-24.1: re2dart compile -o <outputFile> writes formatted Dart across all 4 --code-strategy & all 3 --table-layout options',
      () async {
        await _withTempRe2dartPackage(
          files: {'lib/s.dart': cliScannerSource},
          body: (packageDir) async {
            final codeOutputs = <String, String>{};
            final normalizedCodeOutputs = <String, String>{};
            for (final strategy in const [
              'loopSwitch',
              'nestedIfs',
              'classSwitch',
              'stateFunctions',
            ]) {
              final outRel = 'lib/out_code_$strategy.g.dart';
              final res = await E2eWorkspacePaths.runRe2dartCli(
                [
                  'compile',
                  'lib/s.dart',
                  '--mode=code',
                  '--code-strategy=$strategy',
                  '-o',
                  outRel,
                ],
                workingDirectory: packageDir.path,
              );
              expect(
                res.succeeded,
                isTrue,
                reason:
                    'CLI compile --code-strategy=$strategy -o failed:\n'
                    'stdout:\n${res.stdout}\nstderr:\n${res.stderr}',
              );
              await _expectFileDartFormatted(packageDir, outRel);
              final content = await File(
                p.join(packageDir.path, outRel),
              ).readAsString();
              expect(content, contains(r'_$TempCliScanner'));
              expect(content, isNot(contains('ScannerTable.')));
              expect(content, isNot(contains('RegExp(')));
              codeOutputs[strategy] = content;
              normalizedCodeOutputs[strategy] = _normalizeGeneratedStrategyCode(
                content,
                className: 'TempCliScanner',
                fileStem: 'out_code_$strategy',
              );
            }
            expect(
              normalizedCodeOutputs.values.toSet(),
              hasLength(4),
              reason:
                  'Expected all 4 --code-strategy outputs to emit pairwise '
                  'distinct code bodies',
            );
            expect(
              codeOutputs['stateFunctions'],
              matches(RegExp(r'''@pragma\(['"]vm:prefer-inline['"]\)''')),
              reason:
                  'Expected --code-strategy=stateFunctions to emit '
                  '@pragma(vm:prefer-inline)',
            );

            for (final layout in const [
              'auto',
              'equivalenceStride',
              'rowDisplacement',
            ]) {
              final outRel = 'lib/out_table_$layout.g.dart';
              final res = await E2eWorkspacePaths.runRe2dartCli(
                [
                  'compile',
                  'lib/s.dart',
                  '--mode=table',
                  '--table-layout=$layout',
                  '-o',
                  outRel,
                ],
                workingDirectory: packageDir.path,
              );
              expect(
                res.succeeded,
                isTrue,
                reason:
                    'CLI compile --table-layout=$layout -o failed:\n'
                    'stdout:\n${res.stdout}\nstderr:\n${res.stderr}',
              );
              await _expectFileDartFormatted(packageDir, outRel);
              final content = await File(
                p.join(packageDir.path, outRel),
              ).readAsString();
              expect(content, contains('ScannerTable'));
              expectSurrogateSafe15BitDartTables(content);
              if (layout == 'rowDisplacement') {
                expect(content, contains('ScannerTable.rowDisplacement('));
                expect(
                  content,
                  isNot(contains('ScannerTable.equivalenceStride(')),
                );
                expect(content, contains('base:'));
                expect(content, contains('check:'));
                expect(content, contains('nextState:'));
                expect(content, contains('defaultState:'));
              } else {
                expect(content, contains('ScannerTable.equivalenceStride('));
                expect(content, contains('trans:'));
                expect(content, contains('strideShift:'));
                expect(
                  content,
                  isNot(contains('ScannerTable.rowDisplacement(')),
                );
              }
            }
          },
        );
      },
    );

    test(
      'T2-24.2: re2dart --check <tempDir> full 5-step lifecycle (missing -> generate -> check -> tamper -> regenerate)',
      () async {
        await _withTempRe2dartPackage(
          files: {'lib/s.dart': cliScannerSource},
          body: (packageDir) async {
            final gFile = File(p.join(packageDir.path, 'lib', 's.g.dart'));

            // Step 1: Missing s.g.dart -> --check exits non-zero.
            expect(gFile.existsSync(), isFalse);
            final checkMissing = await E2eWorkspacePaths.runRe2dartCli(
              ['--check', 'lib'],
              workingDirectory: packageDir.path,
            );
            final checkMissingDiag = _expectCliFailed(
              checkMissing,
              'T2-24.2 Step 1 (missing lib/s.g.dart)',
            );
            expect(
              checkMissingDiag,
              matches(
                RegExp(
                  r'(?:^|\n)(?:(?!(?:\.g\.dart|\bpart\b|\bgenerated\b|\boutput\b))[^\n])*'
                  r'(?:\.g\.dart|\bpart\b|\bgenerated\b|\boutput\b)[^\n]*'
                  r'(?:\bmissing\b|\bnot\s+found\b|does\s+not\s+exist)|'
                  r'(?:^|\n)(?:(?!(?:\bmissing\b|\bnot\s+found\b|'
                  r'\b(?:cannot|can\s+not|could\s+not)\s+find\b))[^\n])*'
                  r'(?:\bmissing\b|\bnot\s+found\b|'
                  r'\b(?:cannot|can\s+not|could\s+not)\s+find\b)[^\n]*'
                  r'(?:\.g\.dart|\bpart\b|\bgenerated\b|\boutput\b)|'
                  r'\bout[\s-]+of[\s-]+(?:date|sync)\b|'
                  r'\bnot[\s-]+(?:up[\s-]+to[\s-]+date|in[\s-]+sync)\b|'
                  r'(?:^|\n)(?:(?!(?:\.g\.dart|\bgenerated\b|\boutput\b|\bcontent\b))[^\n])*'
                  r'(?:\.g\.dart|\bgenerated\b|\boutput\b|\bcontent\b)[^\n]*'
                  r'\bdoes\s+not\s+match\b|'
                  r'(?:^|\n)(?:(?!\bdoes\s+not\s+match\b)[^\n])*'
                  r'\bdoes\s+not\s+match\b[^\n]*'
                  r'(?:\.g\.dart|\bgenerated\b|\bexpected\s+(?:output|content|code)\b|\boutput\b)|'
                  r'\bstale\b|\bdiffers?\b|\bmismatch\b|'
                  r'\bmodified\b|\bchanged\b|'
                  r'\bneeds?\s+(?:to\s+be\s+)?(?:(?:re)?generat|updat)|'
                  r'\bwould\s+(?:be\s+)?(?:creat|writ|overwrit|updat|(?:re)?generat)',
                  caseSensitive: false,
                ),
              ),
              reason:
                  'Expected missing/out-of-date diagnostic from --check:\n'
                  '$checkMissingDiag',
            );

            // Step 2: Generate in place -> exits 0 and writes lib/s.g.dart.
            final gen1 = await E2eWorkspacePaths.runRe2dartCli(
              ['lib'],
              workingDirectory: packageDir.path,
            );
            expect(
              gen1.succeeded,
              isTrue,
              reason:
                  'CLI generation failed:\n'
                  'stdout:\n${gen1.stdout}\nstderr:\n${gen1.stderr}',
            );
            expect(gFile.existsSync(), isTrue);

            // Step 3: --check exits 0 and generated file passes dart format.
            final checkFresh = await E2eWorkspacePaths.runRe2dartCli(
              ['--check', 'lib'],
              workingDirectory: packageDir.path,
            );
            expect(
              checkFresh.succeeded,
              isTrue,
              reason:
                  'CLI --check after fresh generation failed:\n'
                  'stdout:\n${checkFresh.stdout}\nstderr:\n${checkFresh.stderr}',
            );
            await _expectFileDartFormatted(packageDir, 'lib/s.g.dart');

            // Step 4: Tamper lib/s.g.dart -> --check exits non-zero.
            final original = await gFile.readAsString();
            await gFile.writeAsString('$original\n// tampered\n');
            final checkStale = await E2eWorkspacePaths.runRe2dartCli(
              ['--check', 'lib'],
              workingDirectory: packageDir.path,
            );
            final checkStaleDiag = _expectCliFailed(
              checkStale,
              'T2-24.2 Step 4 (stale lib/s.g.dart)',
            );
            expect(
              checkStaleDiag,
              matches(
                RegExp(
                  r'\bout[\s-]+of[\s-]+(?:date|sync)\b|'
                  r'\bnot[\s-]+(?:up[\s-]+to[\s-]+date|in[\s-]+sync)\b|'
                  r'(?:^|\n)(?:(?!(?:\.g\.dart|\bgenerated\b|\boutput\b|\bcontent\b))[^\n])*'
                  r'(?:\.g\.dart|\bgenerated\b|\boutput\b|\bcontent\b)[^\n]*'
                  r'\bdoes\s+not\s+match\b|'
                  r'(?:^|\n)(?:(?!\bdoes\s+not\s+match\b)[^\n])*'
                  r'\bdoes\s+not\s+match\b[^\n]*'
                  r'(?:\.g\.dart|\bgenerated\b|\bexpected\s+(?:output|content|code)\b|\boutput\b)|'
                  r'\bstale\b|\bdiffers?\b|\bmismatch\b|'
                  r'\bmodified\b|\bchanged\b|'
                  r'\bneeds?\s+(?:to\s+be\s+)?(?:(?:re)?generat|updat)|'
                  r'\bwould\s+(?:be\s+)?(?:creat|writ|overwrit|updat|(?:re)?generat)',
                  caseSensitive: false,
                ),
              ),
              reason:
                  'Expected stale/out-of-date diagnostic from --check:\n'
                  '$checkStaleDiag',
            );

            // Step 5: Regenerate -> --check exits 0, tamper removed & formatted.
            final gen2 = await E2eWorkspacePaths.runRe2dartCli(
              ['lib'],
              workingDirectory: packageDir.path,
            );
            expect(
              gen2.succeeded,
              isTrue,
              reason:
                  'CLI regeneration failed:\n'
                  'stdout:\n${gen2.stdout}\nstderr:\n${gen2.stderr}',
            );
            final checkRestored = await E2eWorkspacePaths.runRe2dartCli(
              ['--check', 'lib'],
              workingDirectory: packageDir.path,
            );
            expect(
              checkRestored.succeeded,
              isTrue,
              reason:
                  'CLI --check after regeneration failed:\n'
                  'stdout:\n${checkRestored.stdout}\n'
                  'stderr:\n${checkRestored.stderr}',
            );
            final restored = await gFile.readAsString();
            expect(restored, isNot(contains('// tampered')));
            expect(restored, original);
            await _expectFileDartFormatted(packageDir, 'lib/s.g.dart');
          },
        );
      },
    );

    test(
      'T2-24.3: re2dart compile --pattern=... emits valid json, dot, mermaid (with punctuation escaping) & table outputs',
      () async {
        const numPattern = r'(?<num>[0-9]+(?:\.[0-9]+)?)';
        for (final mode in const ['json', 'dot', 'mermaid', 'table']) {
          final res = await E2eWorkspacePaths.runRe2dartCli([
            'compile',
            '--pattern=$numPattern',
            '--mode=$mode',
          ]);
          expect(
            res.succeeded,
            isTrue,
            reason:
                'CLI --pattern --mode=$mode failed:\n'
                'stdout:\n${res.stdout}\nstderr:\n${res.stderr}',
          );
          switch (mode) {
            case 'json':
              expectValidScannerIrJson(res.stdout, expectedRuleCount: 1);
              final m = interpretJsonIrString(res.stdout, '12.5x', 0);
              expect(m, isNotNull);
              expect(m!.start, 0);
              expect(m.end, 4);
              expect(m.namedCaptures['num'], (0, 4));
            case 'dot':
              expectValidDotGraph(res.stdout);
            case 'mermaid':
              expectValidMermaidDiagram(res.stdout);
            case 'table':
              expect(res.stdout, contains('ScannerTable'));
              expectSurrogateSafe15BitDartTables(res.stdout);
          }
        }

        // Punctuation-escaping stress pattern for dot & mermaid visualizations.
        const punctPattern = r'["\\:;<>\(\)]+';
        final dotPunct = await E2eWorkspacePaths.runRe2dartCli([
          'compile',
          '--pattern=$punctPattern',
          '--mode=dot',
        ]);
        expect(
          dotPunct.succeeded,
          isTrue,
          reason:
              'CLI --pattern punctuation --mode=dot failed:\n'
              'stdout:\n${dotPunct.stdout}\nstderr:\n${dotPunct.stderr}',
        );
        expectValidDotGraph(dotPunct.stdout);

        final mermaidPunct = await E2eWorkspacePaths.runRe2dartCli([
          'compile',
          '--pattern=$punctPattern',
          '--mode=mermaid',
        ]);
        expect(
          mermaidPunct.succeeded,
          isTrue,
          reason:
              'CLI --pattern punctuation --mode=mermaid failed:\n'
              'stdout:\n${mermaidPunct.stdout}\nstderr:\n${mermaidPunct.stderr}',
        );
        expectValidMermaidDiagram(mermaidPunct.stdout);
      },
    );

    test(
      'T2-24.4: re2dart compile <rules.json> compiles JSON rule-spec file across json, dot, mermaid & table modes',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          're2dart_e2e_rules_json_',
        );
        try {
          final rulesFile = File(p.join(tempDir.path, 'rules.json'));
          await rulesFile.writeAsString(
            jsonEncode(<String, Object?>{
              'unicode': true,
              'matchPolicy': 'longestMatch',
              'rules': <Map<String, Object?>>[
                <String, Object?>{'name': 'kwIf', 'string': 'if'},
                <String, Object?>{'name': 'ident', 'pattern': '[a-z]+'},
                <String, Object?>{'name': 'ws', 'pattern': r'[ \t\r\n]+'},
              ],
            }),
          );

          for (final mode in const ['json', 'dot', 'mermaid', 'table']) {
            final res = await E2eWorkspacePaths.runRe2dartCli(
              ['compile', rulesFile.path, '--mode=$mode'],
              workingDirectory: tempDir.path,
            );
            expect(
              res.succeeded,
              isTrue,
              reason:
                  'CLI compile rules.json --mode=$mode failed:\n'
                  'stdout:\n${res.stdout}\nstderr:\n${res.stderr}',
            );
            switch (mode) {
              case 'json':
                expectValidScannerIrJson(res.stdout, expectedRuleCount: 3);
                final mKw = interpretJsonIrString(res.stdout, 'if ', 0);
                expect(mKw, isNotNull);
                expect(mKw!.ruleId, 0);
                expect(mKw.end, 2);
                final mId = interpretJsonIrString(res.stdout, 'iffy', 0);
                expect(mId, isNotNull);
                expect(mId!.ruleId, 1);
                expect(mId.end, 4);
              case 'dot':
                expectValidDotGraph(res.stdout);
              case 'mermaid':
                expectValidMermaidDiagram(res.stdout);
              case 'table':
                expect(res.stdout, contains('ScannerTable'));
                expectSurrogateSafe15BitDartTables(res.stdout);
            }
          }
        } finally {
          if (tempDir.existsSync()) {
            await tempDir.delete(recursive: true);
          }
        }
      },
    );

    test(
      'T2-24.5: CLI exits non-zero with diagnostic text on invalid flags, unknown mode/strategy/layout & missing input/file',
      () async {
        // Anti-bypass preflight: fail loudly if bin/re2dart.dart is missing or
        // broken rather than letting missing-binary exit 255 pass vacuously.
        await _expectCliOperationalPreflight();

        final missingPath = p.join(
          Directory.systemTemp.path,
          're2dart_nonexistent_missing_999999.dart',
        );
        final unknownFlagRe = RegExp(
          r'\bunknown-flag-xyz\b|'
          r'\b(?:unknown|unrecognized|invalid|unsupported|unexpected)\s+'
          r'(?:(?:cli|command[- ]line)\s+)?(?:option|flag)\b|'
          r'\bcould\s+not\s+find\s+an\s+option\b',
          caseSensitive: false,
        );
        const missingFileMidErr =
            r'(?:(?:[:\-–—][^\S\n]*|\b(?:file|path|input)[^\S\n]+)'
            r'(?:(?:(?:is|was)\s+)?not\s+found|'
            r"does(?:n't|\s+not)\s+exist)\b|"
            r'\bno\s+such\s+file\b|'
            r'\b(?:PathNotFoundException|FileSystemException)\b)';
        final invalidInvocations = <(String, List<String>, RegExp)>[
          ('unknown top-level flag', ['--unknown-flag-xyz'], unknownFlagRe),
          (
            'unknown compile flag',
            ['compile', '--unknown-flag-xyz'],
            unknownFlagRe,
          ),
          (
            'unknown mode',
            ['compile', '--pattern=[a-z]+', '--mode=bogus_mode_xyz'],
            RegExp(
              r'\bbogus_mode_xyz\b|'
              r'\b(?:invalid|unknown|unsupported|unrecognized|not\s+an?\s+allowed\s+value)\b'
              r'(?:(?:\s*[:=]\s*|\s+(?=\S))(?:a\s+|an\s+|the\s+)?(?:'
              r'builder|build\.yaml|cli|scanner|output|compile|compiler|emission|'
              r'option|flag|value|config|configuration|setting|for|of'
              r')\b){0,5}(?:\s*[:=]\s*|\s+(?=\S))(?:a\s+|an\s+|the\s+)?'
              r'''['"`]?(?:--)?\bmode\b(?!\s*:\s*ScannerMode\.)|'''
              r'\b(?:allowed|valid|supported)\s+modes\b|'
              r'(?:^|\n)(?:(?!(?<!\b(?:unicode|multiline|jit|debug|strict|legacy|'
              r'verbose|quiet|watch|check)\s)\bmode\b(?!\s*:\s*ScannerMode\.))[^\n])*'
              r'(?<!\b(?:unicode|multiline|jit|debug|strict|legacy|verbose|quiet|watch|check)\s)'
              r'\bmode\b(?!\s*:\s*ScannerMode\.)[^\n]*'
              r'(?:\b(?:invalid|unknown|unsupported|unrecognized)\b|'
              r'\bnot\s+(?:an?\s+allowed\s+value|(?:a\s+)?(?:valid|supported|recognized))\b|'
              r'\b(?:allowed|valid|supported)\s+(?:values?|modes?|options?)\b|'
              r'\bexpected\s+one\s+of\b|'
              r'''\bmust\s+be\s+(?:one\s+of\b|in\b|['"`]?(?:code|table|regexp|json|dot|mermaid)\b))''',
              caseSensitive: false,
            ),
          ),
          (
            'unknown code-strategy',
            [
              'compile',
              '--pattern=[a-z]+',
              '--mode=code',
              '--code-strategy=bogus_strategy_xyz',
            ],
            RegExp(
              r'\bbogus_strategy_xyz\b|'
              r'\b(?:invalid|unknown|unsupported|unrecognized|not\s+an?\s+allowed\s+value)\b'
              r'(?:(?:\s*[:=]\s*|\s+(?=\S))(?:a\s+|an\s+|the\s+)?(?:'
              r'cli|scanner|output|compile|compiler|emission|code|'
              r'option|flag|value|config|configuration|setting|for|of'
              r')\b){0,5}(?:\s*[:=]\s*|\s+(?=\S))(?:a\s+|an\s+|the\s+)?'
              r'''['"`]?(?:--)?\b(?:code[- ]?strategy|strategy)\b|'''
              r'\b(?:allowed|valid|supported)\s+(?:code[- ]?)?strategies\b|'
              r'(?:^|\n)(?:(?!\b(?:code[- ]?strategy|strategy)\b)[^\n])*'
              r'\b(?:code[- ]?strategy|strategy)\b[^\n]*'
              r'(?:\b(?:invalid|unknown|unsupported|unrecognized)\b|'
              r'\bnot\s+(?:an?\s+allowed\s+value|(?:a\s+)?(?:valid|supported|recognized))\b|'
              r'\b(?:allowed|valid|supported)\s+(?:values?|strateg(?:y|ies)|options?)\b|'
              r'\bexpected\s+one\s+of\b|'
              r'''\bmust\s+be\s+(?:one\s+of\b|in\b|['"`]?(?:loopSwitch|nestedIfs|classSwitch|stateFunctions)\b))''',
              caseSensitive: false,
            ),
          ),
          (
            'unknown table-layout',
            [
              'compile',
              '--pattern=[a-z]+',
              '--mode=table',
              '--table-layout=bogus_layout_xyz',
            ],
            RegExp(
              r'\bbogus_layout_xyz\b|'
              r'\b(?:invalid|unknown|unsupported|unrecognized|not\s+an?\s+allowed\s+value)\b'
              r'(?:(?:\s*[:=]\s*|\s+(?=\S))(?:a\s+|an\s+|the\s+)?(?:'
              r'cli|scanner|output|compile|compiler|emission|table|'
              r'option|flag|value|config|configuration|setting|for|of'
              r')\b){0,5}(?:\s*[:=]\s*|\s+(?=\S))(?:a\s+|an\s+|the\s+)?'
              r'''['"`]?(?:--)?\b(?:table[- ]?layout|layout)\b|'''
              r'\b(?:allowed|valid|supported)\s+(?:table[- ]?)?layouts\b|'
              r'(?:^|\n)(?:(?!(?<!\bbuild\.yaml\s)\b(?:table[- ]?layout|layout)\b)[^\n])*'
              r'(?<!\bbuild\.yaml\s)\b(?:table[- ]?layout|layout)\b[^\n]*'
              r'(?:\b(?:invalid|unknown|unsupported|unrecognized)\b|'
              r'\bnot\s+(?:an?\s+allowed\s+value|(?:a\s+)?(?:valid|supported|recognized))\b|'
              r'\b(?:allowed|valid|supported)\s+(?:values?|layouts?|options?)\b|'
              r'\bexpected\s+one\s+of\b|'
              r'''\bmust\s+be\s+(?:one\s+of\b|in\b|['"`]?(?:auto|equivalenceStride|rowDisplacement)\b))''',
              caseSensitive: false,
            ),
          ),
          (
            'missing input file',
            ['compile', missingPath, '--mode=json'],
            RegExp(
              r'''re2dart_nonexistent_missing_999999\.dart['"`]?'''
              r'(?:'
              r'\s*(?:[:(\-–—,]\s*)?(?:(?:file|path)\s+)?(?:(?:is|was)\s+)?not\s+found\b|'
              r'\s*(?:(?:is|appears\s+to\s+be)\s+|[:(\-–—]\s*)(?:missing|non[- ]?existent)'
              r'(?=\s*(?:[.!)\r\n]|$|(?:(?:on|from)\s+disk|or\s+(?:unreadable|inaccessible))\b))'
              r')|'
              r'(?:^|\n)(?:(?!re2dart_nonexistent_missing_999999\.dart)[^\n])*'
              r're2dart_nonexistent_missing_999999\.dart[^\n]*(?:'
              r"does(?:n't|\s+not)\s+exist\b|"
              r'\bno\s+such\s+file\b|'
              r"\b(?:cannot|can\s+not|can't|could\s+not|couldn't)\s+be\s+"
              r'(?:found|opened|read|located|accessed)\b|'
              r"\b(?:cannot|can\s+not|can't|could\s+not|couldn't|unable\s+to|failed\s+to)\s+"
              r'(?:open|read|access)\b|'
              r'\b(?:PathNotFoundException|FileSystemException)\b'
              r')|'
              r'(?:^|\n)[^\S\n]*(?:(?:(?:is|was)\s+)?not\s+found|'
              r"does(?:n't|\s+not)\s+exist)\b[^\n]*"
              r're2dart_nonexistent_missing_999999\.dart|'
              '(?:^|\\n)(?:(?!$missingFileMidErr)[^\\n])*$missingFileMidErr[^\\n]*'
              r're2dart_nonexistent_missing_999999\.dart|'
              r'(?:'
              r"\b(?:cannot|can\s+not|can't|could\s+not|couldn't|unable\s+to|failed\s+to)\s+"
              r'(?:open|read|find|locate|access)\s+'
              r'(?:(?:the\s+)?(?:(?:scanner|dart|json)\s+)?'
              r'(?:(?:input|source|target)(?:\s+(?:file|path))?|file|path)\b'
              r'(?:\s*,\s*path\s*=\s*|\s+(?:path\s*=\s*|\bat(?:\s+path)?\b\s*)|'
              r'\s*[:=]\s*|\s+(?=\S)))?'
              r'''(?:['"`][^'"`\n]*|[^\s'"`\n]*)|'''
              r'\b(?:missing|non[- ]?existent)(?:\s*[:=]\s*|\s+(?=\S)(?:(?:the\s+)?'
              r'(?:(?:scanner|dart|json)\s+)?'
              r'(?:(?:input|source|target)(?:\s+(?:file|path))?|file|path)\b'
              r'(?:\s+(?:\bat(?:\s+path)?\b|[:=])|\s*[:=])?\s*)?)'
              r'''(?:['"`][^'"`\n]*|[^\s'"`\n]*)'''
              r')re2dart_nonexistent_missing_999999\.dart|'
              r'\binput\s+file(?:\s*[:\-–—]\s*|\s+)(?:'
              r'(?:(?:is|was)\s+)?not\s+found\b|'
              r"does(?:n't|\s+not)\s+exist\b|"
              r'no\s+such\s+file\b|'
              r"(?:cannot|can\s+not|can't|could\s+not|couldn't)\s+be\s+"
              r'(?:found|opened|read|located|accessed)\b|'
              r"(?:cannot|can\s+not|can't|could\s+not|couldn't|unable\s+to|failed\s+to)\s+"
              r'(?:open|read|find|locate|access)\b|'
              r'(?:is\s+)?(?:missing|non[- ]?existent)'
              r'(?=\s*(?:[.!)\r\n]|$|(?:(?:on|from)\s+disk|or\s+(?:unreadable|inaccessible))\b))'
              r')|'
              r'\b(?:missing|non[- ]?existent|'
              r"(?:cannot|can\s+not|can't|could\s+not|couldn't|unable\s+to|failed\s+to)\s+"
              r'(?:open|read|find|locate|access))'
              r'\s+(?:the\s+)?input\s+file(?=\s*(?:[.!:\-(\r\n]|$))',
              caseSensitive: false,
            ),
          ),
          (
            'missing input args',
            ['compile', '--mode=json'],
            RegExp(
              r'\bmissing\s+(?:an?\s+|required\s+|positional\s+|command[- ]line\s+){0,3}'
              r'(?:(?:dart|json|scanner|target|positional)(?:\s+(?:or\s+)?|\s*/\s*)){0,3}'
              r'<?(?:(?:input|source)\s+(?:files?|paths?|arguments?)|'
              r'inputs?(?!\s+(?:files?|paths?|arguments?)\b)|'
              r'files?|paths?|patterns?|arguments?|--pattern)\b'
              r'(?!\s+(?:field|key|propert(?:y|ies)|entr(?:y|ies)|declaration|handle|header)s?\b|'
              r'''\s+(?:for\s+--|on\s+@|after\s+|['"`])|:\s*(?:['"`]|[./\\]))|'''
              r'\b(?:requires?|expects?|needs?|specify|provide|supply|pass)\s+'
              r'(?:either\s+)?(?:an?\s+|at\s+least\s+one\s+|one\s+or\s+more\s+)?'
              r'(?:(?:dart|json|scanner|target|positional)(?:\s+(?:or\s+)?|\s*/\s*)){0,3}'
              r'<?(?:(?:input|source)\s+(?:files?|paths?|arguments?)|'
              r'inputs?(?!\s+(?:files?|paths?|arguments?)\b)|'
              r'files?|paths?|patterns?|arguments?|--pattern)\b'
              r'(?!\s+(?:field|key|propert(?:y|ies)|entr(?:y|ies)|declaration|handle|header)s?\b)|'
              r'\bexpected\s+(?:either\s+)?(?:an?\s+|at\s+least\s+one\s+|one\s+or\s+more\s+)?'
              r'(?:(?:dart|json|scanner|target|positional)(?:\s+(?:or\s+)?|\s*/\s*)){0,3}'
              r'<?(?:(?:input|source)\s+(?:files?|paths?|arguments?)|'
              r'inputs?(?!\s+(?:files?|paths?|arguments?)\b)|'
              r'files?|paths?|patterns?|arguments?|--pattern)\b'
              r'(?!\s+(?:field|key|propert(?:y|ies)|entr(?:y|ies)|declaration|handle|header)s?\b|'
              r'\s+after\s+)|'
              r'\b(?:inputs?|files?|(?<!\b(?:output|config|package|build)\s)paths?|'
              r'patterns?|arguments?)\s+(?:'
              r'(?:is|are)\s+(?:required|expected)\b|'
              r'required(?=\s*(?:[.!:,;\r\n]|$))|'
              r'(?:is|are)\s+missing(?=\s*(?:[.!)\r\n]|$))|'
              r'must\s+be\s+(?:specified|provided|given)\b|'
              r'(?:(?:is|are|was|were)\s+)?not\s+(?:specified|provided|given)\b'
              r')|'
              r'\bno\s+(?:positional\s+|command[- ]line\s+)?'
              r'(?:(?:input|source)\s+(?:files?|paths?|arguments?)|'
              r'inputs?|files?|paths?|patterns?|arguments?)'
              r'(?:\s+(?:or|and)\s+(?:an?\s+)?'
              r'(?:(?:input|source)\s+(?:files?|paths?|arguments?)|'
              r'inputs?|files?|paths?|patterns?|arguments?|--pattern)){0,3}'
              r'(?:\s+(?:(?:was|were)\s+)?'
              r'(?:specified|provided|given|found(?!\s+(?:at|in)\b))\b|'
              r'\s+to\s+compile\b|\s*(?:$|[.!:,;\r\n]))|'
              r'(?:missing|or)\s+(?:an?\s+)?--pattern\b|'
              r'--pattern\s+(?:(?:is\s+)?required|must\s+be\s+(?:specified|provided)|or\b)|'
              r'(?:^|\n)(?:(?!\busage:)[^\n])*\busage:(?:[ \t]*\r?\n)?[^\n]*\bcompile\b|'
              r'\b(?:too\s+few|not\s+enough)\s+arguments?\b|'
              r'\bnothing\s+to\s+compile\b',
              caseSensitive: false,
            ),
          ),
        ];

        for (final (label, args, expectedDiag) in invalidInvocations) {
          final res = await E2eWorkspacePaths.runRe2dartCli(args);
          final combined = _expectCliFailed(res, 'T2-24.5 $label ($args)');
          expect(
            combined,
            matches(expectedDiag),
            reason:
                'Expected case-specific diagnostic for "$label" ($args), '
                'got:\n$combined',
          );
        }
      },
    );

    test(
      'T2-24.6: re2dart compile exits non-zero with diagnostics on non-regular regexes and shadowed rules (.dart & .json)',
      () async {
        // Anti-bypass preflight: ensure bin/re2dart.dart exists and compiles a
        // valid pattern before asserting negative CLI diagnostics.
        await _expectCliOperationalPreflight();

        // Non-regular regexes via --pattern.
        const badPatterns = <(String, String, String)>[
          (
            'backreference',
            r'(a)\1',
            r'back[- ]?ref|non[- ]?regular|regular\s+subset|'
                r'\bunsupported\s+(?:regex|pattern|syntax|construct|'
                r'escape(?!\s+in\s+(?:unicode|multiline|legacy)\s+mode\b)|'
                r'(?:zero[- ]?width\s+)?assertion)|'
                r'(?:^|\n)(?:(?!(?<!--)(?<!\bconstructor\s)'
                r'\b(?:regex|pattern(?!\s+capture\s+type\b)|syntax|construct|'
                r'escape|assertion)\b)[^\n])*'
                r'(?<!--)(?<!\bconstructor\s)'
                r'\b(?:regex|pattern(?!\s+capture\s+type\b)|syntax|construct|'
                r'escape|assertion)\b[^\n]*\bnot\s+supported\b',
          ),
          (
            'lookbehind',
            r'(?<=a)b',
            r'look[- ]?behind|non[- ]?regular|regular\s+subset|'
                r'\bunsupported\s+(?:regex|pattern|syntax|construct|'
                r'escape(?!\s+in\s+(?:unicode|multiline|legacy)\s+mode\b)|'
                r'(?:zero[- ]?width\s+)?assertion)|'
                r'(?:^|\n)(?:(?!(?<!--)(?<!\bconstructor\s)'
                r'\b(?:regex|pattern(?!\s+capture\s+type\b)|syntax|construct|'
                r'escape|assertion)\b)[^\n])*'
                r'(?<!--)(?<!\bconstructor\s)'
                r'\b(?:regex|pattern(?!\s+capture\s+type\b)|syntax|construct|'
                r'escape|assertion)\b[^\n]*\bnot\s+supported\b',
          ),
          (
            'negative lookahead',
            r'a(?!b)',
            r'(?:negative\s+)?look[- ]?ahead|non[- ]?regular|regular\s+subset|'
                r'\bunsupported\s+(?:regex|pattern|syntax|construct|'
                r'escape(?!\s+in\s+(?:unicode|multiline|legacy)\s+mode\b)|'
                r'(?:zero[- ]?width\s+)?assertion)|'
                r'(?:^|\n)(?:(?!(?<!--)(?<!\bconstructor\s)'
                r'\b(?:regex|pattern(?!\s+capture\s+type\b)|syntax|construct|'
                r'escape|assertion)\b)[^\n])*'
                r'(?<!--)(?<!\bconstructor\s)'
                r'\b(?:regex|pattern(?!\s+capture\s+type\b)|syntax|construct|'
                r'escape|assertion)\b[^\n]*\bnot\s+supported\b',
          ),
        ];

        for (final (label, pat, diagRegex) in badPatterns) {
          final res = await E2eWorkspacePaths.runRe2dartCli([
            'compile',
            '--pattern=$pat',
            '--mode=json',
          ]);
          final combined = _expectCliFailed(res, 'T2-24.6 $label ($pat)');
          expect(
            combined,
            matches(RegExp(diagRegex, caseSensitive: false)),
            reason: 'Missing diagnostic for $label:\n$combined',
          );
        }

        // Shadowed rules in both .dart and .json inputs (neutral filenames &
        // class names with zero diagnostic-keyword overlap).
        await _withTempRe2dartPackage(
          files: {
            'lib/rule_order_scanner.dart': r'''
import 'package:re2dart/re2dart.dart';

part 'rule_order_scanner.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class RuleOrderCliScanner extends Scanner<String> {
  factory RuleOrderCliScanner(String source, {Uri? sourceUrl}) =
      _$RuleOrderCliScanner;
  RuleOrderCliScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'[a-z]+')
  String _id() => match.text;

  @ScanRule.string('if')
  String _kwIf() => 'IF';
}
''',
            'rule_order_rules.json': jsonEncode(<String, Object?>{
              'unicode': true,
              'matchPolicy': 'longestMatch',
              'rules': <Map<String, Object?>>[
                <String, Object?>{'name': 'ident', 'pattern': '[a-z]+'},
                <String, Object?>{'name': 'kwIf', 'string': 'if'},
              ],
            }),
          },
          body: (packageDir) async {
            final dartRes = await E2eWorkspacePaths.runRe2dartCli(
              ['compile', 'lib/rule_order_scanner.dart', '--mode=code'],
              workingDirectory: packageDir.path,
            );
            final dartCombined = _expectCliFailed(
              dartRes,
              'T2-24.6 .dart shadowed rules',
            );
            expect(
              dartCombined,
              matches(_shadowedRulePattern),
              reason:
                  'Expected shadowing diagnostic for .dart input:\n'
                  '$dartCombined',
            );

            final jsonRes = await E2eWorkspacePaths.runRe2dartCli(
              ['compile', 'rule_order_rules.json', '--mode=json'],
              workingDirectory: packageDir.path,
            );
            final jsonCombined = _expectCliFailed(
              jsonRes,
              'T2-24.6 .json shadowed rules',
            );
            expect(
              jsonCombined,
              matches(_shadowedRulePattern),
              reason:
                  'Expected shadowing diagnostic for .json input:\n'
                  '$jsonCombined',
            );
          },
        );
      },
    );

    test(
      'T2-24.7: build.yaml invalid mode: bogus_mode option fails build_runner cleanly',
      () async {
        final result = await _runNegativeScannerBuild(
          cliScannerSource,
          fileName: 's.dart',
          buildYamlContent: '''
targets:
  \$default:
    builders:
      re2dart:
        options:
          mode: bogus_mode
''',
        );
        final diag = _expectTempBuildFailed(
          result,
          'T2-24.7 build.yaml bogus_mode',
        );
        expect(
          diag,
          matches(
            RegExp(
              r'\bbogus_mode\b|'
              r'\b(?:invalid|unknown|unsupported|unrecognized|not\s+an?\s+allowed\s+value)\b'
              r'(?:(?:\s*[:=]\s*|\s+(?=\S))(?:a\s+|an\s+|the\s+)?(?:'
              r'builder|build\.yaml|cli|scanner|output|compile|compiler|emission|'
              r'option|flag|value|config|configuration|setting|for|of'
              r')\b){0,5}(?:\s*[:=]\s*|\s+(?=\S))(?:a\s+|an\s+|the\s+)?'
              r'''['"`]?(?:--)?\bmode\b(?!\s*:\s*ScannerMode\.)|'''
              r'\b(?:allowed|valid|supported)\s+modes\b|'
              r'(?:^|\n)(?:(?!(?<!\b(?:unicode|multiline|jit|debug|strict|legacy|'
              r'verbose|quiet|watch|check)\s)\bmode\b(?!\s*:\s*ScannerMode\.))[^\n])*'
              r'(?<!\b(?:unicode|multiline|jit|debug|strict|legacy|verbose|quiet|watch|check)\s)'
              r'\bmode\b(?!\s*:\s*ScannerMode\.)[^\n]*'
              r'(?:\b(?:invalid|unknown|unsupported|unrecognized)\b|'
              r'\bnot\s+(?:an?\s+allowed\s+value|(?:a\s+)?(?:valid|supported|recognized))\b|'
              r'\b(?:allowed|valid|supported)\s+(?:values?|modes?|options?)\b|'
              r'\bexpected\s+one\s+of\b|'
              r'''\bmust\s+be\s+(?:one\s+of\b|in\b|['"`]?(?:code|table|regexp)\b))''',
              caseSensitive: false,
            ),
          ),
        );
      },
    );
  });
}
