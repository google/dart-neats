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

import 'dart:io' show Directory, Link;

import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/model/lock.dart';
import 'package:vendor/src/model/result.dart';
import 'package:vendor/src/store/git_repository.dart' show CommitId;
import 'package:vendor/src/util/exceptions.dart';

import '../test_git_repository.dart';
import '../test_project.dart';

void main() {
  late TestProject project;
  late TestGitRepository upstream;
  late CommitId first;

  String vendorYaml({String ref = 'main'}) =>
      '''
import_rewrites:
  foo: foo
vendored_dependencies:
  foo:
    package: foo
    git:
      url: ${upstream.path}
      ref: $ref
      path: pkgs/foo
''';

  setUp(() async {
    project = await TestProject.start();
    upstream = await TestGitRepository.create('upstream');
    first = await upstream.commit([
      d.dir('pkgs/foo', [
        d.file('pubspec.yaml', 'name: foo\nenvironment:\n  sdk: ^3.0.0\n'),
        d.file('LICENSE', 'license\n'),
        d.dir('lib', [
          d.file('foo.dart', "import 'package:foo/src/a.dart';\n"),
          d.dir('src', [d.file('a.dart', '// first\n')]),
        ]),
        d.dir('test', [d.file('foo_test.dart', '// test\n')]),
      ]),
    ]);
    await app(vendorYaml: vendorYaml()).create();
  });

  Future<SyncResult> sync() async =>
      await project.runJson(['sync']) as SyncResult;

  Future<List<Problem>> verify() => project.verify();

  test('vendors a package from a git repository', () async {
    check((await sync()).packages.single).isA<PackageAdded>();

    final source =
        VendorLock.fromYaml(project.read('vendor.lock'))
                .dependencies['foo']!
                .source
            as LockedGitSource;
    check((source.url, source.ref, source.path, source.commit))
        .equals((upstream.path, 'main', 'pkgs/foo', first.value));
    await d.dir('app', [
      d.dir('lib/src/third_party/foo', [
        d.file('vendored-pubspec.yaml', contains('name: foo')),
        d.file('LICENSE', 'license\n'),
        d.nothing('test'),
        d.nothing('pkgs'),
        d.file(
          'lib/foo.dart',
          "import 'package:myapp/src/third_party/foo/lib/src/a.dart';\n",
        ),
      ]),
    ]).validate();
    await check(verify()).completes((it) => it.isEmpty());
  });

  test('stays at the pinned commit until the ref changes', () async {
    await sync();
    final second = await upstream.commit([
      d.dir('pkgs/foo/lib/src', [d.file('a.dart', '// second\n')]),
    ]);
    await upstream.run(['tag', 'v2']);

    check((await sync()).packages.single).isA<PackageUnchanged>();
    await check(verify()).completes((it) => it.isEmpty());
    check(project.read('vendor.lock')).contains('commit: $first');

    // Without the scratch repository the pinned commit is fetched again.
    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    await check(verify()).completes((it) => it.isEmpty());
    check((await sync()).packages.single).isA<PackageUnchanged>();

    project.write('vendor.yaml', vendorYaml(ref: 'v2'));
    check((await verify()).single.message).contains('For foo, git.ref is');
    check((await sync()).packages.single).isA<PackageUpdated>();
    check(project.read('vendor.lock'))
      ..contains('ref: v2')
      ..contains('commit: $second');
    await d
        .file('app/lib/src/third_party/foo/lib/src/a.dart', '// second\n')
        .validate();
  });

  test('vendors a symbolic link to a file as that file', () async {
    // The license of the repository, linked from the package.
    await upstream.commit([d.file('LICENSE', 'license of the repository\n')]);
    await upstream.run(['rm', '--quiet', 'pkgs/foo/LICENSE']);
    await upstream.stageLink('pkgs/foo/LICENSE', '../../LICENSE');
    await upstream.stageLink('pkgs/foo/lib/alias.dart', './src/a.dart');
    await upstream.commitStaged();

    check((await sync()).packages.single).isA<PackageAdded>();
    await d.dir('app/lib/src/third_party/foo', [
      d.file('LICENSE', 'license of the repository\n'),
      d.file('lib/alias.dart', '// first\n'),
    ]).validate();
    check(Link(d.path('app/lib/src/third_party/foo/LICENSE')).existsSync())
        .isFalse();
    await check(verify()).completes((it) => it.isEmpty());

    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    await check(verify()).completes((it) => it.isEmpty());
  });

  test('refuses a symbolic link that does not lead to a file', () async {
    await upstream.stageLink('pkgs/foo/lib/folder', 'src');
    await upstream.stageLink('pkgs/foo/lib/gone.dart', 'missing.dart');
    await upstream.stageLink(
      'pkgs/foo/lib/outside.dart',
      '../../../../elsewhere.dart',
    );
    await upstream.stageLink('pkgs/foo/NOTICE', 'missing');
    await upstream.run([
      'update-index',
      '--add',
      '--cacheinfo',
      '160000,$first,pkgs/foo/lib/sub',
    ]);
    await upstream.commitStaged();

    final result = await project.run(['sync']);
    check(result.exitCode).equals(ExitCode.data.code);
    check(result.err)
      ..contains('  lib/folder (symbolic link to a folder)\n')
      ..contains(
        '  lib/gone.dart (symbolic link to a path that is not in the '
        'repository)\n',
      )
      ..contains(
        '  lib/outside.dart (symbolic link to a path outside the '
        'repository)\n',
      )
      ..contains('  lib/sub (submodule)\n')
      ..not((it) => it.contains('NOTICE'));
    await d.nothing('app/lib/src/third_party/foo').validate();

    // Without them among the included files the package is vendored.
    project.write(
      'vendor.yaml',
      '${vendorYaml()}    include: [pubspec.yaml, LICENSE, lib/foo.dart, lib/src/**]\n',
    );
    check((await sync()).packages.single).isA<PackageAdded>();
    await d.dir('app/lib/src/third_party/foo/lib', [
      d.nothing('folder'),
      d.nothing('gone.dart'),
      d.nothing('sub'),
    ]).validate();
  });

  test('fails when the repository cannot be fetched', () async {
    project.write(
      'vendor.yaml',
      vendorYaml().replaceFirst(upstream.path, d.path('nowhere')),
    );
    final result = await project.run(['sync']);
    check(result.exitCode).not((it) => it.equals(0));
    check(result.err).contains('Unable to fetch main from');
    await d.dir('app', [d.nothing('vendor.lock'), d.nothing('lib')]).validate();
  });
}
