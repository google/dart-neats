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

import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/config_editor.dart';

import 'test_project.dart';

void main() {
  late TestProject project;

  setUp(() async => project = await TestProject.start());

  /// Applies [edit] to a `vendor.yaml` with [yaml] and returns the result.
  Future<String> edit(String yaml, void Function(ConfigEditor) edit) async {
    await d.dir('app', [d.file('vendor.yaml', yaml)]).create();
    final editor = ConfigEditor.read(project.context);
    edit(editor);
    editor.save();
    return project.read('vendor.yaml');
  }

  group('insertPatch()', () {
    test('creates the list of patches', () async {
      await check(
        edit('''
vendored_dependencies:
  # Vendored for a fix.
  foo:
    version: 1.0.0
    package: foo
  bar: {package: bar, hosted: {version: 1.0.0}}
''', (editor) => editor.insertPatch('foo', 0, 'fix')),
      ).completes(
        (it) => it.equals('''
vendored_dependencies:
  # Vendored for a fix.
  foo:
    version: 1.0.0
    package: foo
    patches:
      - fix
  bar: {package: bar, hosted: {version: 1.0.0}}
'''),
      );
    });

    test('inserts into the list of patches', () async {
      const yaml = '''
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.0.0
    patches:
      - a # first
      - c
''';
      await check(edit(yaml, (editor) => editor.insertPatch('foo', 1, 'b')))
          .completes(
            (it) => it.equals(
              yaml.replaceFirst('      - c\n', '      - b\n      - c\n'),
            ),
          );
      await check(edit(yaml, (editor) => editor.insertPatch('foo', 2, 'd')))
          .completes((it) => it.equals('$yaml      - d\n'));
      await check(
        edit(yaml, (editor) => editor.insertPatch('foo', 0, 'z')),
      ).completes(
        (it) =>
            it.equals(yaml.replaceFirst('      - a', '      - z\n      - a')),
      );
    });

    test('inserts into an empty list of patches', () async {
      await check(
        edit('''
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.0.0
    patches: []
''', (editor) => editor.insertPatch('foo', 0, 'fix')),
      ).completes((it) => it.contains('    patches: [fix]\n'));
    });
  });

  test('addDependency() and addRootRewrite() create the file', () async {
    final editor = ConfigEditor.read(project.context)
      ..addDependency('foo', {
        'package': 'foo',
        'hosted': {'version': '1.0.0'},
      })
      ..addRootRewrite('foo', 'foo')
      ..addDependency('my_bar', {
        'package': 'bar',
        'git': {'url': 'https://example.com/bar.git', 'path': '.'},
        'import_rewrites': {'foo': 'foo'},
      });
    await d.dir('app').create();
    editor.save();
    check(project.read('vendor.yaml')).equals('''
import_rewrites:
  foo: foo
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.0.0
  my_bar:
    package: bar
    git:
      url: https://example.com/bar.git
      path: .
    import_rewrites:
      foo: foo
''');
  });

  // New keys go where yaml_edit puts them: in alphabetical order when the
  // keys of the mapping are sorted, at the end otherwise.
  test('addDependency() keeps what is in the file', () async {
    await check(
      edit(
        '''
# Packages we patch.
vendored_dependencies:
  foo: # for a fix
    package: foo
    hosted:
      version: 1.0.0
''',
        (editor) {
          editor
            ..addDependency('bar', {
              'package': 'bar',
              'hosted': {'version': '2.0.0'},
            })
            ..addRootRewrite('bar', 'bar');
        },
      ),
    ).completes(
      (it) => it.equals('''
# Packages we patch.
import_rewrites:
  bar: bar
vendored_dependencies:
  bar:
    package: bar
    hosted:
      version: 2.0.0
  foo: # for a fix
    package: foo
    hosted:
      version: 1.0.0
'''),
    );
  });

  test('removeDependency() removes the rewrites to the entry', () async {
    await check(
      edit('''
import_rewrites:
  foo: my_foo
  bar: bar
vendored_dependencies:
  my_foo:
    package: foo
    hosted:
      version: 1.0.0
  bar:
    package: bar
    hosted:
      version: 1.0.0
    import_rewrites:
      foo: my_foo
      baz: baz
  baz:
    package: baz
    hosted:
      version: 1.0.0
    import_rewrites:
      foo: my_foo
''', (editor) => editor.removeDependency('my_foo')),
    ).completes(
      (it) => it.equals('''
import_rewrites:
  bar: bar
vendored_dependencies:
  bar:
    package: bar
    hosted:
      version: 1.0.0
    import_rewrites:
      baz: baz
  baz:
    package: baz
    hosted:
      version: 1.0.0
    import_rewrites:
      {}
'''),
    );
  });

  test('setEntry() sets a key of an entry', () async {
    const yaml = '''
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.0.0 # pinned
  bar:
    package: bar
    git:
      url: https://example.com/bar.git
''';
    await check(
      edit(yaml, (editor) {
        editor
          ..setEntry('foo', ['hosted', 'version'], '1.10.0')
          ..setEntry('foo', ['language_version'], 'upstream')
          ..setEntry('bar', ['git', 'ref'], 'v2');
      }),
    ).completes(
      (it) => it.equals('''
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.10.0 # pinned
    language_version: upstream
  bar:
    package: bar
    git:
      ref: v2
      url: https://example.com/bar.git
'''),
    );
  });
}
