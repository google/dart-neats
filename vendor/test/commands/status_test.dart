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

import 'dart:io' show Directory;

import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/result.dart';

import '../test_project.dart';

void main() {
  late TestProject project;

  setUp(() async {
    project = await TestProject.start();
    await project.server.add(
      package(
        'foo',
        '1.0.0',
        dependencies: {'bar': '^2.0.0', 'path': '^1.9.0', 'meta': 'any'},
        lib: [d.file('foo.dart', 'void foo() {}\n')],
      ),
    );
    await project.server.add(
      package('bar', '2.0.0', lib: [d.file('bar.dart', 'void bar() {}\n')]),
    );
  });

  Future<List<PackageStatus>> status() async =>
      (await project.runJson(['status']) as StatusResult).packages;

  test('without vendored packages', () async {
    await app(vendorYaml: '{}').create();
    expect(await status(), isEmpty);
    expect((await project.run(['status'])).out, 'No vendored packages.\n');
  });

  test('reports the state of each package', () async {
    await app(
      vendorYaml: '''
vendored_dependencies:
  foo:
    package: foo
    version: 1.0.0
''',
    ).create();
    var foo = (await status()).single;
    expect(foo.name, 'foo');
    expect(foo.package, 'foo');
    expect(foo.state, PackageState.notVendored);

    expect((await project.run(['sync'])).exitCode, 0);
    foo = (await status()).single;
    expect(foo.state, PackageState.upToDate);
    expect(foo.editedFiles, isEmpty);

    project.write('vendor.yaml', '''
vendored_dependencies:
  foo:
    package: foo
    version: 1.0.0
    include: ['lib/**']
  my_bar:
    package: bar
    version: 2.0.0
''');
    expect((await status()).map((p) => (p.name, p.package, p.state)), [
      ('foo', 'foo', PackageState.outOfDate),
      ('my_bar', 'bar', PackageState.notVendored),
    ]);

    project.write('vendor.yaml', '{}');
    expect((await status()).single.state, PackageState.removed);
  });

  test('reports edited files', () async {
    await app(
      vendorYaml: '''
vendored_dependencies:
  foo:
    package: foo
    version: 1.0.0
''',
    ).create();
    expect((await project.run(['sync'])).exitCode, 0);
    project.write(
      'lib/src/third_party/foo/lib/foo.dart',
      'void foo() {} // x\n',
    );
    project.write('lib/src/third_party/foo/lib/new.dart', '');

    for (final withCache in [true, false]) {
      if (!withCache) {
        Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
      }
      final foo = (await status()).single;
      expect(foo.editedFiles.map((f) => (f.path, f.kind)), [
        ('lib/foo.dart', FileChangeKind.modified),
        ('lib/new.dart', FileChangeKind.added),
      ]);
    }

    expect(
      (await project.run(['status'])).out,
      allOf(
        contains('foo (package foo): up to date'),
        contains('  changes that are not in a patch:'),
        contains('    modified lib/foo.dart'),
        contains('    added lib/new.dart'),
      ),
    );
  });

  test('reports dependencies that nothing provides', () async {
    await app(
      vendorYaml: '''
vendored_dependencies:
  foo:
    package: foo
    version: 1.0.0
    import_rewrites:
      bar: bar
  bar:
    package: bar
    version: 2.0.0
''',
    ).create();
    project.write(
      'pubspec.yaml',
      '${project.read('pubspec.yaml')}dependencies:\n  path: ^1.9.0\n',
    );
    expect((await project.run(['sync'])).exitCode, 0);

    final packages = await status();
    expect(packages[0].missingDependencies, ['meta']);
    expect(packages[1].missingDependencies, isEmpty);
    expect(
      (await project.run(['status'])).out,
      contains('  depends on meta, which is neither vendored nor a dependency'),
    );
  });
}
