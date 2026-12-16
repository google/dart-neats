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

import 'package:build/build.dart';
import 'package:build_test/build_test.dart';
import 'package:path/path.dart' as p;
import 'package:re2dart/builder.dart';
import 'package:re2dart/compiler.dart';
import 'package:re2dart/src/codegen/cli_runner.dart';
import 'package:re2dart/src/codegen/format_dart.dart';
import 'package:source_gen/builder.dart';
import 'package:test/test.dart';

Future<({TestBuilderResult result, TestReaderWriter rw, List<String> logs})>
_runBuilder(
  Map<String, String> inputs, {
  Map<String, Object?> options = const <String, Object?>{},
}) async {
  final rw = TestReaderWriter(rootPackage: 'test_pkg');
  await rw.testing.loadIsolateSources();
  final logs = <String>[];
  Builder factoryFn(BuilderOptions _) =>
      re2dartBuilder(BuilderOptions(options));

  final result = await testBuilderFactories(
    <Builder Function(BuilderOptions)>[factoryFn, combiningBuilder],
    inputs,
    readerWriter: rw,
    visibleOutputBuilderFactories: <Builder Function(BuilderOptions)>{
      combiningBuilder,
    },
    onLog: (r) => logs.add('${r.level.name}: ${r.message}'),
  );
  return (result: result, rw: rw, logs: logs);
}

String _readAsset(TestReaderWriter rw, [String path = 'lib/s.g.dart']) =>
    rw.testing.readString(AssetId('test_pkg', path));

Future<void> _expectBuildFailure(
  Map<String, String> inputs,
  List<Pattern> expectedSubstrings,
) async {
  final (:result, rw: _, :logs) = await _runBuilder(inputs);
  expect(
    result.succeeded,
    isFalse,
    reason: 'Expected build to fail, but it succeeded!',
  );
  final combined = '${result.errors.join('\n')}\n${logs.join('\n')}';
  for (final sub in expectedSubstrings) {
    expect(combined, contains(sub));
  }
}

Future<({int exitCode, String stdout, String stderr})> _invokeCli(
  List<String> args, {
  required String workingDirectory,
}) async {
  final outBuf = StringBuffer();
  final errBuf = StringBuffer();
  final code = await runRe2dartCli(
    args,
    out: outBuf,
    err: errBuf,
    workingDirectory: workingDirectory,
  );
  return (
    exitCode: code,
    stdout: outBuf.toString(),
    stderr: errBuf.toString(),
  );
}

Future<void> _writeTempPackageEnv(Directory dir) async {
  final pkgConfigUri = await Isolate.packageConfig;
  expect(pkgConfigUri, isNotNull);
  final srcCfgFile = File.fromUri(pkgConfigUri!);
  final decoded =
      jsonDecode(srcCfgFile.readAsStringSync()) as Map<String, Object?>;
  final baseDirUri = srcCfgFile.parent.uri;
  final packages = <Object?>[];
  for (final raw in decoded['packages'] as List<Object?>) {
    final map = Map<String, Object?>.of(raw as Map<String, Object?>);
    if (map['name'] == 'adv_pkg') continue;
    final rootUri = Uri.parse(map['rootUri'] as String);
    if (!rootUri.hasScheme) {
      map['rootUri'] = baseDirUri.resolveUri(rootUri).toString();
    }
    packages.add(map);
  }
  packages.add(<String, Object?>{
    'name': 'adv_pkg',
    'rootUri': '../',
    'packageUri': 'lib/',
    'languageVersion': '3.11',
  });
  decoded['packages'] = packages;

  final dtDir = Directory(p.join(dir.path, '.dart_tool'))
    ..createSync(recursive: true);
  File(
    p.join(dtDir.path, 'package_config.json'),
  ).writeAsStringSync(const JsonEncoder.withIndent('  ').convert(decoded));
  File(p.join(dir.path, 'analysis_options.yaml')).writeAsStringSync(
    'include: package:dart_flutter_team_lints/analysis_options.yaml\n',
  );
}

Future<void> _analyzeAndRunTempPkg(
  Map<String, String> relFiles, {
  String? entryRelPath,
}) async {
  final tmp = Directory.systemTemp.createTempSync('re2dart_m4b_adv_');
  try {
    await _writeTempPackageEnv(tmp);
    for (final entry in relFiles.entries) {
      final f = File(p.join(tmp.path, entry.key));
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(entry.value);
    }

    final dartBin = resolveDartExecutable();
    final ana = await Process.run(
      dartBin,
      <String>['analyze', '--fatal-infos'],
      workingDirectory: tmp.path,
    );
    expect(
      ana.exitCode,
      0,
      reason:
          'dart analyze --fatal-infos failed:\n${ana.stdout}\n${ana.stderr}',
    );

    if (entryRelPath != null) {
      final run = await Process.run(
        dartBin,
        <String>['run', p.join(tmp.path, entryRelPath)],
        workingDirectory: tmp.path,
      );
      expect(
        run.exitCode,
        0,
        reason: 'dart run $entryRelPath failed:\n${run.stdout}\n${run.stderr}',
      );
    }
  } finally {
    tmp.deleteSync(recursive: true);
  }
}

