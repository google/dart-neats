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

import 'dart:io' show Directory, File;

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;

import 'test_project.dart';

void main() {
  late TestProject project;

  setUp(() async {
    project = await TestProject.start();
    await d.dir('app').create();
  });

  test('paths are resolved against the root package', () {
    final ctx = project.context;
    final app = p.join(d.sandbox, 'app');
    expect(ctx.root, app);
    expect(ctx.resolve('lib/a.dart'), p.join(app, 'lib', 'a.dart'));
    expect(
      ctx.vendoredFolder('foo'),
      p.join(app, 'lib', 'src', 'third_party', 'foo'),
    );
    expect(
      ctx.cacheFolder('foo'),
      p.join(app, '.dart_tool', 'vendor', 'cache', 'foo'),
    );
  });

  test('withTempFolder() deletes the folder afterwards', () async {
    late String folder;
    final result = await project.context.withTempFolder((f) async {
      folder = f;
      expect(Directory(f).existsSync(), isTrue);
      expect(p.dirname(f), p.join(d.sandbox, 'app', '.dart_tool', 'vendor'));
      expect(p.basename(f), startsWith('git.tmp.'));
      File(p.join(f, 'file.txt')).writeAsStringSync('x');
      return 42;
    });
    expect(result, 42);
    expect(Directory(folder).existsSync(), isFalse);

    await expectLater(
      project.context.withTempFolder<void>((f) async {
        folder = f;
        throw StateError('failed');
      }),
      throwsStateError,
    );
    expect(Directory(folder).existsSync(), isFalse);
  });

  test('deleteTempFolders()', () async {
    await d.dir('app/.dart_tool/vendor', [
      d.dir('git.tmp.abc', [d.file('a.txt', '')]),
      d.dir('git.tmp.def'),
      d.dir('cache', [d.dir('git.tmp.keep')]),
      d.dir('other'),
      d.file('git.tmp.file', ''),
    ]).create();

    project.context.deleteTempFolders();
    await d.dir('app/.dart_tool/vendor', [
      d.nothing('git.tmp.abc'),
      d.nothing('git.tmp.def'),
      d.dir('cache', [d.dir('git.tmp.keep')]),
      d.dir('other'),
      d.file('git.tmp.file', ''),
    ]).validate();
  });

  test('lock() can be taken again once it is released', () async {
    final first = await project.context.lock();
    expect(File(d.path('app/.dart_tool/vendor/lock')).existsSync(), isTrue);
    await first.close();
    await (await project.context.lock()).close();
  });
}
