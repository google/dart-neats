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
import 'dart:io' show Directory, File, Platform, Process;

import 'package:checks/checks.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/store/git_repository.dart';
import 'package:vendor/src/util/git.dart';

import '../checks_ext.dart';

void main() {
  late GitRepository repository;

  setUp(() async {
    repository = await GitRepository.open(
      Git(Platform.environment, emptyFile: d.path('gitconfig')),
      d.path('repo'),
    );
  });

  test('open() creates the repository once', () async {
    final head = File(d.path('repo/.git/HEAD'));
    check(head.existsSync()).isTrue();
    await d.dir('empty').create();
    await repository.updateRef(
      'HEAD',
      await repository.commit(
        await repository.importTree(d.path('empty')),
        message: 'x',
      ),
    );
    final again = await GitRepository.open(
      Git(Platform.environment, emptyFile: d.path('gitconfig')),
      d.path('repo'),
    );
    await check(again.resolveCommit('HEAD')).completes((it) => it.isNotNull());
  });

  test('importTree() ignores file modes', () async {
    await d.dir('in', [d.file('run.sh', 'echo\n')]).create();
    final tree = await repository.importTree(d.path('in'));
    Process.runSync('chmod', ['+x', d.path('in/run.sh')]);
    await check(repository.importTree(d.path('in')))
        .completes((it) => it.equals(tree));
  }, testOn: '!windows');

  test('a repository that git cannot use is kept and fails', () async {
    // The folder is inside the repository of the test, as that of a project.
    final folder = d.path('repo/.dart_tool/vendor/cache/foo');
    final git = Git(Platform.environment, emptyFile: d.path('gitconfig'));
    await d.dir('empty').create();
    final scratch = await GitRepository.open(git, folder);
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
    final damaged = await GitRepository.open(git, folder);
    await check(damaged.importTree(d.path('empty'))).throws<GitException>();

    head.writeAsStringSync(contents);
    await check(scratch.resolveCommit('refs/vendor/base'))
        .completes((it) => it.equals(commit));
  });

  test('open() deletes the lock files of a command that was killed', () async {
    await d.dir('in', [d.file('a.txt', 'a\n')]).create();
    final tree = await repository.importTree(d.path('in'));
    final commit = await repository.commit(tree, message: 'x');
    await repository.updateRef('refs/vendor/base', commit);
    for (final lock in ['index.lock', 'config.lock', 'refs/vendor/base.lock']) {
      File(d.path('repo/.git/$lock')).writeAsStringSync('');
    }

    final again = await GitRepository.open(
      Git(Platform.environment, emptyFile: d.path('gitconfig')),
      d.path('repo'),
    );
    await check(again.importTree(d.path('in')))
        .completes((it) => it.equals(tree));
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
    await check(repository.importTree(d.path('out')))
        .completes((it) => it.equals(tree));
    // The working tree of the repository is not involved.
    check(Directory(d.path('repo')).listSync().map((e) => p.basename(e.path)))
        .deepEquals(['.git']);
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
    await check(repository.importTree(d.path('out')))
        .completes((it) => it.equals(tree));
  });

  test('an empty folder is the empty tree', () async {
    await d.dir('empty').create();
    final tree = await repository.importTree(d.path('empty'));
    check(tree.value).equals('4b825dc642cb6eb9a060e54bf8d69288fbee4904');
    await repository.exportTree(tree, d.path('out'));
    check(Directory(d.path('out')).listSync()).isEmpty();
  });

  group('trees with symbolic links', () {
    late Map<String, String> ids;
    late TreeId tree;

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
        stdin: utf8.encode('sub/b.txt'),
      );
      final sub = (await git.run([
        'rev-parse',
        '$files:sub',
      ], workingDirectory: d.path('repo'))).trim();
      ids['link.txt'] = link.trim();
      tree = TreeId(
        (await git.run(
          ['mktree'],
          workingDirectory: d.path('repo'),
          stdin: utf8.encode(
            '100644 blob ${ids['a.txt']}\ta.txt\n'
            '120000 blob ${ids['link.txt']}\tlink.txt\n'
            '040000 tree $sub\tsub\n',
          ),
        )).trim(),
      );
    });

    test('entries() lists a tree', () async {
      check([
        for (final entry in (await repository.entries(tree))!)
          (entry.path, entry.isFile, entry.isLink, entry.isFolder),
      ]).deepEquals([
        ('a.txt', true, false, false),
        ('link.txt', false, true, false),
        ('sub', false, false, true),
      ]);
      check([
        for (final entry in (await repository.entries(tree, recursive: true))!)
          entry.path,
      ]).deepEquals(['a.txt', 'link.txt', 'sub/b.txt']);
      await check(repository.entries(TreeId('1' * 40)))
          .completes((it) => it.isNull());
      await check(repository.readBlob(ids['link.txt']!))
          .completes((it) => it.equals('sub/b.txt'));
    });

    test('withFiles() puts files in a tree', () async {
      final changed = await repository.withFiles(tree, {
        'link.txt': ids['a.txt']!,
        'new/c.txt': ids['sub/b.txt']!,
      });
      check({
        for (final entry in (await repository.entries(
          changed,
          recursive: true,
        ))!)
          entry.path: (entry.id, entry.isFile),
      }).deepEquals({
        'a.txt': (ids['a.txt'], true),
        'link.txt': (ids['a.txt'], true),
        'new/c.txt': (ids['sub/b.txt'], true),
        'sub/b.txt': (ids['sub/b.txt'], true),
      });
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

    check((await repository.changes(a, b)).map((c) => '$c')).deepEquals([
      'deleted deleted.txt',
      'added lib/added file.txt',
      'modified modified.txt',
    ]);
    await check(repository.changes(a, a)).completes((it) => it.isEmpty());
  });

  test('commits are deterministic and readable', () async {
    await d.dir('a', [
      d.file('pubspec.yaml', 'name: a\n'),
      d.dir('lib', [d.file('a.dart', '// a\n')]),
    ]).create();
    final tree = await repository.importTree(d.path('a'));

    final base = await repository.commit(tree, message: 'base\n\n{"a": 1}');
    await check(repository.commit(tree, message: 'base\n\n{"a": 1}'))
        .completes((it) => it.equals(base));
    final child = await repository.commit(
      tree,
      parents: [base],
      message: 'child',
    );
    check(child).not((it) => it.equals(base));

    await check(repository.readCommit(base.value)).completes(
      (it) =>
          it.equals((commit: base, tree: tree, message: 'base\n\n{"a": 1}')),
    );
    await check(repository.treeOf(child)).completes((it) => it.equals(tree));
    await check(repository.readCommit('refs/vendor/missing'))
        .completes((it) => it.isNull());
    await check(repository.history('refs/vendor/missing'))
        .completes((it) => it.isEmpty());
    await check(repository.readFileString(tree, 'pubspec.yaml'))
        .completes((it) => it.equals('name: a\n'));
    await check(repository.readFileBytes(tree, 'lib/a.dart'))
        .completes((it) => it.isNotNull().deepEquals(utf8.encode('// a\n')));
    await check(repository.readFileString(tree, 'missing.txt'))
        .completes((it) => it.isNull());
    await check(repository.readFileBytes(tree, 'missing.txt'))
        .completes((it) => it.isNull());
  });

  test('refs', () async {
    await d.dir('empty').create();
    final commit = await repository.commit(
      await repository.importTree(d.path('empty')),
      message: 'x',
    );
    await check(repository.resolveCommit('refs/vendor/upstream'))
        .completes((it) => it.isNull());
    await repository.updateRef('refs/vendor/upstream', commit);
    await check(repository.resolveCommit('refs/vendor/upstream'))
        .completes((it) => it.equals(commit));
    await repository.deleteRef('refs/vendor/upstream');
    await repository.deleteRef('refs/vendor/upstream');
    await check(repository.resolveCommit('refs/vendor/upstream'))
        .completes((it) => it.isNull());
    await check(repository.resolveCommit('--version'))
        .completes((it) => it.isNull());
  });

  test(
    'resolveCommit() returns the commit of an id, of commits only',
    () async {
      await d.dir('empty').create();
      final tree = await repository.importTree(d.path('empty'));
      final commit = await repository.commit(tree, message: 'x');
      await check(repository.resolveCommit(commit.value))
          .completes((it) => it.equals(commit));
      await check(repository.resolveCommit(tree.value))
          .completes((it) => it.isNull());
      await check(repository.resolveCommit('1' * 40))
          .completes((it) => it.isNull());
    },
  );

  test('does not read the configuration of the user', () async {
    // A configuration that requires signed commits, has failing hooks and
    // converts line endings, and variables pointing at another repository.
    final other = await _openWithConfiguration('''
[commit]
  gpgSign = true
[gpg]
  program = /does/not/exist
[core]
  hooksPath = ${gitPath(d.path('home/hooks'))}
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
    check(tree).equals(await repository.importTree(d.path('in')));
    check(commit).equals(await repository.commit(tree, message: 'café'));
  });

  test('failures carry the output of git', () async {
    await check(
      repository.treeOf(
        const CommitId('0000000000000000000000000000000000000000'),
      ),
    ).throws<GitException>(
      (it) => it
        ..has((e) => e.exitCode, 'exitCode').not((it) => it.equals(0))
        ..has((e) => e.toString(), 'toString()').contains('rev-parse'),
    );
  });

  group('patches', () {
    late TreeId base;
    late TreeId changed;

    setUp(() async {
      await d.dir('base', [
        d.file('a.txt', 'one\ntwo\nthree\nfour\nfive\nsix\nseven\n'),
        d.file('binary.dat', [0, 1, 2, 3]),
        d.file('removed.txt', 'bye\n'),
      ]).create();
      await d.dir('changed', [
        d.file('a.txt', 'one\nTWO\nthree\nfour\nfive\nsix\nseven\n'),
        d.file('binary.dat', [0, 1, 2, 3, 4]),
        d.dir('new dir', [d.file('added.txt', 'hello\n')]),
      ]).create();
      base = await repository.importTree(d.path('base'));
      changed = await repository.importTree(d.path('changed'));
    });

    test('diff() is plain git diff output', () async {
      final diff = await repository.diff(base, changed);
      check(diff).text.startsWith('diff --git a/a.txt b/a.txt\nindex ');
      check(diff).text
        ..contains(
          '--- a/a.txt\n+++ b/a.txt\n@@ -1,5 +1,5 @@\n one\n-two\n+TWO\n',
        )
        ..contains('GIT binary patch\n')
        ..contains('diff --git a/removed.txt b/removed.txt\ndeleted file mode')
        ..contains('diff --git a/new dir/added.txt b/new dir/added.txt\n')
        // Object ids are not abbreviated, the output is the same in any
        // repository.
        ..matchesPattern(
          RegExp(r'index [0-9a-f]{40}\.\.[0-9a-f]{40} 100644\n'),
        );
      await check(repository.diff(base, base)).completes((it) => it.isEmpty());
    });

    test('apply() applies and un-applies a patch exactly', () async {
      final diff = await repository.diff(base, changed);
      await check(repository.apply(base, diff))
          .completes((it) => it.equals(changed));
      await check(repository.apply(changed, diff, reverse: true))
          .completes((it) => it.equals(base));
      await check(repository.apply(changed, diff))
          .completes((it) => it.isNull());
      await check(repository.apply(base, diff, reverse: true))
          .completes((it) => it.isNull());
      // A patch without anything but whitespace changes nothing.
      for (final empty in ['', '\n', ' \t\r\n']) {
        await check(repository.apply(base, utf8.encode(empty)))
            .completes((it) => it.equals(base));
      }
      await check(repository.apply(base, utf8.encode('not a patch\n')))
          .completes((it) => it.isNull());
    });

    test('apply() ignores file modes', () async {
      const added =
          'diff --git a/run.sh b/run.sh\n'
          'new file mode 100755\n'
          '--- /dev/null\n'
          '+++ b/run.sh\n'
          '@@ -0,0 +1 @@\n'
          '+echo\n';
      final tree = await repository.apply(base, utf8.encode(added));
      check(tree).equals(
        await repository.apply(
          base,
          utf8.encode(added.replaceFirst('100755', '100644')),
        ),
      );
      await check(repository.diff(base, tree!))
          .completes((it) => it.text.contains('new file mode 100644\n'));
      // A patch that changes a mode only changes nothing.
      const mode =
          'diff --git a/a.txt b/a.txt\nold mode 100644\nnew mode 100755\n';
      await check(repository.apply(base, utf8.encode(mode)))
          .completes((it) => it.equals(base));
    });

    test(
      'diffs and merges do not read the configuration of the user',
      () async {
        final other = await _openWithConfiguration('''
[core]
  abbrev = 4
[diff]
  noprefix = true
  context = 0
  algorithm = patience
  orderFile = ${gitPath(d.path('home/order'))}
[diff "default"]
  binary = true
[merge]
  default = binary
  conflictStyle = diff3
[pull]
  twohead = ours
''');
        await d.dir('onto', [
          d.file('a.txt', 'one\n2\nthree\nfour\nfive\nsix\nseven\n'),
          d.file('binary.dat', [0, 1, 2, 3]),
          d.file('removed.txt', 'bye\n'),
        ]).create();

        Future<Map<String, Object?>> run(GitRepository repository) async {
          final base = await repository.importTree(d.path('base'));
          final changed = await repository.importTree(d.path('changed'));
          final merge = await repository.cherryPick(
            await repository.commit(
              changed,
              parents: [await repository.commit(base, message: 'base')],
              message: 'my-patch',
            ),
            onto: await repository.commit(
              await repository.importTree(d.path('onto')),
              message: 'onto',
            ),
          );
          final diff = await repository.diff(base, changed);
          return {
            'diff': diff,
            'applied': await repository.apply(base, diff),
            'conflicts': merge.conflicts,
            'tree': merge.tree,
          };
        }

        final result = await run(other);
        check(result).deepEquals(await run(repository));
        check(result['applied']).equals(changed);
        check(result['conflicts']).isA<List<String>>().deepEquals(['a.txt']);
      },
    );

    test('apply() does not accept shifted context', () async {
      await d.dir('other', [
        d.file('a.txt', 'one\ntwo\nthree\nFOUR\nfive\nsix\nseven\n'),
        d.file('binary.dat', [0, 1, 2, 3]),
        d.file('removed.txt', 'bye\n'),
      ]).create();
      final other = await repository.importTree(d.path('other'));
      final diff = await repository.diff(base, changed);
      await check(repository.apply(other, diff)).completes((it) => it.isNull());
    });

    test('history() lists a stack from its first commit', () async {
      final first = await repository.commit(base, message: '{"base": true}');
      final second = await repository.commit(
        changed,
        parents: [first],
        message: 'my-patch',
      );
      await check(repository.history(second.value)).completes(
        (it) => it.deepEquals([
          (commit: first, tree: base, subject: '{"base": true}'),
          (commit: second, tree: changed, subject: 'my-patch'),
        ]),
      );
    });

    test('parentTreeOf() returns the tree of the parent', () async {
      final first = await repository.commit(base, message: 'base');
      final second = await repository.commit(
        changed,
        parents: [first],
        message: 'my-patch',
      );
      await check(repository.parentTreeOf(second))
          .completes((it) => it.equals(base));
      await check(repository.parentTreeOf(first)).throws<GitException>();
    });

    group('cherryPick()', () {
      late CommitId baseCommit;
      late CommitId patchCommit;

      setUp(() async {
        baseCommit = await repository.commit(base, message: 'base');
        patchCommit = await repository.commit(
          changed,
          parents: [baseCommit],
          message: 'my-patch',
        );
      });

      Future<CommitId> commitOf(List<d.Descriptor> files) async {
        await d.dir('onto', files).create();
        return await repository.commit(
          await repository.importTree(d.path('onto')),
          message: 'onto',
        );
      }

      test('merges changes in other places', () async {
        final onto = await commitOf([
          d.file('a.txt', 'one\ntwo\nthree\nfour\nfive\nsix\nSEVEN\n'),
          d.file('binary.dat', [0, 1, 2, 3]),
          d.file('removed.txt', 'bye\n'),
          d.file('upstream.txt', 'new\n'),
        ]);
        final merge = await repository.cherryPick(patchCommit, onto: onto);
        check(merge.conflicts).isEmpty();
        await repository.exportTree(merge.tree, d.path('out'));
        await d.dir('out', [
          d.file('a.txt', 'one\nTWO\nthree\nfour\nfive\nsix\nSEVEN\n'),
          d.file('binary.dat', [0, 1, 2, 3, 4]),
          d.nothing('removed.txt'),
          d.file('upstream.txt', 'new\n'),
          d.file('new dir/added.txt', 'hello\n'),
        ]).validate();
      });

      test('attributes in the trees have no effect', () async {
        final onto = await commitOf([
          d.file(
            '.gitattributes',
            '*.txt -diff merge=union conflict-marker-size=20\n',
          ),
          d.file('a.txt', 'one\nzwei\nthree\nfour\nfive\nsix\nseven\n'),
          d.file('binary.dat', [0, 1, 2, 3]),
          d.file('removed.txt', 'bye\n'),
        ]);
        final merge = await repository.cherryPick(patchCommit, onto: onto);
        check(merge.conflicts).deepEquals(['a.txt']);
        await repository.exportTree(merge.tree, d.path('out'));
        check(File(d.path('out/a.txt')).readAsStringSync())
            .contains('\n<<<<<<< ');
        // The working tree of the repository has the attributes now.
        await check(repository.diff(base, changed)).completes(
          (it) => it.text.contains('@@ -1,5 +1,5 @@\n one\n-two\n+TWO\n'),
        );
      });

      test('gives the same tree when the change is there already', () async {
        final onto = await repository.commit(changed, message: 'onto');
        final merge = await repository.cherryPick(patchCommit, onto: onto);
        check(merge.conflicts).isEmpty();
        check(merge.tree).equals(changed);
      });

      test('reports conflicts and leaves markers in the tree', () async {
        final onto = await commitOf([
          d.file('a.txt', 'one\n2\nthree\nfour\nfive\nsix\nseven\n'),
          d.file('binary.dat', [0, 1, 2, 3]),
          d.file('removed.txt', 'changed\n'),
        ]);
        final merge = await repository.cherryPick(patchCommit, onto: onto);
        check(merge.conflicts).deepEquals(['a.txt', 'removed.txt']);
        await repository.exportTree(merge.tree, d.path('out'));
        await d.dir('out', [
          d.file(
            'a.txt',
            allOf(
              startsWith('one\n<<<<<<< HEAD\n2\n=======\nTWO\n>>>>>>> '),
              endsWith(' (my-patch)\nthree\nfour\nfive\nsix\nseven\n'),
            ),
          ),
          // Deleted by the patch and changed below it: the file is kept.
          d.file('removed.txt', 'changed\n'),
          d.file('binary.dat', [0, 1, 2, 3, 4]),
        ]).validate();

        // The working tree is clean for the next merge.
        final again = await repository.cherryPick(
          patchCommit,
          onto: baseCommit,
        );
        check(again.conflicts).isEmpty();
        check(again.tree).equals(changed);
      });
    });
  });
}

/// Opens a scratch repository in `other/` for a user with [configuration],
/// failing hooks and variables that point `git` at another repository.
Future<GitRepository> _openWithConfiguration(String configuration) async {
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
  return await GitRepository.open(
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
