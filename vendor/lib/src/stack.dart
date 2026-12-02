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

import 'dart:convert' show jsonEncode;

import 'context.dart';
import 'exceptions.dart';
import 'git.dart';
import 'lock.dart';
import 'operation.dart';
import 'patch_file.dart';
import 'project.dart';

/// Ref of the last commit of the stack that is applied to a vendored folder.
const appliedRef = 'refs/vendor/applied';

/// Ref of the commit of the patch [slug] from when it was un-applied.
String poppedRef(String slug) => 'refs/vendor/popped/$slug';

/// The commits that make up the contents of a vendored folder.
///
/// The first commit holds the vendored package as the mechanical step builds
/// it, each patch adds a commit. A stack is a value, adding a patch gives a
/// new stack.
final class Stack {
  /// Commit holding the vendored package without patches.
  final String base;

  /// Tree of [base].
  final String baseTree;

  /// The applied patches, in order.
  final List<StackPatch> patches;

  Stack({required this.base, required this.baseTree, this.patches = const []});

  /// Last commit of the stack.
  String get tip => patches.isEmpty ? base : patches.last.commit;

  /// Tree of [tip], the contents the vendored folder should have.
  String get tipTree => patches.isEmpty ? baseTree : patches.last.tree;

  /// Names of the applied patches, in order.
  List<String> get slugs => [for (final patch in patches) patch.slug];

  /// The stack without its last patch.
  Stack get parent => Stack(
    base: base,
    baseTree: baseTree,
    patches: patches.sublist(0, patches.length - 1),
  );
}

/// A patch in a [Stack].
final class StackPatch {
  /// Name of the patch.
  final String slug;

  /// Commit whose difference to its parent is the patch.
  final String commit;

  /// Tree of [commit].
  final String tree;

  /// Tree of the parent of [commit], what the patch applies to.
  final String parentTree;

  StackPatch({
    required this.slug,
    required this.commit,
    required this.tree,
    required this.parentTree,
  });
}

/// Outcome of applying patches to a [Stack].
sealed class StackOutcome {
  /// The stack with the patches that applied.
  final Stack stack;

  StackOutcome(this.stack);
}

/// All patches applied.
final class StackBuilt extends StackOutcome {
  StackBuilt(super.stack);
}

/// A patch did not apply.
final class StackConflict extends StackOutcome {
  /// Name of the patch that did not apply.
  final String slug;

  /// Tree of the attempt, with conflict markers in [files].
  final String tree;

  /// Files with conflicts, relative to the vendored folder.
  final List<String> files;

  /// Names of the patches that are still to be applied after [slug].
  final List<String> remaining;

  StackConflict(
    super.stack, {
    required this.slug,
    required this.tree,
    required this.files,
    required this.remaining,
  });
}

/// The patch stacks of the vendored packages of a [Project].
extension ProjectStacks on Project {
  /// Returns the stack that `vendor.lock` says is applied to the folder of
  /// [name].
  ///
  /// The stack in [repository] is used when it was recorded for the entry in
  /// `vendor.lock` and for the patch files as they are now. Otherwise it is
  /// built again: the mechanical step runs for the entry in `vendor.lock` and
  /// the patch files are applied exactly.
  ///
  /// When the patch files do not apply to that, which happens when a newer
  /// SDK formats the package differently, and [force] is set, the stack is
  /// derived from the vendored folder by un-applying the patch files.
  ///
  /// Throws [VendorFailure] if the stack cannot be built.
  Future<Stack> appliedStack(
    Repository repository,
    String name, {
    bool force = false,
  }) async {
    final locked = lock.dependencies[name]!;
    final cached = await _recordedStack(repository, name, locked);
    if (cached != null) {
      return cached;
    }

    final (baseTree, _) = await buildBase(
      repository,
      name,
      locked.config,
      pin: locked.source,
      rootPackage: lock.rootPackage,
    );
    Stack? stack = await newStack(
      repository,
      baseTree,
      locked,
      rootPackage: lock.rootPackage,
    );
    for (final slug in locked.patches) {
      final tree = await _requirePatch(
        name,
        slug,
      ).applyTo(repository, stack!.tipTree);
      if (tree == null) {
        if (!force) {
          throw VendorFailure(
            ExitCode.data,
            'Patch $slug of $name does not apply to the package that '
            'vendor.lock describes. A newer Dart SDK that formats code '
            'differently causes this. Run `dart run vendor sync --force` to '
            'apply the patches again, changes in $thirdPartyFolder/$name '
            'that are not in a patch are lost.',
          );
        }
        stack = null;
        break;
      }
      stack = await pushPatch(repository, stack, slug, tree);
    }
    stack ??= await _stackFromFolder(repository, name, locked);
    await repository.updateRef(appliedRef, stack.tip);
    return stack;
  }

