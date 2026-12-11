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

import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:vendor/src/model/result.dart';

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
      const SyncResult(
        packages: [],
        rewrittenFiles: [],
        conflict: Conflict(name: 'foo', patch: 'fix', files: ['lib/a.dart']),
      ),
      const PatchResult(name: 'foo', applied: ['a', 'b']),
      const PatchResult(
        name: 'foo',
        applied: ['a'],
        conflict: Conflict(name: 'foo', patch: 'b', files: ['lib/a.dart']),
      ),
      const PatchListResult(
        name: 'foo',
        patches: [
          ListedPatch(slug: 'a', state: PatchState.applied, summary: 'One.'),
          ListedPatch(slug: 'b', state: PatchState.conflict, summary: ''),
          ListedPatch(slug: 'c', state: PatchState.unapplied, summary: ''),
        ],
      ),
      const AbortResult('foo'),
      const AddResult(
        name: 'foo',
        entry: {
          'package': 'foo',
          'hosted': {'version': '1.0.0'},
        },
        addedDependencies: ['bar'],
        removedDependency: true,
        sdkConstraint: '^3.8.0',
        rewrittenFiles: ['lib/a.dart'],
      ),
      const RemoveResult(
        name: 'foo',
        addedDependency: 'foo:^1.0.0',
        rewrittenFiles: ['lib/a.dart'],
        conflict: Conflict(name: 'bar', patch: 'fix', files: []),
      ),
      const RemoveResult(
        name: 'foo',
        addedDependency: null,
        rewrittenFiles: [],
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
            patches: const [
              ListedPatch(slug: 'a', state: PatchState.applied, summary: ''),
            ],
            unlistedPatches: const ['c'],
            missingDependencies: const ['meta'],
          ),
        ],
        conflict: const Conflict(name: 'my_foo', patch: 'b', files: []),
      ),
    ];
    for (final result in results) {
      final json = jsonEncode(result.toJson());
      final parsed = Result.fromJson(jsonDecode(json) as Map<String, Object?>);
      check(parsed.runtimeType).equals(result.runtimeType);
      check(jsonEncode(parsed.toJson())).equals(json);
    }
  });

  test('unknown results are rejected', () {
    check(() => Result.fromJson({'result': 'other'})).throws<FormatException>();
    check(() => PackageChange.fromJson({'name': 'a', 'change': 'other'}))
        .throws<FormatException>();
  });
}
