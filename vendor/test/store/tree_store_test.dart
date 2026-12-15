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
import 'dart:io' show Directory, File;

import 'package:checks/checks.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/store/tree_store.dart';

import '../checks_ext.dart';
import '../test_project.dart';

void main() {
  late TreeStore store;

  setUp(() async {
    final project = await TestProject.start();
    store = await TreeStore.open(project.context, 'foo');
  });

  /// Stores [files], created in the folder [name] of the sandbox, as a tree.
  Future<TreeId> tree(String name, List<d.Descriptor> files) async {
    await d.dir(name, files).create();
    return await store.importFolder(d.path(name));
  }

  test('cachedTree() builds a tree once for a key', () async {
    var builds = 0;
    Future<TreeId> cached(Object? key) => store.cachedTree(
      'slot',
      key: key,
      build: (folder) async {
        builds++;
        check(Directory(folder).listSync()).isEmpty();
        File(p.join(folder, 'a.txt')).writeAsStringSync('build $builds\n');
      },
    );

    final first = await cached({'name': 'a "quoted"\nname', 'version': 1});
    check(builds).equals(1);
    await check(store.readFile(first, 'a.txt'))
        .completes((it) => it.isNotNull().deepEquals(utf8.encode('build 1\n')));

    // An equal key, with the keys of the map in another order.
    await check(cached({'version': 1, 'name': 'a "quoted"\nname'}))
        .completes((it) => it.equals(first));
    check(builds).equals(1);

    // A build that throws leaves the slot as it was.
    await check(
      store.cachedTree(
        'slot',
        key: 'other',
        build: (folder) async => throw const FormatException('no files'),
      ),
    ).throws<FormatException>();
    await check(cached({'name': 'a "quoted"\nname', 'version': 1}))
        .completes((it) => it.equals(first));
    check(builds).equals(1);

    // Another key replaces what the slot holds.
    final second = await cached({'name': 'a "quoted"\nname', 'version': 2});
    check(second).not((it) => it.equals(first));
    check(builds).equals(2);
    await cached({'name': 'a "quoted"\nname', 'version': 1});
    check(builds).equals(3);
  });

  test('apply() and unapply() give the tree on the other side', () async {
    final from = await tree('from', [d.file('a.txt', 'one\ntwo\n')]);
    final to = await tree('to', [
      d.file('a.txt', 'one\n2\n'),
      d.file('b.txt', 'new\n'),
    ]);
    final other = await tree('other', [d.file('a.txt', 'eins\nzwei\n')]);
    final diff = await store.diff(from, to);

    await check(store.apply(from, diff)).completes((it) => it.equals(to));
    await check(store.unapply(to, diff)).completes((it) => it.equals(from));
    await check(store.apply(other, diff)).completes((it) => it.isNull());
    await check(store.unapply(other, diff)).completes((it) => it.isNull());
  });

  test('merge() applies a change on top of another tree', () async {
    const lines = 'three\nfour\nfive\nsix\n';
    final base = await tree('base', [d.file('a.txt', 'one\ntwo\n${lines}7\n')]);
    final changed = await tree('changed', [
      d.file('a.txt', 'one\nTWO\n${lines}7\n'),
    ]);
    Future<MergeResult> merge(TreeId onto) => store.merge(
      base: base,
      changed: changed,
      onto: onto,
      label: 'my-patch',
    );

    // A change in another place.
    final apart = await tree('apart', [
      d.file('a.txt', 'one\ntwo\n${lines}SEVEN\n'),
      d.file('b.txt', 'new\n'),
    ]);
    final merged = await tree('merged', [
      d.file('a.txt', 'one\nTWO\n${lines}SEVEN\n'),
      d.file('b.txt', 'new\n'),
    ]);
    await check(merge(apart))
        .completes((it) => it.isA<MergeSuccess>().tree.equals(merged));

    // A change of the same line.
    final same = await tree('same', [d.file('a.txt', 'one\n2\n${lines}7\n')]);
    final conflict = await merge(same);
    check(conflict).isA<MergeConflict>().files.deepEquals(['a.txt']);
    await check(store.readFile(conflict.tree, 'a.txt')).completes(
      (it) => it.isNotNull().has(utf8.decode, 'text')
        ..startsWith('one\n<<<<<<< HEAD\n2\n=======\nTWO\n>>>>>>> ')
        ..endsWith(' (my-patch)\n${lines}7\n'),
    );

    // The change was made to the tree it is applied on top of.
    await check(merge(base))
        .completes((it) => it.isA<MergeSuccess>().tree.equals(changed));

    await check(
      store.merge(base: base, changed: changed, onto: same, label: 'a\nb'),
    ).throws<ArgumentError>();
  });

  test('saveStack() keeps labeled trees until they are deleted', () async {
    final one = await tree('one', [d.file('a.txt', '1\n')]);
    final two = await tree('two', [d.file('a.txt', '2\n')]);
    const label = 'a "quoted" \\ label\nof two lines';
    Future<List<(String, TreeId)>> load(String name) async => [
      for (final labeled in await store.loadStack(name))
        (labeled.label, labeled.tree),
    ];

    await check(load('popped/fix-1')).completes((it) => it.isEmpty());
    await store.saveStack('popped/fix-1', [
      LabeledTree(label, one),
      LabeledTree('second', two),
      LabeledTree('', one),
    ]);
    // A name that is the start of another one has its own stack.
    await store.saveStack('popped', [LabeledTree('other', two)]);
    await check(load('popped/fix-1')).completes(
      (it) => it.deepEquals([(label, one), ('second', two), ('', one)]),
    );

    // Saving replaces the stack.
    await store.saveStack('popped/fix-1', [LabeledTree('only', two)]);
    await check(load('popped/fix-1'))
        .completes((it) => it.deepEquals([('only', two)]));
    await store.deleteStack('popped/fix-1');
    await check(load('popped/fix-1')).completes((it) => it.isEmpty());
    await check(load('popped'))
        .completes((it) => it.deepEquals([('other', two)]));

    for (final name in ['', 'Applied', 'a b', 'a/', '/a', 'a//b', 'a.b']) {
      await check(
        because: name,
        store.saveStack(name, [LabeledTree('x', one)]),
      ).throws<ArgumentError>();
    }
  });
}