  /// Returns the stack recorded in [repository], if it is the one that
  /// [locked] and the patch files describe.
  Future<Stack?> _recordedStack(
    Repository repository,
    String name,
    LockedDependency locked,
  ) async {
    final tip = await repository.resolve(appliedRef);
    if (tip == null) {
      return null;
    }
    final stack = await readStack(repository, tip);
    final base = (await repository.messageOf(stack.base)).trim();
    if (base != _describeBase(locked, lock.rootPackage) ||
        jsonEncode(stack.slugs) != jsonEncode(locked.patches)) {
      return null;
    }
    for (final patch in stack.patches) {
      final file = PatchFile.read(ctx, name, patch.slug);
      if (file == null ||
          !await _isPatch(
            repository,
            file,
            await repository.diff(patch.parentTree, patch.tree),
            patch,
          )) {
        return null;
      }
    }
    return stack;
  }

  /// Whether [file] is the patch [patch], whose `git diff` output is [diff].
  ///
  /// It is when it has that output. The output is not the same everywhere
  /// for the contents of binary files, so a file that differs in nothing else
  /// is the patch when it applies and gives the tree of [patch].
  Future<bool> _isPatch(
    Repository repository,
    PatchFile file,
    String diff,
    StackPatch patch,
  ) async =>
      file.diff == diff ||
      (withoutBinaryContents(file.diff) == withoutBinaryContents(diff) &&
          await file.applyTo(repository, patch.parentTree) == patch.tree);

  /// Derives the applied stack from the vendored folder of [name], by
  /// un-applying the patch files from the last to the first.
  Future<Stack> _stackFromFolder(
    Repository repository,
    String name,
    LockedDependency locked,
  ) async {
    final disk = await diskTree(repository, name);
    if (disk == null) {
      throw VendorFailure(
        ExitCode.data,
        '$thirdPartyFolder/$name does not exist, and its patches do not '
        'apply to the package that vendor.lock describes.',
      );
    }
    final trees = [disk];
    for (final slug in locked.patches.reversed) {
      final tree = await _requirePatch(
        name,
        slug,
      ).applyTo(repository, trees.first, reverse: true);
      if (tree == null) {
        throw VendorFailure(
          ExitCode.data,
          'Patch $slug of $name applies neither to the package that '
          'vendor.lock describes nor to $thirdPartyFolder/$name.',
        );
      }
      trees.insert(0, tree);
    }
    var stack = await newStack(
      repository,
      trees.first,
      locked,
      rootPackage: lock.rootPackage,
    );
    for (final (index, slug) in locked.patches.indexed) {
      stack = await pushPatch(repository, stack, slug, trees[index + 1]);
    }
    return stack;
  }

  /// Creates a stack without patches from [baseTree], the tree that the
  /// mechanical step gives for [locked] in the root package [rootPackage].
  Future<Stack> newStack(
    Repository repository,
    String baseTree,
    LockedDependency locked, {
    String? rootPackage,
  }) async => Stack(
    base: await repository.commit(
      baseTree,
      message: _describeBase(locked, rootPackage ?? root.name),
    ),
    baseTree: baseTree,
  );

  /// Returns [stack] with the patch [slug] on top, giving the tree [tree].
  Future<Stack> pushPatch(
    Repository repository,
    Stack stack,
    String slug,
    String tree,
  ) async => Stack(
    base: stack.base,
    baseTree: stack.baseTree,
    patches: [
      ...stack.patches,
      StackPatch(
        slug: slug,
        commit: await repository.commit(
          tree,
          parents: [stack.tip],
          message: slug,
        ),
        tree: tree,
        parentTree: stack.tipTree,
      ),
    ],
  );

  /// Reads the stack that ends in the commit [tip] from [repository].
  Future<Stack> readStack(Repository repository, String tip) async {
    final history = await repository.history(tip);
    return Stack(
      base: history.first.commit,
      baseTree: history.first.tree,
      patches: [
        for (var i = 1; i < history.length; i++)
          StackPatch(
            slug: history[i].subject,
            commit: history[i].commit,
            tree: history[i].tree,
            parentTree: history[i - 1].tree,
          ),
      ],
    );
  }

