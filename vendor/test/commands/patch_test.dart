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

import 'dart:convert' show latin1;
import 'dart:io' show Directory, File, Platform, Process;

import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/git.dart';
import 'package:vendor/src/patch_file.dart';
import 'package:vendor/src/result.dart';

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
    version: 1.0.0 # pinned
''',
    ).create();
    await sync();
  });

  test('patch new captures changes as a patch', () async {
    project.write(fooPath, fooLibrary(one: '11'));
    project.write('lib/src/third_party/foo/lib/added.dart', '// added\n');

    final result =
        await project.runJson([
              'patch',
              'new',
              'foo',
              'change-one',
              '-m',
              'Makes one() return 11.\n\nSee https://example.com/issue/1\n',
            ])
            as PatchResult;
    expect(result.name, 'foo');
    expect(result.applied, ['change-one']);
    expect(result.conflict, isNull);

    final patch = project.read(
      'lib/src/third_party/patch/foo-change-one.patch',
    );
    expect(
      patch,
      startsWith(
        'Makes one() return 11.\n\nSee https://example.com/issue/1\n\n'
        'diff --git a/lib/added.dart b/lib/added.dart\n'
        'new file mode 100644\n',
      ),
    );
    expect(
      patch,
      allOf(
        contains('+// added\n'),
        contains('diff --git a/lib/foo.dart b/lib/foo.dart\n'),
        contains('--- a/lib/foo.dart\n+++ b/lib/foo.dart\n'),
        contains(
          '@@ -1,5 +1,5 @@\n /// One.\n-int one() => 1;\n+int one() => 11;\n',
        ),
      ),
    );

    // vendor.yaml is edited in place.
    expect(project.read('vendor.yaml'), '''
# Vendored packages.
vendored_dependencies:
  foo:
    package: foo
    patches:
      - change-one
    version: 1.0.0 # pinned
