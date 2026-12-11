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

import 'dart:math' show max;

import '../context.dart' show thirdPartyFolder;
import '../model/result.dart';

/// Describes [result] for a person, as lines of text.
String describe(Result result) {
  final lines = switch (result) {
    SyncResult() => result.describe(),
    VerifyResult() => result.describe(),
    StatusResult() => result.describe(),
    PatchResult() => result.describe(),
    PatchListResult() => result.describe(),
    AbortResult() => result.describe(),
    AddResult() => result.describe(),
    RemoveResult() => result.describe(),
  };
  return lines.map((line) => '$line\n').join();
}

const _patchLegend = '(+ applied, - not applied, * has conflicts)';

extension on SyncResult {
  Iterable<String> describe() sync* {
    for (final package in packages) {
      switch (package) {
        case PackageAdded(:final name):
          yield 'Added $thirdPartyFolder/$name';
        case PackageUpdated(:final name):
          yield 'Updated $thirdPartyFolder/$name';
        case PackageRemoved(:final name):
          yield 'Removed $thirdPartyFolder/$name';
        case PackageUnchanged():
          break;
      }
    }
    for (final file in rewrittenFiles) {
      yield 'Rewrote imports in $file';
    }
    if (conflict case final conflict?) {
      yield* conflict.describe();
    } else if (rewrittenFiles.isEmpty &&
        packages.every((package) => package is PackageUnchanged)) {
      yield 'Vendored packages are up to date.';
    }
  }
}

extension on VerifyResult {
  Iterable<String> describe() sync* {
    for (final problem in problems) {
      yield problem.message;
      for (final file in problem.files) {
        yield '  $file';
      }
    }
    yield problems.isEmpty
        ? 'Vendored packages are up to date.'
        : 'Run `dart run vendor sync` to update the vendored packages.';
  }
}

extension on StatusResult {
  Iterable<String> describe() sync* {
    for (final package in packages) {
      yield* package.describe();
    }
    if (packages.isEmpty) {
      yield 'No vendored packages.';
    }
    if (packages.any((package) => package.patches.isNotEmpty)) {
      yield _patchLegend;
    }
    if (conflict case final conflict?) {
      yield* conflict.describe();
    }
  }
}

extension on PackageStatus {
  Iterable<String> describe() sync* {
    final state = switch (this.state) {
      PackageState.notVendored => 'not vendored, run sync',
      PackageState.outOfDate => 'vendor.yaml has changed, run sync',
      PackageState.upToDate => 'up to date',
      PackageState.removed => 'not in vendor.yaml, run sync',
    };
    yield '$name (package $package): $state';
    yield* patches.describe(indent: '  ');
    if (unlistedPatches.isNotEmpty) {
      yield '  patch files that are not in vendor.yaml: '
          '${unlistedPatches.join(', ')}';
    }
    if (editedFiles.isNotEmpty) {
      yield '  changes that are not in a patch:';
      for (final file in editedFiles) {
        yield '    $file';
      }
    }
    for (final dependency in missingDependencies) {
      yield '  depends on $dependency, which is neither vendored nor a '
          'dependency of the root package';
    }
  }
}

extension on PatchResult {
  Iterable<String> describe() sync* {
    yield applied.isEmpty
        ? 'No patch of $name is applied.'
        : 'Applied patches of $name: ${applied.join(', ')}';
    if (conflict case final conflict?) {
      yield* conflict.describe();
    }
  }
}

extension on PatchListResult {
  Iterable<String> describe() sync* {
    if (patches.isEmpty) {
      yield '$name has no patches.';
      return;
    }
    yield* patches.describe();
    yield _patchLegend;
  }
}

extension on AbortResult {
  Iterable<String> describe() sync* {
    yield 'Restored $thirdPartyFolder/$name';
  }
}

extension on AddResult {
  Iterable<String> describe() sync* {
    yield 'Added $thirdPartyFolder/$name';
    if (sdkConstraint != null) {
      yield 'Raised the SDK constraint to $sdkConstraint';
    }
    for (final dependency in addedDependencies) {
      yield 'Added $dependency to pubspec.yaml';
    }
    for (final file in rewrittenFiles) {
      yield 'Rewrote imports in $file';
    }
  }
}

extension on RemoveResult {
  Iterable<String> describe() sync* {
    yield 'Removed $name from vendor.yaml';
    if (addedDependency != null) {
      yield 'Added $addedDependency to pubspec.yaml';
    }
    for (final file in rewrittenFiles) {
      yield 'Rewrote imports in $file';
    }
    if (conflict case final conflict?) {
      yield* conflict.describe();
    }
  }
}

extension on Conflict {
  Iterable<String> describe() sync* {
    yield 'Patch $patch of $name has conflicts in:';
    for (final file in files) {
      yield '  $thirdPartyFolder/$name/$file';
    }
    yield 'Resolve them and run `dart run vendor continue`, or run '
        '`dart run vendor abort`.';
  }
}

extension on List<ListedPatch> {
  /// A line for each patch: a symbol for its state, its name and the first
  /// line of its description.
  Iterable<String> describe({String indent = ''}) sync* {
    final width = fold(0, (width, patch) => max(width, patch.slug.length));
    for (final patch in this) {
      final symbol = switch (patch.state) {
        PatchState.applied => '+',
        PatchState.conflict => '*',
        PatchState.unapplied => '-',
      };
      yield '$indent$symbol ${patch.slug.padRight(width)}  ${patch.summary}'
          .trimRight();
    }
  }
}