  /// Applies the patches [slugs] of [name] on top of [stack], in order.
  ///
  /// A patch that is part of [old], the stack applied so far, or that was
  /// un-applied with `patch pop`, is merged with three ways: what it changed
  /// there is applied to the new stack. Other patches must apply exactly.
  ///
  /// Throws [VendorFailure] if a patch has no file, or cannot be merged and
  /// does not apply exactly.
  Future<StackOutcome> applyPatches(
    Repository repository,
    String name,
    Stack stack,
    List<String> slugs, {
    Stack? old,
  }) async {
    for (final (index, slug) in slugs.indexed) {
      final file = _requirePatch(name, slug);
      var source =
          old?.patches.where((patch) => patch.slug == slug).firstOrNull ??
          await _poppedPatch(repository, slug, file);
      var tree = source == null
          ? await file.applyTo(repository, stack.tipTree)
          : null;
      if (source == null && tree == null && old != null) {
        // The patch may apply to the old stack, which gives a commit to merge.
        final onOld = await file.applyTo(repository, old.tipTree);
        if (onOld != null) {
          source = (await pushPatch(repository, old, slug, onOld)).patches.last;
        }
      }
      if (source != null) {
        if (source.parentTree == stack.tipTree) {
          tree = source.tree;
        } else {
          final merge = await repository.cherryPick(
            source.commit,
            onto: stack.tip,
          );
          if (merge.conflicts.isNotEmpty) {
            return StackConflict(
              stack,
              slug: slug,
              tree: merge.tree,
              files: merge.conflicts,
              remaining: slugs.sublist(index + 1),
            );
          }
          tree = merge.tree;
        }
      }
      if (tree == null) {
        throw VendorFailure(
          ExitCode.data,
          'Patch $slug does not apply to $thirdPartyFolder/$name. Edit '
          '${patchPath(name, slug)} or remove the patch from vendor.yaml.',
        );
      }
      stack = await pushPatch(repository, stack, slug, tree);
    }
    return StackBuilt(stack);
  }

  /// Returns the commit of the patch [slug] from when it was un-applied, if
  /// that is still what [file] says.
  Future<StackPatch?> _poppedPatch(
    Repository repository,
    String slug,
    PatchFile file,
  ) async {
    final commit = await repository.resolve(poppedRef(slug));
    if (commit == null) {
      return null;
    }
    final patch = StackPatch(
      slug: slug,
      commit: commit,
      tree: await repository.treeOf(commit),
      parentTree: await repository.treeOf('$commit^'),
    );
    final diff = await repository.diff(patch.parentTree, patch.tree);
    return await _isPatch(repository, file, diff, patch) ? patch : null;
  }

  /// Makes [stack] what is applied to the vendored folder of [name].
  ///
  /// This replaces the folder unless [disk], the tree of its files, is the
  /// tree of the stack already. The file of every patch in the stack is
  /// rewritten to apply exactly to the patch below it, keeping its
  /// description, unless it is that patch already. The entry [locked] is
  /// written to `vendor.lock` with the patches of the stack.
  Future<void> finishStack(
    Repository repository,
    String name,
    Stack stack,
    LockedDependency locked, {
    required String? disk,
  }) async {
    if (stack.tipTree != disk) {
      await place(repository, name, stack.tipTree);
    }
    for (final patch in stack.patches) {
      final diff = await repository.diff(patch.parentTree, patch.tree);
      final file = PatchFile.read(ctx, name, patch.slug);
      if (file == null || !await _isPatch(repository, file, diff, patch)) {
        PatchFile(
          description: file?.description ?? '',
          diff: diff,
        ).write(ctx, name, patch.slug);
      }
      if (diff.isEmpty) {
        ctx.warning(
          'Patch ${patch.slug} of $name changes nothing. If the change is '
          'part of the package now, remove the patch from vendor.yaml.',
        );
      }
      await repository.deleteRef(poppedRef(patch.slug));
    }
    saveLock(lock.withDependency(name, locked.withPatches(stack.slugs)));
    await repository.updateRef(appliedRef, stack.tip);
  }

  /// Leaves the files of [conflict] in the vendored folder of [name] for the
  /// user to resolve, and records that [command] is to be continued.
  Future<void> stopOnConflict(
    Repository repository,
    String name,
    StackConflict conflict,
    LockedDependency locked, {
    required String command,
  }) async {
    await place(repository, name, conflict.tree);
    Operation(
      command: command,
      name: name,
      locked: locked.toJson()..remove('patches'),
      tip: conflict.stack.tip,
      applied: conflict.stack.slugs,
      conflict: conflict.slug,
      files: conflict.files,
      remaining: conflict.remaining,
    ).save(ctx);
  }

  PatchFile _requirePatch(String name, String slug) =>
      PatchFile.read(ctx, name, slug) ??
      (throw VendorFailure(
        ExitCode.config,
        'Patch $slug of $name has no file ${patchPath(name, slug)}.',
      ));

  /// Identifies what the first commit of a stack was built for.
  String _describeBase(LockedDependency locked, String rootPackage) =>
      jsonEncode({
        'root_package': rootPackage,
        ...locked.toJson()..remove('patches'),
      });
}
