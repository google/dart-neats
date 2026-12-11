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
import 'package:vendor/src/rewrite/root_rewrites.dart';

import '../test_project.dart';

void main() {
  late TestProject project;

  setUp(() async {
    project = await TestProject.start();
    await d.dir('app', [
      d.file('pubspec.yaml', 'name: myapp\n'),
      d.dir('lib', [
        d.file('myapp.dart', '''
import 'package:foo/foo.dart';
import 'package:bar/bar.dart';
import 'src/third_party/bar/lib/bar.dart';
'''),
        d.dir('src/third_party', [
          d.dir('foo/lib', [
            d.file('foo.dart', "import 'package:bar/b.dart';\n"),
          ]),
          d.dir('copied', [
            d.file('c.dart', "import 'package:foo/foo.dart';\n"),
          ]),
        ]),
      ]),
      d.dir('test', [
        d.file('a_test.dart', '''
import 'package:myapp/src/third_party/bar/lib/bar.dart';
import '../lib/src/third_party/bar/lib/src/x.dart';
'''),
      ]),
    ]).create();
  });

  List<String> rewrite({
    Map<String, String> applied = const {},
    Map<String, String> desired = const {},
  }) => rewriteRootImports(
    project.context,
    rootPackageName: 'myapp',
    applied: applied,
    desired: desired,
    vendored: ['foo', 'bar'],
  );

  test('nothing changes when the rewrites are the same', () {
    check(rewrite()).isEmpty();
    check(rewrite(applied: {'foo': 'foo'}, desired: {'foo': 'foo'})).isEmpty();
  });

  test('a new rewrite is applied outside vendored folders', () async {
    check(rewrite(desired: {'foo': 'foo'}))
        .deepEquals(['lib/myapp.dart', 'lib/src/third_party/copied/c.dart']);
    await d.dir('app/lib', [
      d.file('myapp.dart', '''
import 'package:myapp/src/third_party/foo/lib/foo.dart';
import 'package:bar/bar.dart';
import 'src/third_party/bar/lib/bar.dart';
'''),
      d.file(
        'src/third_party/copied/c.dart',
        "import 'package:myapp/src/third_party/foo/lib/foo.dart';\n",
      ),
      d.file(
        'src/third_party/foo/lib/foo.dart',
        "import 'package:bar/b.dart';\n",
      ),
    ]).validate();
  });

  test('files that are not UTF-8 are left alone', () async {
    // "// é" in Latin-1 before an import.
    final latin1 = [
      0x2f,
      0x2f,
      0x20,
      0xe9,
      0x0a,
      ..."import 'package:foo/foo.dart';\n".codeUnits,
    ];
    await d.dir('app/test/fixtures', [d.file('latin1.dart', latin1)]).create();
    check(rewrite(desired: {'foo': 'foo'}))
        .deepEquals(['lib/myapp.dart', 'lib/src/third_party/copied/c.dart']);
    await d.file('app/test/fixtures/latin1.dart', latin1).validate();
  });

  test('a removed rewrite is reversed, also for relative imports', () async {
    check(rewrite(applied: {'bar': 'bar'}))
        .deepEquals(['lib/myapp.dart', 'test/a_test.dart']);
    await d.dir('app', [
      d.file('lib/myapp.dart', '''
import 'package:foo/foo.dart';
import 'package:bar/bar.dart';
import 'package:bar/bar.dart';
'''),
      d.file('test/a_test.dart', '''
import 'package:bar/bar.dart';
import 'package:bar/src/x.dart';
'''),
    ]).validate();
  });

  test('a rewrite with a new target is moved', () async {
    check(rewrite(applied: {'bar': 'bar'}, desired: {'bar': 'foo'}))
        .deepEquals(['lib/myapp.dart', 'test/a_test.dart']);
    await d.file('app/lib/myapp.dart', '''
import 'package:foo/foo.dart';
import 'package:bar/bar.dart';
import 'package:myapp/src/third_party/foo/lib/bar.dart';
''').validate();
  });

  test('rewrites are added and removed in one pass', () async {
    check(rewrite(applied: {'bar': 'bar'}, desired: {'foo': 'foo'}))
        .deepEquals([
          'lib/myapp.dart',
          'lib/src/third_party/copied/c.dart',
          'test/a_test.dart',
        ]);
    await d.file('app/lib/myapp.dart', '''
import 'package:myapp/src/third_party/foo/lib/foo.dart';
import 'package:bar/bar.dart';
import 'package:bar/bar.dart';
''').validate();
  });
}