void main() {
  final dartBin = resolveDartExecutable();

  group('M4b-BUG-01: @ScanRule on operator declarations', () {
    test('rejects unary, binary, and index operators with @ScanRule', () async {
      for (final (opLabel, opDecl) in <(String, String)>[
        ('~', '@ScanRule(r"~") int operator ~() => 1;'),
        ('+', r'@ScanRule(r"\+(?<x>[0-9]+)") int operator +(int x) => x;'),
        (
          '[]',
          r'@ScanRule(r"\[(?<x>[0-9]+)\]") int operator [](int x) => x;',
        ),
        (
          '[]=',
          r'@ScanRule(r"(?<a>[0-9]+)=(?<b>[0-9]+)") void operator []=(int a, int b) {}',
        ),
      ]) {
        await _expectBuildFailure(
          <String, String>{
            'test_pkg|lib/s.dart':
                '''
import 'package:re2dart/re2dart.dart';
part 's.g.dart';

abstract class OpScanner extends Scanner<int> {
  OpScanner._(super.source);
  $opDecl
}
''',
          },
          <Pattern>['operator', opLabel],
        );
      }
    });
  });

  group('M4b-BUG-02: async, async*, sync*, and Future @ScanRule methods', () {
    test(
      'rejects async void, async Future, async*, sync*, and implicit Future '
      'on Scanner<Object>/Scanner<dynamic>',
      () async {
        for (final (scannerType, ruleDecl, expected) in <(String, String, String)>[
          ('int', r'@ScanRule(r"\s+") void _ws() async {}', 'synchronous'),
          (
            'Object',
            r'@ScanRule(r"[0-9]+") Future<int> _num() async => 1;',
            'synchronous',
          ),
          (
            'Object',
            r'@ScanRule(r"[0-9]+") Stream<int> _num() async* { yield 1; }',
            'synchronous',
          ),
          (
            'Object',
            r'@ScanRule(r"[0-9]+") Iterable<int> _num() sync* { yield 1; }',
            'synchronous',
          ),
          (
            'Object',
            r'@ScanRule(r"[0-9]+") Future<int> _num() => Future<int>.value(1);',
            'Future',
          ),
          (
            'dynamic',
            r'@ScanRule(r"[0-9]+") Future<int> _num() => Future<int>.value(1);',
            'Future',
          ),
        ]) {
          await _expectBuildFailure(
            <String, String>{
              'test_pkg|lib/s.dart':
                  '''
import 'package:re2dart/re2dart.dart';
part 's.g.dart';

abstract class AsyncTestScanner extends Scanner<$scannerType> {
  AsyncTestScanner._(super.source);
  $ruleDecl
  @ScanRule(r'[a-z]+')
  void _word() {}
}
''',
            },
            <Pattern>[expected],
          );
        }
      },
    );

    test(
      'allows synchronous Future<T> token when Scanner<Future<T>> is explicit',
      () async {
        const src = r'''
import 'package:re2dart/re2dart.dart';

part 's.g.dart';

abstract class ExplicitFutureScanner extends Scanner<Future<int>> {
  factory ExplicitFutureScanner(String source) = _$ExplicitFutureScanner;
  ExplicitFutureScanner._(super.source);

  @ScanRule(r'(?<n>[0-9]+)')
  Future<int> _num(int n) => Future<int>.value(n * 2);
}

Future<void> main() async {
  final s = ExplicitFutureScanner('21');
  final f = s.scan();
  if (f == null || await f != 42 || s.scan() != null) {
    throw StateError('Unexpected result');
  }
}
''';
        final (:result, :rw, logs: _) = await _runBuilder(<String, String>{
          'test_pkg|lib/s.dart': src,
        });
        expect(result.succeeded, isTrue, reason: result.errors.join('\n'));
        await _analyzeAndRunTempPkg(
          <String, String>{
            'lib/s.dart': src,
            'lib/s.g.dart': _readAsset(rw),
          },
          entryRelPath: 'lib/s.dart',
        );
      },
    );
  });

  group(
    'M4b-BUG-03: import-prefixed, record, function, and aliased token types',
    () {
      test(
        'preserves import prefixes across classes, generics, records, functions, '
        'and nullable typedefs cleanly under dart analyze --fatal-infos',
        () async {
          const tokSrc = '''
class Token {
  const Token(this.lexeme);
  final String lexeme;
}
''';
          const scanSrc = r'''
import 'dart:async';

import 'package:re2dart/re2dart.dart';

import 'tokens.dart' as tok;

part 's.g.dart';

typedef PrefixedAlias = tok.Token;
typedef MaybeInt = int?;

abstract class DirectPrefixedScanner extends Scanner<tok.Token> {
  factory DirectPrefixedScanner(String source) = _$DirectPrefixedScanner;
  DirectPrefixedScanner._(super.source);

  @ScanRule(r'[a-z]+')
  tok.Token _id() => tok.Token(match.text);
}

abstract class GenericPrefixedScanner extends Scanner<List<tok.Token>> {
  factory GenericPrefixedScanner(String source) = _$GenericPrefixedScanner;
  GenericPrefixedScanner._(super.source);

  @ScanRule(r'[a-z]+')
  List<tok.Token> _id() => <tok.Token>[tok.Token(match.text)];
}

abstract class RecordPrefixedScanner
    extends Scanner<(tok.Token, {int length})> {
  factory RecordPrefixedScanner(String source) = _$RecordPrefixedScanner;
  RecordPrefixedScanner._(super.source);

  @ScanRule(r'[a-z]+')
  (tok.Token, {int length}) _id() =>
      (tok.Token(match.text), length: match.length);
}

abstract class SinglePosRecordScanner extends Scanner<(tok.Token,)> {
  factory SinglePosRecordScanner(String source) = _$SinglePosRecordScanner;
  SinglePosRecordScanner._(super.source);

  @ScanRule(r'[a-z]+')
  (tok.Token,) _id() => (tok.Token(match.text),);
}

abstract class FunctionPrefixedScanner
    extends Scanner<tok.Token Function(String)> {
  factory FunctionPrefixedScanner(String source) = _$FunctionPrefixedScanner;
  FunctionPrefixedScanner._(super.source);

  @ScanRule(r'[a-z]+')
  tok.Token Function(String) _id() {
    final prefix = match.text;
    return (suffix) => tok.Token('$prefix$suffix');
  }
}

abstract class AliasedScanner extends Scanner<PrefixedAlias> {
  factory AliasedScanner(String source) = _$AliasedScanner;
  AliasedScanner._(super.source);

  @ScanRule(r'[a-z]+')
  PrefixedAlias _id() => tok.Token(match.text);
}

abstract class NullableAliasScanner extends Scanner<MaybeInt> {
  factory NullableAliasScanner(String source) = _$NullableAliasScanner;
  NullableAliasScanner._(super.source);

  @ScanRule(r'(?<n>[0-9]+)')
  MaybeInt _num(int n) => n;
}

abstract class FutureOrNullableScanner extends Scanner<FutureOr<int?>> {
  factory FutureOrNullableScanner(String source) = _$FutureOrNullableScanner;
  FutureOrNullableScanner._(super.source);

  @ScanRule(r'(?<n>[0-9]+)')
  int _num(int n) => n;
}

void main() {
  if (DirectPrefixedScanner('abc').scan()?.lexeme != 'abc') {
    throw StateError('DirectPrefixedScanner failed');
  }
  if (GenericPrefixedScanner('xyz').scan()?.single.lexeme != 'xyz') {
    throw StateError('GenericPrefixedScanner failed');
  }
  final rec = RecordPrefixedScanner('hello').scan()!;
  if (rec.$1.lexeme != 'hello' || rec.length != 5) {
    throw StateError('RecordPrefixedScanner failed');
  }
  if (SinglePosRecordScanner('one').scan()?.$1.lexeme != 'one') {
    throw StateError('SinglePosRecordScanner failed');
  }
  final fn = FunctionPrefixedScanner('pre').scan()!;
  if (fn('Post').lexeme != 'prePost') {
    throw StateError('FunctionPrefixedScanner failed');
  }
  if (AliasedScanner('ok').scan()?.lexeme != 'ok') {
    throw StateError('AliasedScanner failed');
  }
  if (NullableAliasScanner('77').scan() != 77) {
    throw StateError('NullableAliasScanner failed');
  }
  if (FutureOrNullableScanner('99').scan() != 99) {
    throw StateError('FutureOrNullableScanner failed');
  }
}
''';

          final (:result, :rw, logs: _) = await _runBuilder(<String, String>{
            'test_pkg|lib/tokens.dart': tokSrc,
            'test_pkg|lib/s.dart': scanSrc,
          });
          expect(result.succeeded, isTrue, reason: result.errors.join('\n'));
          final gDart = _readAsset(rw);
          expect(gDart, contains('tok.Token? scan()'));
          expect(gDart, contains('List<tok.Token>? scan()'));

          await _analyzeAndRunTempPkg(
            <String, String>{
              'lib/tokens.dart': tokSrc,
              'lib/s.dart': scanSrc,
              'lib/s.g.dart': gDart,
            },
            entryRelPath: 'lib/s.dart',
          );
        },
      );

      test(
        'rejects indirect base scanner whose token type is unimported in leaf '
        'library',
        () async {
          await _expectBuildFailure(
            <String, String>{
              'test_pkg|lib/tok.dart': 'class HiddenTok {}\n',
              'test_pkg|lib/mid.dart': '''
import 'package:re2dart/re2dart.dart';
import 'tok.dart';
abstract class MidScanner extends Scanner<HiddenTok> {
  MidScanner(super.source);
}
''',
              'test_pkg|lib/s.dart': '''
import 'package:re2dart/re2dart.dart';
import 'mid.dart';
part 's.g.dart';
abstract class LeafScanner extends MidScanner {
  LeafScanner._(super.source);
  @ScanRule(r'[a-z]+')
  void _skip() {}
}
''',
            },
            <Pattern>['HiddenTok', 'not imported'],
          );
        },
      );
    },
  );

  group('M4b-BUG-04: Null and Never return types & Scanner<Null>', () {
    test(
      'supports Null skip rules, Never throwing rules on Scanner<void> and '
      'Scanner<T>, and Scanner<Null> across all 3 modes cleanly',
      () async {
        const src = r'''
import 'package:re2dart/re2dart.dart';

part 's.g.dart';

abstract class SinkWithNeverScanner extends Scanner<void> {
  factory SinkWithNeverScanner(String source, List<int> out) =
      _$SinkWithNeverScanner;
  SinkWithNeverScanner._(super.source, this.out);

  final List<int> out;

  @ScanRule(r'(?<n>[0-9]+)')
  void _num(int n) {
    out.add(n);
  }

  @ScanRule(r'!')
  Never _bang() => throw const FormatException('bang!');

  @ScanRule(r'\s+')
  void _ws() {}
}

@ScannerConfig(mode: ScannerMode.code)
abstract class CodeNullNeverScanner extends Scanner<int> {
  factory CodeNullNeverScanner(String source) = _$CodeNullNeverScanner;
  CodeNullNeverScanner._(super.source);

  int wsCount = 0;

  @ScanRule(r'\s+')
  Null _ws() {
    wsCount++;
    return null;
  }

  @ScanRule(r'!')
  Never _bang() => throw const FormatException('code-bang');

  @ScanRule(r'(?<n>[0-9]+)')
  int _num(int n) => n;
}

@ScannerConfig(mode: ScannerMode.table)
abstract class TableNullNeverScanner extends Scanner<int> {
  factory TableNullNeverScanner(String source) = _$TableNullNeverScanner;
  TableNullNeverScanner._(super.source);

  @ScanRule(r'\s+')
  Null _ws() => null;

  @ScanRule(r'!')
  Never _bang() => throw const FormatException('table-bang');

  @ScanRule(r'(?<n>[0-9]+)')
  int _num(int n) => n;
}

@ScannerConfig(mode: ScannerMode.regexp)
abstract class RegexpNullNeverScanner extends Scanner<int> {
  factory RegexpNullNeverScanner(String source) = _$RegexpNullNeverScanner;
  RegexpNullNeverScanner._(super.source);

  @ScanRule(r'\s+')
  Null _ws() => null;

  @ScanRule(r'!')
  Never _bang() => throw const FormatException('regexp-bang');

  @ScanRule(r'(?<n>[0-9]+)')
  int _num(int n) => n;
}

abstract class NullTokenScanner extends Scanner<Null> {
  factory NullTokenScanner(String source) = _$NullTokenScanner;
  NullTokenScanner._(super.source);

  int count = 0;

  @ScanRule(r'[a-z]+')
  Null _word() {
    count++;
    return null;
  }

  @ScanRule(r'\s+')
  void _ws() {}
}

void main() {
  final sinkOut = <int>[];
  SinkWithNeverScanner('10 20', sinkOut).scan();
  if (sinkOut.join(',') != '10,20') {
    throw StateError('Bad sinkOut: $sinkOut');
  }
  var threwSink = false;
  try {
    SinkWithNeverScanner('1 !', <int>[]).scan();
  } on FormatException {
    threwSink = true;
  }
  if (!threwSink) throw StateError('Expected SinkWithNeverScanner to throw');

  final cs = CodeNullNeverScanner('  7  8 ');
  if (cs.scan() != 7 ||
      cs.scan() != 8 ||
      cs.scan() != null ||
      cs.wsCount != 3) {
    throw StateError('CodeNullNeverScanner failed (wsCount=${cs.wsCount})');
  }
  if (TableNullNeverScanner(' 11 ').scan() != 11) {
    throw StateError('TableNullNeverScanner failed');
  }
  if (RegexpNullNeverScanner(' 22 ').scan() != 22) {
    throw StateError('RegexpNullNeverScanner failed');
  }
  final ns = NullTokenScanner('foo bar baz');
  if (ns.scan() != null || ns.count != 3) {
    throw StateError('NullTokenScanner failed: count=${ns.count}');
  }
}
''';

        final (:result, :rw, logs: _) = await _runBuilder(<String, String>{
          'test_pkg|lib/s.dart': src,
        });
        expect(result.succeeded, isTrue, reason: result.errors.join('\n'));
        await _analyzeAndRunTempPkg(
          <String, String>{
            'lib/s.dart': src,
            'lib/s.g.dart': _readAsset(rw),
          },
          entryRelPath: 'lib/s.dart',
        );
      },
    );
  });

  group('M4b-BUG-05: @ScanRule parameter default values rejected', () {
    test(
      'rejects optional named and optional positional default values on '
      '@ScanRule parameters',
      () async {
        for (final paramSig in <String>[
          '{int? minor = 42}',
          '{int minor = 42}',
          '[int? minor = 42]',
          '[int minor = 42]',
        ]) {
          await _expectBuildFailure(
            <String, String>{
              'test_pkg|lib/s.dart':
                  '''
import 'package:re2dart/re2dart.dart';
part 's.g.dart';

abstract class DefParamScanner extends Scanner<int> {
  DefParamScanner._(super.source);

  @ScanRule(r'v(?<minor>[0-9]+)?')
  int _ver($paramSig) => minor ?? 0;
}
''',
            },
            <Pattern>['minor', 'default value', 'int?', 'minor ??'],
          );
        }
      },
    );

    test(
      'nullable parameter without default value + ?? in body works cleanly',
      () async {
        const src = r'''
import 'package:re2dart/re2dart.dart';

part 's.g.dart';

abstract class CleanOptionalParamScanner extends Scanner<int> {
  factory CleanOptionalParamScanner(String source) =
      _$CleanOptionalParamScanner;
  CleanOptionalParamScanner._(super.source);

  @ScanRule(r'v(?<minor>[0-9]+)?', dotAll: true)
  int _ver({int? minor}) => minor ?? 42;

  @ScanRule(r'\s+')
  void _ws() {}
}

void main() {
  final s = CleanOptionalParamScanner('v v7');
  if (s.scan() != 42 || s.scan() != 7 || s.scan() != null) {
    throw StateError('Unexpected optional capture values');
  }
}
''';
        final (:result, :rw, logs: _) = await _runBuilder(<String, String>{
          'test_pkg|lib/s.dart': src,
        });
        expect(result.succeeded, isTrue, reason: result.errors.join('\n'));
        await _analyzeAndRunTempPkg(
          <String, String>{
            'lib/s.dart': src,
            'lib/s.g.dart': _readAsset(rw),
          },
          entryRelPath: 'lib/s.dart',
        );
      },
    );
  });

  group(
    'M4b-BUG-06: indirect inheritance, generic base classes, and mixins',
    () {
      test(
        'supports generic BaseScanner<U>, concrete-type MidScanner, mixins, '
        'cross-library base rules, and subclass overrides',
        () async {
          const midSrc = r'''
import 'package:re2dart/re2dart.dart';

abstract class CrossLibGenericBase<U> extends Scanner<U> {
  CrossLibGenericBase(super.source);

  U wrapWord(String raw);
}

mixin GenericNumberRules<U> {
  U wrapNumber(int value);

  @ScanRule(r'(?<n>[0-9]+)')
  U numRule(int n) => wrapNumber(n);
}

abstract class CrossLibMidScanner extends Scanner<String> {
  CrossLibMidScanner(super.source);

  @ScanRule(r'(?<n>[0-9]+)')
  String numRule(int n) => '#$n';

  @ScanRule(r'\s+')
  void ws() {}
}
''';
          const mainProgram = r'''
import 'package:re2dart/re2dart.dart';

import 'mid.dart';

part 's.g.dart';

mixin WhitespaceMixin {
  int spaces = 0;

  @ScanRule(r'[ \t]+')
  void ws() {
    spaces++;
  }
}

abstract class EmptyMidScanner extends Scanner<String> {
  EmptyMidScanner(super.source);
}

abstract class LeafFromEmptyMid extends EmptyMidScanner with WhitespaceMixin {
  factory LeafFromEmptyMid(String source) = _$LeafFromEmptyMid;
  LeafFromEmptyMid._(super.source);

  @ScanRule(r'[a-z]+')
  String _word() => match.text;
}

abstract class LeafFromGenericBase extends CrossLibGenericBase<String>
    with GenericNumberRules<String>, WhitespaceMixin {
  factory LeafFromGenericBase(String source) = _$LeafFromGenericBase;
  LeafFromGenericBase._(super.source);

  @override
  String wrapWord(String raw) => raw;

  @override
  String wrapNumber(int value) => '#$value';

  @ScanRule(r'[a-z]+')
  String _word() => wrapWord(match.text);
}

abstract class LeafFromCrossLibMid extends CrossLibMidScanner {
  factory LeafFromCrossLibMid(String source) = _$LeafFromCrossLibMid;
  LeafFromCrossLibMid._(super.source);

  @ScanRule(r'[a-z]+')
  String _word() => match.text;
}

abstract class OverridingLeafScanner extends CrossLibMidScanner {
  factory OverridingLeafScanner(String source) = _$OverridingLeafScanner;
  OverridingLeafScanner._(super.source);

  @override
  @ScanRule(r'0d(?<n>[0-9]+)')
  String numRule(int n) => 'dec:$n';
}

void main() {
  final a = LeafFromEmptyMid('hi   there');
  if (a.scan() != 'hi' ||
      a.scan() != 'there' ||
      a.scan() != null ||
      a.spaces != 1) {
    throw StateError('LeafFromEmptyMid failed');
  }

  final b = LeafFromGenericBase('42 foo 7');
  final bTokens = <String>[];
  for (var t = b.scan(); t != null; t = b.scan()) {
    bTokens.add(t);
  }
  if (bTokens.join(',') != '#42,foo,#7' || b.spaces != 2) {
    throw StateError('LeafFromGenericBase failed: $bTokens');
  }

  final m = LeafFromCrossLibMid('10 bar 20');
  final mTokens = <String>[];
  for (var t = m.scan(); t != null; t = m.scan()) {
    mTokens.add(t);
  }
  if (mTokens.join(',') != '#10,bar,#20') {
    throw StateError('LeafFromCrossLibMid failed: $mTokens');
  }

  final c = OverridingLeafScanner('0d99 ');
  if (c.scan() != 'dec:99' || c.scan() != null) {
    throw StateError('OverridingLeafScanner failed');
  }
}
''';

          final (:result, :rw, logs: _) = await _runBuilder(<String, String>{
            'test_pkg|lib/mid.dart': midSrc,
            'test_pkg|lib/s.dart': mainProgram,
          });
          expect(result.succeeded, isTrue, reason: result.errors.join('\n'));

          final gDart = _readAsset(rw);
          expect(gDart, isNot(contains('_\$EmptyMidScanner')));
          expect(gDart, isNot(contains('_\$CrossLibGenericBase')));
          expect(gDart, contains('_\$LeafFromEmptyMid'));
          expect(gDart, contains('_\$LeafFromGenericBase'));
          expect(gDart, contains('_\$LeafFromCrossLibMid'));
          expect(gDart, contains('_\$OverridingLeafScanner'));

          await _analyzeAndRunTempPkg(
            <String, String>{
              'lib/mid.dart': midSrc,
              'lib/s.dart': mainProgram,
              'lib/s.g.dart': gDart,
            },
            entryRelPath: 'lib/s.dart',
          );
        },
      );

      test(
        'still rejects standalone GenericScanner<T> with @ScanRule and '
        'cross-library private @ScanRule',
        () async {
          await _expectBuildFailure(
            <String, String>{
              'test_pkg|lib/s.dart': r'''
import 'package:re2dart/re2dart.dart';
part 's.g.dart';

abstract class GenericWithRule<T> extends Scanner<T> {
  GenericWithRule._(super.source);
  @ScanRule(r'\s+')
  void _ws() {}
}
''',
            },
            <Pattern>['Generic scanner class', 'GenericWithRule'],
          );

          await _expectBuildFailure(
            <String, String>{
              'test_pkg|lib/base.dart': r'''
import 'package:re2dart/re2dart.dart';
abstract class BaseWithPrivateRule<U> extends Scanner<U> {
  BaseWithPrivateRule(super.source);
  @ScanRule(r'\s+')
  void _privateWs() {}
}
''',
              'test_pkg|lib/s.dart': r'''
import 'package:re2dart/re2dart.dart';
import 'base.dart';
part 's.g.dart';
abstract class Leaf extends BaseWithPrivateRule<int> {
  Leaf._(super.source);
  @ScanRule(r'[0-9]+')
  int _num() => 1;
}
''',
            },
            <Pattern>['_privateWs', 'private'],
          );
        },
      );
    },
  );

  group(
    'M4b-BUG-07: redirecting factory filtering and signature validation',
    () {
      test(
        'ignores redirecting factories targeting existing concrete helper '
        'classes while binding the generated _\$ factory',
        () async {
          const src = r'''
import 'package:re2dart/re2dart.dart';

part 's.g.dart';

abstract class TwoFacScanner extends Scanner<int> {
  factory TwoFacScanner.empty() = _EmptyTwoFacScanner;
  factory TwoFacScanner(String source, {Uri? sourceUrl}) = _$TwoFacScanner;
  TwoFacScanner._(super.source, {super.sourceUrl});

  @ScanRule(r'(?<n>[0-9]+)')
  int _num(int n) => n;
}

final class _EmptyTwoFacScanner extends TwoFacScanner {
  _EmptyTwoFacScanner() : super._('');

  @override
  int? scan() => null;
}

void main() {
  if (TwoFacScanner.empty().scan() != null) {
    throw StateError('Expected empty scanner to return null');
  }
  if (TwoFacScanner('123').scan() != 123) {
    throw StateError('Expected generated scanner to return 123');
  }
}
''';
          final (:result, :rw, logs: _) = await _runBuilder(<String, String>{
            'test_pkg|lib/s.dart': src,
          });
          expect(result.succeeded, isTrue, reason: result.errors.join('\n'));
          final gDart = _readAsset(rw);
          expect(gDart, contains('final class _\$TwoFacScanner'));
          expect(gDart, isNot(contains('final class _EmptyTwoFacScanner')));

          await _analyzeAndRunTempPkg(
            <String, String>{
              'lib/s.dart': src,
              'lib/s.g.dart': gDart,
            },
            entryRelPath: 'lib/s.dart',
          );
        },
      );

      test(
        'rejects mismatched named/positional/required/typed factory parameters, '
        'const factories, and conflicting generated class names',
        () async {
          // 1. Named parameter name mismatch (`url` vs `sourceUrl`).
          await _expectBuildFailure(
            <String, String>{
              'test_pkg|lib/s.dart': r'''
import 'package:re2dart/re2dart.dart';
part 's.g.dart';
abstract class BadNameScanner extends Scanner<int> {
  factory BadNameScanner(String source, {Uri? url}) = _$BadNameScanner;
  BadNameScanner._(super.source, {super.sourceUrl});
  @ScanRule(r'[0-9]+')
  int _num() => 1;
}
''',
            },
            <Pattern>['url', 'BadNameScanner._'],
          );

          // 2. Positional vs named kind mismatch.
          await _expectBuildFailure(
            <String, String>{
              'test_pkg|lib/s.dart': r'''
import 'package:re2dart/re2dart.dart';
part 's.g.dart';
abstract class BadKindScanner extends Scanner<int> {
  factory BadKindScanner(String source, [Uri? sourceUrl]) = _$BadKindScanner;
  BadKindScanner._(super.source, {super.sourceUrl});
  @ScanRule(r'[0-9]+')
  int _num() => 1;
}
''',
            },
            <Pattern>['positional parameter'],
          );

          // 3. Required named mismatch.
          await _expectBuildFailure(
            <String, String>{
              'test_pkg|lib/s.dart': r'''
import 'package:re2dart/re2dart.dart';
part 's.g.dart';
abstract class BadReqScanner extends Scanner<int> {
  factory BadReqScanner(String source, {String? prefix}) = _$BadReqScanner;
  BadReqScanner._(super.source, {required this.prefix});
  final String prefix;
  @ScanRule(r'[0-9]+')
  int _num() => 1;
}
''',
            },
            <Pattern>['prefix', 'required'],
          );

          // 4. Parameter type incompatibility.
          await _expectBuildFailure(
            <String, String>{
              'test_pkg|lib/s.dart': r'''
import 'package:re2dart/re2dart.dart';
part 's.g.dart';
abstract class BadTypeScanner extends Scanner<int> {
  factory BadTypeScanner(Object source) = _$BadTypeScanner;
  BadTypeScanner._(super.source);
  @ScanRule(r'[0-9]+')
  int _num() => 1;
}
''',
            },
            <Pattern>['Object', 'String'],
          );

          // 5. const redirecting factory.
          await _expectBuildFailure(
            <String, String>{
              'test_pkg|lib/s.dart': r'''
import 'package:re2dart/re2dart.dart';
part 's.g.dart';
abstract class ConstFacScanner extends Scanner<int> {
  const factory ConstFacScanner(String source) = _$ConstFacScanner;
  ConstFacScanner._(super.source);
  @ScanRule(r'[0-9]+')
  int _num() => 1;
}
''',
            },
            <Pattern>['const'],
          );

          // 6. Multiple distinct unresolved generated class names.
          await _expectBuildFailure(
            <String, String>{
              'test_pkg|lib/s.dart': r'''
import 'package:re2dart/re2dart.dart';
part 's.g.dart';
abstract class MultiGenNameScanner extends Scanner<int> {
  factory MultiGenNameScanner.a(String source) = _$GenA;
  factory MultiGenNameScanner.b(String source) = _$GenB;
  MultiGenNameScanner._(super.source);
  @ScanRule(r'[0-9]+')
  int _num() => 1;
}
''',
            },
            <Pattern>[r'_$GenA', r'_$GenB'],
          );
        },
      );
    },
  );

  group('M4b-BUG-08: // @dart=3.6 language version override formatting', () {
    test(
      'generated .g.dart under // @dart=3.6 passes dart format '
      '--set-exit-if-changed and matches CLI --check byte-for-byte',
      () async {
        const legacySrc = r'''
// @dart=3.6
import 'package:re2dart/re2dart.dart';

part 's.g.dart';

@ScannerConfig(mode: ScannerMode.table)
abstract class LegacyLangScanner extends Scanner<int> {
  factory LegacyLangScanner(
    String source,
    int veryLongParameterNameOne,
    int veryLongParameterNameTwo, {
    Uri? sourceUrl,
  }) = _$LegacyLangScanner;

  LegacyLangScanner._(
    super.source,
    this.veryLongParameterNameOne,
    this.veryLongParameterNameTwo, {
    super.sourceUrl,
  });

  final int veryLongParameterNameOne;
  final int veryLongParameterNameTwo;

  @ScanRule(r'(?<digits>[0-9]+)')
  int _num(int digits) =>
      digits + veryLongParameterNameOne + veryLongParameterNameTwo;
}
''';

        final (:result, :rw, logs: _) = await _runBuilder(<String, String>{
          'test_pkg|lib/s.dart': legacySrc,
        });
        expect(result.succeeded, isTrue, reason: result.errors.join('\n'));
        final builderGDart = _readAsset(rw);
        expect(builderGDart, contains('// @dart=3.6'));

        final tmp = Directory.systemTemp.createTempSync('re2dart_lang36_');
        addTearDown(() => tmp.deleteSync(recursive: true));
        await _writeTempPackageEnv(tmp);

        final libDir = Directory(p.join(tmp.path, 'lib'))
          ..createSync(recursive: true);
        File(p.join(libDir.path, 's.dart')).writeAsStringSync(legacySrc);
        final gDartFile = File(p.join(libDir.path, 's.g.dart'))
          ..writeAsStringSync(builderGDart);

        final fmtRes = await Process.run(
          dartBin,
          <String>[
            'format',
            '--output=none',
            '--set-exit-if-changed',
            gDartFile.path,
          ],
          workingDirectory: tmp.path,
        );
        expect(
          fmtRes.exitCode,
          0,
          reason:
              'dart format --set-exit-if-changed failed on // @dart=3.6 .g.dart:\n'
              '${fmtRes.stdout}\n${fmtRes.stderr}',
        );

        final checkRes = await _invokeCli(
          <String>['--check', 'lib'],
          workingDirectory: tmp.path,
        );
        expect(
          checkRes.exitCode,
          0,
          reason: 'CLI --check disagreed with builder:\n${checkRes.stderr}',
        );
      },
    );
  });

  group('M4b-BUG-09: misplaced @ScanRule and @ScannerConfig declarations', () {
    test(
      'rejects misplaced @ScannerConfig and @ScanRule on top-level '
      'declarations, mixins, enums, extensions, and extension types',
      () async {
        final cases = <(String, String)>[
          ('@ScannerConfig() void topFn() {}', 'top-level function'),
          ('@ScannerConfig() final int topVar = 1;', 'top-level variable'),
          ('@ScanRule("a") final int topVar = 1;', 'top-level variable'),
          ('@ScanRule("a") int get topGet => 1;', 'top-level getter'),
          ('@ScanRule("a") set topSet(int v) {}', 'top-level setter'),
          ('@ScannerConfig() typedef MyAlias = int;', 'typedef'),
          ('@ScannerConfig() mixin BadMix {}', 'mixin'),
          ('@ScanRule("a") mixin BadMix2 {}', 'mixin'),
          ('mixin BadMix3 { @ScanRule("a") int get g => 1; }', 'getter'),
          (
            'mixin BadMix4 { @ScanRule("a") static int s() => 1; }',
            'static',
          ),
          (
            'mixin BadMix5 { @ScanRule("~") int operator ~() => 1; }',
            'operator',
          ),
          ('@ScannerConfig() enum BadEnum { a }', 'enum'),
          ('enum BadEnum2 { a; @ScanRule("a") int m() => 1; }', 'enum'),
          (
            'extension BadExt on int { @ScanRule("a") int m() => 1; }',
            'extension',
          ),
          (
            '@ScannerConfig() extension BadExt2 on int {}',
            'extension',
          ),
          (
            'extension type BadET(int v) { @ScanRule("a") int m() => v; }',
            'extension type',
          ),
          (
            '@ScannerConfig() extension type BadET2(int v) {}',
            'extension type',
          ),
        ];

        for (final (decl, expectedFragment) in cases) {
          await _expectBuildFailure(
            <String, String>{
              'test_pkg|lib/s.dart':
                  '''
import 'package:re2dart/re2dart.dart';
$decl
''',
            },
            <Pattern>[expectedFragment],
          );
        }
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  });

  group('M4b-BUG-10: CLI JSON type validation without uncaught TypeError', () {
    test(
      'returns exit code 1 with descriptive stderr error on malformed JSON '
      'field types',
      () async {
        final tmp = Directory.systemTemp.createTempSync('re2dart_bad_json_');
        addTearDown(() => tmp.deleteSync(recursive: true));

        final badPayloads = <(String, String)>[
          ('{"rules": [{"name": 123, "pattern": "[0-9]+"}]}', '"name"'),
          (
            '{"rules": [{"name": "r", "pattern": 456}]}',
            '"pattern"',
          ),
          (
            '{"rules": [{"name": "r", "pattern": "a", "caseSensitive": "yes"}]}',
            '"caseSensitive"',
          ),
          (
            '{"rules": [{"name": "r", "pattern": "a", "isLiteral": 1}]}',
            '"isLiteral"',
          ),
          (
            '{"rules": [{"name": "r", "pattern": "a", "multiLine": 0}]}',
            '"multiLine"',
          ),
          (
            '{"rules": [{"name": "r", "pattern": "a", "dotAll": []}]}',
            '"dotAll"',
          ),
          (
            '{"rules": [{"name": "r", "pattern": "a", "type": "glob"}]}',
            '"type"',
          ),
          (
            '{"maxRepeat": -5, "rules": [{"pattern": "a"}]}',
            '"maxRepeat"',
          ),
          (
            '{"unicode": "true", "rules": [{"pattern": "a"}]}',
            '"unicode"',
          ),
          ('{"rules": "not_a_list"}', '"rules"'),
        ];

        for (var i = 0; i < badPayloads.length; i++) {
          final (payload, expectedMsg) = badPayloads[i];
          final f = File(p.join(tmp.path, 'bad_$i.json'))
            ..writeAsStringSync(payload);
          final res = await _invokeCli(
            <String>['compile', f.path, '--mode=json'],
            workingDirectory: tmp.path,
          );
          expect(
            res.exitCode,
            1,
            reason: 'Case $i ($payload) exited with ${res.exitCode}',
          );
          expect(res.stderr, contains('Error:'));
          expect(res.stderr, contains(expectedMsg));
        }
      },
    );
  });

  group('M4b-BUG-11: multi-scanner .dart files & --scanner flag in CLI', () {
    test(
      'requires --scanner for json/dot/mermaid on multi-scanner .dart files '
      'and round-trips selected scanner IR JSON cleanly',
      () async {
        final tmp = Directory.systemTemp.createTempSync('re2dart_multi_cli_');
        addTearDown(() => tmp.deleteSync(recursive: true));
        await _writeTempPackageEnv(tmp);

        final libDir = Directory(p.join(tmp.path, 'lib'))
          ..createSync(recursive: true);
        final multiFile = File(p.join(libDir.path, 'multi.dart'))
          ..writeAsStringSync(r'''
import 'package:re2dart/re2dart.dart';

part 'multi.g.dart';

abstract class FirstScanner extends Scanner<String> {
  factory FirstScanner(String source) = _$FirstScanner;
  FirstScanner._(super.source);

  @ScanRule(r'[a-z]+')
  String _word() => match.text;
}

abstract class SecondScanner extends Scanner<int> {
  factory SecondScanner(String source) = _$SecondScanner;
  SecondScanner._(super.source);

  @ScanRule(r'(?<n>[0-9]+)')
  int _digits(int n) => n;
}
''');

        // Without --scanner, json/dot/mermaid fail cleanly listing scanners.
        for (final mode in const <String>['json', 'dot', 'mermaid']) {
          final failRes = await _invokeCli(
            <String>['compile', multiFile.path, '--mode=$mode'],
            workingDirectory: tmp.path,
          );
          expect(failRes.exitCode, 1);
          expect(failRes.stderr, contains('FirstScanner'));
          expect(failRes.stderr, contains('SecondScanner'));
          expect(failRes.stderr, contains('--scanner'));
        }

        // With --scanner=SecondScanner, mermaid has a single stateDiagram-v2
        // header and json round-trips to standalone Dart code!
        final mmdRes = await _invokeCli(
          <String>[
            'compile',
            multiFile.path,
            '--scanner=SecondScanner',
            '--mode=mermaid',
          ],
          workingDirectory: tmp.path,
        );
        expect(mmdRes.exitCode, 0, reason: mmdRes.stderr);
        expect(
          'stateDiagram-v2'.allMatches(mmdRes.stdout).length,
          1,
        );

        final irJsonFile = File(p.join(tmp.path, 'second_ir.json'));
        final jsonRes = await _invokeCli(
          <String>[
            'compile',
            multiFile.path,
            '--scanner=SecondScanner',
            '--mode=json',
            '-o',
            irJsonFile.path,
          ],
          workingDirectory: tmp.path,
        );
        expect(jsonRes.exitCode, 0, reason: jsonRes.stderr);
        final parsedIr = ScannerIr.fromJson(
          jsonDecode(irJsonFile.readAsStringSync()) as Map<String, Object?>,
        );
        expect(parsedIr.rules.single.name, '_digits');

        final roundtripRes = await _invokeCli(
          <String>['compile', irJsonFile.path, '--mode=code'],
          workingDirectory: tmp.path,
        );
        expect(roundtripRes.exitCode, 0, reason: roundtripRes.stderr);
        expect(roundtripRes.stdout, contains('final class GeneratedScanner'));

        // --mode=code without --scanner emits both _$FirstScanner and
        // _$SecondScanner; with --scanner=SecondScanner emits only _$SecondScanner.
        final bothCode = await _invokeCli(
          <String>['compile', multiFile.path, '--mode=code'],
          workingDirectory: tmp.path,
        );
        expect(bothCode.exitCode, 0, reason: bothCode.stderr);
        expect(bothCode.stdout, contains('_\$FirstScanner'));
        expect(bothCode.stdout, contains('_\$SecondScanner'));

        final singleCode = await _invokeCli(
          <String>[
            'compile',
            multiFile.path,
            '--scanner=SecondScanner',
            '--mode=code',
          ],
          workingDirectory: tmp.path,
        );
        expect(singleCode.exitCode, 0, reason: singleCode.stderr);
        expect(singleCode.stdout, isNot(contains('_\$FirstScanner')));
        expect(singleCode.stdout, contains('_\$SecondScanner'));
      },
    );
  });

  group('M4b-BUG-12: nested lib/.../build/ discovery & multi-part libraries', () {
    test(
      'discovers scanners inside lib/src/build/ while skipping top-level '
      'build/, and generates .g.dart for multi-part libraries cleanly',
      () async {
        final tmp = Directory.systemTemp.createTempSync('re2dart_disc_part_');
        addTearDown(() => tmp.deleteSync(recursive: true));
        await _writeTempPackageEnv(tmp);

        // 1. Top-level `build/` directory must still be ignored when scanning `.`
        final topBuildDir = Directory(p.join(tmp.path, 'build'))
          ..createSync(recursive: true);
        File(
          p.join(topBuildDir.path, 'ignored_scanner.dart'),
        ).writeAsStringSync(r'''
import 'package:re2dart/re2dart.dart';
// Deliberately missing `part 'ignored_scanner.g.dart';` — must be skipped!
abstract class IgnoredBuildScanner extends Scanner<int> {
  IgnoredBuildScanner._(super.source);
  @ScanRule(r'[0-9]+')
  int _num() => 1;
}
''');

        // 2. Nested `lib/src/build/` directory MUST be discovered!
        final nestedBuildDir = Directory(
          p.join(tmp.path, 'lib', 'src', 'build'),
        )..createSync(recursive: true);
        File(
          p.join(nestedBuildDir.path, 'nested_scanner.dart'),
        ).writeAsStringSync(r'''
import 'package:re2dart/re2dart.dart';

part 'nested_scanner.g.dart';

abstract class NestedBuildDirScanner extends Scanner<int> {
  factory NestedBuildDirScanner(String source) = _$NestedBuildDirScanner;
  NestedBuildDirScanner._(super.source);

  @ScanRule(r'(?<n>[0-9]+)')
  int _num(int n) => n;
}
''');

        // 3. Multi-part library where `main_lib.dart` has zero `Scanner` /
        //    `ScanRule` tokens and `SplitScanner` lives in `lexer_part.dart`!
        final libDir = Directory(p.join(tmp.path, 'lib'));
        File(p.join(libDir.path, 'main_lib.dart')).writeAsStringSync(r'''
import 'package:re2dart/re2dart.dart';

part 'lexer_part.dart';
part 'main_lib.g.dart';

void main() {
  final s = SplitScanner('if iff 42');
  final tokens = <String>[];
  for (var t = s.scan(); t != null; t = s.scan()) {
    tokens.add(t);
  }
  if (tokens.join(',') != 'KW_IF,ID:iff,NUM:42') {
    throw StateError('Unexpected tokens: $tokens');
  }
}
''');
        File(p.join(libDir.path, 'lexer_part.dart')).writeAsStringSync(r'''
part of 'main_lib.dart';

abstract class SplitScanner extends Scanner<String> {
  factory SplitScanner(String source) = _$SplitScanner;
  SplitScanner._(super.source);

  @ScanRule.string('if')
  String _kwIf() => 'KW_IF';

  @ScanRule(r'[a-z]+')
  String _id() => 'ID:${match.text}';

  @ScanRule(r'(?<n>[0-9]+)')
  String _num(int n) => 'NUM:$n';

  @ScanRule(r'\s+')
  void _ws() {}
}
''');

        // Run default discovery (`dart run re2dart`) and explicit `.` discovery!
        final genRes = await _invokeCli(
          const <String>['.'],
          workingDirectory: tmp.path,
        );
        expect(genRes.exitCode, 0, reason: genRes.stderr);

        expect(
          File(p.join(topBuildDir.path, 'ignored_scanner.g.dart')).existsSync(),
          isFalse,
        );
        expect(
          File(
            p.join(nestedBuildDir.path, 'nested_scanner.g.dart'),
          ).existsSync(),
          isTrue,
        );
        expect(
          File(p.join(libDir.path, 'main_lib.g.dart')).existsSync(),
          isTrue,
        );

        final checkRes = await _invokeCli(
          const <String>['--check'],
          workingDirectory: tmp.path,
        );
        expect(checkRes.exitCode, 0, reason: checkRes.stderr);

        final ana = await Process.run(
          dartBin,
          <String>['analyze', '--fatal-infos', 'lib'],
          workingDirectory: tmp.path,
        );
        expect(
          ana.exitCode,
          0,
          reason: 'dart analyze failed:\n${ana.stdout}\n${ana.stderr}',
        );

        final runRes = await Process.run(
          dartBin,
          <String>['run', p.join(libDir.path, 'main_lib.dart')],
          workingDirectory: tmp.path,
        );
        expect(
          runRes.exitCode,
          0,
          reason: 'Execution failed:\n${runRes.stdout}\n${runRes.stderr}',
        );
      },
    );
  });
}
