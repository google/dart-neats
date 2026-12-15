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

import 'dart:convert' show utf8;

import 'package:checks/checks.dart';
import 'package:pub_semver/pub_semver.dart' show Version;
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/model/config.dart';
import 'package:vendor/src/model/lock.dart';
import 'package:vendor/src/source/model.dart';
import 'package:vendor/src/source/upstream.dart';
import 'package:vendor/src/store/tree_store.dart';
import 'package:vendor/src/util/exceptions.dart';

import '../checks_ext.dart';
import '../test_git_repository.dart';
import '../test_project.dart';

void main() {
  late TestProject project;
  late TreeStore store;

  setUp(() async {
    project = await TestProject.start();
    await d.dir('app').create();
    store = await TreeStore.open(project.context, 'foo');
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
        store,
        name: 'foo',
        package: 'foo',
        source: HostedSource(Version.parse(version), url: hostedUrl),
        pin: pin,
      );

  /// Reads the text file at [path] in [tree], `null` if there is none.
  Future<String?> read(TreeId tree, String path) async {
    final bytes = await store.readFile(tree, path);
    if (bytes == null) {
      return null;
    }
    return utf8.decode(bytes);
  }

  test('fetches and pins a hosted package', () async {
    final upstream = await fetch('1.0.0');

    final source = upstream.source as LockedHostedSource;
    check(source.version).equals(Version(1, 0, 0));
    check(source.url).equals(project.server.url);
    check(source.sha256).equals(project.server.archiveHash('foo', '1.0.0'));
    check(upstream.pubspec.name).equals('foo');
    check(upstream.pubspec.environment['sdk'].toString()).equals('^3.2.0');
    await check(read(upstream.tree, 'lib/foo.dart'))
        .completes((it) => it.equals('// 1.0.0\n'));
    check(project.server.requests)
        .deepEquals(['api/packages/foo', 'archives/foo-1.0.0.tar.gz']);
  });

  test('does not fetch what the repository holds', () async {
    final first = await fetch('1.0.0');
    project.server.requests.clear();

    // With a pin nothing is requested.
    final pinned = await fetch('1.0.0', pin: first.source);
    check(pinned.tree).equals(first.tree);
    check(pinned.source.toJson()).deepEquals(first.source.toJson());
    check(project.server.requests).isEmpty();

    // Without a pin the archive is downloaded, to pin it.
    final unpinned = await fetch('1.0.0');
    check(unpinned.tree).equals(first.tree);
    check(project.server.requests)
        .deepEquals(['api/packages/foo', 'archives/foo-1.0.0.tar.gz']);

    // Another version replaces what is held.
    final other = await fetch('1.1.0');
    check(other.tree).not((it) => it.equals(first.tree));
    check(project.server.requests).contains('archives/foo-1.1.0.tar.gz');
  });

  test('a pin keeps the repository URL it was created with', () async {
    final first = await fetch(
      '1.0.0',
      hostedUrl: Uri.parse('${project.server.url}/'),
    );
    final again = await fetch('1.0.0', pin: first.source);
    check((again.source as LockedHostedSource).url)
        .equals(Uri.parse('${project.server.url}/'));
  });

  test('fails when the archive is not the pinned one', () async {
    final first = await fetch('1.0.0');
    await project.server.add(
      package('foo', '1.0.0', lib: [d.file('foo.dart', '// changed\n')]),
    );

    // What is held is used as long as it matches the pin.
    check((await fetch('1.0.0', pin: first.source)).tree).equals(first.tree);

    final other = await TreeStore.open(project.context, 'other');
    await check(
      fetchUpstream(
        project.context,
        other,
        name: 'other',
        package: 'foo',
        source: HostedSource(Version(1, 0, 0)),
        pin: first.source,
      ),
    ).throws<VendorFailure>(
      (it) => it.message.contains(
        'has sha256 ${project.server.archiveHash('foo', '1.0.0')}, but '
        'vendor.lock pins ${(first.source as LockedHostedSource).sha256}',
      ),
    );
  });

  test('fails for a version that does not exist', () async {
    await check(fetch('3.0.0')).throws<VendorFailure>(
      (it) => it.message.contains('Package foo has no version 3.0.0'),
    );
  });

  test('fails when the archive is not the listed one', () async {
    final first = await fetch('1.0.0');
    final pin = first.source as LockedHostedSource;
    project.server.replacedArchives['foo-1.0.0.tar.gz'] = project.server
        .archive('foo', '1.1.0');
    final served = project.server.archiveHash('foo', '1.1.0');
    final other = await TreeStore.open(project.context, 'other');

    // The listing still has the pinned hash, the archive is what counts.
    await check(
      fetchUpstream(
        project.context,
        other,
        name: 'other',
        package: 'foo',
        source: HostedSource(Version(1, 0, 0)),
        pin: pin,
      ),
    ).throws<VendorFailure>(
      (it) => it.message.contains(
        'has sha256 $served, but vendor.lock pins ${pin.sha256}',
      ),
    );
    await check(
      fetchUpstream(
        project.context,
        other,
        name: 'other',
        package: 'foo',
        source: HostedSource(Version(1, 0, 0)),
      ),
    ).throws<VendorFailure>(
      (it) => it.message.contains(
        'has sha256 $served, but the repository lists ${pin.sha256}',
      ),
    );

    // Nothing of the archive that was served is held: the pinned one is
    // downloaded.
    project.server.replacedArchives.clear();
    project.server.requests.clear();
    final pinned = await fetchUpstream(
      project.context,
      other,
      name: 'other',
      package: 'foo',
      source: HostedSource(Version(1, 0, 0)),
      pin: pin,
    );
    check(pinned.tree).equals(first.tree);
    check(project.server.requests)
        .deepEquals(['api/packages/foo', 'archives/foo-1.0.0.tar.gz']);
  });

  test('pins the archive when the repository lists no hash', () async {
    project.server.provideHashes = false;
    final upstream = await fetch('1.0.0');
    check((upstream.source as LockedHostedSource).sha256)
        .equals(project.server.archiveHash('foo', '1.0.0'));

    // The archive is downloaded again to compare it with the pin.
    project.server.replacedArchives['foo-1.0.0.tar.gz'] = project.server
        .archive('foo', '1.1.0');
    final other = await TreeStore.open(project.context, 'other');
    await check(
      fetchUpstream(
        project.context,
        other,
        name: 'other',
        package: 'foo',
        source: HostedSource(Version(1, 0, 0)),
        pin: upstream.source,
      ),
    ).throws<VendorFailure>(
      (it) => it.message.contains('but vendor.lock pins'),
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
    check(upstream.pubspec.environment).isEmpty();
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
          store,
          name: 'foo',
          package: 'foo',
          source: GitSource(upstream.path, ref: 'main', path: path),
          pin: pin,
        );

    test('fetches and pins a package in a folder of a repository', () async {
      final fetched = await fetchGit();
      final source = fetched.source as LockedGitSource;
      check((source.url, source.ref, source.path, source.commit))
          .equals((upstream.path, 'main', 'pkgs/foo', commit));
      check(fetched.pubspec.name).equals('foo');
      await check(read(fetched.tree, 'lib/foo.dart'))
          .completes((it) => it.equals('// git\n'));
      await check(read(fetched.tree, 'README.md'))
          .completes((it) => it.isNull());
    });

    test('the pin holds when the branch moves', () async {
      final fetched = await fetchGit();
      await upstream.commit([
        d.dir('pkgs/foo/lib', [d.file('foo.dart', '// moved\n')]),
      ]);

      final pinned = await fetchGit(pin: fetched.source);
      check(pinned.tree).equals(fetched.tree);
      check((pinned.source as LockedGitSource).commit).equals(commit);

      final unpinned = await fetchGit();
      check(unpinned.tree).not((it) => it.equals(fetched.tree));
      await check(read(unpinned.tree, 'lib/foo.dart'))
          .completes((it) => it.equals('// moved\n'));
    });

    // On Windows `git` checks out a symbolic link as a file holding the path
    // of the link.
    test(
      'follows a symbolic link to the pubspec.yaml',
      testOn: '!windows',
      () async {
        await upstream.run(['rm', '--quiet', 'pkgs/bar/pubspec.yaml']);
        await upstream.stageLink(
          'pkgs/bar/pubspec.yaml',
          '../foo/pubspec.yaml',
        );
        await upstream.commitStaged();
        check((await fetchGit(path: 'pkgs/bar')).pubspec.name).equals('foo');

        await upstream.stageLink('pkgs/bar/pubspec.yaml', 'name: foo');
        await upstream.commitStaged();
        await check(fetchGit(path: 'pkgs/bar')).throws<VendorFailure>(
          (it) => it.message.contains(
            'The pubspec.yaml of package foo is a symbolic link that does not '
            'lead to a file.',
          ),
        );
      },
    );

    test('fails when the folder is not the package', () async {
      await check(fetchGit(path: 'pkgs/missing')).throws<VendorFailure>(
        (it) => it.message.contains(
          'There is no folder pkgs/missing in ${upstream.path}',
        ),
      );
      // A file and a symbolic link are not folders.
      await upstream.stageLink('link', 'pkgs/foo');
      await upstream.run([
        'update-index',
        '--add',
        '--cacheinfo',
        '160000,$commit,sub',
      ]);
      await upstream.commitStaged();
      for (final path in ['README.md', 'link']) {
        await check(fetchGit(path: path)).throws<VendorFailure>(
          (it) => it.message.contains(
            'There is no folder $path in ${upstream.path}',
          ),
        );
      }
      await check(fetchGit(path: 'pkgs/bar')).throws<VendorFailure>(
        (it) =>
            it.message.contains('Expected package foo and found package bar.'),
      );
      await check(fetchGit(path: '.')).throws<VendorFailure>(
        (it) => it.message.contains('Package foo has no pubspec.yaml.'),
      );
    });
  });
}
