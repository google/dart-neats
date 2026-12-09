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
import 'package:vendor/src/rewrite.dart';

void main() {
  final rewrite = prefixRewrite({
    'package:foo/': 'package:myapp/src/third_party/foo/lib/',
  });

  test('import and export', () {
    check(
      rewriteDirectives('''
import 'package:foo/foo.dart';
import 'package:bar/bar.dart';
export 'package:foo/src/a.dart' show A;
''', rewrite),
    ).equals('''
import 'package:myapp/src/third_party/foo/lib/foo.dart';
import 'package:bar/bar.dart';
export 'package:myapp/src/third_party/foo/lib/src/a.dart' show A;
''');
  });

  test('conditional imports and exports', () {
    check(
      rewriteDirectives('''
import 'package:foo/foo.dart'
    if (dart.library.io) 'package:foo/io.dart'
    if (dart.library.js_interop) 'package:bar/web.dart';
export 'src/a.dart' if (dart.library.io) 'package:foo/io.dart';
''', rewrite),
    ).equals('''
import 'package:myapp/src/third_party/foo/lib/foo.dart'
    if (dart.library.io) 'package:myapp/src/third_party/foo/lib/io.dart'
    if (dart.library.js_interop) 'package:bar/web.dart';
export 'src/a.dart' if (dart.library.io) 'package:myapp/src/third_party/foo/lib/io.dart';
''');
  });

  test('part and part of', () {
    check(
      rewriteDirectives("part 'package:foo/src/part.dart';\n", rewrite),
    ).equals("part 'package:myapp/src/third_party/foo/lib/src/part.dart';\n");
    check(
      rewriteDirectives("part of 'package:foo/foo.dart';\n", rewrite),
    ).equals("part of 'package:myapp/src/third_party/foo/lib/foo.dart';\n");
    check(
      rewriteDirectives('part of foo.bar;\n', rewrite),
    ).equals('part of foo.bar;\n');
  });

  test('@docImport', () {
    check(
      rewriteDirectives('''
/// A library.
///
/// @docImport 'package:foo/foo.dart';
/// @docImport 'package:bar/bar.dart';
library;
''', rewrite),
    ).equals('''
/// A library.
///
/// @docImport 'package:myapp/src/third_party/foo/lib/foo.dart';
/// @docImport 'package:bar/bar.dart';
library;
''');
  });

  test('quotes are kept', () {
    check(
      rewriteDirectives('import "package:foo/foo.dart";\n', rewrite),
    ).equals('import "package:myapp/src/third_party/foo/lib/foo.dart";\n');
    check(
      rewriteDirectives("import r'package:foo/foo.dart';\n", rewrite),
    ).equals("import 'package:myapp/src/third_party/foo/lib/foo.dart';\n");
  });

  test('strings outside directives are left alone', () {
    const source = '''
// import 'package:foo/foo.dart';
const s = 'package:foo/foo.dart';
''';
    check(rewriteDirectives(source, rewrite)).equals(source);
  });

  test('a package with the prefix as name is left alone', () {
    const source = '''
import 'package:foobar/foo.dart';
import 'package:foo';
import 'package:foo/';
''';
    check(rewriteDirectives(source, rewrite)).equals(source);
  });

  test('directives are rewritten in a file with syntax errors', () {
    check(
      rewriteDirectives('''
import 'package:foo/foo.dart';
export 'package:foo/bar.dart'

void main() {
  var x = ;
  if (x {
}}
''', rewrite),
    ).equals('''
import 'package:myapp/src/third_party/foo/lib/foo.dart';
export 'package:myapp/src/third_party/foo/lib/bar.dart'

void main() {
  var x = ;
  if (x {
}}
''');
  });

  test('a directive without URI is skipped', () {
    const source = '''
import ;
import 'package:foo/foo.dart';
''';
    check(rewriteDirectives(source, rewrite)).equals('''
import ;
import 'package:myapp/src/third_party/foo/lib/foo.dart';
''');
  });

  test('new language features do not prevent rewriting', () {
    check(
      rewriteDirectives('''
import 'package:foo/foo.dart';

enum E { a, b }

E f(int x) => switch (x) { 0 => .a, _ => .b };
''', rewrite),
    ).startsWith("import 'package:myapp/src/third_party/foo/lib/foo.dart';");
  });

  group('prefixRewriteWithRelative', () {
    UriRewrite reverse(String file) => prefixRewriteWithRelative(
      {'package:myapp/src/third_party/foo/lib/': 'package:foo/'},
      rootPackage: 'myapp',
      file: file,
    );

    test('package URIs', () {
      check(
        reverse('lib/myapp.dart')(
          'package:myapp/src/third_party/foo/lib/foo.dart',
        ),
      ).equals('package:foo/foo.dart');
      check(reverse('lib/myapp.dart')('package:bar/bar.dart')).isNull();
      check(reverse('lib/myapp.dart')('dart:io')).isNull();
    });

    test('relative URIs from lib/', () {
      check(
        reverse('lib/myapp.dart')('src/third_party/foo/lib/foo.dart'),
      ).equals('package:foo/foo.dart');
      check(
        reverse('lib/src/a/b.dart')('../third_party/foo/lib/src/x.dart'),
      ).equals('package:foo/src/x.dart');
      check(reverse('lib/myapp.dart')('src/other.dart')).isNull();
      check(
        reverse('lib/myapp.dart')('src/third_party/foobar/lib/foo.dart'),
      ).isNull();
    });

    test('relative URIs from outside lib/', () {
      check(
        reverse('test/a_test.dart')('../lib/src/third_party/foo/lib/foo.dart'),
      ).equals('package:foo/foo.dart');
      check(
        reverse('test/a_test.dart')('src/third_party/foo/lib/foo.dart'),
      ).isNull();
    });
  });

  group('languageVersion', () {
    String mark(String source) =>
        rewriteDirectives(source, rewrite, languageVersion: '3.4');

    test('a file without marker gets one at the top', () {
      check(mark('int x = 1;\n')).equals('// @dart=3.4\n\nint x = 1;\n');
      check(mark("// Copyright\n\nimport 'package:foo/foo.dart';\n")).equals(
        '// @dart=3.4\n\n// Copyright\n\n'
        "import 'package:myapp/src/third_party/foo/lib/foo.dart';\n",
      );
      check(mark('')).equals('// @dart=3.4\n\n');
    });

    test('a script tag stays on the first line', () {
      check(
        mark('#!/usr/bin/env dart\nvoid main() {}\n'),
      ).equals('#!/usr/bin/env dart\n// @dart=3.4\n\nvoid main() {}\n');
    });

    test('an existing marker is replaced', () {
      check(
        mark('// Copyright\n// @dart = 2.12\nint x = 1;\n'),
      ).equals('// Copyright\n// @dart=3.4\nint x = 1;\n');
      check(
        mark('// @dart=3.4\nint x = 1;\n'),
      ).equals('// @dart=3.4\nint x = 1;\n');
    });

    test('a part gets the marker of its library', () {
      check(
        mark("part 'a.g.dart';\n\nint x = 1;\n"),
      ).equals("// @dart=3.4\n\npart 'a.g.dart';\n\nint x = 1;\n");
      check(
        mark("part of 'a.dart';\n\nint y = 2;\n"),
      ).equals("// @dart=3.4\n\npart of 'a.dart';\n\nint y = 2;\n");
      check(
        mark("// @dart=2.12\npart of 'a.dart';\n"),
      ).equals("// @dart=3.4\npart of 'a.dart';\n");
    });

    test('without language version markers are left alone', () {
      const source = '// @dart=2.12\nint x = 1;\n';
      check(rewriteDirectives(source, rewrite)).equals(source);
    });
  });
}
