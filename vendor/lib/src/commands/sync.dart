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

import 'dart:io' show Directory;

import '../context.dart';
import '../exceptions.dart';
import '../project.dart';
import '../result.dart';
import '../root_rewrites.dart';

/// Makes the vendored folders what `vendor.yaml` asks for.
///
/// For every package this:
///  * creates, replaces or deletes its folder in `lib/src/third_party/`,
///  * records the result in `vendor.lock`.
///
/// Afterwards changes to the `import_rewrites` of the root package are
/// applied to the Dart files of the root package.
///
/// Throws [VendorFailure] if:
///  * a folder has changes that `vendor.lock` does not describe, unless
///    [force] is set, in which case they are discarded,
///  * a folder to create exists already,
///  * a package cannot be fetched, or differs from what `vendor.lock` pins.
Future<SyncResult> sync(VendorContext ctx, {bool force = false}) async {
  final project = Project.load(ctx);
  final changes = <PackageChange>[];
  final vendored = {
    ...project.lock.dependencies.keys,
    ...project.config.dependencies.keys,
  };

  for (final name in project.config.dependencies.keys) {
    changes.add(await _syncPackage(project, name, force: force));
  }
  for (final name in project.lock.dependencies.keys.toList()) {
    if (!project.config.dependencies.containsKey(name)) {
      changes.add(await _removePackage(project, name, force: force));
    }
  }

  final rewritten = rewriteRootImports(
    ctx,
    rootPackage: project.root.name,
    applied: project.lock.importRewrites,
    desired: project.config.importRewrites,
    vendored: vendored,
  );
  project.saveLock(
    project.lock.withRoot(
      rootPackage: project.root.name,
      importRewrites: project.config.importRewrites,
    ),
  );
  return SyncResult(packages: changes, rewrittenFiles: rewritten);
}

Future<PackageChange> _syncPackage(
  Project project,
  String name, {
  required bool force,
}) async {
  final ctx = project.ctx;
  final dependency = project.config.dependencies[name]!;
  final locked = project.lock.dependencies[name];
  final repository = await project.repository(name);

  if (locked == null) {
    if (exists(ctx.vendoredFolder(name))) {
      throw VendorFailure(
        ExitCode.data,
        'Cannot vendor ${dependency.package} into $thirdPartyFolder/$name, '
        'which exists and is not in vendor.lock.',
      );
    }
    ctx.log('Vendoring ${dependency.package} into $thirdPartyFolder/$name');
    final (tree, pinned) = await project.buildBase(
      repository,
      name,
      dependency,
    );
    await project.place(repository, name, tree);
    project.saveLock(project.lock.withDependency(name, pinned));
    await project.recordApplied(repository, tree, pinned);
    return PackageAdded(name);
  }

  final applied = await project.appliedTree(repository, name);
  final disk = await project.diskTree(repository, name);
  if (disk != null && disk != applied && !force) {
    throw await _uncapturedEdits(project, name, applied, disk);
  }
  final (tree, pinned) = await project.buildBase(
    repository,
    name,
    dependency,
    pin: project.pinFor(dependency, locked),
  );
  if (tree != disk) {
    ctx.log('Updating $thirdPartyFolder/$name');
    await project.place(repository, name, tree);
  }
  project.saveLock(project.lock.withDependency(name, pinned));
  await project.recordApplied(repository, tree, pinned);
  return tree == disk ? PackageUnchanged(name) : PackageUpdated(name);
}

Future<PackageChange> _removePackage(
  Project project,
  String name, {
  required bool force,
}) async {
  final ctx = project.ctx;
  final repository = await project.repository(name);
  final disk = await project.diskTree(repository, name);
  if (disk != null && !force) {
    final applied = await project.appliedTree(repository, name);
    if (disk != applied) {
      throw await _uncapturedEdits(project, name, applied, disk);
    }
  }
  ctx.log('Removing $thirdPartyFolder/$name');
  if (disk != null) {
    Directory(ctx.vendoredFolder(name)).deleteSync(recursive: true);
  }
  project.saveLock(project.lock.withDependency(name, null));
  Directory(ctx.cacheFolder(name)).deleteSync(recursive: true);
  return PackageRemoved(name);
}

Future<VendorFailure> _uncapturedEdits(
  Project project,
  String name,
  String applied,
  String disk,
) async {
  final repository = await project.repository(name);
  final files = await repository.changes(applied, disk);
  return VendorFailure(
    ExitCode.data,
    '$thirdPartyFolder/$name has changes that vendor.lock does not describe:\n'
    '${files.map((f) => '  $f\n').join()}'
    'Run `dart run vendor sync --force` to discard them. A newer Dart SDK '
    'that formats code differently also causes this.',
  );
}
