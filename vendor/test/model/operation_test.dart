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
import 'package:vendor/src/model/operation.dart';
import 'package:vendor/src/store/git_repository.dart' show CommitId;

import '../test_project.dart';

void main() {
  test('an operation is saved, read and cleared', () async {
    final project = await TestProject.start();
    await d.dir('app').create();
    final ctx = project.context;

    check(Operation.read(ctx)).isNull();
    Operation.clear(ctx);

    Operation(
      command: 'sync',
      name: 'foo',
      locked: {
        'package': 'foo',
        'hosted': {'version': '1.0.0'},
      },
      tip: const CommitId('abc'),
      applied: ['a'],
      conflict: 'b',
      files: ['lib/foo.dart'],
      remaining: ['c', 'd'],
    ).save(ctx);
    await d
        .file('app/.dart_tool/vendor/operation.json', contains('"sync"'))
        .validate();

    final operation = Operation.read(ctx)!;
    check(operation.toJson()).deepEquals({
      'command': 'sync',
      'name': 'foo',
      'locked': {
        'package': 'foo',
        'hosted': {'version': '1.0.0'},
      },
      'tip': 'abc',
      'applied': ['a'],
      'conflict': 'b',
      'files': ['lib/foo.dart'],
      'remaining': ['c', 'd'],
    });

    Operation.clear(ctx);
    check(Operation.read(ctx)).isNull();
  });
}
