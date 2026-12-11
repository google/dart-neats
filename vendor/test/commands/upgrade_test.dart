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

import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/model/result.dart';
import 'package:vendor/src/store/git_repository.dart' show CommitId;

import '../test_git_repository.dart';
import '../test_project.dart';

void main() {
  late TestProject project;

  String library(String one, {String two = '2', String more = ''}) =>
      '''
int one() => $one;

int two() => $two;

int three() => 3;
$more''';

  const libraryPath = 'lib/src/third_party/foo/lib/foo.dart';

  setUp(() async {
    project = await TestProject.start();
    final server = project.server;
    await server.add(
      package('foo', '1.0.0', lib: [d.file('foo.dart', library('1'))]),
    );
    await server.add(
      package(
        'foo',
        '1.1.0',
        lib: [d.file('foo.dart', library('1', more: '\nint four() => 4;\n'))],
      ),
    );
    await server.add(
      package(
        'foo',
        '2.0.0',
        sdk: '^3.9.0',
        dependencies: {'meta': '^1.0.0'},
        lib: [d.file('foo.dart', library('1 + 0'))],
      ),
    );
    await server.add(
      package('foo', '3.0.0-dev', lib: [d.file('foo.dart', library('3'))]),
    );
    await app(
      vendorYaml: '''
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.0.0 # to be upgraded
''',
    ).create();
    await project.runJson(['sync']);
    project.write(libraryPath, library('1', two: '22'));
    await project.runJson(['patch', 'new', 'foo', 'my-patch']);
  });

  Future<SyncResult> upgrade(
    List<String> arguments, {
    int exitCode = 0,
  }) async =>
      await project.runJson(['upgrade', ...arguments], exitCode: exitCode)
          as SyncResult;

  test('moves a hosted package to a given version', () async {
    final result = await upgrade(['foo', '1.1.0']);
    check(result.packages.single).isA<PackageUpdated>();
    check(project.read('vendor.yaml'))
        .contains('      version: 1.1.0 # to be upgraded\n');
    check(project.read('vendor.lock')).contains('      version: 1.1.0\n');
    // The patch is merged into the new version.
    check(project.read(libraryPath))
        .equals(library('1', two: '22', more: '\nint four() => 4;\n'));
    await check(project.verify()).completes((it) => it.isEmpty());
    check(project.warnings).isEmpty();
  });

  test('moves a hosted package to the latest version', () async {
    project.write(
      'pubspec.yaml',
      project.read('pubspec.yaml').replaceFirst('^3.5.0', '^3.9.0'),
    );
    await project.runJson(['sync']);

    await upgrade(['foo']);
    check(project.read('vendor.lock')).contains('      version: 2.0.0\n');
    // The new version has a dependency that nothing provides.
    check(project.warnings).contains(
      'foo depends on meta, which is neither vendored nor a dependency of '
      'the root package.',
    );

    // Upgrading again changes nothing.
    final again = await upgrade(['foo']);
    check(again.packages.single).isA<PackageUnchanged>();
  });

  test('stops on a conflict that continue resolves', () async {
    project.write(libraryPath, library('11', two: '22'));
    await project.runJson(['patch', 'fixup', 'foo']);
    project.write(
      'pubspec.yaml',
      project.read('pubspec.yaml').replaceFirst('^3.5.0', '^3.9.0'),
    );
    await project.runJson(['sync']);

    final result = await upgrade(['foo', '2.0.0'], exitCode: 1);
    check(result.conflict!.patch).equals('my-patch');
    check(project.read(libraryPath)).contains('<<<<<<< HEAD\n');

    project.write(libraryPath, library('11 + 0', two: '22'));
    await project.runJson(['continue']);
    check(project.read('vendor.lock')).contains('      version: 2.0.0\n');
    await check(project.verify()).completes((it) => it.isEmpty());
  });

  test('restores vendor.yaml when the upgrade fails', () async {
    final config = project.read('vendor.yaml');
    for (final (arguments, message) in [
      (['foo', '2.0.0'], 'Package foo requires Dart SDK 3.9.0'),
      (['foo', '9.9.9'], 'Package foo has no version 9.9.9'),
      (['foo', 'newest'], '"newest" is not a version.'),
      (['other'], 'other is not in vendor.yaml.'),
      (<String>[], 'Expected a name and optionally a version.'),
    ]) {
      final result = await project.run(['upgrade', ...arguments]);
      check(because: '$arguments', result.exitCode).not((it) => it.equals(0));
      check(result.err).contains(message);
      check(project.read('vendor.yaml')).equals(config);
    }
    await check(project.verify()).completes((it) => it.isEmpty());
  });

  test('refuses to lose changes unless forced', () async {
    project.write(libraryPath, library('1', two: '222'));
    final refused = await project.run(['upgrade', 'foo', '1.1.0']);
    check(refused.exitCode).not((it) => it.equals(0));
    check(refused.err).contains('has changes that are not in a patch');
    check(project.read('vendor.yaml')).contains('version: 1.0.0');

    await upgrade(['foo', '1.1.0', '--force']);
    check(project.read(libraryPath))
        .equals(library('1', two: '22', more: '\nint four() => 4;\n'));
  });

  group('git', () {
    late TestGitRepository upstream;
    late CommitId first;

    setUp(() async {
      upstream = await TestGitRepository.create('upstream');
      first = await upstream.commit([
        d.file('pubspec.yaml', 'name: gitpkg\nenvironment:\n  sdk: ^3.0.0\n'),
        d.dir('lib', [d.file('gitpkg.dart', '// first\n')]),
      ]);
      project.write('vendor.yaml', '''
vendored_dependencies:
  gitpkg:
    package: gitpkg
    git:
      url: ${upstream.path}
      ref: main
''');
      await project.runJson(['sync', '--force']);
      check(project.read('vendor.lock')).contains('commit: $first');
    });

    test('moves to the commit that the ref names now', () async {
      final second = await upstream.commit([
        d.dir('lib', [d.file('gitpkg.dart', '// second\n')]),
      ]);
      check(((await project.runJson(['sync'])) as SyncResult).packages.single)
          .isA<PackageUnchanged>();

      final result = await upgrade(['gitpkg']);
      check(result.packages.single).isA<PackageUpdated>();
      check(project.read('vendor.lock')).contains('commit: $second');
      await d
          .file('app/lib/src/third_party/gitpkg/lib/gitpkg.dart', '// second\n')
          .validate();
      await check(project.verify()).completes((it) => it.isEmpty());
    });

    test('moves to a given ref', () async {
      await upstream.run(['tag', 'v1']);
      await upstream.commit([
        d.dir('lib', [d.file('gitpkg.dart', '// second\n')]),
      ]);
      await upgrade(['gitpkg']);

      await upgrade(['gitpkg', 'v1']);
      check(project.read('vendor.yaml')).contains('      ref: v1\n');
      check(project.read('vendor.lock'))
        ..contains('ref: v1')
        ..contains('commit: $first');
      await d
          .file('app/lib/src/third_party/gitpkg/lib/gitpkg.dart', '// first\n')
          .validate();
    });
  });
}
