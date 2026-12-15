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

import 'dart:convert' show utf8;
import 'dart:io' show Directory, File, FileSystemEntity;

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
  ///  * a symbolic link to a folder,
  ///  * a symbolic link to a path outside the repository,
  ///  * a symbolic link to a path that is not in the commit,
  ///  * a symbolic link that leads through more than [_maxLinks] links,
  ///  * a file or symbolic link whose path, or the path it leads to, is not
  ///    UTF-8 or has the character U+FFFD, which stands for bytes that are
  ///    not UTF-8,
  ///  * a submodule.
  final List<UnsupportedEntry> unsupportedEntries;

  final _Repository _repository;

  /// The files of the package: the id of the contents of each file, by the
  /// path of the file relative to the package.
  final Map<String, String> _files;

  /// Says what the package is in messages.
  final String _description;

  GitPackage._(
    this.commit,
    this.unsupportedEntries,
    this._repository,
    this._files,
    this._description,
  );

  /// Writes the files of the package into [folder], an empty folder.
  ///
  /// Every file has the bytes that it has in the commit. A symbolic link that
  /// leads to a file of the commit is written as that file, the way
  /// `dart pub publish` does when it creates an archive. Nothing is written
  /// for [unsupportedEntries].
  ///
  /// Throws if [folder] is not an empty folder.
  ///
  /// Throws [VendorFailure], with some of the files left in [folder], if a
  /// file cannot be written at its path:
  ///  * `git` does not allow the path, such as one with a `.git` segment,
  ///  * the file system cannot hold the path, or has one path for two, such
  ///    as paths that differ in case.
  Future<void> exportTo(String folder) async {
    if (Directory(folder).listSync().isNotEmpty) {
      throw ArgumentError.value(folder, 'folder', 'Must be empty');
    }
    try {
      // The index gets every file as a regular file, also one that a link
      // leads to: nothing depends on how `git` writes a link.
      await _repository.run(['read-tree', '--empty']);
      await _repository.run(
        ['update-index', '-z', '--index-info'],
        stdin: utf8.encode(
          [
            for (final MapEntry(key: path, value: id) in _files.entries)
              '100644 $id\t$path\x00',
          ].join(),
        ),
      );
      await _repository.run([
        '--work-tree=${gitPath(folder)}',
        'checkout-index',
        '--all',
        '--force',
        '--prefix=${gitPath(folder)}/',
      ]);
    } on GitException catch (e) {
      throw VendorFailure(
        ExitCode.data,
        'Unable to write the files of $_description:\n${e.stderr.trim()}',
      );
    }
    // `git` leaves out a file whose path it does not allow, and a file
    // system can have one path for two, such as paths that differ in case.
    final written = {
      for (final entity in Directory(
        folder,
      ).listSync(recursive: true, followLinks: false))
        if (entity is File)
          p.split(p.relative(entity.path, from: folder)).join('/'),
    };
    final missing = [
      for (final path in _files.keys)
        if (!written.contains(path)) path,
    ];
    if (missing.isNotEmpty) {
      throw VendorFailure(
        ExitCode.data,
        'Unable to write the files of $_description: ${missing.length} of '
        '${_files.length} files are not at their paths, the first is '
        '${missing.first}. Their paths are not allowed by git, or the file '
        'system takes them for other paths.',
      );
    }
  }
}

/// Fetches the package that [source] names for the vendored folder [name].
///
/// The commit is [commit] when given, and what [GitSource.ref] names now
/// otherwise, the default branch without a ref. Commits are fetched into a
/// repository in `.dart_tool/vendor/git/<name>/`, which is created when
/// missing. Nothing is fetched when [commit] is given and the repository
/// holds it.
///
/// `git fetch` runs with the configuration of the user, so that credential
/// helpers, SSH setups and URL rewrites apply.
///
/// Symbolic links are followed the way a file system holding the files of
/// the commit would follow them. A link may lead to a file outside of the
/// folder of the package.
///
/// The repository only holds what was fetched. When `git` cannot read it, it
/// is deleted and the commit is fetched again.
///
/// Throws [VendorFailure] if the commit cannot be fetched, or has no folder
/// [GitSource.path], which is normalized the way `dart pub` normalizes the
/// `path` of a git dependency.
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
      'Unable to read ${source.url} in .dart_tool/vendor/git/$name:\n'
      '${e.stderr.trim()}',
    );
  }
}

/// Fetches the package that [source] names into the repository of [name],
/// like [fetchGitPackage].
///
/// Throws [GitException] if `git` cannot read the repository.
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
  return await _readPackage(repository, source, fetched);
}

