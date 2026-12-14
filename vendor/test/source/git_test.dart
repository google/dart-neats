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

import 'dart:io' show Directory, File, Platform, Process;

import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/store/git_repository.dart';
import 'package:vendor/src/source/git.dart';
import 'package:vendor/src/util/exceptions.dart';
import 'package:vendor/src/util/git.dart';

import '../checks_ext.dart';
import '../test_git_repository.dart';
import '../test_project.dart';

void main() {
  late TestProject project;
  late GitRepository repository;
  late TestGitRepository upstream;
  late CommitId first;
  late CommitId second;
  late CommitId feature;

  setUp(() async {
    project = await TestProject.start();
    await d.dir('app').create();
    repository = await GitRepository.open(
      Git(Platform.environment, emptyFile: d.path('gitconfig')),
      d.path('scratch'),
    );
    upstream = await TestGitRepository.create('upstream');
    first = await upstream.commit([d.file('a.txt', '1\n')], message: 'first');
    await upstream.run(['tag', 'v1']);
    await upstream.run(['checkout', '--quiet', '-b', 'feature']);
    feature = await upstream.commit([
      d.file('a.txt', 'feature\n'),
    ], message: 'feature');
    await upstream.run(['checkout', '--quiet', 'main']);
    second = await upstream.commit([d.file('a.txt', '2\n')], message: 'second');
  });

  test('fetches with the configuration of the user, not their hooks', () async {
    // A hook that fails every change to a ref.
    final hook = File(d.path('hooks/reference-transaction'))
      ..createSync(recursive: true)
      ..writeAsStringSync('#!/bin/sh\ntouch "\$(dirname "\$0")/ran"\nexit 1\n');
    if (!Platform.isWindows) {
      Process.runSync('chmod', ['+x', hook.path]);
    }
    await d.file('gitconfig-user', '''
[core]
  hooksPath = ${gitPath(d.path('hooks'))}
[url "${gitPath(upstream.path)}"]
  insteadOf = https://example.invalid/upstream
''').create();
    const url = 'https://example.invalid/upstream';
    final configured = await GitRepository.open(
      Git({
        ...Platform.environment,
        'GIT_CONFIG_GLOBAL': d.path('gitconfig-user'),
      }, emptyFile: d.path('gitconfig')),
      d.path('scratch'),
    );
    await check(fetchGitCommit(project.context, configured, url))
        .completes((it) => it.equals(second));
    await d.nothing('hooks/ran').validate();
  });

  Future<CommitId> fetch({String? ref, CommitId? commit, String? url}) =>
      fetchGitCommit(
        project.context,
        repository,
        url ?? upstream.path,
        ref: ref,
        commit: commit?.value,
      );

  test('fetches the default branch, a branch, a tag and a commit', () async {
    await check(fetch()).completes((it) => it.equals(second));
    await check(fetch(ref: 'main')).completes((it) => it.equals(second));
    await check(fetch(ref: 'feature')).completes((it) => it.equals(feature));
    await check(fetch(ref: 'refs/heads/feature'))
        .completes((it) => it.equals(feature));
    await check(fetch(ref: 'v1')).completes((it) => it.equals(first));
    await check(fetch(ref: first.value)).completes((it) => it.equals(first));
    await check(fetch(ref: feature.value.substring(0, 10)))
        .completes((it) => it.equals(feature));
    for (final commit in [first, second, feature]) {
      await check(
        repository.readFileBytes(await repository.treeOf(commit), 'a.txt'),
      ).completes((it) => it.isNotNull());
    }
  });

  test('an annotated tag gives the commit it points to', () async {
    await upstream.run(['tag', '--annotate', 'v2', '--message', 'Version 2']);
    await check(fetch(ref: 'v2')).completes((it) => it.equals(second));
  });

  test('a pinned commit is not fetched again', () async {
    await check(fetch(ref: 'main')).completes((it) => it.equals(second));
    Directory(upstream.path).deleteSync(recursive: true);
    await check(fetch(ref: 'main', commit: second))
        .completes((it) => it.equals(second));
    await check(fetch(ref: 'main')).throws<VendorFailure>(
      (it) => it.message.contains('Unable to fetch main from'),
    );
  });

  test('a pinned commit is fetched after the branch has moved', () async {
    final third = await upstream.commit([d.file('a.txt', '3\n')]);
    await check(fetch(ref: 'main', commit: second))
        .completes((it) => it.equals(second));
    await check(repository.resolveCommit(third.value))
        .completes((it) => it.equals(third));
    // The pin wins over what the ref names now.
    await check(fetch(ref: 'main', commit: first))
        .completes((it) => it.equals(first));
  });

  test('fails when the pinned commit is gone', () async {
    await check(fetch(ref: 'main', commit: CommitId('1' * 40)))
        .throws<VendorFailure>(
          (it) => it.message.contains(
            'Unable to fetch commit ${'1' * 40}, which vendor.lock pins',
          ),
        );
  });

  test('fails for a ref or repository that does not exist', () async {
    await check(fetch(ref: 'missing')).throws<VendorFailure>(
      (it) => it.message.contains('Unable to fetch missing from'),
    );
    await check(fetch(ref: 'abcdef1234')).throws<VendorFailure>(
      (it) => it.message.contains('Unable to fetch abcdef1234'),
    );
    await check(fetch(url: d.path('nowhere'))).throws<VendorFailure>(
      (it) =>
          it.message.contains('Unable to fetch HEAD from ${d.path('nowhere')}'),
    );
  });

  test('a relative path is relative to the root package', () async {
    await check(fetch(url: '../upstream')).completes((it) => it.equals(second));
  });

  group('readPackage()', () {
    late CommitId commit;

    /// Commits a package in `pkgs/foo` with [links], which maps the path of
    /// a link in the package to the path it points to.
    Future<void> commitLinks(Map<String, String> links) async {
      await upstream.commit([
        d.file('LICENSE', 'license\n'),
        d.dir('shared', [d.file('s.txt', 'shared\n')]),
        d.dir('pkgs/foo', [
          d.file('pubspec.yaml', 'name: foo\n'),
          d.dir('lib', [
            d.file('foo.dart', '// foo\n'),
            d.dir('src', [d.file('a.dart', '// a\n')]),
          ]),
        ]),
      ]);
      for (final MapEntry(key: path, value: target) in links.entries) {
        await upstream.stageLink('pkgs/foo/$path', target);
      }
      commit = await upstream.commitStaged();
      await fetch(ref: 'main');
    }

    /// Reads the package and returns the contents of its files by path, and
    /// the reasons of its unsupported entries by path.
    Future<(Map<String, String>, Map<String, String>)> read({
      String path = 'pkgs/foo',
    }) async {
      final (tree, unsupported) = (await readPackage(
        repository,
        commit: commit,
        path: path,
      ))!;
      return (
        {
          for (final entry in (await repository.entries(
            tree,
            recursive: true,
          ))!)
            if (entry.isFile) entry.path: await repository.readBlob(entry.id),
        },
        {for (final entry in unsupported) entry.path: entry.reason},
      );
    }

    test('a link to a file becomes the file', () async {
      await commitLinks({
        'LICENSE': '../../LICENSE',
        'lib/alias.dart': 'src/a.dart',
        'lib/dot.dart': './src/a.dart',
        'lib/dots.dart': './/src/./a.dart',
        'lib/up.dart': '../lib/src/../foo.dart',
        'lib/chain.dart': 'alias.dart',
        'lib/shared': '../../../shared',
        'lib/through.txt': 'shared/s.txt',
        // The folder above what `shared` points to, not `lib`.
        'lib/physical.txt': 'shared/../LICENSE',
        // Windows has no such paths, git refuses them there.
        if (!Platform.isWindows) 'lib/line\nbreak.dart': 'foo.dart',
      });

      final (files, links) = await read();
      check(files).deepEquals({
        'pubspec.yaml': 'name: foo\n',
        'LICENSE': 'license\n',
        'lib/foo.dart': '// foo\n',
        'lib/src/a.dart': '// a\n',
        'lib/alias.dart': '// a\n',
        'lib/dot.dart': '// a\n',
        'lib/dots.dart': '// a\n',
        'lib/up.dart': '// foo\n',
        'lib/chain.dart': '// a\n',
        'lib/through.txt': 'shared\n',
        'lib/physical.txt': 'license\n',
        if (!Platform.isWindows) 'lib/line\nbreak.dart': '// foo\n',
      });
      check(links).deepEquals({'lib/shared': 'symbolic link to a folder'});
    });

    test('other links are left, with what they are', () async {
      await commitLinks({
        'lib/folder': 'src',
        'lib/here': '.',
        'lib/root': '../../..',
        'lib/outside.dart': '../../../../elsewhere.dart',
        'lib/absolute.dart': '/etc/hosts',
        'lib/gone.dart': 'missing.dart',
        'lib/under_file.dart': 'foo.dart/x.dart',
        'lib/file_as_folder.dart': 'foo.dart/',
        'lib/self.dart': 'self.dart',
        'lib/loop1.dart': 'loop2.dart',
        'lib/loop2.dart': 'loop1.dart',
        'lib/empty': '',
        'lib/through_empty.dart': 'empty/foo.dart',
        'lib/replacement.dart': 'src/\u{FFFD}.dart',
        'lib/\u{FFFD}.dart': 'foo.dart',
        'lib/in_sub.dart': 'sub/a.dart',
      });
      await upstream.run([
        'update-index',
        '--add',
        '--cacheinfo',
        '160000,$first,pkgs/foo/lib/sub',
      ]);
      commit = await upstream.commitStaged();
      await fetch(ref: 'main');

      const folder = 'symbolic link to a folder';
      const outside = 'symbolic link to a path outside the repository';
      const missing = 'symbolic link to a path that is not in the repository';
      const tooMany = 'symbolic link through more than 40 links';
      final (files, links) = await read();
      check(files.keys)
          .deepEquals(['lib/foo.dart', 'lib/src/a.dart', 'pubspec.yaml']);
      check(links).deepEquals({
        'lib/folder': folder,
        'lib/here': folder,
        'lib/root': folder,
        'lib/outside.dart': outside,
        'lib/absolute.dart': outside,
        'lib/gone.dart': missing,
        'lib/under_file.dart': missing,
        'lib/file_as_folder.dart': missing,
        'lib/self.dart': tooMany,
        'lib/loop1.dart': tooMany,
        'lib/loop2.dart': tooMany,
        'lib/empty': missing,
        'lib/through_empty.dart': missing,
        'lib/replacement.dart':
            'symbolic link to a path that is not UTF-8 or has U+FFFD',
        'lib/\u{FFFD}.dart':
            'symbolic link with a path that is not UTF-8 or has U+FFFD',
        'lib/in_sub.dart': missing,
        'lib/sub': 'submodule',
      });
    });

    test('follows as many links as a file system does', () async {
      await commitLinks({
        'lib/1.dart': 'foo.dart',
        for (var i = 2; i <= 41; i++) 'lib/$i.dart': '${i - 1}.dart',
      });
      final (files, links) = await read();
      check(files['lib/40.dart']).equals('// foo\n');
      check(
        links,
      ).deepEquals({'lib/41.dart': 'symbolic link through more than 40 links'});
    });

    test('the folder of the package is a folder of the commit', () async {
      await commitLinks({'link': 'lib'});
      for (final path in ['pkgs/foo', 'pkgs/foo/', './pkgs/foo']) {
        check((await read(path: path)).$1).containsKey('lib/foo.dart');
      }
      check((await read(path: '.')).$1).containsKey('pkgs/foo/lib/foo.dart');

      for (final path in [
        'pkgs/missing',
        'pkgs/foo/pubspec.yaml',
        'pkgs/foo/link',
        '../pkgs/foo',
        '/pkgs/foo',
      ]) {
        await check(
          because: path,
          readPackage(repository, commit: commit, path: path),
        ).completes((it) => it.isNull());
      }
    });
  });
}
