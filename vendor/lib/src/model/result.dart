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

import 'package:json_annotation/json_annotation.dart';

part 'result.g.dart';

/// Outcome of a command, printed as JSON when `--json` is given.
sealed class Result {
  const Result();

  /// Parses the output of [toJson].
  ///
  /// Throws [FormatException] if the `result` of [json] is not known.
  factory Result.fromJson(Map<String, Object?> json) =>
      switch (json['result']) {
        'sync' => SyncResult.fromJson(json),
        'verify' => VerifyResult.fromJson(json),
        'status' => StatusResult.fromJson(json),
        'patch' => PatchResult.fromJson(json),
        'patch-list' => PatchListResult.fromJson(json),
        'abort' => AbortResult.fromJson(json),
        'add' => AddResult.fromJson(json),
        'remove' => RemoveResult.fromJson(json),
        final other => throw FormatException('Unknown result "$other"'),
      };

  Map<String, Object?> toJson();
}

/// Outcome of `vendor sync`.
@JsonSerializable()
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

  factory SyncResult.fromJson(Map<String, Object?> json) =>
      _$SyncResultFromJson(json);

  @override
  Map<String, Object?> toJson() => {
    'result': 'sync',
    ..._$SyncResultToJson(this),
  };
}

/// A patch that did not apply to a vendored folder.
///
/// The folder holds the files with conflict markers until the conflict is
/// resolved and `vendor continue` runs, or `vendor abort` restores it.
@JsonSerializable()
final class const Conflict({
  /// Name of the vendored folder.
  required final String name,

  /// Name of the patch.
  required final String patch,

  /// Files with conflicts, relative to the vendored folder.
  required final List<String> files,
}) {
  factory Conflict.fromJson(Map<String, Object?> json) =>
      _$ConflictFromJson(json);

  Map<String, Object?> toJson() => _$ConflictToJson(this);
}

/// Outcome of the `vendor patch` commands.
@JsonSerializable()
final class PatchResult extends Result {
  /// Name of the vendored folder.
  final String name;

  /// Names of the patches that are applied now, in order.
  final List<String> applied;

  /// The conflict that `patch push` stopped on, if any.
  final Conflict? conflict;

  const PatchResult({required this.name, required this.applied, this.conflict});

  factory PatchResult.fromJson(Map<String, Object?> json) =>
      _$PatchResultFromJson(json);

  @override
  Map<String, Object?> toJson() => {
    'result': 'patch',
    ..._$PatchResultToJson(this),
  };
}

/// Outcome of `vendor patch list`.
@JsonSerializable()
final class PatchListResult extends Result {
  /// Name of the vendored folder.
  final String name;

  /// The patches that `vendor.yaml` lists for the folder, in order.
  final List<ListedPatch> patches;

  const PatchListResult({required this.name, required this.patches});

  factory PatchListResult.fromJson(Map<String, Object?> json) =>
      _$PatchListResultFromJson(json);

  @override
  Map<String, Object?> toJson() => {
    'result': 'patch-list',
    ..._$PatchListResultToJson(this),
  };
}

/// A patch of a vendored folder, part of [PatchListResult] and
/// [PackageStatus].
@JsonSerializable()
final class const ListedPatch({
  /// Name of the patch.
  required final String slug,
  required final PatchState state,

  /// First line of the description in the patch file, empty if it has none.
  required final String summary,
}) {
  factory ListedPatch.fromJson(Map<String, Object?> json) =>
      _$ListedPatchFromJson(json);

  Map<String, Object?> toJson() => _$ListedPatchToJson(this);
}

/// Whether a patch is part of what a vendored folder holds.
enum PatchState {
  applied,

  /// A command stopped on the patch, the folder holds its conflicts until
  /// `vendor continue` or `vendor abort`.
  conflict,

  unapplied,
}

/// Outcome of `vendor abort`.
@JsonSerializable()
final class AbortResult extends Result {
  /// Name of the vendored folder that was restored.
  final String name;

  const AbortResult(this.name);

  factory AbortResult.fromJson(Map<String, Object?> json) =>
      _$AbortResultFromJson(json);

  @override
  Map<String, Object?> toJson() => {
    'result': 'abort',
    ..._$AbortResultToJson(this),
  };
}

