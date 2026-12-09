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

import 'dart:convert' show jsonDecode;
import 'dart:io' show File, Platform, Process;

import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/cli.dart';
import 'package:vendor/src/version.dart';

import 'test_project.dart';

void main() {
  late TestProject project;

  setUp(() async {
    project = await TestProject.start();
    await project.server.add(
      package('foo', '1.0.0', lib: [d.file('foo.dart', 'void foo() {}\n')]),
    );
    await app(
      vendorYaml: '''
vendored_dependencies:
  foo:
    package: foo
    version: 1.0.0
''',
    ).create();
  });

  test('runs sync when no command is given', () async {
    final result = await project.run([]);
    check(result.exitCode).equals(0);
    check(result.out).equals('Added lib/src/third_party/foo\n');
    check(project.log).contains('Vendoring foo into lib/src/third_party/foo');

    check(
      (await project.run([])).out,
    ).equals('Vendored packages are up to date.\n');
  });

  test('--json prints only JSON on the standard output', () async {
    final result = await project.run(['sync', '--json']);
    check(jsonDecode(result.out)).isA<Map<String, Object?>>().deepEquals({
      'result': 'sync',
      'packages': [
        {'name': 'foo', 'change': 'added'},
      ],
      'rewritten_files': <String>[],
      'conflict': null,
    });
  });

  test('--help', () async {
    final result = await project.run(['--help']);
    check(result.exitCode).equals(0);
    check(result.out)
      ..contains('Usage: dart run vendor [command] [arguments]')
      ..contains('sync')
      ..contains('verify')
      ..contains('status')
      ..contains('add')
      ..contains('remove')
      ..contains('upgrade')
      ..contains('patch')
      ..contains('continue')
      ..contains('abort');
    await d.nothing('app/vendor.lock').validate();

    check(
      (await project.run(['sync', '--help'])).out,
    ).contains('Usage: dart run vendor sync [arguments]');
  });

  test('usage errors', () async {
    for (final arguments in [
      ['unknown'],
      ['--unknown'],
      ['sync', '--unknown'],
    ]) {
      final result = await project.run(arguments);
      check(because: '$arguments', result.exitCode).equals(64);
      check(result.err).contains('Usage: dart run vendor');
    }
  });

  test('needs a package configuration', () async {
    final config = File(d.path('app/.dart_tool/package_config.json'));
    final contents = config.readAsStringSync();
    config.parent.deleteSync(recursive: true);
    for (final arguments in [
      ['sync'],
      ['status'],
      ['verify', '--json'],
    ]) {
      final result = await project.run(arguments);
      check(result.exitCode).equals(78);
      check(result.out).isEmpty();
      check(result.err).equals(
        'There is no package configuration for ${d.path('app')}, run '
        '"dart pub get".\n',
      );
    }
    await d.nothing('app/.dart_tool').validate();

    // A package in a workspace has it in the folder of the workspace.
    File(d.path('.dart_tool/package_config.json'))
      ..createSync(recursive: true)
      ..writeAsStringSync(contents);
    check((await project.run(['status'])).exitCode).equals(0);
  });

  test('--directory selects the root package', () async {
    final out = StringBuffer();
    final exitCode = await runVendor(
      ['--directory', d.path('app'), 'status', '--json'],
      out: out,
      err: StringBuffer(),
    );
    check(exitCode).equals(0);
    check(jsonDecode('$out')).isA<Map<String, Object?>>().deepEquals({
      'result': 'status',
      'packages': [
        {
          'name': 'foo',
          'package': 'foo',
          'state': 'notVendored',
          'edited_files': <Object?>[],
          'patches': <Object?>[],
          'unlisted_patches': <Object?>[],
          'missing_dependencies': <Object?>[],
        },
      ],
      'conflict': null,
    });
  });

  test('the executable reports failures with an exit code', () async {
    final result = await Process.run(Platform.resolvedExecutable, [
      'run',
      'vendor',
      '--directory',
      d.path('missing'),
      'verify',
    ]);
    check(result.stdout).isA<String>().isEmpty();
    check(
      result.stderr,
    ).isA<String>().contains('There is no package configuration for ');
    check(result.exitCode).equals(78);
    check(packageVersion).isNotEmpty();
  });
}
