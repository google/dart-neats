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

import 'git.dart' show FileChange;

export 'git.dart' show FileChange, FileChangeKind;

/// Outcome of a command, printed as JSON when `--json` is given.
sealed class Result {
  const Result();

  /// Parses the output of [toJson].
  factory Result.fromJson(Map<String, Object?> json) =>
      switch (json['result']) {
        'sync' => SyncResult.fromJson(json),
        'verify' => VerifyResult.fromJson(json),
        'status' => StatusResult.fromJson(json),
        'patch' => PatchResult.fromJson(json),
        'patch_list' => PatchListResult.fromJson(json),
        'abort' => AbortResult.fromJson(json),
        'add' => AddResult.fromJson(json),
        'remove' => RemoveResult.fromJson(json),
        final other => throw FormatException('Unknown result "$other"'),
      };

  Map<String, Object?> toJson();
}

/// Outcome of `vendor sync`.
final class SyncResult extends Result {
  /// What happened to each vendored package.
  final List<PackageChange> packages;

  /// Files of the root package whose imports were rewritten, relative to the
  /// root package.
  final List<String> rewrittenFiles;

  /// The conflict that sync stopped on, if any.
  ///
  /// The packages after the one with the conflict have not been synced.
  final Conflict? conflict;

  const SyncResult({
    required this.packages,
    required this.rewrittenFiles,
    this.conflict,
  });

  factory SyncResult.fromJson(Map<String, Object?> json) => SyncResult(
    packages: [
      for (final package in json['packages'] as List<Object?>)
        PackageChange.fromJson(package as Map<String, Object?>),
    ],
    rewrittenFiles: (json['rewritten_files'] as List<Object?>).cast(),
    conflict: Conflict.fromJsonOrNull(json['conflict']),
  );

  @override
  Map<String, Object?> toJson() => {
    'result': 'sync',
    'packages': [for (final package in packages) package.toJson()],
    'rewritten_files': rewrittenFiles,
    'conflict': conflict?.toJson(),
  };
}

/// A patch that did not apply to a vendored folder.
///
/// The folder holds the files with conflict markers until the conflict is
/// resolved and `vendor continue` runs, or `vendor abort` restores it.
final class Conflict {
  /// Name of the vendored folder.
  final String name;

  /// Name of the patch.
  final String patch;

  /// Files with conflicts, relative to the vendored folder.
  final List<String> files;

  const Conflict({
    required this.name,
    required this.patch,
    required this.files,
  });

  factory Conflict.fromJson(Map<String, Object?> json) => Conflict(
    name: json['name'] as String,
    patch: json['patch'] as String,
    files: (json['files'] as List<Object?>).cast(),
  );

  /// Parses the output of [toJson], or returns `null` for `null`.
  static Conflict? fromJsonOrNull(Object? json) =>
      json == null ? null : Conflict.fromJson(json as Map<String, Object?>);

  Map<String, Object?> toJson() => {
    'name': name,
    'patch': patch,
    'files': files,
  };
}

/// Outcome of the `vendor patch` commands.
final class PatchResult extends Result {
  /// Name of the vendored folder.
  final String name;

  /// Names of the patches that are applied now, in order.
  final List<String> applied;

  /// The conflict that `patch push` stopped on, if any.
  final Conflict? conflict;

  const PatchResult({required this.name, required this.applied, this.conflict});

  factory PatchResult.fromJson(Map<String, Object?> json) => PatchResult(
    name: json['name'] as String,
    applied: (json['applied'] as List<Object?>).cast(),
    conflict: Conflict.fromJsonOrNull(json['conflict']),
  );

  @override
  Map<String, Object?> toJson() => {
    'result': 'patch',
    'name': name,
    'applied': applied,
    'conflict': conflict?.toJson(),
  };
}

/// Outcome of `vendor patch list`.
final class PatchListResult extends Result {
  /// Name of the vendored folder.
  final String name;

  /// The patches that `vendor.yaml` lists for the folder, in order.
  final List<ListedPatch> patches;

  const PatchListResult({required this.name, required this.patches});

  factory PatchListResult.fromJson(Map<String, Object?> json) =>
      PatchListResult(
        name: json['name'] as String,
        patches: [
          for (final patch in json['patches'] as List<Object?>)
            ListedPatch.fromJson(patch as Map<String, Object?>),
        ],
      );

  @override
  Map<String, Object?> toJson() => {
    'result': 'patch_list',
    'name': name,
    'patches': [for (final patch in patches) patch.toJson()],
  };
}

/// A patch of a vendored folder, part of [PatchListResult] and
/// [PackageStatus].
final class ListedPatch {
  /// Name of the patch.
  final String slug;

  final PatchState state;

  /// First line of the description in the patch file, empty if it has none.
  final String summary;

  const ListedPatch({
    required this.slug,
    required this.state,
    required this.summary,
  });

