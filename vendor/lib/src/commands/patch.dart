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

import '../config_editor.dart';
import '../context.dart';
import '../model/config.dart';
import '../model/lock.dart';
import '../model/operation.dart';
import '../model/result.dart';
import '../patch_file.dart';
import '../project.dart';
import '../repository.dart';
import '../stack.dart';
import '../util/exceptions.dart';
import 'sync.dart' show uncapturedChanges;

/// Captures the changes in the vendored folder [name] that are not in a patch
/// as the new patch [slug].
///
/// The patch goes after the last applied patch, in `vendor.yaml` and in the
/// stack. Its file starts with [description], when given.
///
/// Throws [VendorFailure] if:
///  * [slug] is not a valid name or is taken,
///  * a line of [description] starts with `diff --git `,
///  * the folder has no changes to capture.
Future<PatchResult> patchNew(
  VendorContext ctx,
  String name,
  String slug, {
  String? description,
}) async {
  final package = await _VendoredPackage.open(ctx, name);
  if (!isValidSlug(slug)) {
    throw VendorFailure(
      ExitCode.usage,
      '"$slug" cannot be the name of a patch, use lowercase letters, digits, '
      '"-" and "_".',
    );
  }
  final text = description?.trim() ?? '';
  if (!isValidDescription(text)) {
    throw VendorFailure(
      ExitCode.usage,
      'A line of the description cannot start with "diff --git ", which is '
      'where the diff of a patch file starts.',
    );
  }
  if (package.dependency.patches.contains(slug) ||
      PatchFile.read(ctx, name, slug) != null) {
    throw VendorFailure(
      ExitCode.usage,
      '$name has a patch named $slug already.',
    );
  }
  if (package.disk == package.stack.tipTree) {
    throw VendorFailure(
      ExitCode.data,
      '$thirdPartyFolder/$name has no changes to capture.',
    );
  }

  final project = package.project;
  final stack = await project.pushPatch(
    package.repository,
    package.stack,
    slug,
    package.disk,
  );
  PatchFile(description: text, diff: '').write(ctx, name, slug);
  ConfigEditor.read(ctx)
    ..insertPatch(name, package.locked.patches.length, slug)
    ..save();
  await project.finishStack(
    package.repository,
    name,
    stack,
    package.locked,
    disk: package.disk,
  );
  return PatchResult(name: name, applied: stack.slugs);
}

/// Folds the changes in the vendored folder [name] that are not in a patch
/// into the last applied patch.
///
/// Throws [VendorFailure] if no patch is applied or the folder has no changes
/// to capture.
Future<PatchResult> patchFixup(VendorContext ctx, String name) async {
  final package = await _VendoredPackage.open(ctx, name);
  final last = package.lastApplied;
  if (package.disk == package.stack.tipTree) {
    throw VendorFailure(
      ExitCode.data,
      '$thirdPartyFolder/$name has no changes to capture.',
    );
  }
  final stack = await package.project.pushPatch(
    package.repository,
    package.stack.parent,
    last.slug,
    package.disk,
  );
  await package.project.finishStack(
    package.repository,
    name,
    stack,
    package.locked,
    disk: package.disk,
  );
  return PatchResult(name: name, applied: stack.slugs);
}

/// Lists the patches that `vendor.yaml` has for the vendored folder [name], in
/// order, each with whether it is applied.
///
/// Throws [VendorFailure] if [name] is not in `vendor.yaml`.
Future<PatchListResult> patchList(VendorContext ctx, String name) async {
  final project = Project.load(ctx, duringOperation: true);
  if (!project.config.dependencies.containsKey(name)) {
    throw VendorFailure(ExitCode.usage, '$name is not in vendor.yaml.');
  }
  return PatchListResult(name: name, patches: listedPatches(project, name));
}

/// The patches that `vendor.yaml` lists for the vendored folder [name] of
/// [project], in order. None if it does not have the folder.
List<ListedPatch> listedPatches(Project project, String name) {
  final ctx = project.ctx;
  // A command that stopped on a conflict has applied patches that
  // vendor.lock does not have yet.
  final operation = switch (Operation.read(ctx)) {
    final operation? when operation.name == name => operation,
    _ => null,
  };
  final applied =
      operation?.applied ??
      project.lock.dependencies[name]?.patches ??
      const <String>[];
  return [
    for (final slug
        in project.config.dependencies[name]?.patches ?? const <String>[])
      ListedPatch(
        slug: slug,
        state: slug == operation?.conflict
            ? PatchState.conflict
            : applied.contains(slug)
            ? PatchState.applied
            : PatchState.unapplied,
        summary:
            PatchFile.read(ctx, name, slug)?.description.split('\n').first ??
            '',
      ),
  ];
}

