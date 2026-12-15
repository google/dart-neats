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
import 'dart:io' show File;

import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/patch_file.dart';
import 'package:vendor/src/store/tree_store.dart';

import 'checks_ext.dart';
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
      check(patch.description).isEmpty();
      check(patch.diff).text.equals(_diff);
      check(contentsOf(patch)).equals(_diff);
    });

    test('a description followed by a diff', () {
      const contents =
          'Fixes a, with café.\n\n'
          'More about the fix,\nwith diff --git in the text.\n\n$_diff';
      final patch = parse(contents);
      check(patch.description).equals(
        'Fixes a, with café.\n\n'
        'More about the fix,\nwith diff --git in the text.',
      );
      check(patch.diff).text.equals(_diff);
      check(contentsOf(patch)).equals(contents);
      check(parse('\u{FEFF}$contents').description).equals(patch.description);
      check(parse('\u{FEFF}$_diff').diff).text.equals(_diff);
    });

    test('a description without diff', () {
      final patch = parse('Fixed in the package.\n\n');
      check(patch.description).equals('Fixed in the package.');
      check(patch.diff).isEmpty();
      check(contentsOf(patch)).equals('Fixed in the package.\n\n');
      check(parse('').diff).isEmpty();
      check(parse('').toBytes()).isEmpty();
    });

    test('CR LF is read as LF', () {
      final patch = parse('Fixes a.\n$_diff'.replaceAll('\n', '\r\n'));
      check(patch.description).equals('Fixes a.');
      check(patch.diff).text.equals(_diff);

      // In some lines only.
      final mixed = parse('Fixes a.\r\n\n${_diff.replaceAll(';\n', ';\r\n')}');
      check(mixed.description).equals('Fixes a.');
      check(mixed.diff).text.equals(_diff);
    });

    test('bytes in a diff that are not UTF-8 are kept', () {
      // "é" in ISO-8859-1.
      final bytes = [
        ...utf8.encode('Fixes café.\n\n$_diff'),
        ...[0x2B, 0xE9, 0x0A],
      ];
      final patch = PatchFile.parse(bytes);
      check(patch.description).equals('Fixes café.');
      check(patch.diff).deepEquals([...utf8.encode(_diff), 0x2B, 0xE9, 0x0A]);
      check(patch.toBytes()).deepEquals(bytes);
    });
  });

  group('files', () {
    late TestProject project;

    setUp(() async {
      project = await TestProject.start();
      await d.dir('app').create();
    });

    test('patchPath()', () {
      check(patchPath('foo', 'fix-a'))
          .equals('lib/src/third_party/patch/foo-fix-a.patch');
    });

    test('read() and write()', () async {
      final ctx = project.context;
      check(PatchFile.read(ctx, 'foo', 'fix')).isNull();

      PatchFile(
        description: 'Fixes a.',
        diff: utf8.encode(_diff),
      ).write(ctx, 'foo', 'fix');
      await d
          .file(
            'app/lib/src/third_party/patch/foo-fix.patch',
            'Fixes a.\n\n$_diff',
          )
          .validate();
      final patch = PatchFile.read(ctx, 'foo', 'fix')!;
      check(patch.description).equals('Fixes a.');
      check(patch.diff).text.equals(_diff);
    });

    test('write() keeps the line endings of the file', () async {
      final ctx = project.context;
      final file = File(d.path('app/lib/src/third_party/patch/foo-fix.patch'));
      PatchFile(
        description: 'Fixes a.',
        diff: utf8.encode(_diff),
      ).write(ctx, 'foo', 'fix');
      final converted = file.readAsStringSync().replaceAll('\n', '\r\n');
      file.writeAsStringSync(converted);
      final modified = file.lastModifiedSync();

      // The same patch is not written again.
      PatchFile(
        description: 'Fixes a.',
        diff: utf8.encode(_diff),
      ).write(ctx, 'foo', 'fix');
      check(file.readAsStringSync()).equals(converted);
      check(file.lastModifiedSync()).equals(modified);

      PatchFile(
        description: 'Fixes b.',
        diff: utf8.encode(_diff),
      ).write(ctx, 'foo', 'fix');
      check(file.readAsStringSync())
          .equals('Fixes b.\n\n$_diff'.replaceAll('\n', '\r\n'));
    });

    test('listPatchFiles() and deletePatchFiles()', () async {
      final ctx = project.context;
      check(listPatchFiles(ctx, 'foo')).isEmpty();
      deletePatchFiles(ctx, 'foo');

      await d.dir('app/lib/src/third_party/patch', [
        d.file('foo-b.patch', ''),
        d.file('foo-a-1.patch', ''),
        d.file('foo_bar-c.patch', ''),
        d.file('foo-notes.txt', ''),
        d.file('other-d.patch', ''),
        d.dir('foo-e.patch'),
      ]).create();
      check(listPatchFiles(ctx, 'foo')).deepEquals(['a-1', 'b']);
      check(listPatchFiles(ctx, 'foo_bar')).deepEquals(['c']);
      check(listPatchFiles(ctx, 'missing')).isEmpty();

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
    final project = await TestProject.start();
    final store = await TreeStore.open(project.context, 'foo');
    Future<TreeId> tree(String name, List<int> data) async {
      await d.dir(name, [d.file('data', data)]).create();
      return store.importFolder(d.path(name));
    }

    final binary = await tree('binary', [0, 1, 2]);
    final lf = await tree('lf', utf8.encode('a\nb\n'));
    final crLf = await tree('crlf', utf8.encode('a\r\nb\r\n'));

    final toLf = PatchFile(diff: await store.diff(binary, lf));
    await check(toLf.applyTo(store, binary)).completes((it) => it.equals(lf));
    await check(toLf.unapplyFrom(store, lf))
        .completes((it) => it.equals(binary));
    await check(toLf.applyTo(store, crLf)).completes((it) => it.isNull());

    final toCrLf = PatchFile(diff: await store.diff(binary, crLf));
    check(toCrLf.diff).text.contains('GIT binary patch');
    await check(store.apply(binary, toCrLf.diff))
        .completes((it) => it.equals(crLf));
    await check(toCrLf.applyTo(store, binary)).completes((it) => it.isNull());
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
    String without(String diff) =>
        utf8.decode(withoutBinaryContents(utf8.encode(diff)));

    check(without(_diff)).equals(_diff);
    check(without('$binary$_diff')).equals('''
diff --git a/lib/data.bin b/lib/data.bin
new file mode 100644
index 0000000..3333333
GIT binary patch
$_diff''');
    check(without('$_diff$binary')).equals(
      without('$_diff${binary.replaceAll('NcmZQzWMT#Y01f~L', 'other')}'),
    );
  });
}
