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

import 'dart:io' show Directory, File, FileSystemEntity, FileSystemEntityType;

import 'package:path/path.dart' as p;

import '../context.dart';
import '../model/config.dart' show GitSource;
import '../util/exceptions.dart';
import '../util/git.dart';
import '../util/process.dart' show ProcessOutput;
import 'model.dart';

final _commitId = RegExp(r'^[0-9a-f]{7,40}$');

/// A package in a commit of a git repository.
final class GitPackage {
  /// Id of the commit, in full.
  final String commit;

  /// The entries of the package that cannot be vendored:
  ///  * a symbolic link that does not lead to a file,
  ///  * a symbolic link to a file outside the repository,
  ///  * a file or symbolic link whose path is not UTF-8 or has the character
  ///    U+FFFD, which stands for bytes that are not UTF-8.
  final List<UnsupportedEntry> unsupportedEntries;

  /// The files of the package: where each file is checked out, by the path of
  /// the file relative to the package.
  final Map<String, String> _files;

  GitPackage._(this.commit, this.unsupportedEntries, this._files);

  /// Copies the files of the package into [folder].
  ///
  /// A symbolic link that leads to a file is written as that file, the way
  /// `dart pub publish` does when it creates an archive. Nothing is written
  /// for [unsupportedEntries].
  ///
  /// The files are copied from `.dart_tool/vendor/git/<name>/`, which holds
  /// them until another commit is fetched for the same vendored folder.
  Future<void> exportTo(String folder) async {
    for (final MapEntry(key: path, value: file) in _files.entries) {
      final target = p.joinAll([folder, ...path.split('/')]);
      Directory(p.dirname(target)).createSync(recursive: true);
      File(file).copySync(target);
    }
  }
}

/// Fetches the package that [source] names for the vendored folder [name].
///
/// The commit is [commit] when given, and what [GitSource.ref] names now
/// otherwise, the default branch without a ref. Commits are fetched into a
/// repository in `.dart_tool/vendor/git/<name>/`, which is created when
/// missing, and the commit is checked out there. Nothing is fetched when
/// [commit] is given and the repository holds it.
///
/// `git fetch` runs with the configuration of the user, so that credential
/// helpers, SSH setups and URL rewrites apply.
///
/// The files of the package are the files that are checked out in the folder
/// [GitSource.path]. A symbolic link stands for the file that the file system
/// finds when it follows the link, which may be a file of the commit outside
/// of the package. Where `git` checks out a symbolic link as a file holding
/// the path of the link, as it does on Windows by default, that file is a
/// file of the package.
///
/// The repository only holds what was fetched. When `git` fails in it, it is
/// deleted and the commit is fetched again.
///
/// Throws [VendorFailure] if:
///  * the commit cannot be fetched or checked out,
///  * the file system cannot hold the files of the commit, such as files
///    whose paths differ only in case,
///  * the commit has no folder [GitSource.path].
Future<GitPackage> fetchGitPackage(
  VendorContext ctx,
  String name,
  GitSource source, {
  String? commit,
}) async {
  try {
    return await _fetchPackage(ctx, name, source, commit);
  } on GitException {
    Directory(ctx.gitFolder(name)).deleteSync(recursive: true);
  }
  try {
    return await _fetchPackage(ctx, name, source, commit);
  } on GitException catch (e) {
    throw VendorFailure(
      ExitCode.data,
      'Unable to check out ${source.url} in .dart_tool/vendor/git/$name:\n'
      '${e.stderr.trim()}',
    );
  }
}

/// Fetches the package that [source] names into the repository of [name],
/// like [fetchGitPackage].
///
/// Throws [GitException] if `git` fails in the repository.
Future<GitPackage> _fetchPackage(
  VendorContext ctx,
  String name,
  GitSource source,
  String? commit,
) async {
  final git = Git.forContext(ctx);
  final repository = _Repository(git, ctx.gitFolder(name));
  await git.openRepository(repository.folder);

  final fetched = await _fetchCommit(ctx, repository, source, commit);
  await repository.run(['checkout', '--quiet', '--force', '--detach', fetched]);
  // Nothing but the files of the commit is left.
  await repository.run(['clean', '--quiet', '-ffdx']);
  final changes = await repository.run(['status', '--porcelain']);
  if (changes.isNotEmpty) {
    throw VendorFailure(
      ExitCode.data,
      'Unable to check out $fetched of ${source.url}: the file system cannot '
      'hold the files of the commit, such as files whose paths differ only in '
      'case.\n$changes',
    );
  }
  return _readPackage(repository.folder, source, fetched);
}

