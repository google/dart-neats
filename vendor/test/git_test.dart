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

import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/git.dart';

void main() {
  late Repository repository;

  setUp(() async {
    repository = await Repository.open(
      Git(Platform.environment, emptyFile: d.path('gitconfig')),
      d.path('repo'),
    );
  });

  test('open() creates the repository once', () async {
    final head = File(d.path('repo/.git/HEAD'));
    expect(head.existsSync(), isTrue);
    await d.dir('empty').create();
    await repository.updateRef(
      'HEAD',
      await repository.commit(
        await repository.importTree(d.path('empty')),
        message: 'x',
      ),
    );
    final again = await Repository.open(
      Git(Platform.environment, emptyFile: d.path('gitconfig')),
      d.path('repo'),
    );
    expect(await again.resolve('HEAD'), isNotNull);
  });

  test('importTree() ignores file modes', () async {
    await d.dir('in', [d.file('run.sh', 'echo\n')]).create();
    final tree = await repository.importTree(d.path('in'));
    Process.runSync('chmod', ['+x', d.path('in/run.sh')]);
    expect(await repository.importTree(d.path('in')), tree);
  }, testOn: '!windows');

  test('a repository that git cannot use is kept and fails', () async {
    // The folder is inside the repository of the test, as that of a project.
    final folder = d.path('repo/.dart_tool/vendor/cache/foo');
    final git = Git(Platform.environment, emptyFile: d.path('gitconfig'));
    await d.dir('empty').create();
    final scratch = await Repository.open(git, folder);
    final commit = await scratch.commit(
      await scratch.importTree(d.path('empty')),
      message: 'x',
    );
    await scratch.updateRef('refs/vendor/base', commit);

    // What a crash leaves of a file that did not reach the disk. Left to
    // search, git uses the repository of the test and does not fail.
    final head = File('$folder/.git/HEAD');
    final contents = head.readAsStringSync();
    head.writeAsStringSync('');
    final damaged = await Repository.open(git, folder);
    await expectLater(
      damaged.importTree(d.path('empty')),
      throwsA(isA<GitException>()),
    );

    head.writeAsStringSync(contents);
    expect(await scratch.resolve('refs/vendor/base'), commit);
  });

  test('open() deletes the lock files of a command that was killed', () async {
    await d.dir('in', [d.file('a.txt', 'a\n')]).create();
    final tree = await repository.importTree(d.path('in'));
    final commit = await repository.commit(tree, message: 'x');
    await repository.updateRef('refs/vendor/base', commit);
    for (final lock in ['index.lock', 'config.lock', 'refs/vendor/base.lock']) {
      File(d.path('repo/.git/$lock')).writeAsStringSync('');
    }

    final again = await Repository.open(
      Git(Platform.environment, emptyFile: d.path('gitconfig')),
      d.path('repo'),
    );
    expect(await again.importTree(d.path('in')), tree);
    await again.updateRef('refs/vendor/base', commit);
    await again.exportTree(tree, d.path('out'));
    await d.file('out/a.txt', 'a\n').validate();
  });

  test('a tree round-trips through importTree() and exportTree()', () async {
    await d.dir('in', [
      d.file('a.txt', 'a\n'),
      d.file('.hidden', 'h\n'),
      d.file('.gitignore', '*.log\n'),
      d.file('ignored.log', 'log\n'),
      d.file('binary.dat', [0, 1, 2, 13, 10, 255]),
      d.dir('sub/dir', [d.file('b.txt', 'b\n')]),
    ]).create();

    final tree = await repository.importTree(d.path('in'));
    await repository.exportTree(tree, d.path('out'));

    await d.dir('out', [
      d.file('a.txt', 'a\n'),
      d.file('.hidden', 'h\n'),
      d.file('.gitignore', '*.log\n'),
      d.file('ignored.log', 'log\n'),
      d.file('binary.dat', [0, 1, 2, 13, 10, 255]),
      d.dir('sub/dir', [d.file('b.txt', 'b\n')]),
    ]).validate();
    expect(await repository.importTree(d.path('out')), tree);
    // The working tree of the repository is not involved.
    expect(Directory(d.path('repo')).listSync().map((e) => e.path), [
      d.path('repo/.git'),
    ]);
  });

  test('files are stored byte for byte', () async {
    final files = d.dir('in', [
      d.file('lf.txt', 'one\ntwo\n'),
      d.file('crlf.txt', 'one\r\ntwo\r\n'),
      d.file('mixed.txt', 'one\r\ntwo\nthree\rfour\r\r\n'),
    ]);
    await files.create();

    final tree = await repository.importTree(d.path('in'));
    await repository.exportTree(tree, d.path('out'));
    await d.dir('out', files.contents).validate();
  });

  test('attributes in a tree have no effect', () async {
    final files = d.dir('in', [
      d.file(
        '.gitattributes',
        '*.txt text eol=crlf\n'
            '*.id ident\n'
            '*.enc working-tree-encoding=UTF-16LE\n',
      ),
      d.file('a.txt', 'one\ntwo\n'),
      d.file('a.id', '\$Id\$\n'),
      d.file('a.enc', 'abc'),
    ]);
    await files.create();

    final tree = await repository.importTree(d.path('in'));
    await repository.exportTree(tree, d.path('out'));
    await d.dir('out', files.contents).validate();
    expect(await repository.importTree(d.path('out')), tree);
  });

  test('an empty folder is the empty tree', () async {
    await d.dir('empty').create();
    final tree = await repository.importTree(d.path('empty'));
    expect(tree, '4b825dc642cb6eb9a060e54bf8d69288fbee4904');
    await repository.exportTree(tree, d.path('out'));
    expect(Directory(d.path('out')).listSync(), isEmpty);
  });

  group('trees with symbolic links', () {
    late Map<String, String> ids;
    late String tree;

    setUp(() async {
      await d.dir('in', [
        d.file('a.txt', 'a\n'),
        d.dir('sub', [d.file('b.txt', 'b\n')]),
      ]).create();
      final files = await repository.importTree(d.path('in'));
      ids = {
        for (final entry in (await repository.entries(files, recursive: true))!)
          entry.path: entry.id,
      };
      // A link is a file holding the path it points to, with another mode.
      final git = Git(Platform.environment, emptyFile: d.path('gitconfig'));
      final link = await git.run(
        ['hash-object', '-w', '--stdin'],
        workingDirectory: d.path('repo'),
        stdin: 'sub/b.txt',
      );
      final sub = (await repository.resolve('$files:sub'))!;
      ids['link.txt'] = link.trim();
      tree = (await git.run(
        ['mktree'],
        workingDirectory: d.path('repo'),
        stdin:
            '100644 blob ${ids['a.txt']}\ta.txt\n'
            '120000 blob ${ids['link.txt']}\tlink.txt\n'
            '040000 tree $sub\tsub\n',
      )).trim();
    });

    test('entries() lists a tree', () async {
      expect(
        [
          for (final entry in (await repository.entries(tree))!)
            (entry.path, entry.isFile, entry.isLink, entry.isFolder),
        ],
        [
          ('a.txt', true, false, false),
          ('link.txt', false, true, false),
          ('sub', false, false, true),
        ],
      );
      expect(
        [
          for (final entry in (await repository.entries(
            tree,
            recursive: true,
          ))!)
            entry.path,
        ],
        ['a.txt', 'link.txt', 'sub/b.txt'],
      );
      expect(await repository.entries('$tree:missing'), isNull);
      expect(await repository.readBlob(ids['link.txt']!), 'sub/b.txt');
    });

    test('withFiles() puts files in a tree', () async {
      final changed = await repository.withFiles(tree, {
        'link.txt': ids['a.txt']!,
        'new/c.txt': ids['sub/b.txt']!,
      });
      expect(
        {
          for (final entry in (await repository.entries(
            changed,
            recursive: true,
          ))!)
            entry.path: (entry.id, entry.isFile),
        },
        {
          'a.txt': (ids['a.txt'], true),
          'link.txt': (ids['a.txt'], true),
          'new/c.txt': (ids['sub/b.txt'], true),
          'sub/b.txt': (ids['sub/b.txt'], true),
        },
      );
    });
  });

  test('changes()', () async {
    await d.dir('a', [
      d.file('same.txt', 'same\n'),
      d.file('modified.txt', '1\n'),
      d.file('deleted.txt', 'x\n'),
    ]).create();
    await d.dir('b', [
      d.file('same.txt', 'same\n'),
      d.file('modified.txt', '2\n'),
      d.dir('lib', [d.file('added file.txt', 'x\n')]),
    ]).create();
    final a = await repository.importTree(d.path('a'));
    final b = await repository.importTree(d.path('b'));

    expect((await repository.changes(a, b)).map((c) => '$c'), [
      'deleted deleted.txt',
      'added lib/added file.txt',
      'modified modified.txt',
    ]);
    expect(await repository.changes(a, a), isEmpty);
  });

  test('commits are deterministic and readable', () async {
    await d.dir('a', [
      d.file('pubspec.yaml', 'name: a\n'),
      d.dir('lib', [d.file('a.dart', '// a\n')]),
    ]).create();
    final tree = await repository.importTree(d.path('a'));

    final base = await repository.commit(tree, message: 'base\n\n{"a": 1}');
    expect(await repository.commit(tree, message: 'base\n\n{"a": 1}'), base);
    final child = await repository.commit(
      tree,
      parents: [base],
      message: 'child',
    );
    expect(child, isNot(base));

    expect((await repository.messageOf(base)).trim(), 'base\n\n{"a": 1}');
    expect(await repository.treeOf(child), tree);
    expect(await repository.readFile(tree, 'pubspec.yaml'), 'name: a\n');
    expect(await repository.readFile(tree, 'lib/a.dart'), '// a\n');
    expect(await repository.readFile(tree, 'missing.txt'), isNull);
  });

  test('refs', () async {
    await d.dir('empty').create();
    final commit = await repository.commit(
      await repository.importTree(d.path('empty')),
      message: 'x',
    );
    expect(await repository.resolve('refs/vendor/upstream'), isNull);
    await repository.updateRef('refs/vendor/upstream', commit);
    expect(await repository.resolve('refs/vendor/upstream'), commit);
    await repository.deleteRef('refs/vendor/upstream');
    await repository.deleteRef('refs/vendor/upstream');
    expect(await repository.resolve('refs/vendor/upstream'), isNull);
    expect(await repository.resolve('--version'), isNull);
  });

  test('does not read the configuration of the user', () async {
    // A configuration that requires signed commits, has failing hooks and
    // converts line endings, and variables pointing at another repository.
    final other = await _openWithConfiguration('''
[commit]
  gpgSign = true
[gpg]
  program = /does/not/exist
[core]
  hooksPath = ${d.path('home/hooks')}
  autocrlf = true
  splitIndex = true
[init]
  defaultObjectFormat = sha256
[i18n]
  commitEncoding = ISO-8859-1
''');
    await d.dir('in', [
      d.file('a.txt', 'one\r\ntwo\r\n'),
      d.file('b.txt', 'b\n'),
    ]).create();

    final tree = await other.importTree(d.path('in'));
    final commit = await other.commit(tree, message: 'café');
    await other.updateRef('refs/vendor/base', commit);
    await other.exportTree(tree, d.path('out'));

    await d.file('out/a.txt', 'one\r\ntwo\r\n').validate();
    await d.nothing('elsewhere').validate();
    // Equal content gives equal ids, whoever commits it.
    expect(tree, await repository.importTree(d.path('in')));
    expect(commit, await repository.commit(tree, message: 'café'));
  });

  test('failures carry the output of git', () async {
    expect(
      () => repository.treeOf('0000000000000000000000000000000000000000'),
      throwsA(
        isA<GitException>()
            .having((e) => e.exitCode, 'exitCode', isNot(0))
            .having((e) => e.toString(), 'toString()', contains('rev-parse')),
      ),
    );
  });
}

