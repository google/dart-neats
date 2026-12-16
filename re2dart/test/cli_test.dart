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

import 'package:path/path.dart' as p;
import 'package:re2dart/compiler.dart';
import 'package:re2dart/src/codegen/cli_runner.dart';
import 'package:re2dart/src/codegen/format_dart.dart';
import 'package:test/test.dart';

String _re2dartRoot() {
  final cwd = Directory.current.path;
  if (File(p.join(cwd, 'pubspec.yaml')).existsSync() &&
      File(p.join(cwd, 'bin', 're2dart.dart')).existsSync()) {
    return p.normalize(p.absolute(cwd));
  }
  final nested = p.join(cwd, 're2dart');
  if (File(p.join(nested, 'bin', 're2dart.dart')).existsSync()) {
    return p.normalize(p.absolute(nested));
  }
  throw StateError('Unable to locate re2dart package root from $cwd');
}

Future<({int exitCode, String stdout, String stderr})> _invokeCli(
  List<String> args, {
  String? workingDirectory,
}) async {
  final outBuf = StringBuffer();
  final errBuf = StringBuffer();
  final code = await runRe2dartCli(
    args,
    out: outBuf,
    err: errBuf,
    workingDirectory: workingDirectory ?? _re2dartRoot(),
  );
  return (
    exitCode: code,
    stdout: outBuf.toString(),
    stderr: errBuf.toString(),
  );
}

Future<String> _writeStandaloneConsumerPackage(
  Directory dir, {
  required String re2dartPkgRoot,
  String? buildYamlContent,
}) async {
  final pkgConfigUri = await Isolate.packageConfig;
  expect(pkgConfigUri, isNotNull);
  final srcCfgFile = File.fromUri(pkgConfigUri!);
  final decoded =
      jsonDecode(srcCfgFile.readAsStringSync()) as Map<String, Object?>;
  final baseDirUri = srcCfgFile.parent.uri;
  final packages = <Object?>[];
  String? buildRunnerBin;
  for (final raw in decoded['packages'] as List<Object?>) {
    final map = Map<String, Object?>.of(raw as Map<String, Object?>);
    if (map['name'] == 'consumer_pkg') continue;
    final rootUri = Uri.parse(map['rootUri'] as String);
    final resolvedRoot = rootUri.hasScheme
        ? rootUri
        : baseDirUri.resolveUri(rootUri);
    map['rootUri'] = resolvedRoot.toString();
    if (map['name'] == 'build_runner') {
      buildRunnerBin = p.join(
        resolvedRoot.toFilePath(),
        'bin',
        'build_runner.dart',
      );
    }
    packages.add(map);
  }
  packages.add(<String, Object?>{
    'name': 'consumer_pkg',
    'rootUri': '../',
    'packageUri': 'lib/',
    'languageVersion': '3.11',
  });
  decoded['packages'] = packages;

  final dartToolDir = Directory(p.join(dir.path, '.dart_tool'))
    ..createSync(recursive: true);
  final pkgConfigOut = p.join(dartToolDir.path, 'package_config.json');
  File(
    pkgConfigOut,
  ).writeAsStringSync(const JsonEncoder.withIndent('  ').convert(decoded));

  final escapedPkgRoot = jsonEncode(re2dartPkgRoot);
  File(p.join(dir.path, 'pubspec.yaml')).writeAsStringSync('''
name: consumer_pkg
publish_to: none
environment:
  sdk: ^3.11.0
dependencies:
  re2dart:
    path: $escapedPkgRoot
  source_span: any
dev_dependencies:
  build_runner: any
''');

  if (buildYamlContent != null) {
    File(p.join(dir.path, 'build.yaml')).writeAsStringSync(buildYamlContent);
  }

  final pubGetRes = await Process.run(
    resolveDartExecutable(),
    <String>['pub', 'get', '--offline'],
    workingDirectory: dir.path,
  );
  expect(
    pubGetRes.exitCode,
    0,
    reason:
        'Offline pub get in temp consumer pkg failed:\n'
        '${pubGetRes.stdout}\n${pubGetRes.stderr}',
  );

  expect(buildRunnerBin, isNotNull);
  return buildRunnerBin!;
}

