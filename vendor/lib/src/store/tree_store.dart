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

import 'dart:convert' show jsonDecode, jsonEncode;
import 'dart:io' show Directory;
import 'dart:typed_data' show Uint8List;

import 'package:path/path.dart' as p;

import '../context.dart';
import '../model/result.dart' show FileChange;
import '../source/git.dart';
import '../source/model.dart' show UnsupportedEntry;
import '../util/byte_string.dart';
import '../util/canonical_json.dart';
import '../util/exceptions.dart';
import 'git_repository.dart';

export 'git_repository.dart' show TreeId;

/// Snapshots of the folder of one vendored package.
///
/// A snapshot is a tree: the files of a folder, byte for byte. Folders with
/// equal files have the same [TreeId], whatever the modes of the files.
///
/// The trees are kept in a scratch git repository in
/// `.dart_tool/vendor/cache/<name>/`.
final class TreeStore {
  final VendorContext _ctx;
  final GitRepository _repository;

  TreeStore._(this._ctx, this._repository);

  /// Opens the store of the vendored package [name], creating it when
  /// missing.
  static Future<TreeStore> open(VendorContext ctx, String name) async =>
      TreeStore._(
        ctx,
        await GitRepository.open(
          Git(
            ctx.environment,
            emptyFile: ctx.resolve('.dart_tool/vendor/gitconfig'),
          ),
          ctx.cacheFolder(name),
        ),
      );

  /// Stores the files in [folder] as a tree, byte for byte.
  Future<TreeId> importFolder(String folder) => _repository.importTree(folder);

  /// Writes the files of [tree] into [folder], which is created when missing.
  Future<void> exportTree(TreeId tree, String folder) =>
      _repository.exportTree(tree, folder);

  /// Returns the contents of the file at [path] in [tree], or `null` if there
  /// is no such file.
  ///
  /// The [path] is relative to the root of the tree, with `/` as separator.
  Future<Uint8List?> readFile(TreeId tree, String path) async {
    final contents = await _repository.readFile(tree, path, binary: true);
    if (contents == null) {
      return null;
    }
    return bytesOf(contents);
  }

  /// Lists the entries of [tree] that are not files:
  ///  * symbolic links,
  ///  * submodules, which are folders holding a git repository.
  Future<List<UnsupportedEntry>> unsupportedEntries(TreeId tree) async => [
    for (final entry in (await _repository.entries(tree, recursive: true))!)
      if (!entry.isFile)
        UnsupportedEntry(
          entry.path,
          entry.isLink ? 'symbolic link' : 'submodule',
        ),
  ];

  /// Returns the tree that [slot] holds for [key], building it when missing.
  ///
  /// A slot holds one tree, with the key it was built for. When [slot] holds
  /// no tree, or one for another key, [build] is called with an empty
  /// temporary folder. The files it leaves there become the tree of [slot].
  ///
  /// The [key] is a JSON value without floating point numbers. Two keys are
  /// the same when they have the same canonical JSON, so the order of the
  /// keys of a map does not matter.
  ///
  /// Throws if:
  ///  * [slot] is not made of `[a-z0-9_-]+` segments separated by `/`,
  ///  * [key] is not such a JSON value,
  ///  * [build] throws, which leaves the slot as it was.
  Future<TreeId> cachedTree(
    String slot, {
    required Object? key,
    required Future<void> Function(String folder) build,
  }) async {
    final ref = _ref('cache', slot);
    final message = _oneLine(canonicalJsonString(key));
    final cached = await _repository.readCommit(ref);
    if (cached != null && cached.message == message) {
      return cached.tree;
    }
    final tree = await _ctx.withTempFolder((temporary) async {
      // A folder of its own, [build] may replace it.
      final folder = p.join(temporary, 'tree');
      Directory(folder).createSync();
      await build(folder);
      return await _repository.importTree(folder);
    });
    await _repository.updateRef(
      ref,
      await _repository.commit(tree, message: message),
    );
    return tree;
  }

  /// Lists the files that differ between the trees [from] and [to].
  Future<List<FileChange>> changes(TreeId from, TreeId to) =>
      _repository.changes(from, to);

  /// Returns what changed from the tree [from] to the tree [to], as the
  /// output of `git diff`.
  ///
  /// The diff is a byte string, see [byteString]: the lines of a file in it
  /// need not be UTF-8. It is empty when the trees are equal.
  Future<String> diff(TreeId from, TreeId to) => _repository.diff(from, to);

  /// Applies [diff], a byte string like [TreeStore.diff] returns, to [tree].
  ///
  /// Returns the resulting tree, or `null` if [diff] does not apply exactly.
  Future<TreeId?> apply(TreeId tree, String diff) =>
      _repository.apply(tree, diff);

  /// Un-applies [diff], a byte string like [TreeStore.diff] returns, from
  /// [tree].
  ///
  /// Returns the tree that [diff] applies to with [tree] as the result, or
  /// `null` if [diff] cannot be un-applied exactly.
  Future<TreeId?> unapply(TreeId tree, String diff) =>
      _repository.apply(tree, diff, reverse: true);

