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
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/context.dart';
import 'package:vendor/src/model/config.dart';
import 'package:vendor/src/source/git.dart';
import 'package:vendor/src/util/exceptions.dart';
import 'package:vendor/src/util/git.dart';

import '../checks_ext.dart';
import '../test_git_repository.dart';
import '../test_project.dart';

void main() {
  late TestProject project;
  late TestGitRepository upstream;
  late String first;
  late String second;
  late String feature;

  setUp(() async {
    project = await TestProject.start();
    await d.dir('app').create();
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

  /// The context of the project for a user with [gitConfiguration] as the
  /// file of their configuration of `git`.
  VendorContext contextWith(String gitConfiguration) => VendorContext(
    root: project.context.root,
    defaultHostedUrl: project.context.defaultHostedUrl,
    client: project.context.client,
    environment: {
      ...Platform.environment,
      'GIT_CONFIG_GLOBAL': gitConfiguration,
    },
    log: (_) {},
    warning: (_) {},
  );

  Future<GitPackage> fetchPackage({
    String? ref,
    String? commit,
    String? url,
    String path = '.',
  }) => fetchGitPackage(
    project.context,
    'foo',
    GitSource(url ?? upstream.path, ref: ref, path: path),
    commit: commit,
  );

  /// Fetches a commit and returns its id.
  Future<String> fetch({String? ref, String? commit, String? url}) async =>
      (await fetchPackage(ref: ref, commit: commit, url: url)).commit;

  /// Writes the files of [package] to the new folder [name] of the sandbox,
  /// and returns the contents of the files by path.
  Future<Map<String, String>> export(
    GitPackage package, [
    String name = 'out',
  ]) async {
    await d.dir(name).create();
    await package.exportTo(d.path(name));
    final files =
        Directory(d.path(name))
            .listSync(recursive: true, followLinks: false)
            .whereType<File>()
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    return {
      for (final file in files)
        p.split(p.relative(file.path, from: d.path(name))).join('/'): file
            .readAsStringSync(),
    };
  }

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
    final package = await fetchGitPackage(
      contextWith(d.path('gitconfig-user')),
      'foo',
      const GitSource('https://example.invalid/upstream'),
    );
    check(package.commit).equals(second);
    await d.nothing('hooks/ran').validate();
  });

  test('fetches the default branch, a branch, a tag and a commit', () async {
    await check(fetch()).completes((it) => it.equals(second));
    await check(fetch(ref: 'main')).completes((it) => it.equals(second));
    await check(fetch(ref: 'feature')).completes((it) => it.equals(feature));
    await check(fetch(ref: 'refs/heads/feature'))
        .completes((it) => it.equals(feature));
    await check(fetch(ref: 'v1')).completes((it) => it.equals(first));
    await check(fetch(ref: first)).completes((it) => it.equals(first));
    await check(fetch(ref: feature.substring(0, 10)))
        .completes((it) => it.equals(feature));

    // The commits are in a repository of the vendored folder.
    await d.dir('app/.dart_tool/vendor/git/foo/.git').validate();
    await d.nothing('app/.dart_tool/vendor/cache').validate();
    for (final (commit, contents) in [
      (first, '1\n'),
      (second, '2\n'),
      (feature, 'feature\n'),
    ]) {
      await check(export(await fetchPackage(commit: commit), 'out-$commit'))
          .completes((it) => it.deepEquals({'a.txt': contents}));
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
    // The pin wins over what the ref names now.
    await check(fetch(ref: 'main', commit: first))
        .completes((it) => it.equals(first));
    // The commit of the branch was fetched with it.
    Directory(upstream.path).deleteSync(recursive: true);
    await check(fetch(ref: 'main', commit: third))
        .completes((it) => it.equals(third));
  });

  test('fails when the pinned commit is gone', () async {
    await check(fetch(ref: 'main', commit: '1' * 40)).throws<VendorFailure>(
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
    // The id of a tree is not that of a commit.
    final tree = await upstream.run(['rev-parse', 'HEAD^{tree}']);
    await check(fetch(ref: tree)).throws<VendorFailure>(
      (it) => it.message.equals(
        'Unable to fetch $tree from ${upstream.path}: it does not name a '
        'commit.',
      ),
    );
    await check(fetch(url: d.path('nowhere'))).throws<VendorFailure>(
      (it) =>
          it.message.contains('Unable to fetch HEAD from ${d.path('nowhere')}'),
    );
  });

  test('a relative path is relative to the root package', () async {
    await check(fetch(url: '../upstream')).completes((it) => it.equals(second));
  });

  test('exportTo() writes the bytes that the files have', () async {
    // Attributes and a configuration that convert files when they are
    // written, and leave these files as they are when they are committed.
    final files = [
      d.file('.gitattributes', 'lf.txt text eol=crlf\n*.id ident\n'),
      d.file('lf.txt', 'one\ntwo\n'),
      d.file('crlf.txt', 'one\r\ntwo\r\n'),
      d.file('mixed.txt', 'one\r\ntwo\nthree\rfour\r\r\n'),
      d.file('a.id', '\$Id\$\n'),
      d.file('binary.dat', [0, 1, 2, 13, 10, 255]),
    ];
    await upstream.commit(files);
    await d.file('gitconfig-user', '[core]\n  autocrlf = true\n').create();

    final package = await fetchGitPackage(
      contextWith(d.path('gitconfig-user')),
      'foo',
      GitSource(upstream.path),
    );
    await d.dir('out').create();
    await package.exportTo(d.path('out'));
    await d.dir('out', [...files, d.file('a.txt', '2\n')]).validate();

    // The folder must be empty.
    await check(package.exportTo(d.path('out'))).throws<ArgumentError>();
  });

  test('exportTo() fails when a file cannot be written', () async {
    // A tree with a folder `.git`, which `git` does not create or write.
    final file = await upstream.run(['rev-parse', 'HEAD:a.txt']);
    final folder = await upstream.run([
      'mktree',
    ], stdin: '100644 blob $file\tHEAD\n');
    final tree = await upstream.run(
      ['mktree'],
      stdin:
          '100644 blob $file\ta.txt\n'
          '040000 tree $folder\t.git\n',
    );
    final commit = await upstream.run(['commit-tree', tree, '-m', 'crafted']);
    await upstream.run(['update-ref', 'refs/heads/crafted', commit]);

    final package = await fetchPackage(ref: 'crafted');
    check(package.commit).equals(commit);
    check(package.unsupportedEntries).isEmpty();
    await check(export(package)).throws<VendorFailure>(
      (it) => it
        ..exitCode.equals(ExitCode.data)
        ..message.startsWith(
          'Unable to write the files of . in ${upstream.path} at $commit: '
          '1 of 2 files are not at their paths, the first is .git/HEAD.',
        ),
    );
  });

  test('fails when the repository of the source cannot be read', () async {
    await fetch(ref: 'main');
    // The tree of the commit is an empty file, as after a crash.
    final tree = await upstream.run(['rev-parse', '$second^{tree}']);
    final object = File(
      p.join(
        project.context.gitFolder('foo'),
        '.git',
        'objects',
        tree.substring(0, 2),
        tree.substring(2),
      ),
    );
    check(object.existsSync()).isTrue();
    // The files of objects are read-only.
    await Process.run(Platform.isWindows ? 'attrib' : 'chmod', [
      Platform.isWindows ? '-R' : 'u+w',
      object.path,
    ]);
    object.writeAsBytesSync([]);

    await check(fetch(ref: 'main', commit: second)).throws<VendorFailure>(
      (it) => it
        ..exitCode.equals(ExitCode.data)
        ..message.startsWith(
          'Unable to read commit $second of ${upstream.path} in '
          '.dart_tool/vendor/git/foo:',
        )
        ..message.endsWith('Delete that folder to fetch the commit again.'),
    );
  });

  group('the package', () {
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
      await upstream.commitStaged();
    }

    /// Fetches the package in [path] of the branch `main`, and returns the
    /// contents of its files by path, and the reasons of its unsupported
    /// entries by path.
    Future<(Map<String, String>, Map<String, String>)> read({
      String path = 'pkgs/foo',
    }) async {
      final package = await fetchPackage(ref: 'main', path: path);
      final name = 'out-${Directory(d.sandbox).listSync().length}';
      return (
        await export(package, name),
        {
          for (final entry in package.unsupportedEntries)
            entry.path: entry.reason,
        },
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

      final (files, unsupported) = await read();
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
      check(unsupported)
          .deepEquals({'lib/shared': 'symbolic link to a folder'});
    });

    test('other entries are left, with what they are', () async {
      await upstream.commit([
        d.dir('pkgs/foo/lib', [d.file('file-\u{FFFD}.txt', 'x\n')]),
      ]);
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
      await upstream.commitStaged();

      const folder = 'symbolic link to a folder';
      const outside = 'symbolic link to a path outside the repository';
      const missing = 'symbolic link to a path that is not in the repository';
      const tooMany = 'symbolic link through more than 40 links';
      final package = await fetchPackage(ref: 'main', path: 'pkgs/foo');
      check({
        for (final entry in package.unsupportedEntries)
          entry.path: entry.reason,
      }).deepEquals({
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
        'lib/file-\u{FFFD}.txt':
            'file with a path that is not UTF-8 or has U+FFFD',
        'lib/in_sub.dart': missing,
        'lib/sub': 'submodule',
      });

      // Nothing is written for them.
      await export(package);
      await d.dir('out', [
        d.file('pubspec.yaml', 'name: foo\n'),
        d.dir('lib', [
          d.file('foo.dart', '// foo\n'),
          d.dir('src', [d.file('a.dart', '// a\n')]),
        ]),
      ]).validate();
      check(Directory(d.path('out')).listSync(recursive: true)).length
          .equals(5);
    });

    test('follows as many links as a file system does', () async {
      await commitLinks({
        'lib/1.dart': 'foo.dart',
        for (var i = 2; i <= 41; i++) 'lib/$i.dart': '${i - 1}.dart',
      });
      final (files, unsupported) = await read();
      check(files['lib/40.dart']).equals('// foo\n');
      check(
        unsupported,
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
          fetchPackage(ref: 'main', path: path),
        ).throws<VendorFailure>(
          (it) => it.message.startsWith(
            'There is no folder $path in ${upstream.path} at ',
          ),
        );
      }
    });
  });
}