  factory ListedPatch.fromJson(Map<String, Object?> json) => ListedPatch(
    slug: json['slug'] as String,
    state: PatchState.fromJson(json['state'] as String),
    summary: json['summary'] as String,
  );

  Map<String, Object?> toJson() => {
    'slug': slug,
    'state': state.toJson(),
    'summary': summary,
  };
}

/// Whether a patch is part of what a vendored folder holds.
enum PatchState {
  applied,

  /// A command stopped on the patch, the folder holds its conflicts until
  /// `vendor continue` or `vendor abort`.
  conflict,

  unapplied;

  static PatchState fromJson(String json) => values.byName(json);

  String toJson() => name;
}

/// Outcome of `vendor abort`.
final class AbortResult extends Result {
  /// Name of the vendored folder that was restored.
  final String name;

  const AbortResult(this.name);

  factory AbortResult.fromJson(Map<String, Object?> json) =>
      AbortResult(json['name'] as String);

  @override
  Map<String, Object?> toJson() => {'result': 'abort', 'name': name};
}

/// What `vendor sync` did to the folder of a vendored package.
sealed class PackageChange {
  /// Name of the vendored folder.
  final String name;

  const PackageChange(this.name);

  factory PackageChange.fromJson(Map<String, Object?> json) {
    final name = json['name'] as String;
    return switch (json['change']) {
      'added' => PackageAdded(name),
      'updated' => PackageUpdated(name),
      'removed' => PackageRemoved(name),
      'unchanged' => PackageUnchanged(name),
      final other => throw FormatException('Unknown change "$other"'),
    };
  }

  Map<String, Object?> toJson() => {
    'name': name,
    'change': switch (this) {
      PackageAdded() => 'added',
      PackageUpdated() => 'updated',
      PackageRemoved() => 'removed',
      PackageUnchanged() => 'unchanged',
    },
  };
}

/// The folder was created.
final class PackageAdded extends PackageChange {
  const PackageAdded(super.name);
}

/// The contents of the folder were replaced.
final class PackageUpdated extends PackageChange {
  const PackageUpdated(super.name);
}

/// The folder was deleted.
final class PackageRemoved extends PackageChange {
  const PackageRemoved(super.name);
}

/// The folder had the right contents already.
final class PackageUnchanged extends PackageChange {
  const PackageUnchanged(super.name);
}

/// Outcome of `vendor verify`.
final class VerifyResult extends Result {
  /// Reasons why the vendored packages are not what `vendor.yaml` asks for.
  final List<Problem> problems;

  const VerifyResult(this.problems);

  factory VerifyResult.fromJson(Map<String, Object?> json) => VerifyResult([
    for (final problem in json['problems'] as List<Object?>)
      Problem.fromJson(problem as Map<String, Object?>),
  ]);

  @override
  Map<String, Object?> toJson() => {
    'result': 'verify',
    'problems': [for (final problem in problems) problem.toJson()],
  };
}

/// Outcome of `vendor add`.
final class AddResult extends Result {
  /// Name of the vendored folder.
  final String name;

  /// The entry of the package in `vendor.lock`, as JSON.
  final Map<String, Object?> entry;

  /// Names of the packages that were added to `pubspec.yaml`.
  final List<String> addedDependencies;

  /// Whether the package was removed from `pubspec.yaml`.
  final bool removedDependency;

  /// The SDK constraint that `pubspec.yaml` was given, or `null` if it was
  /// left alone.
  final String? sdkConstraint;

  /// Files of the root package whose imports were rewritten.
  final List<String> rewrittenFiles;

  const AddResult({
    required this.name,
    required this.entry,
    required this.addedDependencies,
    required this.removedDependency,
    required this.sdkConstraint,
    required this.rewrittenFiles,
  });

  factory AddResult.fromJson(Map<String, Object?> json) => AddResult(
    name: json['name'] as String,
    entry: json['entry'] as Map<String, Object?>,
    addedDependencies: (json['added_dependencies'] as List<Object?>).cast(),
    removedDependency: json['removed_dependency'] as bool,
    sdkConstraint: json['sdk_constraint'] as String?,
    rewrittenFiles: (json['rewritten_files'] as List<Object?>).cast(),
  );

  @override
  Map<String, Object?> toJson() => {
    'result': 'add',
    'name': name,
    'entry': entry,
    'added_dependencies': addedDependencies,
    'removed_dependency': removedDependency,
    'sdk_constraint': sdkConstraint,
    'rewritten_files': rewrittenFiles,
  };
}

/// Outcome of `vendor remove`.
final class RemoveResult extends Result {
  /// Name of the vendored folder that was removed.
  final String name;

  /// The argument of `dart pub add` that put the package back in
  /// `pubspec.yaml`, or `null` if it was not added.
  final String? addedDependency;

