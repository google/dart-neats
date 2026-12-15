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

import 'dart:io' show Directory, File;

import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/model/result.dart';

import '../checks_ext.dart';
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
    await check(status()).completes((it) => it.isEmpty());
    await check(project.run(['status']))
        .completes((it) => it.out.equals('No vendored packages.\n'));
  });

  test('reports the state of each package', () async {
    await app(
      vendorYaml: '''
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.0.0
''',
    ).create();
    var foo = (await status()).single;
    check(foo.name).equals('foo');
    check(foo.package).equals('foo');
    check(foo.state).equals(PackageState.notVendored);

    await check(project.run(['sync'])).completes((it) => it.exitCode.equals(0));
    foo = (await status()).single;
    check(foo.state).equals(PackageState.upToDate);
    check(foo.editedFiles).isEmpty();

    project.write('vendor.yaml', '''
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.0.0
    include: ['lib/**']
  my_bar:
    package: bar
    hosted:
      version: 2.0.0
''');
    check((await status()).map((p) => (p.name, p.package, p.state)))
        .deepEquals([
          ('foo', 'foo', PackageState.outOfDate),
          ('my_bar', 'bar', PackageState.notVendored),
        ]);

    project.write('vendor.yaml', '{}');
    await check(status()).completes(
      (it) =>
          it.single.has((p) => p.state, 'state').equals(PackageState.removed),
    );
  });

  test('reports edited files', () async {
    await app(
      vendorYaml: '''
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.0.0
''',
    ).create();
    await check(project.run(['sync'])).completes((it) => it.exitCode.equals(0));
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
      check(foo.editedFiles.map((f) => (f.path, f.kind))).deepEquals([
        ('lib/foo.dart', FileChangeKind.modified),
        ('lib/new.dart', FileChangeKind.added),
      ]);
    }

    await check(project.run(['status'])).completes(
      (it) => it.out
        ..contains('foo (package foo): up to date')
        ..contains('  changes that are not in a patch:')
        ..contains('    modified lib/foo.dart')
        ..contains('    added lib/new.dart'),
    );
  });

  test('reports dependencies that nothing provides', () async {
    await app(
      vendorYaml: '''
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.0.0
    import_rewrites:
      bar: bar
  bar:
    package: bar
    hosted:
      version: 2.0.0
''',
    ).create();
    project.write(
      'pubspec.yaml',
      '${project.read('pubspec.yaml')}dependencies:\n  path: ^1.9.0\n',
    );
    await check(project.run(['sync'])).completes((it) => it.exitCode.equals(0));

    final packages = await status();
    check(packages[0].missingDependencies).deepEquals(['meta']);
    check(packages[1].missingDependencies).isEmpty();
    await check(project.run(['status'])).completes(
      (it) => it.out.contains(
        '  depends on meta, which is neither vendored nor a dependency',
      ),
    );
  });

  test('reads a vendored pubspec that is not UTF-8', () async {
    await app(
      vendorYaml: '''
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.0.0
''',
    ).create();
    await check(project.run(['sync'])).completes((it) => it.exitCode.equals(0));
    // "é" in ISO-8859-1, in a comment.
    final file = File(
      d.path('app/lib/src/third_party/foo/vendored-pubspec.yaml'),
    );
    file.writeAsBytesSync([...file.readAsBytesSync(), 0x23, 0xE9, 0x0A]);

    final foo = (await status()).single;
    check(foo.missingDependencies).deepEquals(['bar', 'path', 'meta']);
    check(foo.editedFiles.map((f) => f.path))
        .deepEquals(['vendored-pubspec.yaml']);
  });
}
