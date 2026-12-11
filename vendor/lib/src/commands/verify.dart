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

import '../context.dart';
import '../model/operation.dart';
import '../model/result.dart';
import '../patch_file.dart';
import '../project.dart';
import '../repository.dart';
import '../util/exceptions.dart';

/// Checks that the vendored folders are what `vendor.yaml` asks for.
///
/// Nothing in the root package is changed. Every vendored folder is built
/// again from `vendor.lock` and the patch files, and compared with the files
/// on disk. This fetches packages that are not in the scratch repositories
/// under `.dart_tool/`.
///
/// Throws [VendorFailure] if the configuration cannot be read.
Future<VerifyResult> verify(VendorContext ctx) async {
  final project = Project.load(ctx, duringOperation: true);
  final config = project.config;
  final lock = project.lock;
  final problems = <Problem>[];

  final operation = Operation.read(ctx);
  if (operation != null) {
    problems.add(
      Problem(
        'The command "${operation.command}" stopped on a conflict in '
        '$thirdPartyFolder/${operation.name}.',
        name: operation.name,
      ),
    );
  }

  if (lock.rootPackage != project.root.name) {
    problems.add(
      Problem(
        'vendor.lock was written for the root package ${lock.rootPackage}, '
        'and pubspec.yaml says ${project.root.name}.',
      ),
    );
  }
  if (!_sameRewrites(config.importRewrites, lock.importRewrites)) {
    problems.add(
      const Problem(
        'The import_rewrites of the root package in vendor.yaml have not '
        'been applied.',
      ),
    );
  }

  for (final MapEntry(key: name, value: dependency)
      in config.dependencies.entries) {
    final locked = lock.dependencies[name];
    if (locked == null) {
      problems.add(Problem('$name is not vendored.', name: name));
      continue;
    }
    final differences = locked.differences(dependency);
    if (differences.isNotEmpty) {
      problems.addAll([
        for (final difference in differences)
          Problem('For $name, $difference.', name: name),
      ]);
      continue;
    }
    try {
      final repository = await project.repository(name);
      final (base, _) = await project.buildBase(
        repository,
        name,
        locked.config,
        pin: locked.source,
      );
      TreeId? tree = base;
      for (final slug in locked.patches) {
        final file = PatchFile.read(ctx, name, slug);
        tree = await file?.applyTo(repository, tree!);
        if (tree == null) {
          problems.add(
            Problem(
              file == null
                  ? 'Patch $slug of $name has no file ${patchPath(name, slug)}.'
                  : 'Patch $slug of $name does not apply.',
              name: name,
            ),
          );
          break;
        }
      }
      if (tree == null) {
        continue;
      }
      final disk = await project.diskTree(repository, name);
      if (disk == null) {
        problems.add(
          Problem('$thirdPartyFolder/$name does not exist.', name: name),
        );
      } else if (disk != tree) {
        problems.add(
          Problem(
            '$thirdPartyFolder/$name is not what vendor.lock and its patches '
            'describe.',
            name: name,
            files: await repository.changes(tree, disk),
          ),
        );
      }
    } on VendorFailure catch (e) {
      problems.add(Problem(e.message, name: name));
    }
  }
  for (final name in lock.dependencies.keys) {
    if (!config.dependencies.containsKey(name)) {
      problems.add(
        Problem('$name is vendored and not in vendor.yaml.', name: name),
      );
    }
  }
  return VerifyResult(problems);
}

bool _sameRewrites(Map<String, String> a, Map<String, String> b) =>
    a.length == b.length && a.entries.every((e) => b[e.key] == e.value);
