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

import 'package:pub_semver/pub_semver.dart' show Version, VersionConstraint;
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/exceptions.dart';
import 'package:vendor/src/pub.dart';

import 'test_project.dart';

void main() {
  late TestProject project;

  setUp(() async {
    project = await TestProject.start();
    await project.server.add(
      package(
        'foo',
        '1.0.0',
        dependencies: {'bar': '^1.0.0'},
        lib: [d.file('foo.dart', 'int foo() => 1;\n')],
      ),
    );
    await project.server.add(package('foo', '1.1.0'));
    await project.server.add(package('bar', '1.0.0'));
    await project.server.add(package('bar', '1.2.0'));
  });

  test('resolvedVersion()', () async {
    await app(dependencies: {'foo': '1.0.0'}).create();
    final ctx = project.context;
    expect(await ctx.resolvedVersion('foo'), Version(1, 0, 0));
    // Transitive dependencies are resolved too.
    expect(await ctx.resolvedVersion('bar'), Version(1, 2, 0));
    expect(await ctx.resolvedVersion('missing'), isNull);
    expect(await ctx.resolvedVersion('myapp'), isNull);
  });

  test('resolvedVersion() when the dependencies do not resolve', () async {
    await app(dependencies: {'missing': '^1.0.0'}).create();
    expect(await project.context.resolvedVersion('foo'), isNull);
  });

  test('pubAdd(), pubRemove() and pubGet()', () async {
    await app(dependencies: {'bar': '^1.0.0'}).create();
    final ctx = project.context;

    await ctx.pubAdd(['foo:^1.0.0']);
    expect(project.read('pubspec.yaml'), contains('  foo: ^1.0.0\n'));
    await ctx.pubRemove(['bar']);
    expect(project.read('pubspec.yaml'), isNot(contains('  bar:')));
    await ctx.pubGet();
    await d.file('app/pubspec.lock', contains('foo')).validate();

    await expectLater(
      ctx.pubAdd(['missing:^1.0.0']),
      throwsA(
        isA<VendorFailure>().having(
          (e) => e.message,
          'message',
          startsWith('`dart pub add missing:^1.0.0` failed:\n'),
        ),
      ),
    );
  });

  test('savePubspec() and restorePubspec()', () async {
    await app(dependencies: {'bar': '^1.0.0'}).create();
    final ctx = project.context;
    final pubspec = project.read('pubspec.yaml');

    final withoutLock = ctx.savePubspec();
    await ctx.pubAdd(['foo:^1.0.0']);
    final withLock = ctx.savePubspec();
    await ctx.pubRemove(['bar']);

    ctx.restorePubspec(withLock);
    expect(project.read('pubspec.yaml'), contains('  foo: ^1.0.0\n'));
    expect(project.read('pubspec.lock'), contains('bar'));

    ctx.restorePubspec(withoutLock);
    expect(project.read('pubspec.yaml'), pubspec);
    await d.nothing('app/pubspec.lock').validate();
  });

  test('raiseSdkConstraint()', () async {
    for (final (current, expected) in [
      ('^3.5.0', '^3.8.0'),
      ("'>=3.5.0 <4.0.0'", '^3.8.0'),
      ("'>=3.5.0 <3.99.0'", '>=3.8.0 <3.99.0'),
      ("'>=3.5.0 <=4.0.0'", '>=3.8.0 <=4.0.0'),
      ("'>=3.5.0'", '^3.8.0'),
    ]) {
      await d.dir('app', [
        d.file('pubspec.yaml', '''
name: myapp # the app

environment:
  sdk: $current # the SDK
'''),
      ]).create();
      final constraint = project.context.raiseSdkConstraint(
        VersionConstraint.parse(current.replaceAll("'", '')),
        Version(3, 8, 0),
      );
      expect(constraint, expected, reason: current);
      expect(
        project.read('pubspec.yaml'),
        allOf(
          startsWith('name: myapp # the app\n\nenvironment:\n  sdk: '),
          contains(expected),
          endsWith(' # the SDK\n'),
        ),
      );
      expect(
        project.read('pubspec.yaml'),
        isNot(contains('3.5.0')),
        reason: current,
      );
    }
  });

  test(
    'raiseSdkConstraint() keeps an upper bound that is in the way',
    () async {
      for (final current in [
        "'>=3.5.0 <3.8.0'",
        "'>=3.5.0 <=3.7.9'",
        '3.5.0',
      ]) {
        final pubspec = 'name: myapp\nenvironment:\n  sdk: $current\n';
        await d.dir('app', [d.file('pubspec.yaml', pubspec)]).create();
        final constraint = project.context.raiseSdkConstraint(
          VersionConstraint.parse(current.replaceAll("'", '')),
          Version(3, 8, 0),
        );
        expect(constraint, isNull, reason: current);
        expect(project.read('pubspec.yaml'), pubspec);
      }
    },
  );

  test('analysisErrors()', () async {
    await app(
      files: [
        d.dir('lib', [
          d.file('good.dart', 'int x = 1;\n'),
          d.dir('bad', [
            d.file('a.dart', "int x = 'a';\nString y = 1;\n"),
            // A warning is not an error.
            d.file('b.dart', "import 'dart:io';\n"),
          ]),
        ]),
      ],
    ).create();
    final ctx = project.context;
    await ctx.pubGet();
    expect(await ctx.analysisErrors('lib/bad'), 2);
    expect(await ctx.analysisErrors('lib/good.dart'), 0);
    expect(await ctx.analysisErrors('.'), 2);
  });
}
