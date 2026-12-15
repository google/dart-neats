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

import 'dart:convert' show LineSplitter, utf8;
import 'dart:io' show Directory, File, Platform, Process, ProcessSignal;

import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;

import 'test_project.dart';

void main() {
  late TestProject project;

  /// Starts the executable with [arguments] in the root package.
  Future<Process> start(List<String> arguments) => Process.start(
    Platform.resolvedExecutable,
    ['bin/vendor.dart', '--directory', d.path('app'), ...arguments],
    environment: project.context.environment,
  );

  /// The files of the root package that are checked in, by path.
  Map<String, String> checkedIn() => {
    for (final file in [
      File(d.path('app/vendor.lock')),
      ...Directory(d.path('app/lib'))
          .listSync(recursive: true)
          .whereType<File>(),
    ])
      file.path: file.readAsStringSync(),
  };

  setUp(() async {
    project = await TestProject.start();
    await project.server.add(
      package('foo', '1.0.0', lib: [d.file('foo.dart', 'void foo() {}\n')]),
    );
    await project.server.add(
      package('bar', '1.0.0', lib: [d.file('bar.dart', 'void bar() {}\n')]),
    );
    await app(
      vendorYaml: '''
vendored_dependencies:
  foo:
    package: foo
    hosted:
      version: 1.0.0
  bar:
    package: bar
    hosted:
      version: 1.0.0
''',
    ).create();
    check((await project.run(['sync'])).exitCode).equals(0);
  });

  test('commands at once on a fresh checkout all succeed', () async {
    Directory(d.path('app/.dart_tool/vendor')).deleteSync(recursive: true);
    final files = checkedIn();

    final processes = [
      await start(['sync']),
      await start(['verify']),
      await start(['status']),
      await start(['sync']),
    ];
    for (final process in processes) {
      final err = await process.stderr.transform(utf8.decoder).join();
      await process.stdout.drain<void>();
      await check(
        because: err,
        process.exitCode,
      ).completes((it) => it.equals(0));
    }

    check(checkedIn()).deepEquals(files);
    check((await project.run(['verify'])).exitCode).equals(0);
  });

  test('a command that was killed does not block the next one', () async {
    final holder = await Process.start(Platform.resolvedExecutable, [
      'test/hold_lock.dart',
      d.path('app'),
    ]);
    addTearDown(holder.kill);
    final locked = holder.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first;
    await check(locked).completes((it) => it.equals('locked'));
    // What `git` leaves behind when it is killed.
    for (final lock in ['index.lock', 'config.lock']) {
      File(d.path('app/.dart_tool/vendor/cache/foo/.git/$lock'))
          .writeAsStringSync('');
    }

    // The command waits for the lock, and gets it when the holder is gone.
    final waiting = await start(['verify']);
    final err = waiting.stderr.transform(utf8.decoder).join();
    check(holder.kill(ProcessSignal.sigkill)).isTrue();
    await waiting.stdout.drain<void>();
    await check(
      because: await err,
      waiting.exitCode,
    ).completes((it) => it.equals(0));
  });
}
