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
import 'package:vendor/src/model/config.dart';
import 'package:vendor/src/model/result.dart';
import 'package:vendor/src/pub.dart';

import '../pub_test_server.dart';
import '../test_git_repository.dart';
import '../test_project.dart';

void main() {
  late TestProject project;

  setUp(() async {
    project = await TestProject.start();
    final server = project.server;
    await server.add(
      package(
        'foo',
        '1.0.0',
        dependencies: {'bar': '^1.0.0'},
        lib: [
          d.file('foo.dart', '''
import 'package:bar/bar.dart';

int foo() => bar();
'''),
        ],
      ),
    );
    await server.add(
      package(
        'foo',
        '1.1.0',
        dependencies: {'bar': '^1.0.0'},
        lib: [
          d.file('foo.dart', '''
import 'package:bar/bar.dart';

int foo() => bar() + 1;
'''),
        ],
      ),
    );
    await server.add(
      package('bar', '1.0.0', lib: [d.file('bar.dart', 'int bar() => 1;\n')]),
    );
    await server.add(
      package('bar', '2.0.0', lib: [d.file('bar.dart', 'int bar() => 2;\n')]),
    );
  });

  Future<AddResult> add(List<String> arguments) async =>
      await project.runJson(['add', ...arguments]) as AddResult;

  const usesFoo = '''
import 'package:foo/foo.dart';

void main() => print(foo());
''';

  test('vendors the version that the root package resolves to', () async {
    await app(
      dependencies: {'foo': '1.0.0'},
      files: [
        d.dir('bin', [d.file('main.dart', usesFoo)]),
      ],
    ).create();

    final result = await add(['foo']);
    check(result.name).equals('foo');
    check(result.entry)['hosted'].isA<Map>()['version'].equals('1.0.0');
    check(result.addedDependencies).deepEquals(['bar']);
    check(result.removedDependency).isTrue();
    check(result.sdkConstraint).isNull();
    check(result.rewrittenFiles).deepEquals(['bin/main.dart']);

    await d.dir('app', [
      d.file('vendor.yaml', '''
import_rewrites:
  foo: foo
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.0.0
'''),
      d.file('pubspec.yaml', '''
name: myapp
environment:
  sdk: ^3.5.0
dependencies:
  bar: ^1.0.0
'''),
      d.file(
        'bin/main.dart',
        usesFoo.replaceFirst(
          'package:foo/',
          'package:myapp/src/third_party/foo/lib/',
        ),
      ),
      d.file(
        'lib/src/third_party/foo/lib/foo.dart',
        contains('int foo() => bar();'),
      ),
    ]).validate();

    // The root package analyzes with the vendored copy.
    await check(project.context.analysisErrors('.'))
        .completes((it) => it.equals(0));
    await check(project.verify()).completes((it) => it.isEmpty());
    check(
      (await project.runJson([
        'status',
      ]) as StatusResult).packages.single.missingDependencies,
    ).isEmpty();
  });

  test('vendors the latest version of a package that is not used', () async {
    await app().create();
    final result = await add(['foo']);
    check(result.entry)['hosted'].isA<Map>()['version'].equals('1.1.0');
    check(result.removedDependency).isFalse();
    check(result.rewrittenFiles).isEmpty();
    check(project.read('pubspec.yaml')).contains('  bar: ^1.0.0\n');
    check(project.read('lib/src/third_party/foo/lib/foo.dart'))
        .contains('bar() + 1');
  });

  test('vendors a given version under a given name', () async {
    await app(dependencies: {'foo': '^1.0.0'}).create();
    final result = await add(['foo@1.0.0', '--name', 'old_foo']);
    check(result.name).equals('old_foo');
    check(result.entry)['hosted'].isA<Map>()['version'].equals('1.0.0');
    check(project.read('vendor.yaml'))
      ..contains(
        '  old_foo:\n    package: foo\n    hosted:\n      version: 1.0.0\n',
      )
      ..contains('import_rewrites:\n  foo: old_foo\n');
    await d.dir('app/lib/src/third_party', [
      d.dir('old_foo/lib', [d.file('foo.dart', contains('bar();'))]),
      d.nothing('foo'),
    ]).validate();
  });

  test('--no-rewrite keeps the package from pub as it is', () async {
    await app(
      dependencies: {'foo': '^1.0.0'},
      files: [
        d.dir('bin', [d.file('main.dart', usesFoo)]),
      ],
    ).create();

    final result = await add(['foo@1.0.0', '--no-rewrite', '--name', 'foo1']);
    check(result.removedDependency).isFalse();
    check(result.rewrittenFiles).isEmpty();
    check(project.read('vendor.yaml'))
        .not((it) => it.contains('import_rewrites'));
    check(project.read('pubspec.yaml')).contains('  foo: ^1.0.0\n');
    check(project.read('bin/main.dart')).equals(usesFoo);
    await d.dir('app/lib/src/third_party/foo1/lib').validate();
    await check(project.verify()).completes((it) => it.isEmpty());
  });

  test('rewrites a dependency that is vendored already', () async {
    await app().create();
    await add(['bar@1.0.0', '--name', 'my_bar']);
    final result = await add(['foo']);

    check(result.addedDependencies).isEmpty();
    check(result.entry)['import_rewrites']
        .isA<Map<String, Object?>>()
        .deepEquals({'bar': 'my_bar'});
    check(project.read('vendor.yaml'))
        .contains('    import_rewrites:\n      bar: my_bar\n');
    check(
      project.read('lib/src/third_party/foo/lib/foo.dart'),
    ).contains("import 'package:myapp/src/third_party/my_bar/lib/bar.dart';");
    check(project.read('pubspec.yaml')).not((it) => it.contains('bar'));
    await check(project.context.analysisErrors('.'))
        .completes((it) => it.equals(0));
  });

  test(
    'a dev dependency that the package needs becomes a dependency',
    () async {
      await app().create();
      await project.context.pubAdd(['dev:bar:1.0.0']);
      check(project.read('pubspec.yaml'))
          .contains('dev_dependencies:\n  bar: 1.0.0\n');

      final result = await add(['foo']);
      check(result.addedDependencies).deepEquals(['bar']);
      // With the constraint that it had.
      check(project.read('pubspec.yaml'))
        ..contains('\ndependencies:\n  bar: 1.0.0\n')
        ..not((it) => it.contains('dev_dependencies'));
      await check(project.context.analysisErrors('.'))
          .completes((it) => it.equals(0));
    },
  );

  test('keeps the repository of a dependency of the package', () async {
    final other = await PubTestServer.listen();
    addTearDown(other.close);
    await other.add(
      package('baz', '1.0.0', lib: [d.file('baz.dart', 'int baz() => 1;\n')]),
    );
    await project.server.add(
      package(
        'needs_baz',
        '1.0.0',
        dependencies: {'baz': '{hosted: ${other.url}, version: ^1.0.0}'},
        lib: [d.file('needs_baz.dart', "export 'package:baz/baz.dart';\n")],
      ),
    );
    await app().create();

    final result = await add(['needs_baz']);
    check(result.addedDependencies).deepEquals(['baz']);
    check(project.read('pubspec.yaml'))
        .contains('  baz:\n    hosted: ${other.url}\n    version: ^1.0.0\n');
    await check(project.context.analysisErrors('.'))
        .completes((it) => it.equals(0));
  });

  test(
    'keeps a package in pubspec.yaml that a vendored package uses',
    () async {
      await app(
        dependencies: {'foo': '^1.0.0'},
        files: [
          d.dir('bin', [
            d.file('main.dart', '''
import 'package:bar/bar.dart';
import 'package:foo/foo.dart';

void main() => print(foo() + bar());
'''),
          ]),
        ],
      ).create();
      project.write(
        'pubspec.yaml',
        '${project.read('pubspec.yaml')}  bar: ^1.0.0\n',
      );
      await add(['foo']);

      // The vendored foo imports package:bar from pub.
      final result = await add(['bar']);
      check(result.removedDependency).isFalse();
      check(result.rewrittenFiles).deepEquals(['bin/main.dart']);
      check(project.read('pubspec.yaml')).contains('  bar: ^1.0.0\n');
      check(project.warnings.single).equals(
        'foo still uses package:bar from pub, which stays in pubspec.yaml. Add '
        '"bar: bar" to the import_rewrites of its entry in vendor.yaml to use '
        'the vendored copy.',
      );
      await check(project.context.analysisErrors('.'))
          .completes((it) => it.equals(0));
      check(
        (await project.runJson(['status']) as StatusResult).packages.map(
          (p) => p.missingDependencies,
        ),
      ).every((it) => it.isEmpty());
    },
  );

  group('fails and restores the files when', () {
    Future<void> expectFailure(
      List<String> arguments,
      Condition<String> message,
    ) async {
      final pubspec = project.read('pubspec.yaml');
      final result = await project.run(['add', ...arguments]);
      check(result.exitCode).not((it) => it.equals(0));
      check(result.err).which(message);
      check(project.read('pubspec.yaml')).equals(pubspec);
      await d.dir('app', [
        d.nothing('vendor.yaml'),
        d.nothing('vendor.lock'),
        d.nothing('lib'),
      ]).validate();
    }

    test('a dependency conflicts with the root package', () async {
      await app(dependencies: {'bar': '^2.0.0'}).create();
      await expectFailure(
        ['foo'],
        (it) => it
          ..contains('Package foo depends on bar ^1.0.0')
          ..contains('the root package depends on bar ^2.0.0')
          ..contains('dart run vendor add bar --no-rewrite'),
      );
    });

    test('a dependency conflicts with a dev dependency', () async {
      await app().create();
      project.write(
        'pubspec.yaml',
        '${project.read('pubspec.yaml')}dev_dependencies:\n  bar: ^2.0.0\n',
      );
      await expectFailure(
        ['foo'],
        (it) => it
          ..contains('Package foo depends on bar ^1.0.0')
          ..contains('the root package depends on bar ^2.0.0'),
      );
    });

    test('a dependency is a dev dependency from a path', () async {
      await d.dir('local', [
        d.file('pubspec.yaml', 'name: bar\nenvironment:\n  sdk: ^3.0.0\n'),
      ]).create();
      await app().create();
      project.write(
        'pubspec.yaml',
        '${project.read('pubspec.yaml')}'
            'dev_dependencies:\n  bar:\n    path: ../local\n',
      );
      await expectFailure(
        ['foo'],
        (it) => it.contains(
          'Package foo depends on bar, which is a dev dependency of the root '
          'package from a git repository or a path.',
        ),
      );
    });

    test('the dependencies do not resolve', () async {
      await project.server.add(
        package('needs_bar2', '1.0.0', dependencies: {'bar': '^2.0.0'}),
      );
      await app(dependencies: {'needs_bar2': '^1.0.0'}).create();
      await expectFailure(
        ['foo'],
        (it) => it
          ..contains('`dart pub add bar:^1.0.0` failed')
          ..contains('version solving failed')
          ..contains('Vendor the dependency that conflicts first'),
      );
    });

    test('the package does not exist', () async {
      await app().create();
      await expectFailure(['missing'], (it) => it.contains('does not exist'));
      await expectFailure([
        'foo@9.9.9',
      ], (it) => it.contains('has no version 9.9.9'));
    });

    test('the SDK constraint has an upper bound in the way', () async {
      await project.server.add(
        package('newer', '1.0.0', sdk: '^3.8.0', lib: [d.file('a.dart', '')]),
      );
      await app(sdk: "'>=3.5.0 <3.8.0'").create();
      await expectFailure(
        ['newer'],
        (it) => it.contains(
          'Package newer requires Dart SDK 3.8.0, which the SDK constraint '
          '">=3.5.0 <3.8.0" in pubspec.yaml does not allow.',
        ),
      );
    });
  });

  test('vendoring the conflicting dependency first resolves it', () async {
    await app(dependencies: {'bar': '^2.0.0'}).create();
    await add(['bar@1.0.0', '--no-rewrite', '--name', 'bar1']);
    final result = await add(['foo']);
    check(result.entry)['import_rewrites']
        .isA<Map<String, Object?>>()
        .deepEquals({'bar': 'bar1'});
    check(project.read('pubspec.yaml')).contains('  bar: ^2.0.0\n');
    await check(project.context.analysisErrors('.'))
        .completes((it) => it.equals(0));
  });

  test('raises the SDK constraint of the root package', () async {
    await project.server.add(
      package('newer', '1.0.0', sdk: '^3.8.0', lib: [d.file('a.dart', '')]),
    );
    await app(sdk: '^3.5.0').create();

    final result = await add(['newer']);
    check(result.sdkConstraint).equals('^3.8.0');
    check(project.read('pubspec.yaml')).contains('  sdk: ^3.8.0\n');
    await check(project.verify()).completes((it) => it.isEmpty());
    check((await project.run(['add', 'bar', '--name', 'b'])).out)
        .not((it) => it.contains('SDK constraint'));
  });

  test('sets language_version when the code needs an older one', () async {
    await project.server.add(
      package(
        'old',
        '1.0.0',
        sdk: "'>=2.19.0 <4.0.0'",
        // A class used as a mixin is an error since Dart 3.0.
        lib: [
          d.file(
            'old.dart',
            "part 'old.g.dart';\n\nclass A {}\n\nclass B with A {}\n",
          ),
          d.file(
            'old.g.dart',
            "part of 'old.dart';\n\nint generated() => 1;\n",
          ),
        ],
      ),
    );
    await app().create();

    final result = await add(['old']);
    check(result.entry)['language_version'].equals('upstream');
    check(project.read('vendor.yaml'))
        .contains('    language_version: upstream\n');
    check(project.read('lib/src/third_party/old/lib/old.dart'))
        .startsWith('// @dart=2.19\n');
    check(project.read('lib/src/third_party/old/lib/old.g.dart'))
        .startsWith('// @dart=2.19\n');
    check(project.warnings).isEmpty();
    await check(project.context.analysisErrors('.'))
        .completes((it) => it.equals(0));
    await check(project.verify()).completes((it) => it.isEmpty());
  });

  test('leaves language_version alone when the code analyzes', () async {
    await app().create();
    final result = await add(['bar']);
    check(result.entry).not((it) => it.containsKey('language_version'));
    check(project.warnings).isEmpty();
  });

  test('warns about analysis errors it cannot fix', () async {
    await project.server.add(
      package(
        'broken',
        '1.0.0',
        sdk: '^3.5.0',
        lib: [d.file('broken.dart', "int x = 'not an int';\n")],
      ),
    );
    await app().create();
    final result = await add(['broken']);
    check(result.entry).not((it) => it.containsKey('language_version'));
    check(project.warnings.single)
        .equals('lib/src/third_party/broken has 1 analysis errors.');
  });

  test(
    'warns when the language version of the package does not help',
    () async {
      await project.server.add(
        package(
          'broken',
          '1.0.0',
          sdk: "'>=2.19.0 <4.0.0'",
          lib: [d.file('broken.dart', "int x = 'not an int';\n")],
        ),
      );
      await app().create();
      final result = await add(['broken']);
      check(result.entry)['language_version'].equals('upstream');
      check(project.warnings.single)
          .equals('lib/src/third_party/broken has 1 analysis errors.');
    },
  );

  test('imports written after vendoring are left alone, until the package is '
      'vendored again', () async {
    for (final version in ['1.0.0', '2.0.0']) {
      await project.server.add(
        package(
          'pem',
          version,
          lib: [d.file('pem.dart', "String pem() => '$version';\n")],
        ),
      );
    }
    const hosted = "import 'package:pem/pem.dart';\n";
    const vendored =
        "import 'package:myapp/src/third_party/pem/lib/pem.dart';\n";
    const first = 'lib/first.dart';
    const second = 'lib/second.dart';
    await app(dependencies: {'pem': '^1.0.0'}).create();
    project.write(first, '$hosted\nString first() => pem();\n');

    await add(['pem']);
    check(project.read(first)).startsWith(vendored);
    check(project.read('pubspec.yaml')).not((it) => it.contains('pem'));

    // The package from pub is used next to the vendored copy.
    await project.context.pubAdd(['pem:^2.0.0']);
    project.write(second, '$hosted\nString second() => pem();\n');
    final synced = await project.runJson(['sync']) as SyncResult;
    check(synced.rewrittenFiles).isEmpty();
    await check(project.verify()).completes((it) => it.isEmpty());
    check(project.read(first)).startsWith(vendored);
    check(project.read(second)).startsWith(hosted);

    // The dependency that is in pubspec.yaml already is kept as it is.
    final removed = await project.runJson(['remove', 'pem']) as RemoveResult;
    check(removed.rewrittenFiles).deepEquals([first]);
    check(removed.addedDependency).isNull();
    check(project.read(first)).startsWith(hosted);
    check(project.read(second)).startsWith(hosted);
    check(
      because: project.read('pubspec.yaml'),
      'pem'.allMatches(project.read('pubspec.yaml')),
    ).length.equals(1);
    check(project.read('pubspec.yaml')).contains('  pem: ^2.0.0\n');

    final again = await add(['pem']);
    check(again.rewrittenFiles).deepEquals([first, second]);
    check(again.entry)['hosted'].isA<Map>()['version'].equals('2.0.0');
    check(project.read(first)).startsWith(vendored);
    check(project.read(second)).startsWith(vendored);
    check(project.read('pubspec.yaml')).not((it) => it.contains('pem'));
    await check(project.context.analysisErrors('.'))
        .completes((it) => it.equals(0));
  });

  test('vendors a package from a git repository', () async {
    final upstream = await TestGitRepository.create('upstream');
    final commit = await upstream.commit([
      d.dir('pkgs/gitpkg', [
        d.file('pubspec.yaml', 'name: gitpkg\nenvironment:\n  sdk: ^3.0.0\n'),
        d.dir('lib', [d.file('gitpkg.dart', 'int git() => 1;\n')]),
      ]),
    ]);
    await app().create();

    final result = await add([
      'gitpkg',
      '--git-url',
      upstream.path,
      '--git-ref',
      'main',
      '--git-path',
      'pkgs/gitpkg',
    ]);
    check(result.entry['git']).isA<Map<String, Object?>>().deepEquals({
      'url': upstream.path,
      'ref': 'main',
      'path': 'pkgs/gitpkg',
      'commit': commit,
    });
    final source =
        VendorConfig.fromYaml(project.read('vendor.yaml'))
                .dependencies['gitpkg']!
                .source
            as GitSource;
    check((source.url, source.ref, source.path))
        .equals((upstream.path, 'main', 'pkgs/gitpkg'));
    await d
        .file('app/lib/src/third_party/gitpkg/lib/gitpkg.dart', anything)
        .validate();
  });

  test('refuses what is vendored or rewritten already', () async {
    await app().create();
    await add(['bar']);

    var result = await project.run(['add', 'bar']);
    check(result.exitCode).not((it) => it.equals(0));
    check(result.err).contains('bar is vendored already');

    result = await project.run(['add', 'bar@2.0.0', '--name', 'bar2']);
    check(result.exitCode).not((it) => it.equals(0));
    check(
      result.err,
    ).contains('package:bar in the root package are rewritten to bar already');
    check(project.read('vendor.yaml')).not((it) => it.contains('bar2'));
  });

  test('usage errors', () async {
    await app().create();
    for (final (arguments, message) in [
      (<String>[], 'Expected one package.'),
      (['foo', 'bar'], 'Expected one package.'),
      (['foo@latest'], '"latest" is not a version.'),
      (
        ['foo', '--git-ref', 'main'],
        '--git-ref and --git-path need --git-url.',
      ),
      (['foo@1.0.0', '--git-url', 'x'], 'cannot be combined with --git-url'),
      (['Foo'], '"Foo" is not a package name.'),
      (['foo:1.0.0'], '"foo:1.0.0" is not a package name.'),
      (['foo', '--name', 'patch'], 'cannot be the name of a vendored package'),
    ]) {
      final result = await project.run(['add', ...arguments]);
      check(because: '$arguments', result.exitCode).equals(64);
      check(result.err).contains(message);
    }
    await d.nothing('app/vendor.yaml').validate();
  });

  test('prints what it did', () async {
    await project.server.add(
      package(
        'newer',
        '1.0.0',
        sdk: '^3.8.0',
        dependencies: {'bar': '^1.0.0'},
        lib: [d.file('newer.dart', '// newer\n')],
      ),
    );
    await app(
      dependencies: {'newer': '^1.0.0'},
      files: [
        d.dir('lib', [
          d.file('a.dart', "import 'package:newer/newer.dart';\n"),
        ]),
      ],
    ).create();
    project.write(
      'pubspec.yaml',
      project.read('pubspec.yaml').replaceFirst('^3.5.0', '^3.8.0'),
    );
    final result = await project.run(['add', 'newer']);
    check(result.exitCode).equals(0);
    check(result.out).equals('''
Added lib/src/third_party/newer
Added bar to pubspec.yaml
Rewrote imports in lib/a.dart
''');
  });
}