/// Un-applies the last applied patch of the vendored folder [name].
///
/// The patch stays in `vendor.yaml`, `vendor.lock` records that it is not
/// applied.
///
/// Throws [VendorFailure] if no patch is applied, or the folder has changes
/// that are not in a patch.
Future<PatchResult> patchPop(VendorContext ctx, String name) async {
  final package = await _VendoredPackage.open(ctx, name);
  final last = package.lastApplied;
  await package.requireClean();
  // The commit allows merging the patch when it is applied again.
  await package.repository.updateRef(poppedRef(last.slug), last.commit);
  final stack = package.stack.parent;
  await package.project.finishStack(
    package.repository,
    name,
    stack,
    package.locked,
    disk: package.disk,
  );
  return PatchResult(name: name, applied: stack.slugs);
}

/// Applies the next patch that `vendor.yaml` lists for the vendored folder
/// [name].
///
/// When the patch has conflicts, the folder is left with conflict markers and
/// the result has a [PatchResult.conflict].
///
/// Throws [VendorFailure] if all patches are applied, or the folder has
/// changes that are not in a patch.
Future<PatchResult> patchPush(VendorContext ctx, String name) async {
  final package = await _VendoredPackage.open(ctx, name);
  final applied = package.locked.patches.length;
  if (applied == package.dependency.patches.length) {
    throw VendorFailure(ExitCode.data, 'All patches of $name are applied.');
  }
  await package.requireClean();
  final outcome = await package.project.applyPatches(
    package.repository,
    name,
    package.stack,
    [package.dependency.patches[applied]],
  );
  return await finishPatches(
    package.project,
    package.repository,
    name,
    outcome,
    package.locked,
    disk: package.disk,
  );
}

/// Completes `patch push` for [outcome], or stops on its conflict.
Future<PatchResult> finishPatches(
  Project project,
  Repository repository,
  String name,
  StackOutcome outcome,
  LockedDependency locked, {
  required String? disk,
}) async {
  switch (outcome) {
    case StackConflict(:final stack, :final slug, :final files):
      await project.stopOnConflict(
        repository,
        name,
        outcome,
        locked,
        command: 'push',
      );
      return PatchResult(
        name: name,
        applied: stack.slugs,
        conflict: Conflict(name: name, patch: slug, files: files),
      );
    case StackBuilt(:final stack):
      await project.finishStack(repository, name, stack, locked, disk: disk);
      return PatchResult(name: name, applied: stack.slugs);
  }
}

/// A vendored package that the patch commands can work on.
final class _VendoredPackage {
  final Project project;
  final String name;
  final VendoredDependency dependency;
  final LockedDependency locked;
  final Repository repository;

  /// The applied stack.
  final Stack stack;

  /// Tree of the files in the vendored folder.
  final String disk;

  _VendoredPackage._(
    this.project,
    this.name,
    this.dependency,
    this.locked,
    this.repository,
    this.stack,
    this.disk,
  );

  /// Opens the vendored package [name] in the root package of [ctx].
  ///
  /// Throws [VendorFailure] if the package is not vendored, or `vendor.yaml`
  /// asks for something that `vendor sync` has not applied yet, other than
  /// patches after the applied ones.
  static Future<_VendoredPackage> open(VendorContext ctx, String name) async {
    final project = Project.load(ctx);
    final dependency = project.config.dependencies[name];
    final locked = project.lock.dependencies[name];
    if (dependency == null) {
      throw VendorFailure(ExitCode.usage, '$name is not in vendor.yaml.');
    }
    final applied = locked?.patches.length ?? 0;
    if (locked == null ||
        !locked.hasSameBase(dependency) ||
        dependency.patches.length < applied ||
        dependency.patches.take(applied).join('\n') !=
            locked.patches.join('\n')) {
      throw VendorFailure(
        ExitCode.data,
        'The entry of $name in vendor.yaml has not been applied, run '
        '`dart run vendor sync` first.',
      );
    }
    final repository = await project.repository(name);
    final stack = await project.appliedStack(repository, name);
    final disk = await project.diskTree(repository, name);
    if (disk == null) {
      throw VendorFailure(
        ExitCode.data,
        '$thirdPartyFolder/$name does not exist, run `dart run vendor sync`.',
      );
    }
    return _VendoredPackage._(
      project,
      name,
      dependency,
      locked,
      repository,
      stack,
      disk,
    );
  }

  /// The last applied patch.
  ///
  /// Throws [VendorFailure] if no patch is applied.
  StackPatch get lastApplied => stack.patches.isEmpty
      ? throw VendorFailure(ExitCode.data, 'No patch of $name is applied.')
      : stack.patches.last;

  /// Throws [VendorFailure] if the folder has changes that are not in a patch.
  Future<void> requireClean() async {
    if (disk != stack.tipTree) {
      throw await uncapturedChanges(project, name, stack.tipTree, disk);
    }
  }
}
