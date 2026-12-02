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

import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/result.dart';

import '../test_project.dart';

void main() {
  late TestProject project;

  const vendorFoo = '''
import_rewrites:
  foo: foo
vendored_dependencies:
  foo:
    package: foo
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
    expect((await project.run(['sync'])).exitCode, 0);
  });

  Future<List<Problem>> problems() async {
    final before = _snapshot();
    final result = await project.run(['verify', '--json']);
    final verified = Result.fromJson(_json(result.out)) as VerifyResult;
    expect(result.exitCode, verified.problems.isEmpty ? 0 : 1);
    // Verifying changes nothing outside .dart_tool/.
    expect(_snapshot(), before);
    return verified.problems;
  }

  test('succeeds after sync', () async {
    expect(await problems(), isEmpty);
    final result = await project.run(['verify']);
    expect(result.exitCode, 0);
    expect(result.out, 'Vendored packages are up to date.\n');
  });

  test('succeeds without the scratch repository', () async {
    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    project.server.requests.clear();
    expect(await problems(), isEmpty);
    expect(project.server.requests, contains('archives/foo-1.0.0.tar.gz'));
  });

  test('reports files that differ', () async {
    project.write(
      'lib/src/third_party/foo/lib/foo.dart',
      'void foo() {} // x\n',
    );
    project.write('lib/src/third_party/foo/extra.txt', '');

    final problem = (await problems()).single;
    expect(problem.name, 'foo');
    expect(
      problem.message,
      contains('is not what vendor.lock and its patches describe'),
    );
    expect(problem.files.map((f) => '$f'), [
      'added extra.txt',
      'modified lib/foo.dart',
    ]);

    final result = await project.run(['verify']);
    expect(result.exitCode, 1);
    expect(
      result.out,
      allOf(contains('  modified lib/foo.dart'), contains('vendor sync')),
    );
  });

  test('reports a missing folder', () async {
    Directory(
      d.path('app/lib/src/third_party/foo'),
    ).deleteSync(recursive: true);
    expect(
      (await problems()).single.message,
      'lib/src/third_party/foo does not exist.',
    );
  });

  test('reports a vendor.yaml that was not applied', () async {
    project.write('vendor.yaml', '''
vendored_dependencies:
  foo:
    package: foo
    version: 1.1.0
    language_version: upstream
  other:
    package: foo
    version: 1.0.0
''');
    expect((await problems()).map((p) => p.message), [
      'The import_rewrites of the root package in vendor.yaml have not been '
          'applied.',
      'For foo, version is 1.1.0 in vendor.yaml and 1.0.0 in vendor.lock.',
      'For foo, language_version is upstream in vendor.yaml and absent in '
          'vendor.lock.',
      'other is not vendored.',
    ]);

    project.write('vendor.yaml', '{}');
    expect(
      (await problems()).map((p) => p.message),
      contains('foo is vendored and not in vendor.yaml.'),
    );
  });

  test('reports a renamed root package', () async {
    project.write(
      'pubspec.yaml',
      project.read('pubspec.yaml').replaceFirst('myapp', 'renamed'),
    );
    expect(
      (await problems()).map((p) => p.message),
      contains(
        'vendor.lock was written for the root package myapp, and '
        'pubspec.yaml says renamed.',
      ),
    );
  });

  test('reports an archive that differs from vendor.lock', () async {
    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    await project.server.add(
      package('foo', '1.0.0', lib: [d.file('foo.dart', 'void evil() {}\n')]),
    );
    expect((await problems()).single.message, contains('vendor.lock pins'));
  });

  test('reports an SDK constraint that is too low', () async {
    project.write(
      'pubspec.yaml',
      project.read('pubspec.yaml').replaceFirst('^3.5.0', '^2.19.0'),
    );
    expect(
      (await problems()).single.message,
      contains('Package foo requires Dart SDK 3.0.0'),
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
    version: 1.0.0
''');
    expect((await project.run(['sync', '--force'])).exitCode, 0);
    expect(await problems(), isEmpty);

    project.write(
      'pubspec.yaml',
      project.read('pubspec.yaml').replaceFirst('^3.5.0', '^3.8.0'),
    );
    final problem = (await problems()).single;
    expect(problem.files.single.path, 'lib/a.dart');

    expect((await project.run(['sync'])).exitCode, 0);
    expect(await problems(), isEmpty);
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
