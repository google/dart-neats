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
import 'package:re2dart/src/codegen/format_dart.dart';
import 'package:source_gen/builder.dart';
import 'package:test/test.dart';

Future<TestReaderWriter> _createReaderWriter() async {
  final rw = TestReaderWriter(rootPackage: 'test_pkg');
  await rw.testing.loadIsolateSources();
  return rw;
}

Future<({TestBuilderResult result, TestReaderWriter rw, List<String> logs})>
_runRe2dartBuilder(
  String dartSource, {
  Map<String, Object?> options = const <String, Object?>{},
  String assetPath = 'lib/my_scanner.dart',
}) async {
  final rw = await _createReaderWriter();
  final logs = <String>[];
  Builder factoryFn(BuilderOptions _) =>
      re2dartBuilder(BuilderOptions(options));

  final result = await testBuilderFactories(
    <Builder Function(BuilderOptions)>[factoryFn, combiningBuilder],
    <String, Object>{'test_pkg|$assetPath': dartSource},
    readerWriter: rw,
    visibleOutputBuilderFactories: <Builder Function(BuilderOptions)>{
      combiningBuilder,
    },
    onLog: (record) => logs.add('${record.level.name}: ${record.message}'),
  );
  return (result: result, rw: rw, logs: logs);
}

String _readGenerated(
  TestReaderWriter rw, {
  String assetPath = 'lib/my_scanner.g.dart',
}) => rw.testing.readString(AssetId('test_pkg', assetPath));

Future<Map<String, Object?>> _writeTempPackageConfig(Directory dir) async {
  final uri = await Isolate.packageConfig;
  expect(uri, isNotNull);
  final file = File.fromUri(uri!);
  final decoded = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
  final baseDirUri = file.parent.uri;
  final packages = decoded['packages'] as List<Object?>;
  for (final pkg in packages) {
    final map = pkg as Map<String, Object?>;
    final rootUri = Uri.parse(map['rootUri'] as String);
    if (!rootUri.hasScheme) {
      map['rootUri'] = baseDirUri.resolveUri(rootUri).toString();
    }
  }
  final outDir = Directory(p.join(dir.path, '.dart_tool'))
    ..createSync(recursive: true);
  File(
    p.join(outDir.path, 'package_config.json'),
  ).writeAsStringSync(const JsonEncoder.withIndent('  ').convert(decoded));
  return decoded;
}

