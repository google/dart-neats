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
import 'dart:typed_data' show Uint8List;

import 'package:collection/collection.dart' show ListEquality;

import 'context.dart';
import 'model/lock.dart';
import 'model/operation.dart';
import 'patch_file.dart';
import 'project.dart';
import 'store/tree_store.dart';
import 'util/canonical_json.dart';
import 'util/exceptions.dart';

/// Name of the saved stack that is applied to a vendored folder.
const appliedStackName = 'applied';

/// Name of the saved stack that a command built before it stopped on a
/// conflict.
const conflictStackName = 'conflict';

/// Name of the saved stack of the patch [slug] from when it was un-applied:
/// the tree it applied to, then the tree it gave.
String _poppedStackName(String slug) => 'popped/$slug';

/// The trees that make up the contents of a vendored folder.
///
/// The base holds the vendored package as the mechanical step builds it, each
/// patch adds a tree. A stack is a value, adding a patch gives a new stack.
final class Stack {
  /// What [baseTree] was built for, as canonical JSON: the entry in
  /// `vendor.lock` without its patches, and the name of the root package.
  final String baseLabel;

  /// Tree holding the vendored package without patches.
  final TreeId baseTree;

  /// The applied patches, in order.
  final List<StackPatch> patches;

  Stack({
    required this.baseLabel,
    required this.baseTree,
    this.patches = const [],
  });

  /// Creates the stack that [trees] holds: the base first, then a tree for
  /// each patch, labeled with the name of the patch.
  ///
  /// Throws if [trees] is empty.
  factory Stack.fromLabeledTrees(List<LabeledTree> trees) {
    if (trees.isEmpty) {
      throw ArgumentError.value(trees, 'trees', 'A stack has a base');
    }
    return Stack(
      baseLabel: trees.first.label,
      baseTree: trees.first.tree,
      patches: [
        for (var i = 1; i < trees.length; i++)
          StackPatch(
            slug: trees[i].label,
            tree: trees[i].tree,
            parentTree: trees[i - 1].tree,
          ),
      ],
    );
  }

  /// The trees of this stack, as [Stack.fromLabeledTrees] reads them.
  List<LabeledTree> toLabeledTrees() => [
    LabeledTree(baseLabel, baseTree),
    for (final patch in patches) LabeledTree(patch.slug, patch.tree),
  ];

  /// The contents the vendored folder should have.
  TreeId get tipTree => patches.isEmpty ? baseTree : patches.last.tree;

  /// Names of the applied patches, in order.
  List<String> get slugs => [for (final patch in patches) patch.slug];

  /// The stack without its last patch.
  Stack get parent => Stack(
    baseLabel: baseLabel,
    baseTree: baseTree,
    patches: patches.sublist(0, patches.length - 1),
  );

  /// This stack with the patch [slug] on top, giving the tree [tree].
  Stack push(String slug, TreeId tree) => Stack(
    baseLabel: baseLabel,
    baseTree: baseTree,
    patches: [
      ...patches,
      StackPatch(slug: slug, tree: tree, parentTree: tipTree),
    ],
  );
}

