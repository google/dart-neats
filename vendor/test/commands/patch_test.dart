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

import 'dart:convert' show latin1, utf8;
import 'dart:io' show Directory, File, Platform, Process;

import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/model/result.dart';
import 'package:vendor/src/patch_file.dart';
import 'package:vendor/src/stack.dart' show appliedStackName;
import 'package:vendor/src/store/git_repository.dart' show Git;
import 'package:vendor/src/store/tree_store.dart';

import '../checks_ext.dart';
import '../test_project.dart';

/// The library of package `foo`, with [one] and [four] as the bodies of two
/// of its functions.
String fooLibrary({String one = '1', String four = '4', String more = ''}) =>
    '''
/// One.
int one() => $one;

/// Two.
int two() => 2;

/// Three.
int three() => 3;

/// Four.
int four() => $four;
$more''';

const fooPath = 'lib/src/third_party/foo/lib/foo.dart';

void main() {
  late TestProject project;

  Future<SyncResult> sync() async =>
      await project.runJson(['sync']) as SyncResult;

  Future<PatchResult> patch(List<String> arguments, {int exitCode = 0}) async =>
      await project.runJson(['patch', ...arguments], exitCode: exitCode)
          as PatchResult;

  Future<List<Problem>> verifyProblems() => project.verify();

  Future<PackageStatus> packageStatus() async =>
      (await project.runJson(['status']) as StatusResult).packages.single;

  setUp(() async {
    project = await TestProject.start();
    await project.server.add(
      package('foo', '1.0.0', lib: [d.file('foo.dart', fooLibrary())]),
    );
    // A version with changes away from the first function.
    await project.server.add(
      package(
        'foo',
        '1.1.0',
        lib: [
          d.file(
            'foo.dart',
            fooLibrary(four: '2 + 2', more: '\n/// Five.\nint five() => 5;\n'),
          ),
        ],
      ),
    );
    // A version that changes the first function.
    await project.server.add(
      package(
        'foo',
        '1.2.0',
        lib: [d.file('foo.dart', fooLibrary(one: '0 + 1'))],
      ),
    );
    await project.server.add(
      package('bar', '1.0.0', lib: [d.file('bar.dart', '// bar\n')]),
    );
    await app(
      vendorYaml: '''
# Vendored packages.
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.0.0 # pinned
''',
    ).create();
    await sync();
  });

  test('patch new captures changes as a patch', () async {
    project.write(fooPath, fooLibrary(one: '11'));
    project.write('lib/src/third_party/foo/lib/added.dart', '// added\n');

    final result = await project.runJson([
      'patch',
      'new',
      'foo',
      'change-one',
      '-m',
      'Makes one() return 11.\n\nSee https://example.com/issue/1\n',
    ]) as PatchResult;
    check(result.name).equals('foo');
    check(result.applied).deepEquals(['change-one']);
    check(result.conflict).isNull();

    final patch = project.read(
      'lib/src/third_party/patch/foo-change-one.patch',
    );
    check(patch).startsWith(
      'Makes one() return 11.\n\nSee https://example.com/issue/1\n\n'
      'diff --git a/lib/added.dart b/lib/added.dart\n'
      'new file mode 100644\n',
    );
    check(patch)
      ..contains('+// added\n')
      ..contains('diff --git a/lib/foo.dart b/lib/foo.dart\n')
      ..contains('--- a/lib/foo.dart\n+++ b/lib/foo.dart\n')
      ..contains(
        '@@ -1,5 +1,5 @@\n /// One.\n-int one() => 1;\n+int one() => 11;\n',
      );

    // vendor.yaml is edited in place.
    check(project.read('vendor.yaml')).equals('''
# Vendored packages.
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.0.0 # pinned
    patches:
      - change-one
''');
    check(project.read('vendor.lock'))
        .contains('    patches:\n      - change-one\n');
    // The files in the folder are what they were.
    check(project.read(fooPath)).equals(fooLibrary(one: '11'));

    check((await sync()).packages.single).isA<PackageUnchanged>();
    await check(verifyProblems()).completes((it) => it.isEmpty());
    final status = await packageStatus();
    check(status.patches.single.state).equals(PatchState.applied);
    check(status.editedFiles).isEmpty();
  });

  test('a patch from a git that compresses differently is kept', () async {
    const path = 'lib/src/third_party/patch/foo-add-data.patch';
    project.write(fooPath, fooLibrary(one: '11'));
    File(d.path('app/lib/src/third_party/foo/lib/data.bin'))
        .writeAsBytesSync([for (var i = 0; i < 600; i++) i % 256]);
    await patch(['new', 'foo', 'add-data']);
    final written = project.read(path);

    // The same change, with the binary file compressed otherwise.
    final store = await TreeStore.open(project.context, 'foo');
    final [base, patched] = await store.loadStack(appliedStackName);
    final other =
        await Git(Platform.environment, emptyFile: d.path('gitconfig')).run([
          '-c',
          'core.looseCompression=0',
          'diff',
          '--binary',
          '--full-index',
          '--no-renames',
          base.tree.value,
          patched.tree.value,
        ], workingDirectory: d.path('app/.dart_tool/vendor/cache/foo'));
    check(other).not((it) => it.equals(written));
    check(withoutBinaryContents(utf8.encode(other)))
        .deepEquals(withoutBinaryContents(utf8.encode(written)));
    project.write(path, other);

    await check(verifyProblems()).completes((it) => it.isEmpty());
    check((await sync()).packages.single).isA<PackageUnchanged>();
    await patch(['pop', 'foo']);
    await patch(['push', 'foo']);
    check(project.read(path)).equals(other);

    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    await check(verifyProblems()).completes((it) => it.isEmpty());
    check((await sync()).packages.single).isA<PackageUnchanged>();
    check(project.read(path)).equals(other);

    // Contents that do not give the file are not the patch.
    project.write(
      path,
      other.replaceFirstMapped(
        RegExp(r'(literal [0-9]+\n.)(.)'),
        (match) => '${match[1]}${match[2] == '0' ? '1' : '0'}',
      ),
    );
    check((await verifyProblems()).single.message)
        .equals('Patch add-data of foo does not apply.');
  });

  test('patches hold text with LF, and bytes that are not UTF-8', () async {
    // The first file has CR LF and a CR on its own, the other is ISO-8859-1.
    await project.server.add(
      package(
        'data',
        '1.0.0',
        lib: [
          d.file('crlf.txt', 'one\r\ntwo\rthree\r\nfour\r\n'),
          d.file('latin.txt', latin1.encode('one\ncafé\n')),
        ],
      ),
    );
    project.write('vendor.yaml', '''
vendored_dependencies:
  data:
    package: data
    hosted:
      version: 1.0.0
''');
    await sync();
    for (final name in ['crlf.txt', 'latin.txt']) {
      final file = File(d.path('app/lib/src/third_party/data/lib/$name'));
      file.writeAsStringSync(
        file.readAsStringSync(encoding: latin1).replaceFirst('one', 'ONE'),
        encoding: latin1,
      );
    }
    await patch(['new', 'data', 'upper']);
    check(
        File(d.path('app/lib/src/third_party/patch/data-upper.patch'))
            .readAsStringSync(encoding: latin1),
      )
      ..contains('\n-one\n+ONE\n two\rthree\n four\n')
      ..endsWith('\n-one\n+ONE\n caf\u00E9\n')
      ..not((it) => it.contains('\r\n'));
    await check(verifyProblems()).completes((it) => it.isEmpty());
    check((await sync()).packages.single).isA<PackageUnchanged>();

    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    await check(verifyProblems()).completes((it) => it.isEmpty());
    check((await sync()).packages.single).isA<PackageUnchanged>();
  });

  test('patches of a checkout with CR LF line endings', () async {
    const first = 'lib/src/third_party/patch/foo-change-one.patch';
    const second = 'lib/src/third_party/patch/foo-change-four.patch';
    project.write(fooPath, fooLibrary(one: '11'));
    await patch(['new', 'foo', 'change-one', '-m', 'Makes one() return 11.']);
    // What a version control system that converts line endings checks out.
    for (final path in [fooPath, first, 'vendor.lock']) {
      project.write(path, project.read(path).replaceAll('\n', '\r\n'));
    }
    await check(verifyProblems()).completes((it) => it.isEmpty());
    check((await packageStatus()).editedFiles).isEmpty();

    // A new patch file has LF, its lines are those of the file with LF.
    project.write(
      fooPath,
      fooLibrary(one: '11', four: '44').replaceAll('\n', '\r\n'),
    );
    await patch(['new', 'foo', 'change-four']);
    check(project.read(second))
        .contains('\n-int four() => 4;\n+int four() => 44;\n');
    check(project.read(second)).not((it) => it.contains('\r'));

    // Files that are written again keep CR LF.
    project.write(
      fooPath,
      fooLibrary(one: '11', four: '444').replaceAll('\n', '\r\n'),
    );
    project.write(second, project.read(second).replaceAll('\n', '\r\n'));
    await patch(['fixup', 'foo']);
    check(project.read(second))
        .contains('\r\n-int four() => 4;\r\n+int four() => 444;\r\n');
    await patch(['pop', 'foo']);
    check(project.read(fooPath))
        .equals(fooLibrary(one: '11').replaceAll('\n', '\r\n'));
    await patch(['push', 'foo']);
    check(project.read(fooPath))
        .equals(fooLibrary(one: '11', four: '444').replaceAll('\n', '\r\n'));
    check(project.read(first)).startsWith('Makes one() return 11.\r\n\r\n');
    check(project.read('vendor.lock')).contains('\r\n');

    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    await check(verifyProblems()).completes((it) => it.isEmpty());
    check((await sync()).packages.single).isA<PackageUnchanged>();
  });

  test('patches of files with CRs before a line end', () async {
    const folder = 'lib/src/third_party/cr/lib';
    const path = 'lib/src/third_party/patch/cr-edit.patch';
    final run = '\r' * 300000;
    await project.server.add(
      package(
        'cr',
        '1.0.0',
        lib: [
          d.file('runs.txt', 'one\r\r\ntwo\r\r\nthree\n'),
          d.file('tail.txt', 'one\ntwo\nlast\r'),
          d.file('mac.txt', 'one\rtwo\rthree\r'),
          d.file('only.txt', run),
        ],
      ),
    );
    project.write('vendor.yaml', '''
vendored_dependencies:
  cr:
    package: cr
    hosted:
      version: 1.0.0
''');
    await sync();

    // Edits that keep the CRs the package has the files with.
    final edited = {
      'runs.txt': 'one\r\r\nTWO\r\r\nthree\n',
      'tail.txt': 'one\ntwo\nLAST\r',
      'mac.txt': 'one\rTWO\rthree\r',
      'only.txt': 'text$run',
    };
    void edit() {
      for (final MapEntry(key: name, value: contents) in edited.entries) {
        project.write('$folder/$name', contents);
      }
    }

    edit();
    await patch(['new', 'cr', 'edit']);
    final file = project.read(path);
    const noNewline = r'\ No newline at end of file';
    check(file)
      ..contains('\n one\n-two\n+TWO\n three\n')
      ..contains('\n-last\n$noNewline\n+LAST\n$noNewline\n')
      ..contains('\n-one\rtwo\rthree\n$noNewline\n+one\rTWO\rthree\n')
      ..contains('\n+text\n$noNewline\n')
      ..not((it) => it.contains('\r\n'));
    await check(verifyProblems()).completes((it) => it.isEmpty());
    check((await sync()).packages.single).isA<PackageUnchanged>();

    // A fresh checkout, without the folder: the files have no such CRs.
    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    Directory(d.path('app/lib/src/third_party/cr')).deleteSync(recursive: true);
    await sync();
    check(project.read('$folder/runs.txt')).equals('one\nTWO\nthree\n');
    check(project.read('$folder/tail.txt')).equals('one\ntwo\nLAST');
    check(project.read('$folder/mac.txt')).equals('one\rTWO\rthree');
    check(project.read('$folder/only.txt')).equals('text');
    check(project.read(path)).equals(file);
    await check(verifyProblems()).completes((it) => it.isEmpty());

    // A fresh checkout with the folder as it was edited.
    edit();
    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    await check(verifyProblems()).completes((it) => it.isEmpty());
    check((await sync()).packages.single).isA<PackageUnchanged>();
    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    await project.runJson(['sync', '--force']);
    await check(verifyProblems()).completes((it) => it.isEmpty());
    check(project.read(path)).equals(file);
    check(project.read('$folder/tail.txt')).equals('one\ntwo\nLAST\r');
  });

  test('a patch that adds an executable file', () async {
    // What `git diff` writes for a file that is executable.
    const path = 'lib/src/third_party/patch/foo-add-script.patch';
    const script = 'lib/src/third_party/foo/lib/run.sh';
    project.write(path, '''
diff --git a/lib/run.sh b/lib/run.sh
new file mode 100755
--- /dev/null
+++ b/lib/run.sh
@@ -0,0 +1 @@
+echo hi
''');
    project.write('vendor.yaml', '''
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.0.0
    patches:
      - add-script
''');

    await sync();
    check(project.read(script)).equals('echo hi\n');
    // File modes are ignored: the patch file has none.
    check(project.read(path))
      ..contains('new file mode 100644\n')
      ..not((it) => it.contains('100755'));
    if (!Platform.isWindows) {
      // No execute bit.
      check(File(d.path('app/$script')).statSync().mode & 0x49).equals(0);
    }
    await check(verifyProblems()).completes((it) => it.isEmpty());
    check((await sync()).packages.single).isA<PackageUnchanged>();

    // A file that is made executable is the same file.
    if (!Platform.isWindows) {
      Process.runSync('chmod', ['+x', d.path('app/$script')]);
    }
    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    await check(verifyProblems()).completes((it) => it.isEmpty());
    await project.runJson(['sync', '--force']);
    await check(verifyProblems()).completes((it) => it.isEmpty());
  });

  test('patch new puts the patch after the applied ones', () async {
    project.write(fooPath, fooLibrary(one: '11'));
    await patch(['new', 'foo', 'first']);
    project.write(fooPath, fooLibrary(one: '11', four: '44'));
    check((await patch(['new', 'foo', 'second'])).applied)
        .deepEquals(['first', 'second']);

    await patch(['pop', 'foo']);
    project.write('lib/src/third_party/foo/lib/extra.dart', '// extra\n');
    check((await patch(['new', 'foo', 'between'])).applied)
        .deepEquals(['first', 'between']);
    check(project.read('vendor.yaml')).contains(
      '    patches:\n      - first\n      - between\n      - second\n',
    );
    // A patch without description is the output of git diff.
    check(project.read('lib/src/third_party/patch/foo-between.patch'))
        .startsWith('diff --git a/lib/extra.dart b/lib/extra.dart\n');

    check((await patch(['push', 'foo'])).applied)
        .deepEquals(['first', 'between', 'second']);
    check(project.read(fooPath)).equals(fooLibrary(one: '11', four: '44'));
    await check(verifyProblems()).completes((it) => it.isEmpty());
  });

  test('patch new fails when there is nothing to capture', () async {
    Future<void> expectFailure(List<String> arguments, String message) async {
      final result = await project.run(['patch', 'new', ...arguments]);
      check(because: '$arguments', result.exitCode).not((it) => it.equals(0));
      check(result.err).contains(message);
    }

    await expectFailure(['foo', 'slug'], 'has no changes to capture');
    project.write(fooPath, fooLibrary(one: '11'));
    await expectFailure(['foo', 'Not A Slug'], 'cannot be the name of a patch');
    for (final description in [
      'Changes one().\ndiff --git is how a diff starts.',
      ' \u{FEFF}diff --git is how a diff starts.',
    ]) {
      await expectFailure([
        'foo',
        'slug',
        '-m',
        description,
      ], 'A line of the description cannot start with "diff --git "');
    }
    await expectFailure(['other', 'slug'], 'other is not in vendor.yaml');
    await expectFailure(['foo'], 'Expected 2 arguments and got 1');
    await patch(['new', 'foo', 'slug']);
    project.write(fooPath, fooLibrary(one: '111'));
    await expectFailure(['foo', 'slug'], 'foo has a patch named slug already');

    // A patch file that vendor.yaml does not list is not overwritten.
    project.write('lib/src/third_party/patch/foo-unlisted.patch', '');
    await expectFailure(['foo', 'unlisted'], 'has a patch named unlisted');
    check((await packageStatus()).unlistedPatches).deepEquals(['unlisted']);
  });

  test('patch commands need the entry in vendor.yaml to be applied', () async {
    project.write('vendor.yaml', '''
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.1.0
  bar:
    package: bar
    hosted:
      version: 1.0.0
''');
    for (final arguments in [
      ['new', 'foo', 'slug'],
      ['fixup', 'foo'],
      ['pop', 'bar'],
      ['push', 'foo'],
    ]) {
      final result = await project.run(['patch', ...arguments]);
      check(result.exitCode).not((it) => it.equals(0));
      check(result.err).contains('run `dart run vendor sync` first');
    }
  });

  test('patch fixup folds changes into the last applied patch', () async {
    var result = await project.run(['patch', 'fixup', 'foo']);
    check(result.exitCode).not((it) => it.equals(0));
    check(result.err).contains('No patch of foo is applied.');

    project.write(fooPath, fooLibrary(one: '11'));
    await patch(['new', 'foo', 'change', '-m', 'Changes numbers.']);
    result = await project.run(['patch', 'fixup', 'foo']);
    check(result.exitCode).not((it) => it.equals(0));
    check(result.err).contains('has no changes to capture');

    project.write(fooPath, fooLibrary(one: '11', four: '44'));
    check((await patch(['fixup', 'foo'])).applied).deepEquals(['change']);
    final file = project.read('lib/src/third_party/patch/foo-change.patch');
    check(file)
      ..startsWith('Changes numbers.\n\ndiff --git ')
      ..contains('+int one() => 11;\n')
      ..contains('+int four() => 44;\n');
    await check(verifyProblems()).completes((it) => it.isEmpty());
    check((await sync()).packages.single).isA<PackageUnchanged>();
  });

  test('patch pop and push move through the stack', () async {
    project.write(fooPath, fooLibrary(one: '11'));
    await patch(['new', 'foo', 'first']);
    project.write(fooPath, fooLibrary(one: '11', four: '44'));
    await patch(['new', 'foo', 'second']);
    final lock = project.read('vendor.lock');
    final second = project.read('lib/src/third_party/patch/foo-second.patch');

    check((await patch(['pop', 'foo'])).applied).deepEquals(['first']);
    check(project.read(fooPath)).equals(fooLibrary(one: '11'));
    check(project.read('vendor.lock'))
        .contains('    patches:\n      - first\n');
    check(project.read('vendor.lock')).not((it) => it.contains('second'));
    // The patch stays in vendor.yaml and keeps its file.
    check(project.read('vendor.yaml')).contains('      - second\n');
    check(project.read('lib/src/third_party/patch/foo-second.patch'))
        .equals(second);
    check((await verifyProblems()).map((p) => p.message))
        .deepEquals(['For foo, patch second is not applied.']);
    final status = await packageStatus();
    check(status.state).equals(PackageState.outOfDate);
    check(status.patches.map((p) => (p.slug, p.state))).deepEquals([
      ('first', PatchState.applied),
      ('second', PatchState.unapplied),
    ]);

    check((await patch(['pop', 'foo'])).applied).isEmpty();
    check(project.read(fooPath)).equals(fooLibrary());
    check(project.read('vendor.lock')).contains('    patches: []\n');
    final result = await project.run(['patch', 'pop', 'foo']);
    check(result.exitCode).not((it) => it.equals(0));
    check(result.err).contains('No patch of foo is applied.');

    check((await patch(['push', 'foo'])).applied).deepEquals(['first']);
    check((await patch(['push', 'foo'])).applied)
        .deepEquals(['first', 'second']);
    check(project.read(fooPath)).equals(fooLibrary(one: '11', four: '44'));
    check(project.read('vendor.lock')).equals(lock);
    await check(verifyProblems()).completes((it) => it.isEmpty());
    final done = await project.run(['patch', 'push', 'foo']);
    check(done.exitCode).not((it) => it.equals(0));
    check(done.err).contains('All patches of foo are applied.');
  });

  test('sync applies patches that are not applied', () async {
    project.write(fooPath, fooLibrary(one: '11'));
    await patch(['new', 'foo', 'first']);
    await patch(['pop', 'foo']);

    check((await sync()).packages.single).isA<PackageUpdated>();
    check(project.read(fooPath)).equals(fooLibrary(one: '11'));
    await check(verifyProblems()).completes((it) => it.isEmpty());
  });

  test('pop and push refuse to lose changes', () async {
    project.write(fooPath, fooLibrary(one: '11'));
    await patch(['new', 'foo', 'first']);
    project.write(fooPath, fooLibrary(one: '11', four: '4 + 0'));
    await patch(['new', 'foo', 'second']);
    await patch(['pop', 'foo']);
    project.write(fooPath, fooLibrary(one: '11', four: '44'));

    for (final command in ['pop', 'push']) {
      final result = await project.run(['patch', command, 'foo']);
      check(result.exitCode).not((it) => it.equals(0));
      check(result.err)
        ..contains('has changes that are not in a patch')
        ..contains('modified lib/foo.dart')
        ..contains('patch fixup foo');
    }
    check(project.read(fooPath)).equals(fooLibrary(one: '11', four: '44'));
  });

  test('a patch in the middle of the stack can be changed', () async {
    project.write(fooPath, fooLibrary(one: '11'));
    await patch(['new', 'foo', 'first']);
    project.write(fooPath, fooLibrary(one: '11', four: '44'));
    await patch(['new', 'foo', 'second']);

    await patch(['pop', 'foo']);
    project.write(fooPath, fooLibrary(one: '111'));
    await patch(['fixup', 'foo']);
    check((await patch(['push', 'foo'])).applied)
        .deepEquals(['first', 'second']);

    check(project.read(fooPath)).equals(fooLibrary(one: '111', four: '44'));
    check(project.read('lib/src/third_party/patch/foo-first.patch'))
        .contains('+int one() => 111;\n');
    await check(verifyProblems()).completes((it) => it.isEmpty());
    // The patches apply exactly, with or without scratch repository.
    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    await check(verifyProblems()).completes((it) => it.isEmpty());
    check((await sync()).packages.single).isA<PackageUnchanged>();
  });

  group('conflict in patch push', () {
    setUp(() async {
      project.write(fooPath, fooLibrary(one: '11'));
      await patch(['new', 'foo', 'first']);
      project.write(fooPath, fooLibrary(one: '11 + 1'));
      await patch(['new', 'foo', 'second']);
      project.write(fooPath, fooLibrary(one: '11 + 1', four: '44'));
      await patch(['new', 'foo', 'third']);

      // Change the first patch in a way that the second does not apply to.
      await patch(['pop', 'foo']);
      await patch(['pop', 'foo']);
      project.write(fooPath, fooLibrary(one: '12'));
      await patch(['fixup', 'foo']);
    });

    test('stops with conflict markers', () async {
      final result = await patch(['push', 'foo'], exitCode: 1);
      check(result.applied).deepEquals(['first']);
      check(result.conflict!.name).equals('foo');
      check(result.conflict!.patch).equals('second');
      check(result.conflict!.files).deepEquals(['lib/foo.dart']);
      check(project.read(fooPath))
        ..contains('<<<<<<< HEAD\nint one() => 12;\n=======\n')
        ..contains('int one() => 11 + 1;\n>>>>>>> ')
        ..contains('(second)\n');
      check(project.read('vendor.lock')).contains('patches:\n      - first\n');

      final text = await project.run(['status']);
      check(text.out)
        ..contains('Patch second of foo has conflicts in:')
        ..contains('  lib/src/third_party/foo/lib/foo.dart')
        ..contains('dart run vendor continue');
      final status = await project.runJson(['status']) as StatusResult;
      check(status.conflict!.patch).equals('second');
      check((await verifyProblems()).first.message).equals(
        'The command "push" stopped on a conflict in lib/src/third_party/foo.',
      );

      // Other commands wait for the conflict to be dealt with.
      for (final arguments in [
        ['sync'],
        ['sync', '--force'],
        ['patch', 'pop', 'foo'],
        ['patch', 'new', 'foo', 'x'],
      ]) {
        final refused = await project.run(arguments);
        check(
          because: '$arguments',
          refused.exitCode,
        ).not((it) => it.equals(0));
        check(refused.err).contains('stopped on a conflict');
      }
    });

    test('continue needs what was built before the conflict', () async {
      await patch(['push', 'foo'], exitCode: 1);
      Directory(d.path('app/.dart_tool/vendor/cache'))
          .deleteSync(recursive: true);
      project.write(fooPath, fooLibrary(one: '12 + 1'));

      await check(project.run(['continue'])).completes(
        (it) => it
          ..exitCode.equals(65)
          ..err.contains(
            'What the command "push" built for lib/src/third_party/foo '
            'before the conflict is gone, run `dart run vendor abort`.',
          ),
      );
      await check(project.run(['abort'])).completes(
        (it) => it
          ..exitCode.equals(65)
          ..err.contains('run `dart run vendor sync --force`'),
      );
      await d.nothing('app/lib/src/third_party/foo').validate();
    });

    test('abort without scratch repository and vendored folder', () async {
      await patch(['push', 'foo'], exitCode: 1);
      Directory(d.path('app/.dart_tool/vendor/cache'))
          .deleteSync(recursive: true);
      Directory(d.path('app/lib/src/third_party/foo'))
          .deleteSync(recursive: true);

      await check(project.run(['abort'])).completes(
        (it) => it
          ..exitCode.equals(65)
          ..err.contains('run `dart run vendor sync --force`'),
      );
      await check(project.run(['status']))
          .completes((it) => it.exitCode.equals(0));
    });

    test('patch list shows the patches and where the stack is', () async {
      const first = 'lib/src/third_party/patch/foo-first.patch';
      project.write(
        first,
        'Changes one().\n\nDetails.\n\n${project.read(first)}',
      );
      Future<String> list() async =>
          (await project.run(['patch', 'list', 'foo'])).out;

      await check(list()).completes(
        (it) => it.equals(
          '+ first   Changes one().\n'
          '- second\n'
          '- third\n'
          '(+ applied, - not applied, * has conflicts)\n',
        ),
      );
      await patch(['push', 'foo'], exitCode: 1);
      await check(list()).completes(
        (it) => it.startsWith('+ first   Changes one().\n* second\n- third\n'),
      );
      await check(project.run(['status'])).completes(
        (it) => it.out.contains(
          '  + first   Changes one().\n'
          '  * second\n'
          '  - third\n'
          '(+ applied, - not applied, * has conflicts)\n',
        ),
      );
      final result =
          await project.runJson(['patch', 'list', 'foo']) as PatchListResult;
      check(result.patches.map((p) => (p.slug, p.state, p.summary)))
          .deepEquals([
            ('first', PatchState.applied, 'Changes one().'),
            ('second', PatchState.conflict, ''),
            ('third', PatchState.unapplied, ''),
          ]);
    });

    test('continue refuses files with conflict markers', () async {
      await patch(['push', 'foo'], exitCode: 1);
      final result = await project.run(['continue']);
      check(result.exitCode).not((it) => it.equals(0));
      check(result.err)
          .contains('lib/src/third_party/foo/lib/foo.dart still has conflict');
    });

    test('continue takes the folder as the resolution', () async {
      await patch(['push', 'foo'], exitCode: 1);
      project.write(fooPath, fooLibrary(one: '12 + 1'));

      final result = await project.runJson(['continue']) as PatchResult;
      check(result.applied).deepEquals(['first', 'second']);
      check(result.conflict).isNull();
      check(project.read('lib/src/third_party/patch/foo-second.patch'))
          .contains('-int one() => 12;\n+int one() => 12 + 1;\n');
      await d.nothing('app/.dart_tool/vendor/operation.json').validate();

      check((await patch(['push', 'foo'])).applied)
          .deepEquals(['first', 'second', 'third']);
      check(project.read(fooPath))
          .equals(fooLibrary(one: '12 + 1', four: '44'));
      await check(verifyProblems()).completes((it) => it.isEmpty());
    });

    test('abort restores the folder', () async {
      await patch(['push', 'foo'], exitCode: 1);
      final result = await project.runJson(['abort']) as AbortResult;
      check(result.name).equals('foo');
      check(project.read(fooPath)).equals(fooLibrary(one: '12'));
      check((await packageStatus()).patches.map((p) => (p.slug, p.state)))
          .deepEquals([
            ('first', PatchState.applied),
            ('second', PatchState.unapplied),
            ('third', PatchState.unapplied),
          ]);
      check((await project.runJson(['status']) as StatusResult).conflict)
          .isNull();

      for (final command in ['continue', 'abort']) {
        final none = await project.run([command]);
        check(none.exitCode).not((it) => it.equals(0));
        check(none.err).contains('No command is waiting');
      }
    });
  });

  group('upgrading a patched package', () {
    setUp(() async {
      project.write(fooPath, fooLibrary(one: '11'));
      await patch(['new', 'foo', 'change-one', '-m', 'Changes one().']);
      project.write('lib/src/third_party/foo/lib/extra.dart', '// extra\n');
      await patch(['new', 'foo', 'add-extra']);
    });

    void setVersion(String version, {String more = ''}) =>
        project.write('vendor.yaml', '''
import_rewrites:
  foo: foo
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: $version
    patches:
      - change-one
      - add-extra
$more''');

    for (final withCache in [true, false]) {
      test('patches are merged into the new version '
          '${withCache ? 'with' : 'without'} scratch repository', () async {
        if (!withCache) {
          Directory(d.path('app/.dart_tool/vendor'))
              .deleteSync(recursive: true);
        }
        final before = project.read(
          'lib/src/third_party/patch/foo-change-one.patch',
        );
        setVersion('1.1.0');

        check((await sync()).packages.single).isA<PackageUpdated>();
        check(project.read(fooPath)).equals(
          fooLibrary(
            one: '11',
            four: '2 + 2',
            more: '\n/// Five.\nint five() => 5;\n',
          ),
        );
        await d
            .file('app/lib/src/third_party/foo/lib/extra.dart', '// extra\n')
            .validate();
        check(project.read('vendor.lock')).contains('version: 1.1.0');
        // The patch file is rewritten for the new version.
        final after = project.read(
          'lib/src/third_party/patch/foo-change-one.patch',
        );
        check(after).not((it) => it.equals(before));
        check(after).startsWith('Changes one().\n\ndiff --git ');
        await check(verifyProblems()).completes((it) => it.isEmpty());
      });
    }

    test('a conflict stops sync until it is continued', () async {
      project.write('lib/myapp.dart', "import 'package:foo/foo.dart';\n");
      setVersion(
        '1.2.0',
        more: '  bar:\n    package: bar\n    hosted:\n      version: 1.0.0\n',
      );

      final stopped =
          await project.runJson(['sync'], exitCode: 1) as SyncResult;
      check(stopped.packages).isEmpty();
      check(stopped.conflict!.name).equals('foo');
      check(stopped.conflict!.patch).equals('change-one');
      check(stopped.conflict!.files).deepEquals(['lib/foo.dart']);
      check(project.read(fooPath)).contains(
        '<<<<<<< HEAD\nint one() => 0 + 1;\n=======\nint one() => 11;\n',
      );
      // Nothing else has happened yet.
      check(project.read('vendor.lock')).contains('version: 1.0.0');
      await d.nothing('app/lib/src/third_party/bar').validate();
      check(project.read('lib/myapp.dart')).contains('package:foo/foo.dart');
      final text = await project.run(['sync']);
      check(text.exitCode).not((it) => it.equals(0));

      project.write(fooPath, fooLibrary(one: '0 + 11'));
      final result = await project.runJson(['continue']) as SyncResult;
      check(result.conflict).isNull();
      check(result.packages.map((p) => (p.name, p.runtimeType)))
          .deepEquals([('foo', PackageUpdated), ('bar', PackageAdded)]);
      check(result.rewrittenFiles).deepEquals(['lib/myapp.dart']);

      check(project.read(fooPath)).equals(fooLibrary(one: '0 + 11'));
      await d
          .file('app/lib/src/third_party/foo/lib/extra.dart', '// extra\n')
          .validate();
      check(project.read('lib/src/third_party/patch/foo-change-one.patch'))
        ..startsWith('Changes one().\n\n')
        ..contains('-int one() => 0 + 1;\n+int one() => 0 + 11;\n');
      check(project.read('vendor.lock'))
        ..contains('version: 1.2.0')
        ..contains('patches:\n      - change-one\n      - add-extra\n');
      await check(verifyProblems()).completes((it) => it.isEmpty());
    });

    test('continue applies a remaining patch as its file is now', () async {
      const extra = 'lib/src/third_party/patch/foo-add-extra.patch';
      setVersion('1.2.0');
      await project.runJson(['sync'], exitCode: 1);

      // The file of the patch that is still to be applied is edited.
      project.write(
        extra,
        project.read(extra).replaceFirst('+// extra\n', '+// edited\n'),
      );
      project.write(fooPath, fooLibrary(one: '0 + 11'));
      await project.runJson(['continue']);

      check(project.read('lib/src/third_party/foo/lib/extra.dart'))
          .equals('// edited\n');
      check(project.read(extra)).contains('+// edited\n');
      await check(verifyProblems()).completes((it) => it.isEmpty());
    });

    test('a conflict can be aborted', () async {
      final lock = project.read('vendor.lock');
      setVersion('1.2.0');
      await project.runJson(['sync'], exitCode: 1);

      await project.runJson(['abort']);
      check(project.read(fooPath)).equals(fooLibrary(one: '11'));
      check(project.read('vendor.lock')).equals(lock);
      check((await packageStatus()).state).equals(PackageState.outOfDate);

      // Going back to the old version leaves everything as it was.
      setVersion('1.0.0');
      check((await sync()).packages.single).isA<PackageUnchanged>();
      await check(verifyProblems()).completes((it) => it.isEmpty());
    });

    test('a patch that is part of the new version becomes empty', () async {
      await project.server.add(
        package(
          'foo',
          '1.3.0',
          lib: [d.file('foo.dart', fooLibrary(one: '11'))],
        ),
      );
      setVersion('1.3.0');

      check((await sync()).packages.single).isA<PackageUpdated>();
      check(project.warnings.single)
          .contains('Patch change-one of foo changes nothing');
      check(project.read('lib/src/third_party/patch/foo-change-one.patch'))
          .equals('Changes one().\n\n');
      check(project.read(fooPath)).equals(fooLibrary(one: '11'));
      await check(verifyProblems()).completes((it) => it.isEmpty());

      // Without scratch repository the empty patch still applies.
      Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
      await check(verifyProblems()).completes((it) => it.isEmpty());
    });

    test('a patch removed from vendor.yaml is un-applied', () async {
      project.write(
        'vendor.yaml',
        project.read('vendor.yaml').replaceFirst('      - change-one\n', ''),
      );
      check((await sync()).packages.single).isA<PackageUpdated>();
      check(project.read(fooPath)).equals(fooLibrary());
      await d
          .file('app/lib/src/third_party/foo/lib/extra.dart', '// extra\n')
          .validate();
      await check(verifyProblems()).completes((it) => it.isEmpty());
      // The file is kept, sync does not delete patches.
      check((await packageStatus()).unlistedPatches).deepEquals(['change-one']);
    });

    test('patches can be reordered in vendor.yaml', () async {
      project.write(
        'vendor.yaml',
        project
            .read('vendor.yaml')
            .replaceFirst(
              '      - change-one\n      - add-extra\n',
              '      - add-extra\n      - change-one\n',
            ),
      );
      check((await verifyProblems()).single.message).equals(
        'For foo, patches are applied in another order than vendor.yaml '
        'lists them.',
      );
      // The tree is the same, the patch files are rewritten.
      await sync();
      check(project.read(fooPath)).equals(fooLibrary(one: '11'));
      check(project.read('vendor.lock'))
          .contains('patches:\n      - add-extra\n      - change-one\n');
      await check(verifyProblems()).completes((it) => it.isEmpty());
    });

    test('removing the package deletes its patches', () async {
      project.write('lib/src/third_party/patch/other-fix.patch', '');
      project.write('vendor.yaml', '{}');
      check((await sync()).packages.single).isA<PackageRemoved>();
      await d.dir('app/lib/src/third_party', [
        d.nothing('foo'),
        d.dir('patch', [
          d.nothing('foo-change-one.patch'),
          d.nothing('foo-add-extra.patch'),
          d.file('other-fix.patch', ''),
        ]),
      ]).validate();
    });

    test('a missing patch file is an error', () async {
      File(d.path('app/lib/src/third_party/patch/foo-add-extra.patch'))
          .deleteSync();
      final result = await project.run(['sync']);
      check(result.exitCode).not((it) => it.equals(0));
      check(result.err).contains(
        'Patch add-extra of foo has no file '
        'lib/src/third_party/patch/foo-add-extra.patch.',
      );
      check((await verifyProblems()).single.message)
          .contains('Patch add-extra of foo has no file');
    });

    test('an applied patch can be dropped with its file', () async {
      const extra = 'lib/src/third_party/patch/foo-add-extra.patch';
      File(d.path('app/lib/src/third_party/patch/foo-change-one.patch'))
          .deleteSync();
      project.write(
        'vendor.yaml',
        project.read('vendor.yaml').replaceFirst('      - change-one\n', ''),
      );

      check((await sync()).packages.single).isA<PackageUpdated>();
      check(project.read(fooPath)).equals(fooLibrary());
      check(project.read('vendor.lock'))
          .contains('patches:\n      - add-extra');
      await check(verifyProblems()).completes((it) => it.isEmpty());

      // Without the scratch repository the file is needed.
      File(d.path('app/$extra')).deleteSync();
      Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
      await check(project.run(['sync'])).completes(
        (it) => it
          ..exitCode.equals(78)
          ..err.contains(
            'Patch add-extra of foo is applied according to vendor.lock and '
            'has no file $extra. Restore the file, for example from version '
            'control.',
          ),
      );
    });

    test('a patch that does not apply is reported by verify', () async {
      project.write(
        'lib/src/third_party/patch/foo-change-one.patch',
        project
            .read('lib/src/third_party/patch/foo-change-one.patch')
            .replaceFirst('-int one() => 1;', '-int one() => 100;'),
      );
      check((await verifyProblems()).single.message)
          .equals('Patch change-one of foo does not apply.');
    });

    test('patch files with CRLF line endings apply', () async {
      for (final slug in ['change-one', 'add-extra']) {
        final path = 'lib/src/third_party/patch/foo-$slug.patch';
        project.write(path, project.read(path).replaceAll('\n', '\r\n'));
      }
      await check(verifyProblems()).completes((it) => it.isEmpty());
      check((await sync()).packages.single).isA<PackageUnchanged>();

      Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
      await check(verifyProblems()).completes((it) => it.isEmpty());
    });

    test('a description edited by hand is kept', () async {
      const path = 'lib/src/third_party/patch/foo-add-extra.patch';
      project.write(path, 'Adds a library.\n\n${project.read(path)}');
      await check(verifyProblems()).completes((it) => it.isEmpty());

      setVersion('1.1.0');
      await sync();
      check(project.read(path)).startsWith('Adds a library.\n\ndiff --git ');
    });
  });

  group('a new language version reformats the package', () {
    setUp(() async {
      await project.server.add(
        package(
          'styled',
          '1.0.0',
          lib: [
            d.file('a.dart', '''
void f() {
  g(1, 2,);
  // one
  // two
  h(0);
}

void g(int a, int b) {}

void h(int a) {}
'''),
          ],
        ),
      );
      project.write('vendor.yaml', '''
vendored_dependencies:
  styled:
    package: styled
    hosted:
      version: 1.0.0
''');
      await sync();
      // A patch whose context is code that the formatter treats differently.
      const path = 'lib/src/third_party/styled/lib/a.dart';
      check(project.read(path)).contains('    2,\n  );\n  // one\n');
      project.write(path, project.read(path).replaceFirst('h(0)', 'h(1)'));
      await patch(['new', 'styled', 'change-argument']);
      project.write(
        'pubspec.yaml',
        project.read('pubspec.yaml').replaceFirst('^3.5.0', '^3.8.0'),
      );
    });

    test('sync merges the patches', () async {
      check((await verifyProblems()).single.name).equals('styled');
      check((await sync()).packages.single).isA<PackageUpdated>();
      check(project.read('lib/src/third_party/styled/lib/a.dart'))
          .contains('  g(1, 2);\n  // one\n  // two\n  h(1);\n');
      await check(verifyProblems()).completes((it) => it.isEmpty());
    });

    test('sync --force merges them without scratch repository', () async {
      Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
      final refused = await project.run(['sync']);
      check(refused.exitCode).not((it) => it.equals(0));
      check(refused.err)
        ..contains('Patch change-argument of styled does not apply')
        ..contains('sync --force');

      final forced = await project.runJson(['sync', '--force']) as SyncResult;
      check(forced.packages.single).isA<PackageUpdated>();
      check(project.read('lib/src/third_party/styled/lib/a.dart'))
          .contains('  g(1, 2);\n  // one\n  // two\n  h(1);\n');
      await check(verifyProblems()).completes((it) => it.isEmpty());
    });
  });
}
