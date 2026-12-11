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

import 'dart:io' show FileSystemEntity;

import 'package:path/path.dart' as p;

import '../context.dart';
import '../store/git_repository.dart';
import '../util/exceptions.dart';
import 'model.dart';

final _commitId = RegExp(r'^[0-9a-f]{7,40}$');

/// Reads the package in the folder [path] of [commit].
///
/// A symbolic link in the package that leads to a file of [commit] is replaced
/// by that file, the way `dart pub publish` does when it creates an archive.
/// The file may be outside of [path]. Links are followed the way a file system
/// holding the files of [commit] would follow them.
///
/// Returns the tree of the package, and the entries left in it that are not
/// files:
///  * a link to a folder,
///  * a link to a path outside the repository,
///  * a link to a path that is not in [commit],
///  * a link that leads through more than [_maxLinks] links,
///  * a link whose path, or the path it leads to, is not UTF-8 or has the
///    character U+FFFD, which stands for bytes that are not UTF-8,
///  * a submodule.
///
/// Returns `null` if [commit] has no folder [path], which is normalized the
/// way `dart pub` normalizes the `path` of a git dependency.
Future<(TreeId, List<UnsupportedEntry>)?> readPackage(
  GitRepository repository, {
  required CommitId commit,
  required String path,
}) async {
  final trees = _Trees(repository);
  // The trees from the root of the repository down to the package.
  final folders = [await repository.treeOf(commit)];
  for (final name in p.posix.split(p.posix.normalize(path))) {
    if (name == '.') {
      continue;
    }
    final entry = (await trees.list(folders.last))[name];
    if (entry == null || !entry.isFolder) {
      return null;
    }
    folders.add(TreeId(entry.id));
  }

  final files = <String, String>{};
  final unsupported = <UnsupportedEntry>[];
  for (final entry in (await repository.entries(
    folders.last,
    recursive: true,
  ))!) {
    if (entry.isFile) {
      continue;
    }
    if (!entry.isLink) {
      unsupported.add(UnsupportedEntry(entry.path, 'submodule'));
      continue;
    }
    // A path that is not UTF-8 was decoded with replacement characters, and
    // is not the path of the link.
    if (entry.path.contains(_replacement)) {
      unsupported.add(
        UnsupportedEntry(
          entry.path,
          'symbolic link with a path that is not UTF-8 or has U+FFFD',
        ),
      );
      continue;
    }
    final String reason;
    switch (await trees.follow(folders, entry.path)) {
      case _File(:final id):
        files[entry.path] = id;
        continue;
      case _Folder():
        reason = 'symbolic link to a folder';
      case _Outside():
        reason = 'symbolic link to a path outside the repository';
      case _Missing():
        reason = 'symbolic link to a path that is not in the repository';
      case _TooManyLinks():
        reason = 'symbolic link through more than $_maxLinks links';
      case _Unreadable():
        reason = 'symbolic link to a path that is not UTF-8 or has U+FFFD';
    }
    unsupported.add(UnsupportedEntry(entry.path, reason));
  }
  return (
    files.isEmpty
        ? folders.last
        : await repository.withFiles(folders.last, files),
    unsupported,
  );
}

/// Number of symbolic links that are followed to find where a path leads,
/// which is the limit of Linux.
const _maxLinks = 40;

/// What the UTF-8 decoder puts in place of bytes that are not UTF-8.
const _replacement = '\u{FFFD}';

/// Where a path in a commit leads.
sealed class _Target {
  const _Target();
}

/// The path leads to a file, [id] names its contents.
final class _File extends _Target {
  final String id;

  const _File(this.id);
}

final class _Folder extends _Target {
  const _Folder();
}

/// The path leaves the repository.
final class _Outside extends _Target {
  const _Outside();
}

/// The path names something that is not in the commit.
final class _Missing extends _Target {
  const _Missing();
}

final class _TooManyLinks extends _Target {
  const _TooManyLinks();
}

/// The path has the character that stands for bytes that are not UTF-8, what
/// it names cannot be looked up.
final class _Unreadable extends _Target {
  const _Unreadable();
}

/// The trees of a commit, for following paths in it.
final class _Trees {
  final GitRepository _repository;

  /// The entries of the trees listed so far, by name. The key is the id of
  /// the tree.
  final _listed = <TreeId, Map<String, TreeEntry>>{};