''');
    expect(
      project.read('vendor.lock'),
      contains('    patches:\n      - change-one\n'),
    );
    // The files in the folder are what they were.
    expect(project.read(fooPath), fooLibrary(one: '11'));

    expect((await sync()).packages.single, isA<PackageUnchanged>());
    expect(await verifyProblems(), isEmpty);
    final status = await packageStatus();
    expect(status.patches.single.state, PatchState.applied);
    expect(status.editedFiles, isEmpty);
  });

  test('a patch from a git that compresses differently is kept', () async {
    const path = 'lib/src/third_party/patch/foo-add-data.patch';
    project.write(fooPath, fooLibrary(one: '11'));
    File(
      d.path('app/lib/src/third_party/foo/lib/data.bin'),
    ).writeAsBytesSync([for (var i = 0; i < 600; i++) i % 256]);
    await patch(['new', 'foo', 'add-data']);
    final written = project.read(path);

    // The same change, with the binary file compressed otherwise.
    final other =
        await Git(Platform.environment, emptyFile: d.path('gitconfig')).run([
          '-c',
          'core.looseCompression=0',
          'diff',
          '--binary',
          '--full-index',
          '--no-renames',
          'refs/vendor/applied~1',
          'refs/vendor/applied',
        ], workingDirectory: d.path('app/.dart_tool/vendor/cache/foo'));
    expect(other, isNot(written));
    expect(withoutBinaryContents(other), withoutBinaryContents(written));
    project.write(path, other);

    expect(await verifyProblems(), isEmpty);
    expect((await sync()).packages.single, isA<PackageUnchanged>());
    await patch(['pop', 'foo']);
    await patch(['push', 'foo']);
    expect(project.read(path), other);

    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    expect(await verifyProblems(), isEmpty);
    expect((await sync()).packages.single, isA<PackageUnchanged>());
    expect(project.read(path), other);

    // Contents that do not give the file are not the patch.
    project.write(
      path,
      other.replaceFirstMapped(
        RegExp(r'(literal [0-9]+\n.)(.)'),
        (match) => '${match[1]}${match[2] == '0' ? '1' : '0'}',
      ),
    );
    expect(
      (await verifyProblems()).single.message,
      'Patch add-data of foo does not apply.',
    );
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
    expect(
      File(
        d.path('app/lib/src/third_party/patch/data-upper.patch'),
      ).readAsStringSync(encoding: latin1),
      allOf(
        contains('\n-one\n+ONE\n two\rthree\n four\n'),
        endsWith('\n-one\n+ONE\n caf\u00E9\n'),
        isNot(contains('\r\n')),
      ),
    );
    expect(await verifyProblems(), isEmpty);
    expect((await sync()).packages.single, isA<PackageUnchanged>());

    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    expect(await verifyProblems(), isEmpty);
    expect((await sync()).packages.single, isA<PackageUnchanged>());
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
    expect(await verifyProblems(), isEmpty);
    expect((await packageStatus()).editedFiles, isEmpty);

    // A new patch file has LF, its lines are those of the file with LF.
    project.write(
      fooPath,
      fooLibrary(one: '11', four: '44').replaceAll('\n', '\r\n'),
    );
    await patch(['new', 'foo', 'change-four']);
    expect(
      project.read(second),
      allOf(contains('\n-int four() => 4;\n+int four() => 44;\n')),
    );
    expect(project.read(second), isNot(contains('\r')));

    // Files that are written again keep CR LF.
    project.write(
      fooPath,
      fooLibrary(one: '11', four: '444').replaceAll('\n', '\r\n'),
    );
    project.write(second, project.read(second).replaceAll('\n', '\r\n'));
    await patch(['fixup', 'foo']);
    expect(
      project.read(second),
      contains('\r\n-int four() => 4;\r\n+int four() => 444;\r\n'),
    );
    await patch(['pop', 'foo']);
    expect(
      project.read(fooPath),
      fooLibrary(one: '11').replaceAll('\n', '\r\n'),
    );
    await patch(['push', 'foo']);
    expect(
      project.read(fooPath),
      fooLibrary(one: '11', four: '444').replaceAll('\n', '\r\n'),
    );
    expect(project.read(first), startsWith('Makes one() return 11.\r\n\r\n'));
    expect(project.read('vendor.lock'), contains('\r\n'));

    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    expect(await verifyProblems(), isEmpty);
    expect((await sync()).packages.single, isA<PackageUnchanged>());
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
    expect(
      file,
      allOf(
        contains('\n one\n-two\n+TWO\n three\n'),
        contains('\n-last\n$noNewline\n+LAST\n$noNewline\n'),
        contains('\n-one\rtwo\rthree\n$noNewline\n+one\rTWO\rthree\n'),
        contains('\n+text\n$noNewline\n'),
        isNot(contains('\r\n')),
      ),
    );
    expect(await verifyProblems(), isEmpty);
    expect((await sync()).packages.single, isA<PackageUnchanged>());

    // A fresh checkout, without the folder: the files have no such CRs.
    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    Directory(d.path('app/lib/src/third_party/cr')).deleteSync(recursive: true);
    await sync();
    expect(project.read('$folder/runs.txt'), 'one\nTWO\nthree\n');
    expect(project.read('$folder/tail.txt'), 'one\ntwo\nLAST');
    expect(project.read('$folder/mac.txt'), 'one\rTWO\rthree');
    expect(project.read('$folder/only.txt'), 'text');
    expect(project.read(path), file);
    expect(await verifyProblems(), isEmpty);

    // A fresh checkout with the folder as it was edited.
    edit();
    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    expect(await verifyProblems(), isEmpty);
    expect((await sync()).packages.single, isA<PackageUnchanged>());
    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    await project.runJson(['sync', '--force']);
    expect(await verifyProblems(), isEmpty);
    expect(project.read(path), file);
    expect(project.read('$folder/tail.txt'), 'one\ntwo\nLAST\r');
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
    version: 1.0.0
    patches:
      - add-script
''');

    await sync();
    expect(project.read(script), 'echo hi\n');
    // File modes are ignored: the patch file has none.
    expect(
      project.read(path),
      allOf(contains('new file mode 100644\n'), isNot(contains('100755'))),
    );
    if (!Platform.isWindows) {
      // No execute bit.
      expect(File(d.path('app/$script')).statSync().mode & 0x49, 0);
    }
    expect(await verifyProblems(), isEmpty);
    expect((await sync()).packages.single, isA<PackageUnchanged>());

    // A file that is made executable is the same file.
    if (!Platform.isWindows) {
      Process.runSync('chmod', ['+x', d.path('app/$script')]);
    }
    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    expect(await verifyProblems(), isEmpty);
    await project.runJson(['sync', '--force']);
    expect(await verifyProblems(), isEmpty);
  });

  test('patch new puts the patch after the applied ones', () async {
    project.write(fooPath, fooLibrary(one: '11'));
    await patch(['new', 'foo', 'first']);
    project.write(fooPath, fooLibrary(one: '11', four: '44'));
    expect((await patch(['new', 'foo', 'second'])).applied, [
      'first',
      'second',
    ]);

    await patch(['pop', 'foo']);
    project.write('lib/src/third_party/foo/lib/extra.dart', '// extra\n');
    expect((await patch(['new', 'foo', 'between'])).applied, [
      'first',
      'between',
    ]);
    expect(
      project.read('vendor.yaml'),
      contains(
        '    patches:\n      - first\n      - between\n      - second\n',
      ),
    );
    // A patch without description is the output of git diff.
    expect(
      project.read('lib/src/third_party/patch/foo-between.patch'),
      startsWith('diff --git a/lib/extra.dart b/lib/extra.dart\n'),
    );

    expect((await patch(['push', 'foo'])).applied, [
      'first',
      'between',
      'second',
    ]);
    expect(project.read(fooPath), fooLibrary(one: '11', four: '44'));
    expect(await verifyProblems(), isEmpty);
  });

  test('patch new fails when there is nothing to capture', () async {
    Future<void> expectFailure(List<String> arguments, String message) async {
      final result = await project.run(['patch', 'new', ...arguments]);
      expect(result.exitCode, isNot(0), reason: '$arguments');
      expect(result.err, contains(message));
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
    expect((await packageStatus()).unlistedPatches, ['unlisted']);
  });

  test('patch commands need the entry in vendor.yaml to be applied', () async {
    project.write('vendor.yaml', '''
vendored_dependencies:
  foo:
    package: foo
    version: 1.1.0
  bar:
    package: bar
    version: 1.0.0
''');
    for (final arguments in [
      ['new', 'foo', 'slug'],
      ['fixup', 'foo'],
      ['pop', 'bar'],
      ['push', 'foo'],
    ]) {
      final result = await project.run(['patch', ...arguments]);
      expect(result.exitCode, isNot(0));
      expect(result.err, contains('run `dart run vendor sync` first'));
    }
  });

  test('patch fixup folds changes into the last applied patch', () async {
    var result = await project.run(['patch', 'fixup', 'foo']);
    expect(result.exitCode, isNot(0));
    expect(result.err, contains('No patch of foo is applied.'));

    project.write(fooPath, fooLibrary(one: '11'));
    await patch(['new', 'foo', 'change', '-m', 'Changes numbers.']);
    result = await project.run(['patch', 'fixup', 'foo']);
    expect(result.exitCode, isNot(0));
    expect(result.err, contains('has no changes to capture'));

    project.write(fooPath, fooLibrary(one: '11', four: '44'));
    expect((await patch(['fixup', 'foo'])).applied, ['change']);
    final file = project.read('lib/src/third_party/patch/foo-change.patch');
    expect(
      file,
      allOf(
        startsWith('Changes numbers.\n\ndiff --git '),
        contains('+int one() => 11;\n'),
        contains('+int four() => 44;\n'),
      ),
    );
    expect(await verifyProblems(), isEmpty);
    expect((await sync()).packages.single, isA<PackageUnchanged>());
  });

  test('patch pop and push move through the stack', () async {
    project.write(fooPath, fooLibrary(one: '11'));
    await patch(['new', 'foo', 'first']);
    project.write(fooPath, fooLibrary(one: '11', four: '44'));
    await patch(['new', 'foo', 'second']);
    final lock = project.read('vendor.lock');
    final second = project.read('lib/src/third_party/patch/foo-second.patch');

    expect((await patch(['pop', 'foo'])).applied, ['first']);
    expect(project.read(fooPath), fooLibrary(one: '11'));
    expect(
      project.read('vendor.lock'),
      contains('    patches:\n      - first\n'),
    );
    expect(project.read('vendor.lock'), isNot(contains('second')));
    // The patch stays in vendor.yaml and keeps its file.
    expect(project.read('vendor.yaml'), contains('      - second\n'));
    expect(project.read('lib/src/third_party/patch/foo-second.patch'), second);
    expect((await verifyProblems()).map((p) => p.message), [
      'For foo, patch second is not applied.',
    ]);
    final status = await packageStatus();
    expect(status.state, PackageState.outOfDate);
    expect(status.patches.map((p) => (p.slug, p.state)), [
      ('first', PatchState.applied),
      ('second', PatchState.unapplied),
    ]);

    expect((await patch(['pop', 'foo'])).applied, isEmpty);
    expect(project.read(fooPath), fooLibrary());
    expect(project.read('vendor.lock'), contains('    patches: []\n'));
    final result = await project.run(['patch', 'pop', 'foo']);
    expect(result.exitCode, isNot(0));
    expect(result.err, contains('No patch of foo is applied.'));

    expect((await patch(['push', 'foo'])).applied, ['first']);
    expect((await patch(['push', 'foo'])).applied, ['first', 'second']);
    expect(project.read(fooPath), fooLibrary(one: '11', four: '44'));
    expect(project.read('vendor.lock'), lock);
    expect(await verifyProblems(), isEmpty);
    final done = await project.run(['patch', 'push', 'foo']);
    expect(done.exitCode, isNot(0));
    expect(done.err, contains('All patches of foo are applied.'));
  });

  test('sync applies patches that are not applied', () async {
    project.write(fooPath, fooLibrary(one: '11'));
    await patch(['new', 'foo', 'first']);
    await patch(['pop', 'foo']);

    expect((await sync()).packages.single, isA<PackageUpdated>());
    expect(project.read(fooPath), fooLibrary(one: '11'));
    expect(await verifyProblems(), isEmpty);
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
      expect(result.exitCode, isNot(0));
      expect(
        result.err,
        allOf(
          contains('has changes that are not in a patch'),
          contains('modified lib/foo.dart'),
          contains('patch fixup foo'),
        ),
      );
    }
    expect(project.read(fooPath), fooLibrary(one: '11', four: '44'));
  });

  test('a patch in the middle of the stack can be changed', () async {
    project.write(fooPath, fooLibrary(one: '11'));
    await patch(['new', 'foo', 'first']);
    project.write(fooPath, fooLibrary(one: '11', four: '44'));
    await patch(['new', 'foo', 'second']);

    await patch(['pop', 'foo']);
    project.write(fooPath, fooLibrary(one: '111'));
    await patch(['fixup', 'foo']);
    expect((await patch(['push', 'foo'])).applied, ['first', 'second']);

    expect(project.read(fooPath), fooLibrary(one: '111', four: '44'));
    expect(
      project.read('lib/src/third_party/patch/foo-first.patch'),
      contains('+int one() => 111;\n'),
    );
    expect(await verifyProblems(), isEmpty);
    // The patches apply exactly, with or without scratch repository.
    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    expect(await verifyProblems(), isEmpty);
    expect((await sync()).packages.single, isA<PackageUnchanged>());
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
      expect(result.applied, ['first']);
      expect(result.conflict!.name, 'foo');
      expect(result.conflict!.patch, 'second');
      expect(result.conflict!.files, ['lib/foo.dart']);
      expect(
        project.read(fooPath),
        allOf(
          contains('<<<<<<< HEAD\nint one() => 12;\n=======\n'),
          contains('int one() => 11 + 1;\n>>>>>>> '),
          contains('(second)\n'),
        ),
      );
      expect(
        project.read('vendor.lock'),
        contains('patches:\n      - first\n'),
      );

      final text = await project.run(['status']);
      expect(
        text.out,
        allOf(
          contains('Patch second of foo has conflicts in:'),
          contains('  lib/src/third_party/foo/lib/foo.dart'),
          contains('dart run vendor continue'),
        ),
      );
      final status = await project.runJson(['status']) as StatusResult;
      expect(status.conflict!.patch, 'second');
      expect(
        (await verifyProblems()).first.message,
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
        expect(refused.exitCode, isNot(0), reason: '$arguments');
        expect(refused.err, contains('stopped on a conflict'));
      }
    });

    test('patch list shows the patches and where the stack is', () async {
      const first = 'lib/src/third_party/patch/foo-first.patch';
      project.write(
        first,
        'Changes one().\n\nDetails.\n\n${project.read(first)}',
      );
      Future<String> list() async =>
          (await project.run(['patch', 'list', 'foo'])).out;

      expect(
        await list(),
        '+ first   Changes one().\n'
        '- second\n'
        '- third\n'
        '(+ applied, - not applied, * has conflicts)\n',
      );
      await patch(['push', 'foo'], exitCode: 1);
      expect(
        await list(),
        startsWith('+ first   Changes one().\n* second\n- third\n'),
      );
      expect(
        (await project.run(['status'])).out,
        contains(
          '  + first   Changes one().\n'
          '  * second\n'
          '  - third\n'
          '(+ applied, - not applied, * has conflicts)\n',
        ),
      );
      final result =
          await project.runJson(['patch', 'list', 'foo']) as PatchListResult;
      expect(result.patches.map((p) => (p.slug, p.state, p.summary)), [
        ('first', PatchState.applied, 'Changes one().'),
        ('second', PatchState.conflict, ''),
        ('third', PatchState.unapplied, ''),
      ]);
    });

    test('continue refuses files with conflict markers', () async {
      await patch(['push', 'foo'], exitCode: 1);
      final result = await project.run(['continue']);
      expect(result.exitCode, isNot(0));
      expect(
        result.err,
        contains('lib/src/third_party/foo/lib/foo.dart still has conflict'),
      );
    });

    test('continue takes the folder as the resolution', () async {
      await patch(['push', 'foo'], exitCode: 1);
      project.write(fooPath, fooLibrary(one: '12 + 1'));

      final result = await project.runJson(['continue']) as PatchResult;
      expect(result.applied, ['first', 'second']);
      expect(result.conflict, isNull);
      expect(
        project.read('lib/src/third_party/patch/foo-second.patch'),
        contains('-int one() => 12;\n+int one() => 12 + 1;\n'),
      );
      await d.nothing('app/.dart_tool/vendor/operation.json').validate();

      expect((await patch(['push', 'foo'])).applied, [
        'first',
        'second',
        'third',
      ]);
      expect(project.read(fooPath), fooLibrary(one: '12 + 1', four: '44'));
      expect(await verifyProblems(), isEmpty);
    });

    test('abort restores the folder', () async {
      await patch(['push', 'foo'], exitCode: 1);
      final result = await project.runJson(['abort']) as AbortResult;
      expect(result.name, 'foo');
      expect(project.read(fooPath), fooLibrary(one: '12'));
      expect((await packageStatus()).patches.map((p) => (p.slug, p.state)), [
        ('first', PatchState.applied),
        ('second', PatchState.unapplied),
        ('third', PatchState.unapplied),
      ]);
      expect(
        (await project.runJson(['status']) as StatusResult).conflict,
        isNull,
      );

      for (final command in ['continue', 'abort']) {
        final none = await project.run([command]);
        expect(none.exitCode, isNot(0));
        expect(none.err, contains('No command is waiting'));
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
    version: $version
    patches:
      - change-one
      - add-extra
$more''');

    for (final withCache in [true, false]) {
      test('patches are merged into the new version '
          '${withCache ? 'with' : 'without'} scratch repository', () async {
        if (!withCache) {
          Directory(
            d.path('app/.dart_tool/vendor'),
          ).deleteSync(recursive: true);
        }
        final before = project.read(
          'lib/src/third_party/patch/foo-change-one.patch',
        );
        setVersion('1.1.0');

        expect((await sync()).packages.single, isA<PackageUpdated>());
        expect(
          project.read(fooPath),
          fooLibrary(
            one: '11',
            four: '2 + 2',
            more: '\n/// Five.\nint five() => 5;\n',
          ),
        );
        await d
            .file('app/lib/src/third_party/foo/lib/extra.dart', '// extra\n')
            .validate();
        expect(project.read('vendor.lock'), contains('version: 1.1.0'));
        // The patch file is rewritten for the new version.
        final after = project.read(
          'lib/src/third_party/patch/foo-change-one.patch',
        );
        expect(after, isNot(before));
        expect(after, startsWith('Changes one().\n\ndiff --git '));
        expect(await verifyProblems(), isEmpty);
      });
    }

    test('a conflict stops sync until it is continued', () async {
      project.write('lib/myapp.dart', "import 'package:foo/foo.dart';\n");
      setVersion(
        '1.2.0',
        more: '  bar:\n    package: bar\n    version: 1.0.0\n',
      );

      final stopped =
          await project.runJson(['sync'], exitCode: 1) as SyncResult;
      expect(stopped.packages, isEmpty);
      expect(stopped.conflict!.name, 'foo');
      expect(stopped.conflict!.patch, 'change-one');
      expect(stopped.conflict!.files, ['lib/foo.dart']);
      expect(
        project.read(fooPath),
        contains(
          '<<<<<<< HEAD\nint one() => 0 + 1;\n=======\nint one() => 11;\n',
        ),
      );
      // Nothing else has happened yet.
      expect(project.read('vendor.lock'), contains('version: 1.0.0'));
      await d.nothing('app/lib/src/third_party/bar').validate();
      expect(project.read('lib/myapp.dart'), contains('package:foo/foo.dart'));
      final text = await project.run(['sync']);
      expect(text.exitCode, isNot(0));

      project.write(fooPath, fooLibrary(one: '0 + 11'));
      final result = await project.runJson(['continue']) as SyncResult;
      expect(result.conflict, isNull);
      expect(result.packages.map((p) => (p.name, p.runtimeType)), [
        ('foo', PackageUpdated),
        ('bar', PackageAdded),
      ]);
      expect(result.rewrittenFiles, ['lib/myapp.dart']);

      expect(project.read(fooPath), fooLibrary(one: '0 + 11'));
      await d
          .file('app/lib/src/third_party/foo/lib/extra.dart', '// extra\n')
          .validate();
      expect(
        project.read('lib/src/third_party/patch/foo-change-one.patch'),
        allOf(
          startsWith('Changes one().\n\n'),
          contains('-int one() => 0 + 1;\n+int one() => 0 + 11;\n'),
        ),
      );
      expect(
        project.read('vendor.lock'),
        allOf(
          contains('version: 1.2.0'),
          contains('patches:\n      - change-one\n      - add-extra\n'),
        ),
      );
      expect(await verifyProblems(), isEmpty);
    });

    test('a conflict can be aborted', () async {
      final lock = project.read('vendor.lock');
      setVersion('1.2.0');
      await project.runJson(['sync'], exitCode: 1);

      await project.runJson(['abort']);
      expect(project.read(fooPath), fooLibrary(one: '11'));
      expect(project.read('vendor.lock'), lock);
      expect((await packageStatus()).state, PackageState.outOfDate);

      // Going back to the old version leaves everything as it was.
      setVersion('1.0.0');
      expect((await sync()).packages.single, isA<PackageUnchanged>());
      expect(await verifyProblems(), isEmpty);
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

      expect((await sync()).packages.single, isA<PackageUpdated>());
      expect(
        project.warnings.single,
        contains('Patch change-one of foo changes nothing'),
      );
      expect(
        project.read('lib/src/third_party/patch/foo-change-one.patch'),
        'Changes one().\n\n',
      );
      expect(project.read(fooPath), fooLibrary(one: '11'));
      expect(await verifyProblems(), isEmpty);

      // Without scratch repository the empty patch still applies.
      Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
      expect(await verifyProblems(), isEmpty);
    });

    test('a patch removed from vendor.yaml is un-applied', () async {
      project.write(
        'vendor.yaml',
        project.read('vendor.yaml').replaceFirst('      - change-one\n', ''),
      );
      expect((await sync()).packages.single, isA<PackageUpdated>());
      expect(project.read(fooPath), fooLibrary());
      await d
          .file('app/lib/src/third_party/foo/lib/extra.dart', '// extra\n')
          .validate();
      expect(await verifyProblems(), isEmpty);
      // The file is kept, sync does not delete patches.
      expect((await packageStatus()).unlistedPatches, ['change-one']);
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
      expect(
        (await verifyProblems()).single.message,
        'For foo, patches are applied in another order than vendor.yaml '
        'lists them.',
      );
      // The tree is the same, the patch files are rewritten.
      await sync();
      expect(project.read(fooPath), fooLibrary(one: '11'));
      expect(
        project.read('vendor.lock'),
        contains('patches:\n      - add-extra\n      - change-one\n'),
      );
      expect(await verifyProblems(), isEmpty);
    });

    test('removing the package deletes its patches', () async {
      project.write('lib/src/third_party/patch/other-fix.patch', '');
      project.write('vendor.yaml', '{}');
      expect((await sync()).packages.single, isA<PackageRemoved>());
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
      File(
        d.path('app/lib/src/third_party/patch/foo-add-extra.patch'),
      ).deleteSync();
      final result = await project.run(['sync']);
      expect(result.exitCode, isNot(0));
      expect(
        result.err,
        contains(
          'Patch add-extra of foo has no file '
          'lib/src/third_party/patch/foo-add-extra.patch.',
        ),
      );
      expect(
        (await verifyProblems()).single.message,
        contains('Patch add-extra of foo has no file'),
      );
    });

    test('a patch that does not apply is reported by verify', () async {
      project.write(
        'lib/src/third_party/patch/foo-change-one.patch',
        project
            .read('lib/src/third_party/patch/foo-change-one.patch')
            .replaceFirst('-int one() => 1;', '-int one() => 100;'),
      );
      expect(
        (await verifyProblems()).single.message,
        'Patch change-one of foo does not apply.',
      );
    });

    test('patch files with CRLF line endings apply', () async {
      for (final slug in ['change-one', 'add-extra']) {
        final path = 'lib/src/third_party/patch/foo-$slug.patch';
        project.write(path, project.read(path).replaceAll('\n', '\r\n'));
      }
      expect(await verifyProblems(), isEmpty);
      expect((await sync()).packages.single, isA<PackageUnchanged>());

      Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
      expect(await verifyProblems(), isEmpty);
    });

    test('a description edited by hand is kept', () async {
      const path = 'lib/src/third_party/patch/foo-add-extra.patch';
      project.write(path, 'Adds a library.\n\n${project.read(path)}');
      expect(await verifyProblems(), isEmpty);

      setVersion('1.1.0');
      await sync();
      expect(project.read(path), startsWith('Adds a library.\n\ndiff --git '));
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
    version: 1.0.0
''');
      await sync();
      // A patch whose context is code that the formatter treats differently.
      const path = 'lib/src/third_party/styled/lib/a.dart';
      expect(project.read(path), contains('    2,\n  );\n  // one\n'));
      project.write(path, project.read(path).replaceFirst('h(0)', 'h(1)'));
      await patch(['new', 'styled', 'change-argument']);
      project.write(
        'pubspec.yaml',
        project.read('pubspec.yaml').replaceFirst('^3.5.0', '^3.8.0'),
      );
    });

    test('sync merges the patches', () async {
      expect((await verifyProblems()).single.name, 'styled');
      expect((await sync()).packages.single, isA<PackageUpdated>());
      expect(
        project.read('lib/src/third_party/styled/lib/a.dart'),
        contains('  g(1, 2);\n  // one\n  // two\n  h(1);\n'),
      );
      expect(await verifyProblems(), isEmpty);
    });

    test('sync --force merges them without scratch repository', () async {
      Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
      final refused = await project.run(['sync']);
      expect(refused.exitCode, isNot(0));
      expect(
        refused.err,
        allOf(
          contains('Patch change-argument of styled does not apply'),
          contains('sync --force'),
        ),
      );

      final forced = await project.runJson(['sync', '--force']) as SyncResult;
      expect(forced.packages.single, isA<PackageUpdated>());
      expect(
        project.read('lib/src/third_party/styled/lib/a.dart'),
        contains('  g(1, 2);\n  // one\n  // two\n  h(1);\n'),
      );
      expect(await verifyProblems(), isEmpty);
    });
  });
}
