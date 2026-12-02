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

  const SyncResult({required this.packages, required this.rewrittenFiles});

  factory SyncResult.fromJson(Map<String, Object?> json) => SyncResult(
    packages: [
      for (final package in json['packages'] as List<Object?>)
        PackageChange.fromJson(package as Map<String, Object?>),
    ],
    rewrittenFiles: (json['rewritten_files'] as List<Object?>).cast(),
  );

  @override
  Map<String, Object?> toJson() => {
    'result': 'sync',
    'packages': [for (final package in packages) package.toJson()],
    'rewritten_files': rewrittenFiles,
  };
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

  const StatusResult({required this.packages});

  factory StatusResult.fromJson(Map<String, Object?> json) => StatusResult(
    packages: [
      for (final package in json['packages'] as List<Object?>)
        PackageStatus.fromJson(package as Map<String, Object?>),
    ],
  );

  @override
  Map<String, Object?> toJson() => {
    'result': 'status',
    'packages': [for (final package in packages) package.toJson()],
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

  /// Files in the vendored folder that differ from what `vendor.lock`
  /// describes.
  final List<FileChange> editedFiles;

  /// Dependencies of the package that are neither rewritten to a vendored
  /// package nor dependencies of the root package.
  final List<String> missingDependencies;

  const PackageStatus({
    required this.name,
    required this.package,
    required this.state,
    this.editedFiles = const [],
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
    missingDependencies: (json['missing_dependencies'] as List<Object?>).cast(),
  );

  Map<String, Object?> toJson() => {
    'name': name,
    'package': package,
    'state': state.toJson(),
    'edited_files': [for (final file in editedFiles) file.toJson()],
    'missing_dependencies': missingDependencies,
  };
}
