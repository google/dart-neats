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

import 'dart:convert' show JsonDecoder;
import 'dart:io' show Directory, File;

import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/model/result.dart';

import '../checks_ext.dart';
import '../test_project.dart';

void main() {
  late TestProject project;

  const vendorFoo = '''
import_rewrites:
  foo: foo
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.0.0
''';

  setUp(() async {
    project = await TestProject.start();
    await project.server.add(
      package('foo', '1.0.0', lib: [d.file('foo.dart', 'void foo() {}\n')]),
    );
    await project.server.add(
      package('foo', '1.1.0', lib: [d.file('foo.dart', 'void foo() {}\n')]),
    );
    await app(vendorYaml: vendorFoo).create();
    await check(project.run(['sync'])).completes((it) => it.exitCode.equals(0));
  });

  Future<List<Problem>> problems() async {
    final before = _snapshot();
    final result = await project.run(['verify', '--json']);
    final verified = Result.fromJson(_json(result.out)) as VerifyResult;
    check(result.exitCode).equals(verified.problems.isEmpty ? 0 : 1);
    // Verifying changes nothing outside .dart_tool/.
    check(_snapshot()).deepEquals(before);
    return verified.problems;
  }

  test('succeeds after sync', () async {
    await check(problems()).completes((it) => it.isEmpty());
    final result = await project.run(['verify']);
    check(result.exitCode).equals(0);
    check(result.out).equals('Vendored packages are up to date.\n');
  });

  test('succeeds without the scratch repository', () async {
    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    project.server.requests.clear();
    await check(problems()).completes((it) => it.isEmpty());
    check(project.server.requests).contains('archives/foo-1.0.0.tar.gz');
  });

  test('reports files that differ', () async {
    project.write(
      'lib/src/third_party/foo/lib/foo.dart',
      'void foo() {} // x\n',
    );
    project.write('lib/src/third_party/foo/extra.txt', '');

    final problem = (await problems()).single;
    check(problem.name).equals('foo');
    check(problem.message)
        .contains('is not what vendor.lock and its patches describe');
    check(problem.files.map((f) => '$f'))
        .deepEquals(['added extra.txt', 'modified lib/foo.dart']);

    final result = await project.run(['verify']);
    check(result.exitCode).equals(1);
    check(result.out)
      ..contains('  modified lib/foo.dart')
      ..contains('vendor sync');
  });

  test('reports a missing folder', () async {
    Directory(d.path('app/lib/src/third_party/foo'))
        .deleteSync(recursive: true);
    await check(problems()).completes(
      (it) =>
          it.single.message.equals('lib/src/third_party/foo does not exist.'),
    );
  });

  test('reports a vendor.yaml that was not applied', () async {
    project.write('vendor.yaml', '''
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.1.0
    language_version: upstream
  other:
    package: foo
    hosted:
      version: 1.0.0
''');
    check((await problems()).map((p) => p.message)).deepEquals([
      'The import_rewrites of the root package in vendor.yaml have not been '
          'applied.',
      'For foo, hosted.version is 1.1.0 in vendor.yaml and 1.0.0 in vendor.lock.',
      'For foo, language_version is upstream in vendor.yaml and absent in '
          'vendor.lock.',
      'other is not vendored.',
    ]);

    project.write('vendor.yaml', '{}');
    check((await problems()).map((p) => p.message))
        .contains('foo is vendored and not in vendor.yaml.');
  });

  test('reports a renamed root package', () async {
    project.write(
      'pubspec.yaml',
      project.read('pubspec.yaml').replaceFirst('myapp', 'renamed'),
    );
    check((await problems()).map((p) => p.message)).contains(
      'vendor.lock was written for the root package myapp, and '
      'pubspec.yaml says renamed.',
    );
  });

  test('reports an archive that differs from vendor.lock', () async {
    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    await project.server.add(
      package('foo', '1.0.0', lib: [d.file('foo.dart', 'void evil() {}\n')]),
    );
    await check(problems())
        .completes((it) => it.single.message.contains('vendor.lock pins'));
  });

  test('reports an SDK constraint that is too low', () async {
    project.write(
      'pubspec.yaml',
      project.read('pubspec.yaml').replaceFirst('^3.5.0', '^2.19.0'),
    );
    await check(problems()).completes(
      (it) => it.single.message.contains('Package foo requires Dart SDK 3.0.0'),
    );
  });

  test('reports formatting of another language version', () async {
    await project.server.add(
      package(
        'styled',
        '1.0.0',
        lib: [d.file('a.dart', 'void f(){g(1,2,);}\nvoid g(int a,int b){}\n')],
      ),
    );
    project.write('vendor.yaml', '''
vendored_dependencies:
  styled:
    package: styled
    hosted:
      version: 1.0.0
''');
    await check(project.run(['sync', '--force']))
        .completes((it) => it.exitCode.equals(0));
    await check(problems()).completes((it) => it.isEmpty());

    project.write(
      'pubspec.yaml',
      project.read('pubspec.yaml').replaceFirst('^3.5.0', '^3.8.0'),
    );
    final problem = (await problems()).single;
    check(problem.files.single.path).equals('lib/a.dart');

    await check(project.run(['sync'])).completes((it) => it.exitCode.equals(0));
    await check(problems()).completes((it) => it.isEmpty());
  });
}

Map<String, Object?> _json(String source) =>
    (const JsonDecoder().convert(source) as Map).cast();

/// The files of the root package outside `.dart_tool/`, with their contents.
Map<String, String> _snapshot() {
  final root = Directory(d.path('app'));
  return {
    for (final entity in root.listSync(recursive: true))
      if (entity is File && !entity.path.contains('.dart_tool'))
        entity.path: entity.readAsStringSync(),
  };
}
