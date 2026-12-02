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

import 'dart:io' show Platform;

import 'package:pub_semver/pub_semver.dart' show Version;
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/config.dart';
import 'package:vendor/src/exceptions.dart';
import 'package:vendor/src/git.dart';
import 'package:vendor/src/lock.dart';
import 'package:vendor/src/source/upstream.dart';

import '../test_git_repository.dart';
import '../test_project.dart';

void main() {
  late TestProject project;
  late Repository repository;

  setUp(() async {
    project = await TestProject.start();
    await d.dir('app').create();
    repository = await Repository.open(
      Git(Platform.environment, emptyFile: d.path('gitconfig')),
      d.path('repo'),
    );
    await project.server.add(
      package(
        'foo',
        '1.0.0',
        sdk: '^3.2.0',
        lib: [d.file('foo.dart', '// 1.0.0\n')],
      ),
    );
    await project.server.add(
      package('foo', '1.1.0', lib: [d.file('foo.dart', '// 1.1.0\n')]),
    );
  });

  Future<Upstream> fetch(String version, {LockedSource? pin, Uri? hostedUrl}) =>
      fetchUpstream(
        project.context,
        repository,
        package: 'foo',
        source: HostedSource(Version.parse(version), hostedUrl: hostedUrl),
        pin: pin,
      );

  Matcher failsWith(String message) => throwsA(
    isA<VendorFailure>().having((e) => e.message, 'message', contains(message)),
  );

  test('fetches and pins a hosted package', () async {
    final upstream = await fetch('1.0.0');

    final source = upstream.source as LockedHostedSource;
    expect(source.version, Version(1, 0, 0));
    expect(source.hostedUrl, project.server.url);
    expect(source.sha256, project.server.archiveHash('foo', '1.0.0'));
    expect(upstream.pubspec.name, 'foo');
    expect(upstream.pubspec.environment['sdk'].toString(), '^3.2.0');
    expect(
      await repository.readFile(upstream.tree, 'lib/foo.dart'),
      '// 1.0.0\n',
    );
    expect(project.server.requests, [
      'api/packages/foo',
      'archives/foo-1.0.0.tar.gz',
    ]);
  });

  test('does not fetch what the repository holds', () async {
    final first = await fetch('1.0.0');
    project.server.requests.clear();

    // With a pin nothing is requested.
    final pinned = await fetch('1.0.0', pin: first.source);
    expect(pinned.tree, first.tree);
    expect(pinned.source.toJson(), first.source.toJson());
    expect(project.server.requests, isEmpty);

    // Without a pin the hash is looked up, the archive is not downloaded.
    final unpinned = await fetch('1.0.0');
    expect(unpinned.tree, first.tree);
    expect(project.server.requests, ['api/packages/foo']);

    // Another version replaces what is held.
    final other = await fetch('1.1.0');
    expect(other.tree, isNot(first.tree));
    expect(project.server.requests, contains('archives/foo-1.1.0.tar.gz'));
  });

  test('a pin keeps the repository URL it was created with', () async {
    final first = await fetch(
      '1.0.0',
      hostedUrl: Uri.parse('${project.server.url}/'),
    );
    final again = await fetch('1.0.0', pin: first.source);
    expect(
      (again.source as LockedHostedSource).hostedUrl,
      Uri.parse('${project.server.url}/'),
    );
  });

  test('fails when the archive is not the pinned one', () async {
    final first = await fetch('1.0.0');
    await project.server.add(
      package('foo', '1.0.0', lib: [d.file('foo.dart', '// changed\n')]),
    );

    // What is held is used as long as it matches the pin.
    expect((await fetch('1.0.0', pin: first.source)).tree, first.tree);

    final other = await Repository.open(
      Git(Platform.environment, emptyFile: d.path('gitconfig')),
      d.path('other'),
    );
    expect(
      fetchUpstream(
        project.context,
        other,
        package: 'foo',
        source: HostedSource(Version(1, 0, 0)),
        pin: first.source,
      ),
      failsWith(
        'has sha256 ${project.server.archiveHash('foo', '1.0.0')}, but '
        'vendor.lock pins ${(first.source as LockedHostedSource).sha256}',
      ),
    );
  });

  test('fails for a version that does not exist', () async {
    expect(fetch('3.0.0'), failsWith('Package foo has no version 3.0.0'));
  });

  test('fails when the archive is not the listed one', () async {
    final first = await fetch('1.0.0');
    final pin = first.source as LockedHostedSource;
    project.server.replacedArchives['foo-1.0.0.tar.gz'] = project.server
        .archive('foo', '1.1.0');
    final served = project.server.archiveHash('foo', '1.1.0');
    final other = await Repository.open(
      Git(Platform.environment, emptyFile: d.path('gitconfig')),
      d.path('other'),
    );

    // The listing still has the pinned hash, the archive is what counts.
    await expectLater(
      fetchUpstream(
        project.context,
        other,
        package: 'foo',
        source: HostedSource(Version(1, 0, 0)),
        pin: pin,
      ),
      failsWith('has sha256 $served, but vendor.lock pins ${pin.sha256}'),
    );
    await expectLater(
      fetchUpstream(
        project.context,
        other,
        package: 'foo',
        source: HostedSource(Version(1, 0, 0)),
      ),
      failsWith('has sha256 $served, but the repository lists ${pin.sha256}'),
    );
    expect(await other.resolve('refs/vendor/upstream'), isNull);
  });

  test('pins the archive when the repository lists no hash', () async {
    project.server.provideHashes = false;
    final upstream = await fetch('1.0.0');
    expect(
      (upstream.source as LockedHostedSource).sha256,
      project.server.archiveHash('foo', '1.0.0'),
    );

    // The archive is downloaded again to compare it with the pin.
    project.server.replacedArchives['foo-1.0.0.tar.gz'] = project.server
        .archive('foo', '1.1.0');
    final other = await Repository.open(
      Git(Platform.environment, emptyFile: d.path('gitconfig')),
      d.path('other'),
    );
    expect(
      fetchUpstream(
        project.context,
        other,
        package: 'foo',
        source: HostedSource(Version(1, 0, 0)),
        pin: upstream.source,
      ),
      failsWith('but vendor.lock pins'),
    );
  });

  test('reads a pubspec.yaml without SDK constraint', () async {
    await project.server.add(
      d.dir('foo', [
        d.file('pubspec.yaml', 'name: foo\nversion: 4.0.0\n'),
        d.dir('lib', [d.file('foo.dart', '')]),
      ]),
    );
    final upstream = await fetch('4.0.0');
    expect(upstream.pubspec.environment, isEmpty);
  });

  group('git', () {
    late TestGitRepository upstream;
    late String commit;

    setUp(() async {
      upstream = await TestGitRepository.create('upstream');
      commit = await upstream.commit([
        d.file('README.md', '# Repository\n'),
        d.dir('pkgs/foo', [
          d.file('pubspec.yaml', 'name: foo\nversion: 0.1.0\n'),
          d.dir('lib', [d.file('foo.dart', '// git\n')]),
        ]),
        d.dir('pkgs/bar', [d.file('pubspec.yaml', 'name: bar\n')]),
      ]);
    });

    Future<Upstream> fetchGit({String path = 'pkgs/foo', LockedSource? pin}) =>
        fetchUpstream(
          project.context,
          repository,
          package: 'foo',
          source: GitSource(upstream.path, ref: 'main', path: path),
          pin: pin,
        );

    test('fetches and pins a package in a folder of a repository', () async {
      final fetched = await fetchGit();
      final source = fetched.source as LockedGitSource;
      expect(
        (source.url, source.ref, source.path, source.commit),
        (upstream.path, 'main', 'pkgs/foo', commit),
      );
      expect(fetched.pubspec.name, 'foo');
      expect(
        await repository.readFile(fetched.tree, 'lib/foo.dart'),
        '// git\n',
      );
      expect(await repository.readFile(fetched.tree, 'README.md'), isNull);
    });

    test('the pin holds when the branch moves', () async {
      final fetched = await fetchGit();
      await upstream.commit([
        d.dir('pkgs/foo/lib', [d.file('foo.dart', '// moved\n')]),
      ]);

      final pinned = await fetchGit(pin: fetched.source);
      expect(pinned.tree, fetched.tree);
      expect((pinned.source as LockedGitSource).commit, commit);

      final unpinned = await fetchGit();
      expect(unpinned.tree, isNot(fetched.tree));
      expect(
        await repository.readFile(unpinned.tree, 'lib/foo.dart'),
        '// moved\n',
      );
    });

    test('follows a symbolic link to the pubspec.yaml', () async {
      await upstream.run(['rm', '--quiet', 'pkgs/bar/pubspec.yaml']);
      await upstream.stageLink('pkgs/bar/pubspec.yaml', '../foo/pubspec.yaml');
      await upstream.commitStaged();
      expect((await fetchGit(path: 'pkgs/bar')).pubspec.name, 'foo');

      await upstream.stageLink('pkgs/bar/pubspec.yaml', 'name: foo');
      await upstream.commitStaged();
      await expectLater(
        fetchGit(path: 'pkgs/bar'),
        failsWith(
          'The pubspec.yaml of package foo is a symbolic link to a path '
          'that is not in the repository.',
        ),
      );
    });

    test('fails when the folder is not the package', () async {
      expect(
        fetchGit(path: 'pkgs/missing'),
        failsWith('There is no folder pkgs/missing in ${upstream.path}'),
      );
      // A file, a symbolic link and a submodule are not folders.
      await upstream.stageLink('link', 'pkgs/foo');
      await upstream.run([
        'update-index',
        '--add',
        '--cacheinfo',
        '160000,$commit,sub',
      ]);
      await upstream.commitStaged();
      for (final path in ['README.md', 'link', 'sub']) {
        await expectLater(
          fetchGit(path: path),
          failsWith('There is no folder $path in ${upstream.path}'),
        );
      }
      expect(
        fetchGit(path: 'pkgs/bar'),
        failsWith('Expected package foo and found package bar.'),
      );
      expect(
        fetchGit(path: '.'),
        failsWith('Package foo has no pubspec.yaml.'),
      );
    });
  });
}
