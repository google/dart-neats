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

import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/vendor.dart';

import '../test_context.dart';

void main() {
  testWithContext('vendor and un-vendor a package', (ctx) async {
    await d.dir('.', [
      d.file('vendor.yaml', '''
import_rewrites:
  foo: foo
vendored_dependencies:
  foo:
    package: foo
    version: 1.2.3
'''),
      d.file('pubspec.yaml', 'name: myapp'),
      d.dir('lib', [
        d.file('myapp.dart', "import 'package:foo/foo.dart';\n"),
      ]),
      d.dir('tool', [
        d.file('gen.dart', "import 'package:foo/foo.dart';\n"),
      ]),
      d.dir('example', [
        d.file('pubspec.yaml', 'name: example'),
        d.file('example.dart', "import 'package:foo/foo.dart';\n"),
      ]),
    ]).create();

    await ctx.server.add(d.dir('foo', [
      d.file('pubspec.yaml', '{"name": "foo", "version": "1.2.3"}'),
      d.dir('lib', [
        d.file('foo.dart', '''
/// @docImport 'package:foo/src/doc.dart';
library;

import 'package:foo/src/a.dart';
part 'package:foo/src/part.dart';
'''),
        d.dir('src', [
          d.file('a.dart', 'void a( {}\n'),
          d.file('doc.dart', ''),
          d.file('part.dart', "part of 'package:foo/foo.dart';\n"),
        ]),
      ]),
    ]));

    await vendor(ctx.context);

    const vendored = 'package:myapp/src/third_party/foo/lib';
    await d.dir('.', [
      d.dir('lib', [
        d.file('myapp.dart', "import '$vendored/foo.dart';\n"),
        d.dir('src/third_party/foo/lib', [
          d.file('foo.dart', '''
/// @docImport '$vendored/src/doc.dart';
library;

import '$vendored/src/a.dart';
part '$vendored/src/part.dart';
'''),
          d.file('src/part.dart', "part of '$vendored/foo.dart';\n"),
        ]),
      ]),
      d.file('tool/gen.dart', "import '$vendored/foo.dart';\n"),
      // Nested packages are not part of the root package.
      d.file('example/example.dart', "import 'package:foo/foo.dart';\n"),
    ]).validate();

    // Imports written after vendoring can be relative.
    await d.dir('lib', [
      d.file('relative.dart', "import 'src/third_party/foo/lib/foo.dart';\n"),
    ]).create();
    await d.file('vendor.yaml', '{}').create();

    await vendor(ctx.context);

    await d.dir('.', [
      d.dir('lib', [
        d.file('myapp.dart', "import 'package:foo/foo.dart';\n"),
        d.file('relative.dart', "import 'package:foo/foo.dart';\n"),
        d.dir('src/third_party', [d.nothing('foo')]),
      ]),
      d.file('tool/gen.dart', "import 'package:foo/foo.dart';\n"),
    ]).validate();
  });

  test('dry run on a project without vendored packages', () async {
    final warnings = <String>[];
    await d.dir('.', [
      d.file('vendor.yaml', '''
vendored_dependencies:
  foo:
    package: foo
    version: 1.2.3
'''),
      d.file('pubspec.yaml', 'name: myapp'),
    ]).create();

    await withTestContext((ctx) async {
      await vendor(ctx.context, dryRun: true);
    }, onWarning: warnings.add);

    expect(warnings, isEmpty);
    await d.nothing('lib').validate();
  });
}