void main() {
  final pkgRoot = _re2dartRoot();
  final dartBin = resolveDartExecutable();

  group('example/ verification & CLI --check', () {
    test(
      'dart run re2dart --check example exits 0 on up-to-date examples',
      () async {
        final res = await Process.run(
          dartBin,
          <String>[
            p.join(pkgRoot, 'bin', 're2dart.dart'),
            '--check',
            'example',
          ],
          workingDirectory: pkgRoot,
        );
        expect(
          res.exitCode,
          0,
          reason: 'stdout:\n${res.stdout}\nstderr:\n${res.stderr}',
        );
      },
    );

    test('all example/*.dart programs execute cleanly with exit 0', () async {
      final exampleFiles = <String>[
        p.join(pkgRoot, 'example', 'calc_scanner.dart'),
        p.join(pkgRoot, 'example', 'markdown_sink_scanner.dart'),
      ];
      for (final examplePath in exampleFiles) {
        final res = await Process.run(
          dartBin,
          <String>['run', examplePath],
          workingDirectory: pkgRoot,
        );
        expect(
          res.exitCode,
          0,
          reason:
              '$examplePath failed:\nstdout:\n${res.stdout}\nstderr:\n${res.stderr}',
        );
      }
    });

    test(
      'generates *.g.dart in temp copy, fails --check when stale/missing without '
      'writing, and passes --check after regeneration',
      () async {
        final tmp = Directory.systemTemp.createTempSync('re2dart_cli_check_');
        addTearDown(() => tmp.deleteSync(recursive: true));

        final srcDart = File(p.join(pkgRoot, 'example', 'calc_scanner.dart'));
        final copiedDart = File(p.join(tmp.path, 'calc_scanner.dart'))
          ..writeAsStringSync(srcDart.readAsStringSync());
        final copiedGDart = File(p.join(tmp.path, 'calc_scanner.g.dart'));

        // 1. Missing .g.dart -> --check must fail without creating .g.dart.
        final missingCheck = await _invokeCli(
          <String>['--check', copiedDart.path],
          workingDirectory: tmp.path,
        );
        expect(missingCheck.exitCode, isNonZero);
        expect(missingCheck.stderr, contains('calc_scanner.g.dart'));
        expect(copiedGDart.existsSync(), isFalse);

        // 2. Generate .g.dart -> exits 0 and writes formatted file.
        final genRes = await _invokeCli(
          <String>[tmp.path],
          workingDirectory: tmp.path,
        );
        expect(genRes.exitCode, 0, reason: genRes.stderr);
        expect(copiedGDart.existsSync(), isTrue);

        // 3. Up-to-date --check -> exits 0.
        final okCheck = await _invokeCli(
          <String>['--check', tmp.path],
          workingDirectory: tmp.path,
        );
        expect(okCheck.exitCode, 0, reason: okCheck.stderr);

        // 4. Modify .g.dart -> --check exits non-zero without overwriting!
        final originalBytes = copiedGDart.readAsStringSync();
        final staleBytes = '$originalBytes\n// stale edit\n';
        copiedGDart.writeAsStringSync(staleBytes);

        final staleCheck = await _invokeCli(
          <String>['--check', tmp.path],
          workingDirectory: tmp.path,
        );
        expect(staleCheck.exitCode, isNonZero);
        expect(staleCheck.stderr, contains('Out of date'));
        expect(copiedGDart.readAsStringSync(), staleBytes);
      },
    );
  });

  group('re2dart compile across all 6 modes and 3 input kinds', () {
    const allModes = <String>[
      'code',
      'table',
      'regexp',
      'json',
      'dot',
      'mermaid',
    ];

    test(
      'compiles --pattern across all 6 modes and strategies/layouts',
      () async {
        for (final mode in allModes) {
          final res = await _invokeCli(<String>[
            'compile',
            '--pattern=(?<key>[a-z]+)=(?<val>[0-9]+)',
            '--mode=$mode',
            '--match-policy=leftmostFirst',
          ]);
          expect(
            res.exitCode,
            0,
            reason: 'mode=$mode failed:\n${res.stderr}',
          );
          switch (mode) {
            case 'code':
              expect(res.stdout, contains('final class GeneratedScanner'));
              expect(res.stdout, contains('matchAsPrefix('));
            case 'table':
              expect(res.stdout, contains('static final ScannerTable table'));
              expect(res.stdout, contains('decodeScannerTable('));
            case 'regexp':
              expect(res.stdout, contains('RegExp('));
            case 'json':
              final ir = ScannerIr.fromJson(
                jsonDecode(res.stdout) as Map<String, Object?>,
              );
              expect(ir.rules.single.captures, hasLength(2));
            case 'dot':
              expect(res.stdout, contains('digraph'));
            case 'mermaid':
              expect(res.stdout, contains('stateDiagram-v2'));
          }
        }

        // Verify --code-strategy, --table-layout, and --no-unicode flags.
        final sfRes = await _invokeCli(<String>[
          'compile',
          '--pattern=[a-z0-9]+',
          '--mode=code',
          '--code-strategy=stateFunctions',
          '--no-unicode',
        ]);
        expect(sfRes.exitCode, 0, reason: sfRes.stderr);
        expect(sfRes.stdout, contains('GeneratedScanner'));

        final rdRes = await _invokeCli(<String>[
          'compile',
          '--pattern=[a-z0-9]+',
          '--mode=table',
          '--table-layout=rowDisplacement',
        ]);
        expect(rdRes.exitCode, 0, reason: rdRes.stderr);
        expect(rdRes.stdout, contains('ScannerTable.rowDisplacement'));
      },
    );

    test(
      'compiles .json rule spec across all 6 modes and writes -o file',
      () async {
        final tmp = Directory.systemTemp.createTempSync('re2dart_cli_json_');
        addTearDown(() => tmp.deleteSync(recursive: true));
        await _writeStandaloneConsumerPackage(tmp, re2dartPkgRoot: pkgRoot);

        final specFile = File(p.join(tmp.path, 'rules.json'))
          ..writeAsStringSync(
            jsonEncode(<String, Object?>{
              'unicode': true,
              'matchPolicy': 'longestMatch',
              'rules': <Object?>[
                <String, Object?>{
                  'name': 'ifKw',
                  'string': 'if',
                },
                <String, Object?>{
                  'name': 'ident',
                  'pattern': r'(?<id>[a-zA-Z_]\w*)',
                },
                <String, Object?>{
                  'name': 'num',
                  'pattern': r'[0-9]+',
                },
              ],
            }),
          );

        for (final mode in allModes) {
          final ext = switch (mode) {
            'code' || 'table' || 'regexp' => 'dart',
            'json' => 'json',
            'dot' => 'dot',
            'mermaid' => 'mmd',
            _ => 'txt',
          };
          final outFile = File(p.join(tmp.path, 'out_$mode.$ext'));
          final res = await _invokeCli(<String>[
            'compile',
            specFile.path,
            '--mode=$mode',
            '-o',
            outFile.path,
          ]);
          expect(res.exitCode, 0, reason: 'mode=$mode stderr: ${res.stderr}');
          expect(outFile.existsSync(), isTrue);
          expect(outFile.readAsStringSync(), isNotEmpty);

          if (ext == 'dart') {
            final fmtCheck = await Process.run(dartBin, <String>[
              'format',
              '--output=none',
              '--set-exit-if-changed',
              outFile.path,
            ]);
            expect(
              fmtCheck.exitCode,
              0,
              reason:
                  'mode=$mode output was not formatted:\n${fmtCheck.stderr}',
            );
          }
        }

        // Also verify re2dart-ir JSON round-trip compilation to code & table!
        final irJsonPath = p.join(tmp.path, 'out_json.json');
        final rtCodeRes = await _invokeCli(<String>[
          'compile',
          irJsonPath,
          '--mode=code',
        ]);
        expect(rtCodeRes.exitCode, 0, reason: rtCodeRes.stderr);
        expect(rtCodeRes.stdout, contains('final class GeneratedScanner'));
      },
    );

    test('compiles .dart scanner file across all 6 modes', () async {
      final calcPath = p.join(pkgRoot, 'example', 'calc_scanner.dart');
      for (final mode in allModes) {
        final res = await _invokeCli(<String>[
          'compile',
          calcPath,
          '--mode=$mode',
        ]);
        expect(
          res.exitCode,
          0,
          reason: 'calc_scanner mode=$mode failed:\n${res.stderr}',
        );
        switch (mode) {
          case 'code' || 'table' || 'regexp':
            expect(res.stdout, contains("part of 'calc_scanner.dart';"));
            expect(res.stdout, contains('final class _\$CalcScanner'));
          case 'json':
            final ir = ScannerIr.fromJson(
              jsonDecode(res.stdout) as Map<String, Object?>,
            );
            expect(ir.rules, isNotEmpty);
          case 'dot':
            expect(res.stdout, contains('digraph "CalcScanner"'));
          case 'mermaid':
            expect(res.stdout, contains('stateDiagram-v2'));
        }
      }
    });
  });

  group('end-to-end build_runner integration with build.yaml global override', () {
    test(
      'dart run build_runner build honors build.yaml mode override and matches '
      'dart run re2dart --check byte-for-byte',
      () async {
        final tmp = Directory.systemTemp.createTempSync(
          're2dart_build_runner_',
        );
        addTearDown(() => tmp.deleteSync(recursive: true));

        final buildRunnerBin = await _writeStandaloneConsumerPackage(
          tmp,
          re2dartPkgRoot: pkgRoot,
          buildYamlContent: '''
targets:
  \$default:
    builders:
      re2dart|re2dart:
        options:
          mode: table
          table_layout: rowDisplacement
''',
        );

        final libDir = Directory(p.join(tmp.path, 'lib'))
          ..createSync(recursive: true);
        File(p.join(libDir.path, 'mini_scanner.dart')).writeAsStringSync(r'''
import 'package:re2dart/re2dart.dart';

part 'mini_scanner.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class MiniScanner extends Scanner<String> {
  factory MiniScanner(String source) = _$MiniScanner;
  MiniScanner._(super.source);

  @ScanRule.string('fn')
  String _fn() => 'FN';

  @ScanRule(r'(?<id>[a-zA-Z]+)')
  String _id(String id) => 'ID:$id';

  @ScanRule(r'\s+')
  void _ws() {}
}

void main() {
  final s = MiniScanner('fn fnName');
  final out = <String>[];
  for (var t = s.scan(); t != null; t = s.scan()) {
    out.add(t);
  }
  if (out.join(',') != 'FN,ID:fnName') {
    throw StateError('Unexpected tokens: $out');
  }
}
''');

        final pkgConfigPath = p.join(
          tmp.path,
          '.dart_tool',
          'package_config.json',
        );
        final brRes = await Process.run(
          dartBin,
          <String>[
            '--packages=$pkgConfigPath',
            buildRunnerBin,
            'build',
            '--delete-conflicting-outputs',
          ],
          workingDirectory: tmp.path,
        );
        expect(
          brRes.exitCode,
          0,
          reason: 'build_runner failed:\n${brRes.stdout}\n${brRes.stderr}',
        );

        final gDartFile = File(p.join(libDir.path, 'mini_scanner.g.dart'));
        expect(gDartFile.existsSync(), isTrue);
        final gDartContent = gDartFile.readAsStringSync();
        expect(gDartContent, contains('ScannerTable.rowDisplacement('));

        // Verify `re2dart --check --mode=table --table-layout=rowDisplacement`
        // agrees byte-for-byte with `build_runner` output!
        final checkRes = await _invokeCli(
          <String>[
            '--check',
            '--mode=table',
            '--table-layout=rowDisplacement',
            'lib',
          ],
          workingDirectory: tmp.path,
        );
        expect(
          checkRes.exitCode,
          0,
          reason: 'CLI --check differed from build_runner:\n${checkRes.stderr}',
        );

        // Execute the build_runner-generated scanner!
        final execRes = await Process.run(
          dartBin,
          <String>[
            '--packages=$pkgConfigPath',
            p.join(libDir.path, 'mini_scanner.dart'),
          ],
          workingDirectory: tmp.path,
        );
        expect(
          execRes.exitCode,
          0,
          reason: 'Generated scanner execution failed:\n${execRes.stderr}',
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  });
}