/// What `vendor sync` did to the folder of a vendored package.
sealed class PackageChange {
  /// Name of the vendored folder.
  final String name;

  const PackageChange(this.name);

  /// Parses the output of [toJson].
  ///
  /// Throws [FormatException] if the `change` of [json] is not known.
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
@JsonSerializable()
final class VerifyResult extends Result {
  /// Reasons why the vendored packages are not what `vendor.yaml` asks for.
  final List<Problem> problems;

  const VerifyResult(this.problems);

  factory VerifyResult.fromJson(Map<String, Object?> json) =>
      _$VerifyResultFromJson(json);

  @override
  Map<String, Object?> toJson() => {
    'result': 'verify',
    ..._$VerifyResultToJson(this),
  };
}

/// Outcome of `vendor add`.
@JsonSerializable()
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

  factory AddResult.fromJson(Map<String, Object?> json) =>
      _$AddResultFromJson(json);

  @override
  Map<String, Object?> toJson() => {
    'result': 'add',
    ..._$AddResultToJson(this),
  };
}

/// Outcome of `vendor remove`.
@JsonSerializable()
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

  factory RemoveResult.fromJson(Map<String, Object?> json) =>
      _$RemoveResultFromJson(json);

  @override
  Map<String, Object?> toJson() => {
    'result': 'remove',
    ..._$RemoveResultToJson(this),
  };
}

/// A reason why `vendor verify` fails.
@JsonSerializable()
final class const Problem(
  final String message, {

  /// Name of the vendored folder concerned, or `null` for the root package.
  final String? name,

  /// Files that differ from what they should be, relative to the vendored
  /// folder.
  final List<FileChange> files = const [],
}) {
  factory Problem.fromJson(Map<String, Object?> json) =>
      _$ProblemFromJson(json);

  Map<String, Object?> toJson() => _$ProblemToJson(this);
}

/// Outcome of `vendor status`.
@JsonSerializable()
final class StatusResult extends Result {
  final List<PackageStatus> packages;

  /// The conflict that a command stopped on and that is waiting for
  /// `vendor continue` or `vendor abort`, if any.
  final Conflict? conflict;

  const StatusResult({required this.packages, this.conflict});

  factory StatusResult.fromJson(Map<String, Object?> json) =>
      _$StatusResultFromJson(json);

  @override
  Map<String, Object?> toJson() => {
    'result': 'status',
    ..._$StatusResultToJson(this),
  };
}

/// How the entry of a vendored package in `vendor.yaml` relates to
/// `vendor.lock`.
@JsonEnum(fieldRename: FieldRename.kebab)
enum PackageState {
  /// In `vendor.yaml` and not vendored yet.
  notVendored,

  /// Vendored from an entry that has changed since.
  outOfDate,

  /// Vendored from the entry as it is.
  upToDate,

  /// Vendored and no longer in `vendor.yaml`.
  removed,
}

/// The state of one vendored package, part of [StatusResult].
@JsonSerializable()
final class const PackageStatus({
  /// Name of the vendored folder.
  required final String name,

  /// Name of the package.
  required final String package,
  required final PackageState state,

  /// Files in the vendored folder with changes that are not in a patch.
  final List<FileChange> editedFiles = const [],

  /// The patches that `vendor.yaml` lists for the folder, in order.
  final List<ListedPatch> patches = const [],

  /// Names of the patch files that `vendor.yaml` does not list.
  final List<String> unlistedPatches = const [],

  /// Dependencies of the package that are neither rewritten to a vendored
  /// package nor dependencies of the root package.
  final List<String> missingDependencies = const [],
}) {
  factory PackageStatus.fromJson(Map<String, Object?> json) =>
      _$PackageStatusFromJson(json);

  Map<String, Object?> toJson() => _$PackageStatusToJson(this);
}

/// How a file differs between two trees.
enum FileChangeKind { added, modified, deleted }

/// A file that differs between two trees.
@JsonSerializable()
final class FileChange(
  /// Path relative to the root of the trees, with `/` as separator.
  final String path,
  final FileChangeKind kind,
) {
  factory FileChange.fromJson(Map<String, Object?> json) =>
      _$FileChangeFromJson(json);

  Map<String, Object?> toJson() => _$FileChangeToJson(this);

  @override
  String toString() => '${kind.name} $path';
}
