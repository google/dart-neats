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
import 'package:vendor/src/config.dart';

void main() {
  test('an empty file is an empty configuration', () {
    for (final yaml in ['', '{}', '# comment\n']) {
      final config = VendorConfig.fromYaml(yaml);
      expect(config.importRewrites, isEmpty);
      expect(config.dependencies, isEmpty);
    }
  });

  test('entries with defaults', () {
    final config = VendorConfig.fromYaml('''
import_rewrites:
  foo: my_foo
vendored_dependencies:
  my_foo:
    package: foo
    version: 1.2.3-beta+4
''');
    expect(config.importRewrites, {'foo': 'my_foo'});
    final foo = config.dependencies['my_foo']!;
    expect(foo.package, 'foo');
    final source = foo.source as HostedSource;
    expect(source.version.toString(), '1.2.3-beta+4');
    expect(source.hostedUrl, isNull);
    expect(foo.languageVersion, isA<InheritLanguageVersion>());
    expect(foo.importRewrites, isEmpty);
    expect(foo.include, defaultInclude);
  });

  test('entries with everything', () {
    final config = VendorConfig.fromYaml('''
vendored_dependencies:
  foo:
    package: foo
    version: 1.0.0
    hosted: https://example.com/pub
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
    version: 2.0.0
    language_version: 3.10
''');
    final foo = config.dependencies['foo']!;
    expect(
      (foo.source as HostedSource).hostedUrl,
      Uri.parse('https://example.com/pub'),
    );
    expect(foo.languageVersion, isA<UpstreamLanguageVersion>());
    expect(foo.importRewrites, {'bar': 'bar'});
    expect(foo.include, ['lib/**', 'LICENSE']);
    expect(foo.toJson(), {
      'package': 'foo',
      'version': '1.0.0',
      'hosted': 'https://example.com/pub',
      'language_version': 'upstream',
      'import_rewrites': {'bar': 'bar'},
      'include': ['lib/**', 'LICENSE'],
      'patches': ['fix-typo', 'add_feature-2'],
    });
    expect(config.dependencies['bar']!.patches, isEmpty);

    // YAML reads 3.10 as the number 3.1, the configuration does not.
    final version =
        config.dependencies['bar']!.languageVersion as ExactLanguageVersion;
    expect((version.major, version.minor), (3, 10));
    expect(version.toJson(), '3.10');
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
    expect(foo.url, 'https://example.com/foo.git');
    expect(foo.ref, isNull);
    expect(foo.path, '.');
    expect(foo.toJson(), {
      'git': {'url': 'https://example.com/foo.git', 'path': '.'},
    });
    final bar = config.dependencies['bar']!.source as GitSource;
    expect((bar.url, bar.ref, bar.path), ('../bar', 'v1.0.0', 'pkgs/bar'));
    expect(bar.toJson(), {
      'git': {'url': '../bar', 'ref': 'v1.0.0', 'path': 'pkgs/bar'},
    });
  });

  test('language_version', () {
    expect(LanguageVersion.parse('inherit'), isA<InheritLanguageVersion>());
    expect(LanguageVersion.parse('upstream'), isA<UpstreamLanguageVersion>());
    expect(LanguageVersion.parse('2.19').toJson(), '2.19');
    for (final invalid in ['', '3', '3.x', '3.5.0', 'latest', '^3.5']) {
      expect(
        () => LanguageVersion.parse(invalid),
        throwsFormatException,
        reason: invalid,
      );
    }
    for (final quoted in ['"3.10"', "'3.10'", '3.10']) {
      final config = VendorConfig.fromYaml('''
vendored_dependencies:
  foo: {package: foo, version: 1.0.0, language_version: $quoted}
''');
      expect(config.dependencies['foo']!.languageVersion.toJson(), '3.10');
    }
  });

  group('invalid configuration', () {
    void expectInvalid(String yaml, String message) => expect(
      () => VendorConfig.fromYaml(yaml, sourceUrl: Uri.parse('vendor.yaml')),
      throwsA(
        isA<FormatException>().having(
          (e) => e.toString(),
          'toString()',
          allOf(contains(message), contains('vendor.yaml')),
        ),
      ),
      reason: yaml,
    );

    String entry(String body) => 'vendored_dependencies:\n  foo:\n$body';

    test('structure', () {
      expectInvalid('- a', 'Expected a mapping');
      expectInvalid('unknown: 1', 'Unrecognized key "unknown"');
      expectInvalid(
        'import_rewrites: [a]',
        '"import_rewrites" must be a mapping',
      );
      expectInvalid(
        'vendored_dependencies:\n  foo: 1',
        '"foo" must be a mapping',
      );
      expectInvalid(
        entry('    package: foo\n'),
        'Exactly one of "version" and "git" must be given',
      );
      expectInvalid(
        entry('    package: foo\n    version: 1.0.0\n    git: {url: x}\n'),
        'Exactly one of "version" and "git" must be given',
      );
      expectInvalid(
        entry('    package: foo\n    hosted: https://x\n    git: {url: x}\n'),
        '"hosted" cannot be combined with "git"',
      );
      expectInvalid(
        entry('    package: foo\n    git: https://example.com/foo.git\n'),
        '"git" must be a mapping',
      );
      expectInvalid(
        entry('    package: foo\n    git: {ref: main}\n'),
        'Missing "url"',
      );
      expectInvalid(
        entry('    package: foo\n    git: {url: x, branch: main}\n'),
        'Unrecognized key "branch"',
      );
      expectInvalid(entry('    version: 1.0.0\n'), 'Missing "package"');
      expectInvalid(
        entry('    package: foo\n    version: 1.0.0\n    extra: 1\n'),
        'Unrecognized key "extra"',
      );
      expectInvalid(
        entry('    package: foo\n    version: 1.0.0\n    include: lib\n'),
        '"include" must be a list',
      );
    });

    test('values', () {
      expectInvalid(entry('    package: foo\n    version: 1.0\n'), 'version');
      expectInvalid(
        entry('    package: Foo-bar\n    version: 1.0.0\n'),
        '"Foo-bar" is not a package name',
      );
      expectInvalid(
        entry('    package: foo\n    version: 1.0.0\n    hosted: ftp://x\n'),
        'must be an http:// or https:// URL',
      );
      expectInvalid(
        entry('    package: foo\n    version: 1.0.0\n    include: ["lib/["]\n'),
        '"lib/[" is not a glob pattern',
      );
      expectInvalid(
        entry(
          '    package: foo\n    version: 1.0.0\n    language_version: new\n',
        ),
        'language_version must be',
      );
    });

    test('patches', () {
      for (final slug in ['Fix', 'a b', 'a.b', '""', 'a/b']) {
        expectInvalid(
          entry('    package: foo\n    version: 1.0.0\n    patches: [$slug]\n'),
          'cannot be the name of a patch',
        );
      }
      expectInvalid(
        entry('    package: foo\n    version: 1.0.0\n    patches: [a, b, a]\n'),
        'A patch is listed more than once',
      );
      expectInvalid(
        entry('    package: foo\n    version: 1.0.0\n    patches: a\n'),
        '"patches" must be a list',
      );
    });

    test('names', () {
      for (final name in ['patch', 'my-foo', 'Foo', '1foo']) {
        expectInvalid(
          'vendored_dependencies:\n'
              '  $name: {package: foo, version: 1.0.0}\n',
          'cannot be the name of a vendored package',
        );
      }
    });

    test('import_rewrites', () {
      const foo = '  foo: {package: foo, version: 1.0.0}\n';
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
            '  foo: {package: foo, version: 1.0.0, import_rewrites: {foo: foo}}\n',
        'Imports of package:foo within itself are always rewritten',
      );
    });
  });
}
