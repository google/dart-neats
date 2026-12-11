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
import 'package:vendor/src/rewrite/files.dart';

void main() {
  test('listDartFiles', () async {
    await d.dir('pkg', [
      d.file('pubspec.yaml', 'name: pkg'),
      d.file('build.dart', ''),
      d.file('README.md', ''),
      d.dir('lib', [
        d.file('pkg.dart', ''),
        d.dir('src', [
          d.file('a.dart', ''),
          d.dir('third_party', [
            d.dir('foo', [
              d.file('vendored-pubspec.yaml', 'name: foo'),
              d.dir('lib', [d.file('foo.dart', '')]),
            ]),
            d.dir('copied', [d.file('copied.dart', '')]),
          ]),
        ]),
      ]),
      d.dir('tool', [d.file('gen.dart', '')]),
      d.dir('integration_test', [d.file('a_test.dart', '')]),
      d.dir('example', [
        d.file('pubspec.yaml', 'name: example'),
        d.dir('lib', [d.file('example.dart', '')]),
      ]),
      d.dir('.dart_tool', [d.file('hidden.dart', '')]),
    ]).create();

    check(listDartFiles(d.path('pkg'))).deepEquals([
      'build.dart',
      'integration_test/a_test.dart',
      'lib/pkg.dart',
      'lib/src/a.dart',
      'lib/src/third_party/copied/copied.dart',
      'lib/src/third_party/foo/lib/foo.dart',
      'tool/gen.dart',
    ]);

    check(listDartFiles(d.path('pkg'), exclude: {'lib/src/third_party/foo'}))
        .deepEquals([
          'build.dart',
          'integration_test/a_test.dart',
          'lib/pkg.dart',
          'lib/src/a.dart',
          'lib/src/third_party/copied/copied.dart',
          'tool/gen.dart',
        ]);

    check(listDartFiles(d.path('pkg/lib/src/third_party/foo')))
        .deepEquals(['lib/foo.dart']);
    check(listDartFiles(d.path('missing'))).isEmpty();
  });
}
