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
import '../model/result.dart';
import '../patch_file.dart';
import '../project.dart';
import '../rewrite/root_rewrites.dart';
import '../stack.dart';
import '../store/tree_store.dart';
import '../util/exceptions.dart';

/// Makes the vendored folders what `vendor.yaml` asks for.
///
/// For every package this:
///  * creates, replaces or deletes its folder in `lib/src/third_party/`,
///  * applies the patches listed in `vendor.yaml`, merging them when the
///    package below them has changed,
///  * rewrites the patch files to apply exactly,
///  * records the result in `vendor.lock`.
///
/// Afterwards changes to the `import_rewrites` of the root package are
/// applied to the Dart files of the root package.
///
/// The packages named in [repin] are fetched again and pinned to what their
/// source is now, which moves a git source to the commit of its ref.
///
/// When a patch has conflicts, the vendored folder is left with conflict
/// markers and the result has a [SyncResult.conflict]. Packages after it and
/// the root package are synced by `vendor continue`.
///
/// Throws [VendorFailure] if:
///  * a folder has changes that are not in a patch, unless [force] is set, in
///    which case they are discarded,
///  * a folder to create exists already,
///  * a package cannot be fetched, or differs from what `vendor.lock` pins,
///  * a command that stopped on a conflict has not been continued or aborted.
Future<SyncResult> sync(
  VendorContext ctx, {
  bool force = false,
  Set<String> repin = const {},
}) async {
  final project = Project.load(ctx);
  final changes = <PackageChange>[];
  final vendored = {
    ...project.lock.dependencies.keys,
    ...project.config.dependencies.keys,
  };

  for (final name in project.config.dependencies.keys) {
    final (change, conflict) = await _syncPackage(
      project,
      name,
      force: force,
      repin: repin.contains(name),
    );
    if (conflict != null) {
      return SyncResult(
        packages: changes,
        rewrittenFiles: const [],
        conflict: conflict,
      );
    }
    changes.add(change);
  }
  for (final name in project.lock.dependencies.keys.toList()) {
    if (!project.config.dependencies.containsKey(name)) {
      changes.add(await _removePackage(project, name, force: force));
    }
  }

  final rewritten = rewriteRootImports(
    ctx,
    rootPackageName: project.root.name,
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

Future<(PackageChange, Conflict?)> _syncPackage(
  Project project,
  String name, {
  required bool force,
  required bool repin,
}) async {
  final ctx = project.ctx;
  final dependency = project.config.dependencies[name]!;
  final locked = project.lock.dependencies[name];
  final store = await project.store(name);

  Stack? old;
  TreeId? disk;
  if (locked == null) {
    if (exists(ctx.vendoredFolder(name))) {
      throw VendorFailure(
        ExitCode.data,
        'Cannot vendor ${dependency.package} into $thirdPartyFolder/$name, '
        'which exists and is not in vendor.lock.',
      );
    }
    ctx.log('Vendoring ${dependency.package} into $thirdPartyFolder/$name');
  } else {
    old = await project.appliedStack(store, name, force: force);
    disk = await project.diskTree(store, name);
    if (disk != null && disk != old.tipTree && !force) {
      throw await uncapturedChanges(project, name, old.tipTree, disk);
    }
  }

  final (baseTree, pinned) = await project.buildBase(
    store,
    name,
    dependency,
    pin: repin ? null : project.pinFor(dependency, locked),
  );
  final outcome = await project.applyPatches(
    store,
    name,
    project.newStack(baseTree, pinned),
    dependency.patches,
    old: old,
  );
  switch (outcome) {
    case StackConflict(:final slug, :final files):
      await project.stopOnConflict(
        store,
        name,
        outcome,
        pinned,
        command: 'sync',
      );
      return (
        PackageUpdated(name),
        Conflict(name: name, patch: slug, files: files),
      );
    case StackBuilt(:final stack):
      if (locked != null && stack.tipTree != disk) {
        ctx.log('Updating $thirdPartyFolder/$name');
      }
      await project.finishStack(store, name, stack, pinned, disk: disk);
      return (
        switch (locked) {
          null => PackageAdded(name),
          _ when stack.tipTree == disk => PackageUnchanged(name),
          _ => PackageUpdated(name),
        },
        null,
      );
  }
}

Future<PackageChange> _removePackage(
  Project project,
  String name, {
  required bool force,
}) async {
  final ctx = project.ctx;
  final store = await project.store(name);
  final disk = await project.diskTree(store, name);
  if (disk != null && !force) {
    final applied = await project.appliedStack(store, name);
    if (disk != applied.tipTree) {
      throw await uncapturedChanges(project, name, applied.tipTree, disk);
    }
  }
  ctx.log('Removing $thirdPartyFolder/$name');
  if (disk != null) {
    Directory(ctx.vendoredFolder(name)).deleteSync(recursive: true);
  }
  deletePatchFiles(ctx, name);
  project.saveLock(project.lock.withDependency(name, null));
  Directory(ctx.cacheFolder(name)).deleteSync(recursive: true);
  final git = Directory(ctx.gitFolder(name));
  if (git.existsSync()) {
    git.deleteSync(recursive: true);
  }
  return PackageRemoved(name);
}

/// Describes the files of the vendored folder of [name] that differ between
/// the tree [applied] of its patch stack and the tree [disk] of the folder.
Future<VendorFailure> uncapturedChanges(
  Project project,
  String name,
  TreeId applied,
  TreeId disk,
) async {
  final store = await project.store(name);
  final files = await store.changes(applied, disk);
  return VendorFailure(
    ExitCode.data,
    '$thirdPartyFolder/$name has changes that are not in a patch:\n'
    '${files.map((f) => '  $f\n').join()}'
    'Capture them with `dart run vendor patch new $name <slug>` or '
    '`dart run vendor patch fixup $name`, or discard them with '
    '`dart run vendor sync --force`.',
  );
}
