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

import 'dart:convert' show jsonDecode, jsonEncode;

import 'package:test/test.dart';
import 'package:vendor/src/result.dart';

void main() {
  test('results round-trip through JSON', () {
    final results = <Result>[
      const SyncResult(
        packages: [
          PackageAdded('a'),
          PackageUpdated('b'),
          PackageRemoved('c'),
          PackageUnchanged('d'),
        ],
        rewrittenFiles: ['lib/a.dart'],
      ),
      VerifyResult([
        const Problem('root problem'),
        Problem(
          'package problem',
          name: 'foo',
          files: [
            FileChange('lib/a.dart', FileChangeKind.added),
            FileChange('lib/b.dart', FileChangeKind.modified),
            FileChange('lib/c.dart', FileChangeKind.deleted),
          ],
        ),
      ]),
      StatusResult(
        packages: [
          PackageStatus(
            name: 'my_foo',
            package: 'foo',
            state: PackageState.outOfDate,
            editedFiles: [FileChange('lib/a.dart', FileChangeKind.modified)],
            missingDependencies: const ['meta'],
          ),
        ],
      ),
    ];
    for (final result in results) {
      final json = jsonEncode(result.toJson());
      final parsed = Result.fromJson(jsonDecode(json) as Map<String, Object?>);
      expect(parsed.runtimeType, result.runtimeType);
      expect(jsonEncode(parsed.toJson()), json);
    }
  });

  test('unknown results are rejected', () {
    expect(() => Result.fromJson({'result': 'other'}), throwsFormatException);
    expect(
      () => PackageChange.fromJson({'name': 'a', 'change': 'other'}),
      throwsFormatException,
    );
  });
}