  /// Files of the root package whose imports were rewritten.
  final List<String> rewrittenFiles;

  /// The conflict that the sync stopped on, if any.
  ///
  /// A package that imported the removed one is built again, its patches may
  /// not apply.
  final Conflict? conflict;

  const RemoveResult({
    required this.name,
    required this.addedDependency,
    required this.rewrittenFiles,
    this.conflict,
  });

  factory RemoveResult.fromJson(Map<String, Object?> json) => RemoveResult(
    name: json['name'] as String,
    addedDependency: json['added_dependency'] as String?,
    rewrittenFiles: (json['rewritten_files'] as List<Object?>).cast(),
    conflict: Conflict.fromJsonOrNull(json['conflict']),
  );

  @override
  Map<String, Object?> toJson() => {
    'result': 'remove',
    'name': name,
    'added_dependency': addedDependency,
    'rewritten_files': rewrittenFiles,
    'conflict': conflict?.toJson(),
  };
}

/// A reason why `vendor verify` fails.
final class Problem {
  /// Name of the vendored folder concerned, or `null` for the root package.
  final String? name;

  final String message;

  /// Files that differ from what they should be, relative to the vendored
  /// folder.
  final List<FileChange> files;

  const Problem(this.message, {this.name, this.files = const []});

  factory Problem.fromJson(Map<String, Object?> json) => Problem(
    json['message'] as String,
    name: json['name'] as String?,
    files: [
      for (final file in json['files'] as List<Object?>)
        FileChange.fromJson(file as Map<String, Object?>),
    ],
  );

  Map<String, Object?> toJson() => {
    'name': name,
    'message': message,
    'files': [for (final file in files) file.toJson()],
  };
}

/// Outcome of `vendor status`.
final class StatusResult extends Result {
  final List<PackageStatus> packages;

  /// The conflict that a command stopped on and that is waiting for
  /// `vendor continue` or `vendor abort`, if any.
  final Conflict? conflict;

  const StatusResult({required this.packages, this.conflict});

  factory StatusResult.fromJson(Map<String, Object?> json) => StatusResult(
    packages: [
      for (final package in json['packages'] as List<Object?>)
        PackageStatus.fromJson(package as Map<String, Object?>),
    ],
    conflict: Conflict.fromJsonOrNull(json['conflict']),
  );

  @override
  Map<String, Object?> toJson() => {
    'result': 'status',
    'packages': [for (final package in packages) package.toJson()],
    'conflict': conflict?.toJson(),
  };
}

/// How the entry of a vendored package in `vendor.yaml` relates to
/// `vendor.lock`.
enum PackageState {
  /// In `vendor.yaml` and not vendored yet.
  notVendored,

  /// Vendored from an entry that has changed since.
  outOfDate,

  /// Vendored from the entry as it is.
  upToDate,

  /// Vendored and no longer in `vendor.yaml`.
  removed;

  static PackageState fromJson(String json) => values.byName(json);

  String toJson() => name;
}

/// The state of one vendored package, part of [StatusResult].
final class PackageStatus {
  /// Name of the vendored folder.
  final String name;

  /// Name of the package.
  final String package;

  final PackageState state;

  /// Files in the vendored folder with changes that are not in a patch.
  final List<FileChange> editedFiles;

  /// The patches that `vendor.yaml` lists for the folder, in order.
  final List<ListedPatch> patches;

  /// Names of the patch files that `vendor.yaml` does not list.
  final List<String> unlistedPatches;

  /// Dependencies of the package that are neither rewritten to a vendored
  /// package nor dependencies of the root package.
  final List<String> missingDependencies;

  const PackageStatus({
    required this.name,
    required this.package,
    required this.state,
    this.editedFiles = const [],
    this.patches = const [],
    this.unlistedPatches = const [],
    this.missingDependencies = const [],
  });

  factory PackageStatus.fromJson(Map<String, Object?> json) => PackageStatus(
    name: json['name'] as String,
    package: json['package'] as String,
    state: PackageState.fromJson(json['state'] as String),
    editedFiles: [
      for (final file in json['edited_files'] as List<Object?>)
        FileChange.fromJson(file as Map<String, Object?>),
    ],
    patches: [
      for (final patch in json['patches'] as List<Object?>)
        ListedPatch.fromJson(patch as Map<String, Object?>),
    ],
    unlistedPatches: (json['unlisted_patches'] as List<Object?>).cast(),
    missingDependencies: (json['missing_dependencies'] as List<Object?>).cast(),
  );

  Map<String, Object?> toJson() => {
    'name': name,
    'package': package,
    'state': state.toJson(),
    'edited_files': [for (final file in editedFiles) file.toJson()],
    'patches': [for (final patch in patches) patch.toJson()],
    'unlisted_patches': unlistedPatches,
    'missing_dependencies': missingDependencies,
  };
}