  /// Applies what changed from the tree [base] to the tree [changed] on top
  /// of the tree [onto], with a three-way merge.
  ///
  /// The [label] names the change. When the merge has conflicts, the result
  /// is a [MergeConflict], and the conflict markers in the files of its tree
  /// show [label].
  ///
  /// Throws if [label] has a line break.
  Future<MergeResult> merge({
    required TreeId base,
    required TreeId changed,
    required TreeId onto,
    required String label,
  }) async {
    if (label.contains('\n') || label.contains('\r')) {
      throw ArgumentError.value(label, 'label', 'Must be a single line');
    }
    if (base == onto) {
      return MergeSuccess(changed);
    }
    // The conflict markers show the first line of the message of the commit
    // that is picked.
    final parent = await _repository.commit(base, message: 'base');
    final change = await _repository.commit(
      changed,
      parents: [parent],
      message: label,
    );
    final target = await _repository.commit(onto, message: 'onto');
    final picked = await _repository.cherryPick(change, onto: target);
    if (picked.conflicts.isEmpty) {
      return MergeSuccess(picked.tree);
    }
    return MergeConflict(picked.tree, picked.conflicts);
  }

  /// Remembers [stack] under [name], in place of the stack that was saved
  /// there.
  ///
  /// The trees of [stack] are kept with their labels, in order, until
  /// another stack is saved under [name] or [deleteStack] is called. Saving
  /// an empty [stack] deletes the saved one.
  ///
  /// Throws if [name] is not made of `[a-z0-9_-]+` segments separated by
  /// `/`.
  Future<void> saveStack(String name, List<LabeledTree> stack) async {
    final ref = _ref('stack', name);
    if (stack.isEmpty) {
      await _repository.deleteRef(ref);
      return;
    }
    // A chain of commits, one for each tree, with its label as the message.
    var tip = await _repository.commit(
      stack.first.tree,
      message: _oneLine(stack.first.label),
    );
    for (final labeled in stack.skip(1)) {
      tip = await _repository.commit(
        labeled.tree,
        parents: [tip],
        message: _oneLine(labeled.label),
      );
    }
    await _repository.updateRef(ref, tip);
  }

  /// Returns the stack that was saved under [name], in order, or an empty
  /// list if there is none.
  ///
  /// Throws if [name] is not made of `[a-z0-9_-]+` segments separated by
  /// `/`.
  Future<List<LabeledTree>> loadStack(String name) async => [
    for (final commit in await _repository.history(_ref('stack', name)))
      LabeledTree(_fromOneLine(commit.subject), commit.tree),
  ];

  /// Forgets the stack that was saved under [name], if there is one.
  ///
  /// Throws if [name] is not made of `[a-z0-9_-]+` segments separated by
  /// `/`.
  Future<void> deleteStack(String name) async {
    await _repository.deleteRef(_ref('stack', name));
  }

  /// Fetches the package in the folder [path] of a commit of the git
  /// repository at [url].
  ///
  /// The commit is [commit] when given, which is not fetched again when the
  /// store holds it. Otherwise it is the commit that [ref] names now, or the
  /// default branch without [ref].
  ///
  /// A symbolic link in the package that leads to a file of the commit is
  /// stored as that file. The package is kept until another one is fetched.
  ///
  /// Throws [VendorFailure] if the commit cannot be fetched, or has no folder
  /// [path].
  Future<GitPackage> fetchGitPackage(
    String url, {
    String? ref,
    required String path,
    String? commit,
  }) async {
    final fetched = await fetchGitCommit(
      _ctx,
      _repository,
      url,
      ref: ref,
      commit: commit,
    );
    await _repository.updateRef(_gitPackageRef, fetched);
    final package = await readPackage(_repository, commit: fetched, path: path);
    if (package == null) {
      throw VendorFailure(
        ExitCode.data,
        'There is no folder $path in $url at $fetched.',
      );
    }
    final (tree, unsupportedEntries) = package;
    return GitPackage(fetched.value, tree, unsupportedEntries);
  }
}

/// A tree with a label.
final class LabeledTree(
  /// Says what [tree] is. Any text, a [TreeStore] keeps it as it is.
  final String label,
  final TreeId tree,
);

/// Outcome of [TreeStore.merge].
sealed class MergeResult {
  /// The merged files, with conflict markers when this is a [MergeConflict].
  final TreeId tree;

  MergeResult(this.tree);
}

/// The change applied without conflicts.
final class MergeSuccess extends MergeResult {
  MergeSuccess(super.tree);
}

/// The change conflicts with the tree it was applied on top of.
final class MergeConflict extends MergeResult {
  /// Files with conflict markers, relative to the root of the tree and with
  /// `/` as separator. There is at least one.
  final List<String> files;

  MergeConflict(super.tree, this.files);
}

/// A package fetched from a git repository.
final class GitPackage(
  /// Id of the commit that the package is in.
  final String commit,

  /// Tree holding the files of the package.
  final TreeId tree,

  /// The entries of [tree] that are not files, and cannot be vendored.
  final List<UnsupportedEntry> unsupportedEntries,
);

/// Ref of the commit that the last package fetched from a git repository is
/// in.
const _gitPackageRef = 'refs/vendor/git-package';

final _name = RegExp(r'^[a-z0-9_-]+(/[a-z0-9_-]+)*$');

/// Returns the ref that keeps what is stored as [name] among the things of
/// [kind].
///
/// A `/` of [name] is not one of the ref: `a` and `a/b` are two names, and
/// `git` has no ref below another ref.
///
/// Throws if [name] is not made of `[a-z0-9_-]+` segments separated by `/`.
String _ref(String kind, String name) {
  if (!_name.hasMatch(name)) {
    throw ArgumentError.value(
      name,
      'name',
      'Must be [a-z0-9_-]+ segments separated by "/"',
    );
  }
  return 'refs/vendor/$kind/${name.replaceAll('/', '+')}';
}

/// Returns the message of a commit that holds [text].
///
/// A JSON string has any text on one line, and `git` keeps a message of one
/// line as it is.
String _oneLine(String text) => jsonEncode(text);

/// Returns the text that [_oneLine] gave the message [line] for.
String _fromOneLine(String line) => jsonDecode(line) as String;
