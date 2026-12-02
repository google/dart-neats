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

import 'dart:io' show File;

import 'package:path/path.dart' as p;
import 'package:pubspec_parse/pubspec_parse.dart' show Pubspec;

import '../context.dart';
import '../exceptions.dart';
import '../operation.dart';
import '../patch_file.dart';
import '../project.dart';
import '../result.dart';
import '../stack.dart';
import 'patch.dart' show listedPatches;

/// Reports the state of every vendored package.
///
/// Nothing in the root package is changed.
///
/// Throws [VendorFailure] if the configuration cannot be read.
Future<StatusResult> status(VendorContext ctx) async {
  final project = Project.load(ctx, duringOperation: true);
  final config = project.config;
  final lock = project.lock;
  final operation = Operation.read(ctx);

  final packages = <PackageStatus>[];
  for (final name in {...config.dependencies.keys, ...lock.dependencies.keys}) {
    final dependency = config.dependencies[name];
    final locked = lock.dependencies[name];
    var edited = const <FileChange>[];
    // A folder with a conflict holds the attempt to apply a patch.
    if (locked != null && operation?.name != name) {
      final repository = await project.repository(name);
      final applied = await project.appliedStack(repository, name);
      final disk = await project.diskTree(repository, name);
      if (disk != null && disk != applied.tipTree) {
        edited = await repository.changes(applied.tipTree, disk);
      }
    }
    final listed = dependency?.patches ?? const <String>[];
    packages.add(
      PackageStatus(
        name: name,
        package: (dependency?.package ?? locked?.package)!,
        state: switch ((dependency, locked)) {
          (_, null) => PackageState.notVendored,
          (null, _) => PackageState.removed,
          (final dependency?, final locked?) =>
            locked.differences(dependency).isEmpty
                ? PackageState.upToDate
                : PackageState.outOfDate,
        },
        editedFiles: edited,
        patches: listedPatches(project, name),
        unlistedPatches: [
          for (final slug in listPatchFiles(ctx, name))
            if (!listed.contains(slug)) slug,
        ],
        missingDependencies: _missingDependencies(project, name),
      ),
    );
  }
  return StatusResult(
    packages: packages,
    conflict: operation == null
        ? null
        : Conflict(
            name: operation.name,
            patch: operation.conflict,
            files: operation.files,
          ),
  );
}

/// Lists the dependencies of the vendored package [name] that nothing
/// provides.
///
/// A dependency is provided when the entry of [name] rewrites it to a vendored
/// package, or when the root package depends on it.
List<String> _missingDependencies(Project project, String name) {
  final dependency = project.config.dependencies[name];
  final file = File(
    p.join(project.ctx.vendoredFolder(name), 'vendored-pubspec.yaml'),
  );
  if (dependency == null || !file.existsSync()) {
    return const [];
  }
  final Pubspec pubspec;
  try {
    pubspec = Pubspec.parse(file.readAsStringSync(), lenient: true);
  } on Exception {
    return const [];
  }
  return [
    for (final package in pubspec.dependencies.keys)
      if (!dependency.importRewrites.containsKey(package) &&
          !project.root.pubspec.dependencies.containsKey(package))
        package,
  ];
}
