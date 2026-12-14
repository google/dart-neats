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

import 'dart:convert' show jsonEncode;

import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/model/result.dart';
import 'package:vendor/src/pub.dart';

import '../test_git_repository.dart';
import '../test_project.dart';

void main() {
  late TestProject project;

  const usesFoo = '''
import 'package:foo/foo.dart';

void main() => print(foo());
''';

  setUp(() async {
    project = await TestProject.start();
    await project.server.add(
      package(
        'foo',
        '1.0.0',
        dependencies: {'bar': '^1.0.0'},
        lib: [
          d.file('foo.dart', '''
import 'package:bar/bar.dart';

int foo() => bar();
'''),
        ],
      ),
    );
    await project.server.add(
      package('bar', '1.0.0', lib: [d.file('bar.dart', 'int bar() => 1;\n')]),
    );
    await app(
      dependencies: {'foo': '^1.0.0'},
      files: [
        d.dir('bin', [d.file('main.dart', usesFoo)]),
      ],
    ).create();
  });

  Future<RemoveResult> remove(List<String> arguments) async =>
      await project.runJson(['remove', ...arguments]) as RemoveResult;

  test('reverses vendor add', () async {
    await project.runJson(['add', 'foo']);
    project.write(
      'lib/src/third_party/foo/lib/foo.dart',
      '${project.read('lib/src/third_party/foo/lib/foo.dart')}// patched\n',
    );
    await project.runJson(['patch', 'new', 'foo', 'my-fix']);

    final result = await remove(['foo']);
    check(result.name).equals('foo');
    check(result.addedDependency).equals('foo:^1.0.0');
    check(result.rewrittenFiles).deepEquals(['bin/main.dart']);
    check(result.conflict).isNull();

    await d.dir('app', [
      d.file('bin/main.dart', usesFoo),
      d.file('pubspec.yaml', contains('  foo: ^1.0.0\n')),
      d.file('vendor.yaml', isNot(contains('foo'))),
      d.file('vendor.lock', isNot(contains('foo'))),
      d.dir('lib/src/third_party', [d.nothing('foo'), d.nothing('patch')]),
    ]).validate();
    await check(project.context.analysisErrors('.'))
        .completes((it) => it.equals(0));
    await check(project.verify()).completes((it) => it.isEmpty());
    check((await project.run(['remove', 'foo'])).err)
        .contains('foo is not in vendor.yaml.');
  });

  test('refuses to lose changes unless forced', () async {
    await project.runJson(['add', 'foo']);
    final config = project.read('vendor.yaml');
    project.write('lib/src/third_party/foo/lib/extra.dart', '// extra\n');

    final refused = await project.run(['remove', 'foo']);
    check(refused.exitCode).not((it) => it.equals(0));
    check(refused.err).contains('has changes that are not in a patch');
    check(project.read('vendor.yaml')).equals(config);
    await d
        .file('app/lib/src/third_party/foo/lib/extra.dart', '// extra\n')
        .validate();

    await remove(['foo', '--force']);
    await d.nothing('app/lib/src/third_party/foo').validate();
  });

  test('leaves pubspec.yaml alone when nothing imported the copy', () async {
    await project.runJson(['add', 'bar', '--no-rewrite', '--name', 'my_bar']);
    final pubspec = project.read('pubspec.yaml');

    final result = await remove(['my_bar']);
    check(result.addedDependency).isNull();
    check(result.rewrittenFiles).isEmpty();
    check(project.read('pubspec.yaml')).equals(pubspec);
  });

  test('keeps a dev dependency on the package as it is', () async {
    await project.runJson(['add', 'foo']);
    await project.server.add(
      package('foo', '2.0.0', lib: [d.file('foo.dart', 'int foo() => 2;\n')]),
    );
    await project.context.pubAdd(['dev:foo:^2.0.0']);
    final pubspec = project.read('pubspec.yaml');
    check(pubspec).contains('dev_dependencies:\n  foo: ^2.0.0\n');

    final result = await remove(['foo']);
    check(result.addedDependency).isNull();
    check(result.rewrittenFiles).deepEquals(['bin/main.dart']);
    check(project.read('bin/main.dart')).equals(usesFoo);
    check(project.read('pubspec.yaml')).equals(pubspec);
  });

  test('un-vendors a dependency of another vendored package', () async {
    await project.runJson(['add', 'bar', '--no-rewrite']);
    await project.runJson(['add', 'foo']);
    check(project.read('pubspec.yaml')).not((it) => it.contains('bar'));

    final result = await remove(['bar']);
    check(result.addedDependency).equals('bar:^1.0.0');
    check(project.read('vendor.yaml'))
      ..not((it) => it.contains('bar'))
      ..contains('  foo:\n');
    check(project.read('lib/src/third_party/foo/lib/foo.dart'))
        .contains("import 'package:bar/bar.dart';");
    check(project.read('pubspec.yaml')).contains('  bar: ^1.0.0\n');
    await check(project.context.analysisErrors('.'))
        .completes((it) => it.equals(0));
    await check(project.verify()).completes((it) => it.isEmpty());
  });

  test('adds a package from git back as a git dependency', () async {
    final upstream = await TestGitRepository.create('upstream');
    await upstream.commit([
      d.file('pubspec.yaml', 'name: gitpkg\nenvironment:\n  sdk: ^3.0.0\n'),
      d.dir('lib', [d.file('gitpkg.dart', 'int git() => 1;\n')]),
    ]);
    await project.runJson(['add', 'gitpkg', '--git-url', upstream.path]);
    await d.dir('app/.dart_tool/vendor/git/gitpkg').validate();

    final result = await remove(['gitpkg']);
    await d.nothing('app/.dart_tool/vendor/git/gitpkg').validate();
    await d.nothing('app/.dart_tool/vendor/cache/gitpkg').validate();
    check(result.addedDependency).equals(
      'gitpkg:${jsonEncode({
        'git': {'url': upstream.path, 'path': '.'},
      })}',
    );
    check(project.read('pubspec.yaml')).contains('  gitpkg:\n    git:');
  });

  test('prints what it did', () async {
    await project.runJson(['add', 'foo']);
    final result = await project.run(['remove', 'foo']);
    check(result.exitCode).equals(0);
    check(result.out).equals('''
Removed foo from vendor.yaml
Added foo:^1.0.0 to pubspec.yaml
Rewrote imports in bin/main.dart
''');
  });
}
