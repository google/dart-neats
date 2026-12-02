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
import 'dart:io' show File, Platform;

import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/git.dart';
import 'package:vendor/src/patch_file.dart';

import 'test_project.dart';

const _diff = '''
diff --git a/lib/a.dart b/lib/a.dart
index 1111111..2222222 100644
--- a/lib/a.dart
+++ b/lib/a.dart
@@ -1 +1 @@
-int a = 1;
+int a = 2;
''';

void main() {
  group('PatchFile.parse()', () {
    PatchFile parse(String contents) => PatchFile.parse(utf8.encode(contents));
    String contentsOf(PatchFile patch) => utf8.decode(patch.toBytes());

    test('a diff without description', () {
      final patch = parse(_diff);
      expect(patch.description, isEmpty);
      expect(patch.diff, _diff);
      expect(contentsOf(patch), _diff);
    });

    test('a description followed by a diff', () {
      const contents =
          'Fixes a, with café.\n\n'
          'More about the fix,\nwith diff --git in the text.\n\n$_diff';
      final patch = parse(contents);
      expect(
        patch.description,
        'Fixes a, with café.\n\n'
        'More about the fix,\nwith diff --git in the text.',
      );
      expect(patch.diff, _diff);
      expect(contentsOf(patch), contents);
      expect(parse('\u{FEFF}$contents').description, patch.description);
      expect(parse('\u{FEFF}$_diff').diff, _diff);
    });

    test('a description without diff', () {
      final patch = parse('Fixed in the package.\n\n');
      expect(patch.description, 'Fixed in the package.');
      expect(patch.diff, isEmpty);
      expect(contentsOf(patch), 'Fixed in the package.\n\n');
      expect(parse('').diff, isEmpty);
      expect(parse('').toBytes(), isEmpty);
    });

    test('CR LF is read as LF', () {
      final patch = parse('Fixes a.\n$_diff'.replaceAll('\n', '\r\n'));
      expect(patch.description, 'Fixes a.');
      expect(patch.diff, _diff);

      // In some lines only.
      final mixed = parse('Fixes a.\r\n\n${_diff.replaceAll(';\n', ';\r\n')}');
      expect(mixed.description, 'Fixes a.');
      expect(mixed.diff, _diff);
    });

    test('bytes in a diff that are not UTF-8 are kept', () {
      // "é" in ISO-8859-1.
      final bytes = [
        ...utf8.encode('Fixes café.\n\n$_diff'),
        ...[0x2B, 0xE9, 0x0A],
      ];
      final patch = PatchFile.parse(bytes);
      expect(patch.description, 'Fixes café.');
      expect(patch.diff, '$_diff+\u00E9\n');
      expect(patch.toBytes(), bytes);
    });
  });

  group('files', () {
    late TestProject project;

    setUp(() async {
      project = await TestProject.start();
      await d.dir('app').create();
    });

    test('patchPath()', () {
      expect(
        patchPath('foo', 'fix-a'),
        'lib/src/third_party/patch/foo-fix-a.patch',
      );
    });

    test('read() and write()', () async {
      final ctx = project.context;
      expect(PatchFile.read(ctx, 'foo', 'fix'), isNull);

      PatchFile(description: 'Fixes a.', diff: _diff).write(ctx, 'foo', 'fix');
      await d
          .file(
            'app/lib/src/third_party/patch/foo-fix.patch',
            'Fixes a.\n\n$_diff',
          )
          .validate();
      final patch = PatchFile.read(ctx, 'foo', 'fix')!;
      expect(patch.description, 'Fixes a.');
      expect(patch.diff, _diff);
    });

    test('write() keeps the line endings of the file', () async {
      final ctx = project.context;
      final file = File(d.path('app/lib/src/third_party/patch/foo-fix.patch'));
      PatchFile(description: 'Fixes a.', diff: _diff).write(ctx, 'foo', 'fix');
      final converted = file.readAsStringSync().replaceAll('\n', '\r\n');
      file.writeAsStringSync(converted);
      final modified = file.lastModifiedSync();

      // The same patch is not written again.
      PatchFile(description: 'Fixes a.', diff: _diff).write(ctx, 'foo', 'fix');
      expect(file.readAsStringSync(), converted);
      expect(file.lastModifiedSync(), modified);

      PatchFile(description: 'Fixes b.', diff: _diff).write(ctx, 'foo', 'fix');
      expect(
        file.readAsStringSync(),
        'Fixes b.\n\n$_diff'.replaceAll('\n', '\r\n'),
      );
    });

    test('listPatchFiles() and deletePatchFiles()', () async {
      final ctx = project.context;
      expect(listPatchFiles(ctx, 'foo'), isEmpty);
      deletePatchFiles(ctx, 'foo');

      await d.dir('app/lib/src/third_party/patch', [
        d.file('foo-b.patch', ''),
        d.file('foo-a-1.patch', ''),
        d.file('foo_bar-c.patch', ''),
        d.file('foo-notes.txt', ''),
        d.file('other-d.patch', ''),
        d.dir('foo-e.patch'),
      ]).create();
      expect(listPatchFiles(ctx, 'foo'), ['a-1', 'b']);
      expect(listPatchFiles(ctx, 'foo_bar'), ['c']);
      expect(listPatchFiles(ctx, 'missing'), isEmpty);

      deletePatchFiles(ctx, 'foo');
      await d.dir('app/lib/src/third_party/patch', [
        d.nothing('foo-b.patch'),
        d.nothing('foo-a-1.patch'),
        d.file('foo_bar-c.patch', ''),
        d.file('foo-notes.txt', ''),
        d.file('other-d.patch', ''),
      ]).validate();
    });

    test('deletePatchFiles() removes an empty patch folder', () async {
      await d.dir('app/lib/src/third_party/patch', [
        d.file('foo-a.patch', ''),
      ]).create();
      deletePatchFiles(project.context, 'foo');
      await d.dir('app/lib/src/third_party', [d.nothing('patch')]).validate();
    });
  });

  test('applyTo() refuses a patch that gives text with CR LF', () async {
    final repository = await Repository.open(
      Git(Platform.environment, emptyFile: d.path('gitconfig')),
      d.path('repo'),
    );
    Future<String> tree(String name, List<int> data) async {
      await d.dir(name, [d.file('data', data)]).create();
      return repository.importTree(d.path(name));
    }

    final binary = await tree('binary', [0, 1, 2]);
    final lf = await tree('lf', utf8.encode('a\nb\n'));
    final crLf = await tree('crlf', utf8.encode('a\r\nb\r\n'));

    final toLf = PatchFile(diff: await repository.diff(binary, lf));
    expect(await toLf.applyTo(repository, binary), lf);
    expect(await toLf.applyTo(repository, lf, reverse: true), binary);
    expect(await toLf.applyTo(repository, crLf), isNull);

    final toCrLf = PatchFile(diff: await repository.diff(binary, crLf));
    expect(toCrLf.diff, contains('GIT binary patch'));
    expect(await repository.apply(binary, toCrLf.diff), crLf);
    expect(await toCrLf.applyTo(repository, binary), isNull);
  });

  test('withoutBinaryContents() drops the contents of binary files', () {
    const binary = '''
diff --git a/lib/data.bin b/lib/data.bin
new file mode 100644
index 0000000..3333333
GIT binary patch
literal 6
NcmZQzWMT#Y01f~L

literal 0
HcmV?d00001

''';
    expect(withoutBinaryContents(_diff), _diff);
    expect(withoutBinaryContents('$binary$_diff'), '''
diff --git a/lib/data.bin b/lib/data.bin
new file mode 100644
index 0000000..3333333
GIT binary patch
$_diff''');
    expect(
      withoutBinaryContents('$_diff$binary'),
      withoutBinaryContents(
        '$_diff${binary.replaceAll('NcmZQzWMT#Y01f~L', 'other')}',
      ),
    );
  });
}