/// Opens a scratch repository in `other/` for a user with [configuration],
/// failing hooks and variables that point `git` at another repository.
Future<Repository> _openWithConfiguration(String configuration) async {
  await d.dir('home', [
    d.file('.gitconfig', configuration),
    d.file('order', 'removed.txt\n'),
    d.dir('hooks', [
      for (final hook in ['reference-transaction', 'post-checkout'])
        d.file(hook, '#!/bin/sh\nexit 1\n'),
    ]),
  ]).create();
  if (!Platform.isWindows) {
    Process.runSync('chmod', [
      '+x',
      d.path('home/hooks/reference-transaction'),
      d.path('home/hooks/post-checkout'),
    ]);
  }
  return await Repository.open(
    Git({
      ...Platform.environment,
      'HOME': d.path('home'),
      'XDG_CONFIG_HOME': d.path('home'),
      'GIT_CONFIG_GLOBAL': d.path('home/.gitconfig'),
      'GIT_CONFIG_NOSYSTEM': '1',
      'GIT_DIR': d.path('elsewhere/.git'),
      'GIT_WORK_TREE': d.path('elsewhere'),
      'GIT_INDEX_FILE': d.path('elsewhere/index'),
      'GIT_QUARANTINE_PATH': d.path('elsewhere/quarantine'),
      'GIT_DEFAULT_HASH': 'sha256',
      'GIT_COMMITTER_NAME': 'Someone',
      'GIT_DIFF_OPTS': '--unified=0',
      'GIT_EXTERNAL_DIFF': 'false',
    }, emptyFile: d.path('gitconfig')),
    d.path('other'),
  );
}
