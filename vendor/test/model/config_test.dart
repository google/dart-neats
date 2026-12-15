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

import 'package:checked_yaml/checked_yaml.dart' show ParsedYamlException;
import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:vendor/src/model/config.dart';

void main() {
  test('an empty file is an empty configuration', () {
    for (final yaml in ['', '{}', '# comment\n']) {
      final config = VendorConfig.fromYaml(yaml);
      check(config.importRewrites).isEmpty();
      check(config.dependencies).isEmpty();
    }
  });

  test('entries with defaults', () {
    final config = VendorConfig.fromYaml('''
import_rewrites:
  foo: my_foo
vendored_dependencies:
  my_foo:
    package: foo
    hosted:
      version: 1.2.3-beta+4
''');
    check(config.importRewrites).deepEquals({'foo': 'my_foo'});
    final foo = config.dependencies['my_foo']!;
    check(foo.package).equals('foo');
    final source = foo.source as HostedSource;
    check(source.version.toString()).equals('1.2.3-beta+4');
    check(source.url).isNull();
    check(foo.languageVersion).isA<InheritLanguageVersion>();
    check(foo.importRewrites).isEmpty();
    check(foo.include).deepEquals(defaultInclude);
  });

  test('entries with everything', () {
    final config = VendorConfig.fromYaml('''
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.0.0
      url: https://example.com/pub
    language_version: upstream
    import_rewrites:
      bar: bar
    include:
      - lib/**
      - LICENSE
    patches:
      - fix-typo
      - add_feature-2
  bar:
    package: bar
    hosted:
      version: 2.0.0
    language_version: "3.10"
''');
    final foo = config.dependencies['foo']!;
    check((foo.source as HostedSource).url)
        .equals(Uri.parse('https://example.com/pub'));
    check(foo.languageVersion).isA<UpstreamLanguageVersion>();
    check(foo.importRewrites).deepEquals({'bar': 'bar'});
    check(foo.include).deepEquals(['lib/**', 'LICENSE']);
    check(foo.toJson()).deepEquals({
      'package': 'foo',
      'hosted': {'version': '1.0.0', 'url': 'https://example.com/pub'},
      'language_version': 'upstream',
      'import_rewrites': {'bar': 'bar'},
      'include': ['lib/**', 'LICENSE'],
      'patches': ['fix-typo', 'add_feature-2'],
    });
    check(config.dependencies['bar']!.patches).isEmpty();

    final version =
        config.dependencies['bar']!.languageVersion as ExactLanguageVersion;
    check((version.major, version.minor)).equals((3, 10));
    check(version.toJson()).equals('3.10');
  });

  test('git sources', () {
    final config = VendorConfig.fromYaml('''
vendored_dependencies:
  foo:
    package: foo
    git:
      url: https://example.com/foo.git
  bar:
    package: bar
    git:
      url: ../bar
      ref: v1.0.0
      path: pkgs/bar
''');
    final foo = config.dependencies['foo']!.source as GitSource;
    check(foo.url).equals('https://example.com/foo.git');
    check(foo.ref).isNull();
    check(foo.path).equals('.');
    check(foo.toJson())
        .deepEquals({'url': 'https://example.com/foo.git', 'path': '.'});
    final bar = config.dependencies['bar']!.source as GitSource;
    check((bar.url, bar.ref, bar.path))
        .equals(('../bar', 'v1.0.0', 'pkgs/bar'));
    check(bar.toJson())
        .deepEquals({'url': '../bar', 'ref': 'v1.0.0', 'path': 'pkgs/bar'});
  });

  test('language_version', () {
    check(LanguageVersion.fromJson('inherit')).isA<InheritLanguageVersion>();
    check(LanguageVersion.fromJson('upstream')).isA<UpstreamLanguageVersion>();
    check(LanguageVersion.fromJson('2.19').toJson()).equals('2.19');
    for (final invalid in ['', '3', '3.x', '3.5.0', 'latest', '^3.5', 3.5]) {
      check(
        because: '$invalid',
        () => LanguageVersion.fromJson(invalid),
      ).throws<FormatException>();
    }
    for (final quoted in ['"3.10"', "'3.10'"]) {
      final config = VendorConfig.fromYaml('''
vendored_dependencies:
  foo: {package: foo, hosted: {version: 1.0.0}, language_version: $quoted}
''');
      check(config.dependencies['foo']!.languageVersion.toJson())
          .equals('3.10');
    }
  });

  group('invalid configuration', () {
    void expectInvalid(String yaml, String message) {
      final error = check(
        because: yaml,
        () => VendorConfig.fromYaml(yaml, sourceUrl: Uri.parse('vendor.yaml')),
      ).throws<ParsedYamlException>();
      error.has((e) => e.formattedMessage, 'formattedMessage').isNotNull()
        ..contains(message)
        ..contains('vendor.yaml');
    }

    const hosted = '{version: 1.0.0}';
    String entry(String body) => 'vendored_dependencies:\n  foo:\n$body';

    test('structure', () {
      expectInvalid('- a', 'Not a map');
      expectInvalid('unknown: 1', 'Unrecognized keys: [unknown]');
      expectInvalid(
        'import_rewrites: [a]',
        'Unsupported value for "import_rewrites"',
      );
      expectInvalid(
        'vendored_dependencies:\n  foo: 1',
        'Unsupported value for "vendored_dependencies"',
      );
      expectInvalid(
        entry('    package: foo\n'),
        'Exactly one of "hosted" and "git" must be given',
      );
      expectInvalid(
        entry('    package: foo\n    hosted: $hosted\n    git: {url: x}\n'),
        'Exactly one of "hosted" and "git" must be given',
      );
      expectInvalid(
        entry('    package: foo\n    git: https://example.com/foo.git\n'),
        'Unsupported value for "git"',
      );
      expectInvalid(
        entry('    package: foo\n    git: {ref: main}\n'),
        'Missing key "url"',
      );
      expectInvalid(
        entry('    package: foo\n    git: {url: x, branch: main}\n'),
        'Unrecognized keys: [branch]',
      );
      expectInvalid(entry('    hosted: $hosted\n'), 'Missing key "package"');
      expectInvalid(
        entry('    package: foo\n    hosted: $hosted\n    extra: 1\n'),
        'Unrecognized keys: [extra]',
      );
      expectInvalid(
        entry('    package: foo\n    hosted: $hosted\n    include: lib\n'),
        'Unsupported value for "include"',
      );
    });

    test('values', () {
      expectInvalid(
        entry('    package: foo\n    hosted: {version: 1.0}\n'),
        'Unsupported value for "version"',
      );
      expectInvalid(
        entry('    package: Foo-bar\n    hosted: $hosted\n'),
        '"Foo-bar" is not a package name',
      );
      expectInvalid(
        entry('    package: foo\n    hosted: {version: 1.0.0, url: ftp://x}\n'),
        'must be an http:// or https:// URL',
      );
      expectInvalid(
        entry(
          '    package: foo\n    hosted: $hosted\n    include: ["lib/["]\n',
        ),
        '"lib/[" is not a glob pattern',
      );
      for (final languageVersion in ['new', '3.10']) {
        expectInvalid(
          entry(
            '    package: foo\n    hosted: $hosted\n'
            '    language_version: $languageVersion\n',
          ),
          'language_version must be "inherit", "upstream" or a version in '
          'quotes such as "3.5"',
        );
      }
    });

    test('patches', () {
      for (final slug in ['Fix', 'a b', 'a.b', '""', 'a/b']) {
        expectInvalid(
          entry(
            '    package: foo\n    hosted: $hosted\n    patches: [$slug]\n',
          ),
          'cannot be the name of a patch',
        );
      }
      expectInvalid(
        entry(
          '    package: foo\n    hosted: $hosted\n    patches: [a, b, a]\n',
        ),
        'A patch is listed more than once',
      );
      expectInvalid(
        entry('    package: foo\n    hosted: $hosted\n    patches: a\n'),
        'Unsupported value for "patches"',
      );
    });

    test('names', () {
      for (final name in ['patch', 'my-foo', 'Foo', '1foo']) {
        expectInvalid(
          'vendored_dependencies:\n'
              '  $name: {package: foo, hosted: {version: 1.0.0}}\n',
          'cannot be the name of a vendored package',
        );
      }
    });

    test('import_rewrites', () {
      const foo = '  foo: {package: foo, hosted: {version: 1.0.0}}\n';
      expectInvalid(
        'import_rewrites: {foo: bar}\nvendored_dependencies:\n$foo',
        'Cannot rewrite package:foo to "bar"',
      );
      expectInvalid(
        'import_rewrites: {foo: foo, bar: foo}\nvendored_dependencies:\n$foo',
        'Cannot rewrite both package:foo and package:bar to "foo"',
      );
      expectInvalid(
        'import_rewrites: {Foo: foo}\nvendored_dependencies:\n$foo',
        '"Foo" is not a package name',
      );
      expectInvalid(
        'vendored_dependencies:\n'
            '  foo: {package: foo, hosted: {version: 1.0.0}, import_rewrites: {foo: foo}}\n',
        'Imports of package:foo within itself are always rewritten',
      );
    });
  });
}