/// Reads the package that [source] names from the commit [fetched] of
/// [repository].
///
/// Throws [VendorFailure] if the commit has no folder [GitSource.path].
Future<GitPackage> _readPackage(
  _Repository repository,
  GitSource source,
  String fetched,
) async {
  // The ref keeps the commit from being collected.
  await repository.run(['update-ref', '--no-deref', _packageRef, fetched]);

  final trees = _Trees(repository);
  // The trees from the root of the repository down to the package.
  final folders = [fetched];
  for (final segment in p.posix.split(p.posix.normalize(source.path))) {
    if (segment == '.') {
      continue;
    }
    final entry = (await trees.list(folders.last))[segment];
    if (entry == null || !entry.isFolder) {
      throw VendorFailure(
        ExitCode.data,
        'There is no folder ${source.path} in ${source.url} at $fetched.',
      );
    }
    folders.add(entry.id);
  }

  final files = <String, String>{};
  final unsupported = <UnsupportedEntry>[];
  for (final entry in await repository.entries(folders.last, recursive: true)) {
    // A path that is not UTF-8 was decoded with replacement characters, and
    // is not the path of the entry.
    final unreadable = entry.path.contains(_replacement);
    if (entry.isFile && unreadable) {
      unsupported.add(
        UnsupportedEntry(
          entry.path,
          'file with a path that is not UTF-8 or has U+FFFD',
        ),
      );
      continue;
    }
    if (entry.isFile) {
      files[entry.path] = entry.id;
      continue;
    }
    if (!entry.isLink) {
      unsupported.add(UnsupportedEntry(entry.path, 'submodule'));
      continue;
    }
    if (unreadable) {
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
  return GitPackage._(
    fetched,
    unsupported,
    repository,
    files,
    '${source.path} in ${source.url} at $fetched',
  );
}

/// Ref of the commit that the last package fetched into a repository is in.
const _packageRef = 'refs/vendor/package';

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

/// The repository that the commits of a git source are fetched into.
///
/// Trees and commits are named by their ids. A commit can be given where a
/// tree is asked for, it stands for its tree.
final class _Repository {
  final Git _git;

  /// Folder of the repository.
  final String folder;

  _Repository(this._git, this.folder);

  /// Runs `git` with [arguments] in the repository and returns the text of
  /// its standard output.
  ///
  /// Throws [GitException] when the exit code is not zero.
  Future<String> run(List<String> arguments, {List<int>? stdin}) =>
      _git.run(arguments, workingDirectory: folder, stdin: stdin);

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

  /// Lists the entries of [tree].
  ///
  /// With [recursive] the entries of folders are listed instead of the
  /// folders.
  Future<List<_Entry>> entries(String tree, {bool recursive = false}) async {
    final output = await run([
      'ls-tree',
      '-z',
      if (recursive) '-r',
      '--end-of-options',
      tree,
    ]);
    return [
      // An entry is `<mode> <type> <id>\t<path>`.
      for (final entry in output.split('\x00'))
        if (entry.split('\t') case [final fields, ...final path])
          if (fields.split(' ') case [final mode, _, final id])
            _Entry(path: path.join('\t'), mode: mode, id: id),
    ];
  }

  /// Returns the path that the symbolic link with the id [id] points to.
  Future<String> readLink(String id) => run(['cat-file', 'blob', id]);
}

/// An entry of a tree.
final class _Entry {
  /// Path relative to the root of the tree, with `/` as separator.
  final String path;

  /// Mode of the entry, which tells what [id] names:
  ///  * `100644` or `100755` -> a file,
  ///  * `120000` -> a symbolic link, a file holding the path it points to,
  ///  * `040000` -> a folder,
  ///  * `160000` -> a submodule.
  final String mode;

  /// Id of the object holding the entry.
  final String id;

  _Entry({required this.path, required this.mode, required this.id});

  bool get isFile => mode.startsWith('100');

  bool get isLink => mode == '120000';

  bool get isFolder => mode == '040000';
}

/// The trees of a commit, for following paths in it.
final class _Trees {
  final _Repository _repository;

  /// The entries of the trees listed so far, by name. The key is the id of
  /// the tree.
  final _listed = <String, Map<String, _Entry>>{};

  /// The paths that the symbolic links read so far point to. The key is the
  /// id of the link.
  final _targets = <String, String>{};

  _Trees(this._repository);

  /// Lists the entries of [tree] by name.
  Future<Map<String, _Entry>> list(String tree) async => _listed[tree] ??= {
    for (final entry in await _repository.entries(tree)) entry.path: entry,
  };

  /// Follows [path] from the folder [from], the way a file system would.
  ///
  /// The folder is given as its trees, from the root of the repository down
  /// to the folder itself. Symbolic links are followed, [path] may name one.
  Future<_Target> follow(List<String> from, String path) async {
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
        folders.add(entry.id);
        continue;
      }
      if (entry.isLink) {
        links++;
        if (links > _maxLinks) {
          return const _TooManyLinks();
        }
        final target = _targets[entry.id] ??= await _repository.readLink(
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