/// Finds the files of the package that [source] names in [checkout], the
/// folder that the commit [commit] is checked out in.
///
/// Throws [VendorFailure] if the commit has no folder [GitSource.path].
GitPackage _readPackage(String checkout, GitSource source, String commit) {
  final root = Directory(checkout).resolveSymbolicLinksSync();
  final packagePath = p.normalize(source.path);
  // A folder of the commit is not the repository and is not above it, and no
  // folder on the way is a symbolic link, which could lead out of the commit.
  var isFolder =
      p.isRelative(packagePath) &&
      p.split(packagePath).first.toLowerCase() != '.git';
  var folder = root;
  for (final segment in p.split(packagePath)) {
    folder = p.normalize(p.join(folder, segment));
    isFolder =
        isFolder &&
        segment != '..' &&
        FileSystemEntity.typeSync(folder, followLinks: false) ==
            FileSystemEntityType.directory;
  }
  if (!isFolder) {
    throw VendorFailure(
      ExitCode.data,
      'There is no folder ${source.path} in ${source.url} at $commit.',
    );
  }

  final files = <String, String>{};
  final unsupported = <UnsupportedEntry>[];
  // A file system lists its entries in any order.
  final entities = Directory(folder).listSync(
    recursive: true,
    followLinks: false,
  )..sort((a, b) => a.path.compareTo(b.path));
  for (final entity in entities) {
    final path = p.split(p.relative(entity.path, from: folder)).join('/');
    if (entity is Directory || !_isCheckedOut(root, entity.path)) {
      continue;
    }
    // A path that is not UTF-8 was decoded with replacement characters, and
    // is not the path of the entry.
    if (path.contains('\u{FFFD}')) {
      unsupported.add(
        UnsupportedEntry(path, 'path that is not UTF-8 or has U+FFFD'),
      );
      continue;
    }
    if (entity is File) {
      files[path] = entity.path;
      continue;
    }
    if (!FileSystemEntity.isFileSync(entity.path)) {
      unsupported.add(
        UnsupportedEntry(path, 'symbolic link that does not lead to a file'),
      );
      continue;
    }
    final target = entity.resolveSymbolicLinksSync();
    if (!_isCheckedOut(root, target)) {
      unsupported.add(
        UnsupportedEntry(
          path,
          'symbolic link to a file outside the repository',
        ),
      );
      continue;
    }
    files[path] = target;
  }
  return GitPackage._(commit, unsupported, files);
}

/// Whether [path] is of a file or folder of the commit that is checked out in
/// [root]: it is in [root], and not in the folder `.git` of the repository.
bool _isCheckedOut(String root, String path) =>
    p.isWithin(root, path) &&
    p.split(p.relative(path, from: root)).first.toLowerCase() != '.git';

/// The repository that the commits of a git source are fetched into, and
/// that a commit is checked out in.
final class _Repository {
  final Git _git;

  /// Folder of the repository.
  final String folder;

  _Repository(this._git, this.folder);

  /// Runs `git` with [arguments] in the repository and returns the text of
  /// its standard output.
  ///
  /// Throws [GitException] when the exit code is not zero.
  Future<String> run(List<String> arguments) =>
      _git.run(arguments, workingDirectory: folder);

  /// Returns the id of the commit that [revision] names, or `null` if there
  /// is no such commit.
  ///
  /// The [revision] is the name of a ref, the id of a commit that the
  /// repository need not hold, or anything else `git` takes for a commit.
  Future<String?> resolveCommit(String revision) async {
    final result = await _git.tryRun([
      'rev-parse',
      '--verify',
      '--quiet',
      '--end-of-options',
      '$revision^{commit}',
    ], workingDirectory: folder);
    return result.exitCode == 0 ? result.stdout.trim() : null;
  }

  /// Fetches [refspecs] from the repository at [url], with the configuration
  /// of the user.
  ///
  /// A fetched ref that is not stored by its refspec is left in `FETCH_HEAD`.
  /// Returns the outcome whatever the exit code, the caller decides what a
  /// failure means.
  Future<ProcessOutput> fetch(String url, List<String> refspecs) => _git.tryRun(
    [
      'fetch',
      '--quiet',
      '--no-tags',
      '--force',
      '--no-auto-maintenance',
      '--',
      url,
      ...refspecs,
    ],
    workingDirectory: folder,
    remote: true,
  );
}

/// Fetches a commit of the git repository that [source] names into
/// [repository] and returns its id.
///
/// The commit is what [GitSource.ref] names now, or the default branch
/// without a ref. When [commit] is given, that commit is fetched instead,
/// and nothing is fetched if [repository] holds it already.
///
/// Throws [VendorFailure] if the commit cannot be fetched.
Future<String> _fetchCommit(
  VendorContext ctx,
  _Repository repository,
  GitSource source,
  String? commit,
) async {
  final url = source.url;
  if (commit != null) {
    final held = await repository.resolveCommit(commit);
    if (held != null) {
      return held;
    }
  }
  // A path is relative to the root package, not to the repository.
  final remote =
      p.isRelative(url) &&
          FileSystemEntity.isDirectorySync(p.join(ctx.root, url))
      ? p.normalize(p.join(ctx.root, url))
      : url;
  final name = source.ref ?? 'HEAD';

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
      fetched.exitCode == 0
          ? 'Unable to fetch $name from $url: it does not name a commit.'
          : 'Unable to fetch $name from $url:\n${fetched.stderr.trim()}',
    );
  }

  // The commit may no longer be in the history of the ref.
  final held = await repository.resolveCommit(commit);
  if (held != null) {
    return held;
  }
  final fetchedCommit = await repository.fetch(remote, [commit]);
  final pinned = await repository.resolveCommit(commit);
  if (pinned == null) {
    throw VendorFailure(
      ExitCode.unavailable,
      'Unable to fetch commit $commit, which vendor.lock pins, from '
      '$url.\n${fetchedCommit.stderr.trim()}',
    );
  }
  return pinned;
}