  /// The paths that the symbolic links read so far point to. The key is the
  /// id of the link.
  final _targets = <String, String>{};

  _Trees(this._repository);

  /// Lists the entries of [tree] by name.
  Future<Map<String, TreeEntry>> list(TreeId tree) async => _listed[tree] ??= {
    for (final entry in (await _repository.entries(tree))!) entry.path: entry,
  };

  /// Follows [path] from the folder [from], the way a file system would.
  ///
  /// The folder is given as its trees, from the root of the repository down
  /// to the folder itself. Symbolic links are followed, [path] may name one.
  Future<_Target> follow(List<TreeId> from, String path) async {
    final folders = [...from];
    // The names that are still to be followed, the next one last.
    final names = path.split('/').reversed.toList();
    var links = 0;
    while (names.isNotEmpty) {
      final name = names.removeLast();
      if (name.isEmpty || name == '.') {
        continue;
      }
      if (name == '..') {
        if (folders.length == 1) {
          return const _Outside();
        }
        folders.removeLast();
        continue;
      }
      final entry = (await list(folders.last))[name];
      if (entry == null) {
        return const _Missing();
      }
      if (entry.isFolder) {
        folders.add(TreeId(entry.id));
        continue;
      }
      if (entry.isLink) {
        links++;
        if (links > _maxLinks) {
          return const _TooManyLinks();
        }
        final target = _targets[entry.id] ??= await _repository.readBlob(
          entry.id,
        );
        // A file system has nothing at the empty path.
        if (target.isEmpty) {
          return const _Missing();
        }
        if (target.startsWith('/')) {
          return const _Outside();
        }
        if (target.contains(_replacement)) {
          return const _Unreadable();
        }
        names.addAll(target.split('/').reversed);
        continue;
      }
      // A file is where the path ends, or it is used as a folder. A
      // submodule has no files in the commit.
      return entry.isFile && names.isEmpty ? _File(entry.id) : const _Missing();
    }
    return const _Folder();
  }
}

/// Fetches a commit of the git repository at [url] into [repository] and
/// returns its id.
///
/// The commit is what [ref] names now, or the default branch without [ref].
/// When [commit] is given, that commit is fetched instead, and nothing is
/// fetched if [repository] holds it already.
///
/// `git fetch` runs with the configuration of the user, so that credential
/// helpers, SSH setups and URL rewrites apply.
///
/// Throws [VendorFailure] if the commit cannot be fetched.
Future<CommitId> fetchGitCommit(
  VendorContext ctx,
  GitRepository repository,
  String url, {
  String? ref,
  String? commit,
}) async {
  if (commit != null) {
    final held = await repository.resolveCommit(commit);
    if (held != null) {
      return held;
    }
  }
  // A path is relative to the root package, not to the scratch repository.
  final remote =
      p.isRelative(url) &&
          FileSystemEntity.isDirectorySync(p.join(ctx.root, url))
      ? p.normalize(p.join(ctx.root, url))
      : url;
  final name = ref ?? 'HEAD';

  ctx.log('Fetching $name from $url');
  final fetched = await repository.fetch(remote, [name]);
  if (commit == null) {
    final resolved = fetched.exitCode == 0
        ? await repository.resolveCommit('FETCH_HEAD')
        : null;
    if (resolved != null) {
      return resolved;
    }
    // Servers may refuse to serve a commit by id, and never serve an
    // abbreviated one. The branches and tags may have it.
    if (_commitId.hasMatch(name)) {
      await repository.fetch(remote, [
        '+refs/heads/*:refs/vendor/remote/heads/*',
        '+refs/tags/*:refs/vendor/remote/tags/*',
      ]);
      final resolved = await repository.resolveCommit(name);
      if (resolved != null) {
        return resolved;
      }
    }
    throw VendorFailure(
      ExitCode.unavailable,
      'Unable to fetch $name from $url:\n${fetched.stderr.trim()}',
    );
  }

  if (await repository.resolveCommit(commit) == null) {
    // The commit is no longer in the history of the ref.
    await repository.fetch(remote, [commit]);
  }
  final pinned = await repository.resolveCommit(commit);
  if (pinned == null) {
    throw VendorFailure(
      ExitCode.unavailable,
      'Unable to fetch commit $commit, which vendor.lock pins, from '
      '$url.\n${fetched.stderr.trim()}',
    );
  }
  return pinned;
}