void main() {
  group('re2dartBuilder happy-path generation & runtime execution', () {
    test(
      'generates formatted Scanner<T> code with all capture types, nullable '
      'captures, named params, void/nullable skip, and runtime int overflow',
      () async {
        const scannerSource = r'''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

part 'my_scanner.g.dart';

sealed class Tok {
  const Tok();
}

final class NumTok extends Tok {
  const NumTok(this.small, this.big, this.dec, this.flt, this.optTag);
  final int small;
  final int big;
  final BigInt dec;
  final double flt;
  final String? optTag;
}

final class SpanTok extends Tok {
  const SpanTok(this.id, this.raw);
  final FileSpan id;
  final SourceSpan? raw;
}

@ScannerConfig(mode: ScannerMode.code)
abstract class FullScanner extends Scanner<Tok> {
  factory FullScanner(String source, {Uri? sourceUrl}) = _$FullScanner;
  FullScanner._(super.source, {super.sourceUrl});

  @ScanRule(
    r'(?<small>[0-9]{1,3}):(?<big>[0-9]+):(?<dec>[0-9]+):(?<flt>[0-9]+\.[0-9]+)(?:#(?<optTag>[a-z]+))?',
  )
  Tok _tuple(
    int small, {
    required int big,
    required BigInt dec,
    required double flt,
    String? optTag,
  }) => NumTok(small, big, dec, flt, optTag);

  @ScanRule(r'@(?<id>[a-zA-Z_]\w*)(?:\((?<raw>[a-z0-9]+)\))?')
  Tok? _ident(FileSpan id, SourceSpan? raw) {
    if (id.text == 'ignore') return null;
    return SpanTok(id, raw);
  }

  @ScanRule.string('skip_me')
  void _skipKeyword() {}

  @ScanRule(r'\s+')
  void _ws() {}
}
''';

        final (:result, :rw, :logs) = await _runRe2dartBuilder(scannerSource);
        expect(result.succeeded, isTrue, reason: result.errors.join('\n'));

        final gDart = _readGenerated(rw);
        expect(gDart, contains('// GENERATED CODE - DO NOT MODIFY BY HAND'));
        expect(gDart, contains("part of 'my_scanner.dart';"));
        expect(gDart, contains('// Re2dartGenerator'));
        expect(
          gDart,
          contains('final class _\$FullScanner extends FullScanner'),
        );

        // Statically bounded 3-digit `small` elides `parseIntCapture`, while
        // unbounded `big` uses `parseIntCapture` for 64-bit overflow wrapping.
        expect(gDart, contains('int.parse('));
        expect(gDart, contains('parseIntCapture('));
        expect(gDart, contains('BigInt.parse('));
        expect(gDart, contains('double.parse('));

        // Execute the generated scanner in a temp directory to verify runtime
        // behavior end-to-end (including 64-bit int overflow wrapping!).
        final tmp = Directory.systemTemp.createTempSync(
          're2dart_builder_exec_',
        );
        addTearDown(() => tmp.deleteSync(recursive: true));
        await _writeTempPackageConfig(tmp);

        File(p.join(tmp.path, 'my_scanner.dart')).writeAsStringSync(
          '''
$scannerSource

void main() {
  final s = FullScanner(
    '42:1000:99999999999999999999999999:2.5#ok skip_me @ignore @hello(abc) 7:9999999999999999999999999:1:1.0',
    sourceUrl: Uri.parse('test.txt'),
  );
  final t1 = s.scan() as NumTok;
  if (t1.small != 42 || t1.big != 1000 || t1.flt != 2.5 || t1.optTag != 'ok') {
    throw StateError('Bad t1: \${t1.small}, \${t1.big}, \${t1.flt}, \${t1.optTag}');
  }
  if (t1.dec != BigInt.parse('99999999999999999999999999')) {
    throw StateError('Bad BigInt: \${t1.dec}');
  }
  final t2 = s.scan() as SpanTok;
  if (t2.id.text != 'hello' || t2.raw?.text != 'abc') {
    throw StateError('Bad t2: \${t2.id.text}, \${t2.raw?.text}');
  }
  try {
    s.scan();
    throw StateError('Expected SourceSpanFormatException on 64-bit overflow');
  } on SourceSpanFormatException catch (e) {
    if (e.span?.text != '9999999999999999999999999') {
      throw StateError('Wrong overflow span: \${e.span?.text}');
    }
  }
}
''',
        );
        File(p.join(tmp.path, 'my_scanner.g.dart')).writeAsStringSync(gDart);

        final dartBin = resolveDartExecutable();
        final fmtCheck = await Process.run(dartBin, <String>[
          'format',
          '--output=none',
          '--set-exit-if-changed',
          p.join(tmp.path, 'my_scanner.g.dart'),
        ]);
        expect(
          fmtCheck.exitCode,
          0,
          reason:
              'Generated .g.dart was not formatted:\n${fmtCheck.stdout}\n${fmtCheck.stderr}',
        );

        final runRes = await Process.run(dartBin, <String>[
          'run',
          p.join(tmp.path, 'my_scanner.dart'),
        ]);
        expect(
          runRes.exitCode,
          0,
          reason:
              'Execution failed:\n${runRes.stdout}\n${runRes.stderr}\nLogs: $logs',
        );
      },
    );

    test(
      'supports Scanner<void> push/sink scanners, unnamed constructors, and '
      'custom constructor parameter forwarding',
      () async {
        const source = r'''
import 'package:re2dart/re2dart.dart';

part 'my_scanner.g.dart';

class UnrelatedHelper {
  const UnrelatedHelper();
}

@ScannerConfig(mode: ScannerMode.table)
abstract class SinkScanner extends Scanner<void> {
  factory SinkScanner(
    String source,
    List<String> out, {
    Uri? sourceUrl,
    required String prefix,
    int multiplier = 1,
  }) = _$SinkScanner;

  SinkScanner._(
    super.source,
    this.out, {
    super.sourceUrl,
    required this.prefix,
    this.multiplier = 1,
  });

  final List<String> out;
  final String prefix;
  final int multiplier;

  @ScanRule(r'(?<n>[0-9]+)')
  void _num(int n) {
    out.add('$prefix:${n * multiplier}');
  }

  @ScanRule(r'\s+')
  void _ws() {}
}

abstract class UnnamedCtorScanner extends Scanner<int> {
  UnnamedCtorScanner(super.source, [this.offset = 0]);

  final int offset;

  @ScanRule(r'(?<v>[0-9]+)')
  int _val(int v) => v + offset;
}
''';

        final (:result, :rw, logs: _) = await _runRe2dartBuilder(source);
        expect(result.succeeded, isTrue, reason: result.errors.join('\n'));
        final gDart = _readGenerated(rw);

        expect(
          gDart,
          contains(
            '_\$SinkScanner(\n'
            '    super.source,\n'
            '    super.out, {\n'
            '    super.sourceUrl,\n'
            '    required super.prefix,\n'
            '    super.multiplier,\n'
            '  }) : super._();',
          ),
        );
        expect(
          gDart,
          contains('_\$UnnamedCtorScanner(super.source, [super.offset]);'),
        );
        expect(gDart, contains('void scan()'));
        expect(gDart, contains('ScannerTable.'));
      },
    );

    test(
      'applies global BuilderOptions overrides for mode, code_strategy, and '
      'table_layout',
      () async {
        const source = r'''
import 'package:re2dart/re2dart.dart';

part 'my_scanner.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class ModeTestScanner extends Scanner<String> {
  factory ModeTestScanner(String source) = _$ModeTestScanner;
  ModeTestScanner._(super.source);

  @ScanRule.string('if')
  String _kw() => 'KW';

  @ScanRule(r'[a-z]+')
  String _id() => match.text;
}
''';

        // 1. Override `code` -> `table` + `rowDisplacement`.
        final tableRun = await _runRe2dartBuilder(
          source,
          options: const <String, Object?>{
            'mode': 'table',
            'table_layout': 'rowDisplacement',
          },
        );
        expect(
          tableRun.result.succeeded,
          isTrue,
          reason: tableRun.result.errors.join('\n'),
        );
        final tableGDart = _readGenerated(tableRun.rw);
        expect(tableGDart, contains('ScannerTable.rowDisplacement('));

        // 2. Override `code` -> `regexp`.
        final regexpRun = await _runRe2dartBuilder(
          source,
          options: const <String, Object?>{'mode': 'regexp'},
        );
        expect(
          regexpRun.result.succeeded,
          isTrue,
          reason: regexpRun.result.errors.join('\n'),
        );
        final regexpGDart = _readGenerated(regexpRun.rw);
        expect(regexpGDart, contains('RegExp('));

        // 3. Override `code_strategy` -> `classSwitch` & `stateFunctions`.
        final classSwitchRun = await _runRe2dartBuilder(
          source,
          options: const <String, Object?>{
            'mode': 'code',
            'code_strategy': 'classSwitch',
          },
        );
        expect(classSwitchRun.result.succeeded, isTrue);
        expect(
          _readGenerated(classSwitchRun.rw),
          contains('_re2AsciiEc'),
        );

        final stateFnRun = await _runRe2dartBuilder(
          source,
          options: const <String, Object?>{
            'mode': 'code',
            'code_strategy': 'stateFunctions',
          },
        );
        expect(stateFnRun.result.succeeded, isTrue);
        expect(_readGenerated(stateFnRun.rw), contains('vm:prefer-inline'));
      },
    );

    test('rejects unknown or invalid BuilderOptions eagerly', () {
      expect(
        () => re2dartBuilder(
          const BuilderOptions(<String, Object?>{'mode': 'invalid_mode'}),
        ),
        throwsArgumentError,
      );
      expect(
        () => re2dartBuilder(
          const BuilderOptions(<String, Object?>{'unknown_key': 'value'}),
        ),
        throwsArgumentError,
      );
      expect(
        () => re2dartBuilder(
          const BuilderOptions(<String, Object?>{
            'code_strategy': 'badStrategy',
          }),
        ),
        throwsArgumentError,
      );
      expect(
        () => re2dartBuilder(
          const BuilderOptions(<String, Object?>{'table_layout': 'badLayout'}),
        ),
        throwsArgumentError,
      );
    });
  });

  group('re2dartBuilder compile-time diagnostics', () {
    Future<void> expectBuildError(
      String dartSource,
      List<Pattern> expectedSubstrings, {
      Map<String, Object?> options = const <String, Object?>{},
    }) async {
      final (:result, rw: _, :logs) = await _runRe2dartBuilder(
        dartSource,
        options: options,
      );
      expect(result.succeeded, isFalse, reason: 'Expected build to fail!');
      final combined = '${result.errors.join('\n')}\n${logs.join('\n')}';
      for (final pattern in expectedSubstrings) {
        expect(combined, contains(pattern));
      }
    }

    test('rejects non-abstract Scanner subclass', () async {
      await expectBuildError(
        r'''
import 'package:re2dart/re2dart.dart';
part 'my_scanner.g.dart';

class ConcreteScanner extends Scanner<int> {
  ConcreteScanner(super.source);

  @ScanRule(r'[0-9]+')
  int _num() => 1;
}
''',
        <Pattern>['ConcreteScanner', 'abstract'],
      );
    });

    test('rejects Scanner subclass with no @ScanRule methods', () async {
      await expectBuildError(
        r'''
import 'package:re2dart/re2dart.dart';
part 'my_scanner.g.dart';

abstract class EmptyScanner extends Scanner<int> {
  EmptyScanner._(super.source);
}
''',
        <Pattern>['EmptyScanner', 'at least one @ScanRule'],
      );
    });

    test('rejects DateTime capture parameter', () async {
      await expectBuildError(
        r'''
import 'package:re2dart/re2dart.dart';
part 'my_scanner.g.dart';

abstract class DateScanner extends Scanner<String> {
  DateScanner._(super.source);

  @ScanRule(r'(?<ts>[0-9]{4}-[0-9]{2}-[0-9]{2})')
  String _date(DateTime ts) => ts.toIso8601String();
}
''',
        <Pattern>['DateTime', 'ts'],
      );
    });

    test('rejects unsupported capture parameter type (bool)', () async {
      await expectBuildError(
        r'''
import 'package:re2dart/re2dart.dart';
part 'my_scanner.g.dart';

abstract class BoolScanner extends Scanner<bool> {
  BoolScanner._(super.source);

  @ScanRule(r'(?<flag>true|false)')
  bool _flag(bool flag) => flag;
}
''',
        <Pattern>['Unsupported capture parameter type', 'bool', 'flag'],
      );
    });

    test('rejects unbound method parameter not in rule pattern', () async {
      await expectBuildError(
        r'''
import 'package:re2dart/re2dart.dart';
part 'my_scanner.g.dart';

abstract class UnboundScanner extends Scanner<String> {
  UnboundScanner._(super.source);

  @ScanRule(r'(?<first>[a-z]+)')
  String _word(String first, String typoName) => '$first$typoName';
}
''',
        <Pattern>['typoName', 'does not match any named capture group'],
      );
    });

    test(
      'rejects non-nullable parameter bound to optional capture group',
      () async {
        await expectBuildError(
          r'''
import 'package:re2dart/re2dart.dart';
part 'my_scanner.g.dart';

abstract class NullabilityScanner extends Scanner<int> {
  NullabilityScanner._(super.source);

  @ScanRule(r'v(?<minor>[0-9]+)?')
  int _ver(int minor) => minor;
}
''',
          <Pattern>['minor', 'optional', 'int?'],
        );
      },
    );

    test(
      'rejects invalid int capture pattern and reports shortest counterexample',
      () async {
        await expectBuildError(
          r'''
import 'package:re2dart/re2dart.dart';
part 'my_scanner.g.dart';

abstract class BadHexScanner extends Scanner<int> {
  BadHexScanner._(super.source);

  @ScanRule(r'0x(?<hex>[0-9a-fA-F]+)')
  int _hex(int hex) => hex;
}
''',
          <Pattern>[
            'hex',
            'int',
            'counterexample',
            RegExp(r'"[A-Fa-f]"'),
          ],
        );
      },
    );

    test(
      'rejects invalid double capture pattern and reports shortest counterexample',
      () async {
        await expectBuildError(
          r'''
import 'package:re2dart/re2dart.dart';
part 'my_scanner.g.dart';

abstract class BadDoubleScanner extends Scanner<double> {
  BadDoubleScanner._(super.source);

  @ScanRule(r'(?<val>[0-9]+(?:\.[0-9]+){2})')
  double _flt(double val) => val;
}
''',
          <Pattern>['val', 'double', 'counterexample', '"0.0.0"'],
        );
      },
    );

    test(
      'rejects invalid BigInt capture pattern and reports shortest counterexample',
      () async {
        await expectBuildError(
          r'''
import 'package:re2dart/re2dart.dart';
part 'my_scanner.g.dart';

abstract class BadBigIntScanner extends Scanner<BigInt> {
  BadBigIntScanner._(super.source);

  @ScanRule(r'n=(?<big>[0-9]*)')
  BigInt _big(BigInt big) => big;
}
''',
          <Pattern>['big', 'BigInt', 'counterexample', '""'],
        );
      },
    );

    test('rejects shadowed rule', () async {
      await expectBuildError(
        r'''
import 'package:re2dart/re2dart.dart';
part 'my_scanner.g.dart';

abstract class ShadowedScanner extends Scanner<String> {
  ShadowedScanner._(super.source);

  @ScanRule(r'[a-z]+')
  String _ident() => match.text;

  @ScanRule.string('return')
  String _returnKw() => 'RETURN';
}
''',
        <Pattern>['_returnKw', 'shadow'],
      );
    });

    test('rejects empty-string-matching rule in looping scanner', () async {
      await expectBuildError(
        r'''
import 'package:re2dart/re2dart.dart';
part 'my_scanner.g.dart';

abstract class EmptyMatchScanner extends Scanner<String> {
  EmptyMatchScanner._(super.source);

  @ScanRule(r'[a-z]*')
  String _maybeWord() => match.text;
}
''',
        <Pattern>['_maybeWord', 'empty'],
      );
    });

    test(
      'rejects non-regular regex syntax error with pattern offset',
      () async {
        await expectBuildError(
          r'''
import 'package:re2dart/re2dart.dart';
part 'my_scanner.g.dart';

abstract class NonRegularScanner extends Scanner<String> {
  NonRegularScanner._(super.source);

  @ScanRule(r'(?<tag>[a-z]+)=\k<tag>')
  String _backref(String tag) => tag;
}
''',
          <Pattern>['_backref', 'offset'],
        );
      },
    );

    test(
      'rejects loop-variable FileSpan capture in ScannerMode.regexp',
      () async {
        await expectBuildError(
          r'''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';
part 'my_scanner.g.dart';

@ScannerConfig(mode: ScannerMode.regexp)
abstract class LoopSpanScanner extends Scanner<FileSpan?> {
  LoopSpanScanner._(super.source);

  @ScanRule(r'(?:a+|(?<item>b+))+')
  FileSpan? _looped(FileSpan? item) => item;
}
''',
          <Pattern>['item', 'ScannerMode.regexp'],
        );
      },
    );
  });
}