/// A patch in a [Stack].
final class StackPatch({
  /// Name of the patch.
  required final String slug,

  /// Tree that the patch gives.
  required final TreeId tree,

  /// Tree that the patch applies to.
  required final TreeId parentTree,
});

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
  final TreeId tree;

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
  /// The stack saved in [store] is used when it was saved for the entry in
  /// `vendor.lock` and no patch file is another patch than the one it has.
  /// Otherwise it is built again: the mechanical step runs for the entry in
  /// `vendor.lock` and the patch files are applied exactly.
  ///
  /// When the patch files do not apply to that, which happens when a newer
  /// SDK formats the package differently, and [force] is set, the stack is
  /// derived from the vendored folder by un-applying the patch files.
  ///
  /// Throws [VendorFailure] if the stack cannot be built.
  Future<Stack> appliedStack(
    TreeStore store,
    String name, {
    bool force = false,
  }) async {
    final locked = lock.dependencies[name]!;
    final cached = await _recordedStack(store, name, locked);
    if (cached != null) {
      return cached;
    }

    final (baseTree, _) = await buildBase(
      store,
      name,
      locked.config,
      pin: locked.source,
      rootPackageName: lock.rootPackage,
    );
    Stack? stack = newStack(
      baseTree,
      locked,
      rootPackageName: lock.rootPackage,
    );
    for (final slug in locked.patches) {
      final tree = await _requireAppliedPatch(
        name,
        slug,
      ).applyTo(store, stack!.tipTree);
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
      stack = stack.push(slug, tree);
    }
    stack ??= await _stackFromFolder(store, name, locked);
    await store.saveStack(appliedStackName, stack.toLabeledTrees());
    return stack;
  }

  /// Returns the stack saved in [store], if it is the one that [locked]
  /// describes and no patch file is another patch than the one it has.
  Future<Stack?> _recordedStack(
    TreeStore store,
    String name,
    LockedDependency locked,
  ) async {
    final saved = await store.loadStack(appliedStackName);
    if (saved.isEmpty) {
      return null;
    }
    final stack = Stack.fromLabeledTrees(saved);
    // After the root package is renamed, `vendor.lock` has the old name
    // until `sync` is done with all packages. A package that it finished
    // before it stopped on a conflict is built for the new name already.
    // Taking that stack is safe: it is a claim about the folder, which is
    // compared with the files on disk.
    final builtFor = [
      _describeBase(locked, lock.rootPackage),
      _describeBase(locked, root.name),
    ];
    if (!builtFor.contains(stack.baseLabel) ||
        jsonEncode(stack.slugs) != jsonEncode(locked.patches)) {
      return null;
    }
    for (final patch in stack.patches) {
      final file = PatchFile.read(ctx, name, patch.slug);
      if (file == null) {
        // No file says that the patch is another one.
        continue;
      }
      final diff = await store.diff(patch.parentTree, patch.tree);
      if (!await _isPatch(store, file, diff, patch)) {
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
    TreeStore store,
    PatchFile file,
    Uint8List diff,
    StackPatch patch,
  ) async =>
      _sameBytes(file.diff, diff) ||
      (_sameBytes(
            withoutBinaryContents(file.diff),
            withoutBinaryContents(diff),
          ) &&
          await file.applyTo(store, patch.parentTree) == patch.tree);

  /// Derives the applied stack from the vendored folder of [name], by
  /// un-applying the patch files from the last to the first.
  Future<Stack> _stackFromFolder(
    TreeStore store,
    String name,
    LockedDependency locked,
  ) async {
    final disk = await diskTree(store, name);
    if (disk == null) {
      throw VendorFailure(
        ExitCode.data,
        '$thirdPartyFolder/$name does not exist, and its patches do not '
        'apply to the package that vendor.lock describes.',
      );
    }
    final trees = [disk];
    for (final slug in locked.patches.reversed) {
      final tree = await _requireAppliedPatch(
        name,
        slug,
      ).unapplyFrom(store, trees.first);
      if (tree == null) {
        throw VendorFailure(
          ExitCode.data,
          'Patch $slug of $name applies neither to the package that '
          'vendor.lock describes nor to $thirdPartyFolder/$name.',
        );
      }
      trees.insert(0, tree);
    }
    var stack = newStack(
      trees.first,
      locked,
      rootPackageName: lock.rootPackage,
    );
    for (final (index, slug) in locked.patches.indexed) {
      stack = stack.push(slug, trees[index + 1]);
    }
    return stack;
  }

  /// Creates a stack without patches from [baseTree], the tree that the
  /// mechanical step gives for [locked] in the root package [rootPackageName].
  Stack newStack(
    TreeId baseTree,
    LockedDependency locked, {
    String? rootPackageName,
  }) => Stack(
    baseLabel: _describeBase(locked, rootPackageName ?? root.name),
    baseTree: baseTree,
  );

  /// Applies the patches [slugs] of [name] on top of [stack], in order.
  ///
  /// A patch that is part of [old], the stack applied so far, or that was
  /// un-applied with `patch pop`, is merged with three ways: what it changed
  /// there is applied to the new stack. The patch file decides what it
  /// changed there, [old] tells what the file was written against. Other
  /// patches must apply exactly.
  ///
  /// Throws [VendorFailure] if a patch has no file, or cannot be merged and
  /// does not apply exactly.
  Future<StackOutcome> applyPatches(
    TreeStore store,
    String name,
    Stack stack,
    List<String> slugs, {
    Stack? old,
  }) async {
    for (final (index, slug) in slugs.indexed) {
      final file = _requirePatch(name, slug);
      var source =
          await _oldPatch(store, old, slug, file) ??
          await _poppedPatch(store, slug, file);
      var tree = source == null
          ? await file.applyTo(store, stack.tipTree)
          : null;
      if (source == null && tree == null && old != null) {
        // The patch may apply to the old stack, which gives a change to merge.
        final onOld = await file.applyTo(store, old.tipTree);
        if (onOld != null) {
          source = StackPatch(slug: slug, tree: onOld, parentTree: old.tipTree);
        }
      }
      if (source != null) {
        final merge = await store.merge(
          base: source.parentTree,
          changed: source.tree,
          onto: stack.tipTree,
          label: slug,
        );
        switch (merge) {
          case MergeConflict(:final files):
            return StackConflict(
              stack,
              slug: slug,
              tree: merge.tree,
              files: files,
              remaining: slugs.sublist(index + 1),
            );
          case MergeSuccess():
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
      stack = stack.push(slug, tree);
    }
    return StackBuilt(stack);
  }

  /// Returns what [file], the file of the patch [slug], changes in [old]:
  ///  * the patch [slug] of [old], if [file] is that patch,
  ///  * what [file] gives for the tree that the patch [slug] of [old]
  ///    applied to, if it applies to that tree exactly.
  ///
  /// Returns `null` if [old] is `null` or has no patch [slug], or [file] is
  /// neither.
  Future<StackPatch?> _oldPatch(
    TreeStore store,
    Stack? old,
    String slug,
    PatchFile file,
  ) async {
    final previous = old?.patches
        .where((patch) => patch.slug == slug)
        .firstOrNull;
    if (previous == null) {
      return null;
    }
    final diff = await store.diff(previous.parentTree, previous.tree);
    if (await _isPatch(store, file, diff, previous)) {
      return previous;
    }
    // The file was edited since the stack was applied.
    final tree = await file.applyTo(store, previous.parentTree);
    if (tree == null) {
      return null;
    }
    return StackPatch(slug: slug, tree: tree, parentTree: previous.parentTree);
  }

  /// Saves [patch], which is being un-applied, in [store]: what it changed
  /// allows merging it when it is applied again.
  Future<void> savePoppedPatch(TreeStore store, StackPatch patch) =>
      store.saveStack(_poppedStackName(patch.slug), [
        LabeledTree('parent', patch.parentTree),
        LabeledTree(patch.slug, patch.tree),
      ]);

  /// Returns the patch [slug] from when it was un-applied, if that is still
  /// what [file] says.
  Future<StackPatch?> _poppedPatch(
    TreeStore store,
    String slug,
    PatchFile file,
  ) async {
    final saved = await store.loadStack(_poppedStackName(slug));
    if (saved.isEmpty) {
      return null;
    }
    final [parent, popped] = saved;
    final patch = StackPatch(
      slug: slug,
      tree: popped.tree,
      parentTree: parent.tree,
    );
    final diff = await store.diff(patch.parentTree, patch.tree);
    return await _isPatch(store, file, diff, patch) ? patch : null;
  }

  /// Makes [stack] what is applied to the vendored folder of [name].
  ///
  /// This replaces the folder unless [disk], the tree of its files, is the
  /// tree of the stack already. The file of every patch in the stack is
  /// rewritten to apply exactly to the patch below it, keeping its
  /// description, unless it is that patch already. The entry [locked] is
  /// written to `vendor.lock` with the patches of the stack.
  Future<void> finishStack(
    TreeStore store,
    String name,
    Stack stack,
    LockedDependency locked, {
    required TreeId? disk,
  }) async {
    if (stack.tipTree != disk) {
      await place(store, name, stack.tipTree);
    }
    for (final patch in stack.patches) {
      final diff = await store.diff(patch.parentTree, patch.tree);
      final file = PatchFile.read(ctx, name, patch.slug);
      if (file == null || !await _isPatch(store, file, diff, patch)) {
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
      await store.deleteStack(_poppedStackName(patch.slug));
    }
    saveLock(lock.withDependency(name, locked.withPatches(stack.slugs)));
    await store.saveStack(appliedStackName, stack.toLabeledTrees());
  }

  /// Leaves the files of [conflict] in the vendored folder of [name] for the
  /// user to resolve, and records that [command] is to be continued from the
  /// stack built so far.
  Future<void> stopOnConflict(
    TreeStore store,
    String name,
    StackConflict conflict,
    LockedDependency locked, {
    required String command,
  }) async {
    await place(store, name, conflict.tree);
    await store.saveStack(conflictStackName, conflict.stack.toLabeledTrees());
    Operation(
      command: command,
      name: name,
      locked: locked.toJson()..remove('patches'),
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

  /// Reads the file of the patch [slug], which is needed to build the stack
  /// that `vendor.lock` says is applied to the folder of [name].
  PatchFile _requireAppliedPatch(String name, String slug) =>
      PatchFile.read(ctx, name, slug) ??
      (throw VendorFailure(
        ExitCode.config,
        'Patch $slug of $name is applied according to vendor.lock and has no '
        'file ${patchPath(name, slug)}. Restore the file, for example from '
        'version control.',
      ));

  /// Identifies what the base of a stack was built for.
  String _describeBase(LockedDependency locked, String rootPackageName) =>
      canonicalJsonString({
        'root_package': rootPackageName,
        ...locked.toJson()..remove('patches'),
      });
}

/// Whether [a] and [b] have the same bytes.
bool _sameBytes(List<int> a, List<int> b) =>
    const ListEquality<int>().equals(a, b);
