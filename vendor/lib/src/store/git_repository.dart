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

import 'dart:convert' show LineSplitter, utf8;
import 'dart:io' show Directory, File, Platform, ProcessException;
import 'dart:typed_data' show Uint8List;

import 'package:path/path.dart' as p;

import '../model/result.dart' show FileChange, FileChangeKind;
import '../util/exceptions.dart';
import '../util/process.dart';

/// Exception thrown when a `git` command fails.
final class GitException implements Exception {
  final List<String> arguments;
  final int exitCode;
  final String stdout;
  final String stderr;

  GitException(this.arguments, this.exitCode, this.stdout, this.stderr);

  @override
  String toString() =>
      'git ${arguments.join(' ')} failed with exit code $exitCode:\n'
      '$stderr$stdout';
}

/// Identity and date of the commits in a scratch repository, so that equal
/// content gives equal commit ids.
const _commitVariables = {
  'GIT_AUTHOR_NAME': _identity,
  'GIT_AUTHOR_EMAIL': _email,
  'GIT_AUTHOR_DATE': _commitDate,
  'GIT_COMMITTER_NAME': _identity,
  'GIT_COMMITTER_EMAIL': _email,
  'GIT_COMMITTER_DATE': _commitDate,
};

const _identity = 'package:vendor';
const _email = 'vendor@localhost';
const _commitDate = '2000-01-01T00:00:00+0000';

/// Variables of the user that `git fetch` does not get: those pointing at a
/// repository other than the one in the working directory, which are set when
/// running from a hook.
const _repositoryVariables = {
  'GIT_DIR',
  'GIT_WORK_TREE',
  'GIT_INDEX_FILE',
  'GIT_OBJECT_DIRECTORY',
  'GIT_ALTERNATE_OBJECT_DIRECTORIES',
  'GIT_COMMON_DIR',
  'GIT_PREFIX',
  'GIT_NAMESPACE',
  'GIT_QUARANTINE_PATH',
};

/// Contents of the file `info/attributes` of a scratch repository.
///
/// The attributes in this file win over those in `.gitattributes` files, which
/// a vendored package may have, and over those of the user. Every attribute
/// that changes how `git` stores, writes, compares or merges a file has a
/// value here, so that a tree is the same on all machines:
///  * `text` is unset, `git` never converts line endings,
///  * the others are reset: text and binary files are told apart by their
///    contents.
const _attributes =
    '* -text !ident !filter !working-tree-encoding '
    '!diff !merge !conflict-marker-size !whitespace\n';

/// Runs the `git` executable.
///
/// Only an invocation that talks to a remote runs with the configuration of
/// the user, so that credential helpers, SSH setups and URL rewrites apply.
/// Every other invocation reads no configuration
/// but that of the scratch repository, and gets no `GIT_*` variable of the
/// user: it gives the same result for everyone.
final class Git {
  final Map<String, String> _local;
  final Map<String, String> _remote;

  /// Creates a runner for a user with the variables [environment].
  ///
  /// The file [emptyFile] is created empty, `git` reads it in place of the
  /// configuration of the user and of the system.
  Git(Map<String, String> environment, {required String emptyFile})
    : _local = {
        for (final MapEntry(:key, :value) in environment.entries)
          if (!key.toUpperCase().startsWith('GIT_')) key: value,
        'GIT_CONFIG_GLOBAL': p.absolute(emptyFile),
        'GIT_CONFIG_SYSTEM': p.absolute(emptyFile),
        ..._commitVariables,
      },
      _remote = {
        for (final MapEntry(:key, :value) in environment.entries)
          if (!_repositoryVariables.contains(key.toUpperCase())) key: value,
      } {
    File(emptyFile)
      ..createSync(recursive: true)
      ..writeAsStringSync('');
  }

  /// Runs `git` with [arguments] in [workingDirectory] and returns the text
  /// of its standard output.
  ///
  /// The repository is the folder `.git` in [workingDirectory], which is its
  /// working tree. Both are named to `git`, which fails when the folder is
  /// not a repository. Left to search, `git` uses a repository it finds in a
  /// folder above instead.
  ///
  /// The bytes of [stdin] are the standard input of `git`. With [remote],
  /// `git` runs with the configuration of the user.
  ///
  /// Throws [GitException] when the exit code is not zero.
  Future<String> run(
    List<String> arguments, {
    required String workingDirectory,
    List<int>? stdin,
    bool remote = false,
  }) async => _checked(
    arguments,
    await tryRun(
      arguments,
      workingDirectory: workingDirectory,
      stdin: stdin,
      remote: remote,
    ),
  ).stdout;

  /// Runs `git` like [run] and returns the bytes of its standard output,
  /// which need not be text.
  Future<Uint8List> runBytes(
    List<String> arguments, {
    required String workingDirectory,
    List<int>? stdin,
    bool remote = false,
  }) async => _checked(
    arguments,
    await tryRun(
      arguments,
      workingDirectory: workingDirectory,
      stdin: stdin,
      remote: remote,
    ),
  ).stdoutBytes;

  /// Returns [output], the outcome of running `git` with [arguments].
  ///
  /// Throws [GitException] when its exit code is not zero.
  ProcessOutput _checked(List<String> arguments, ProcessOutput output) {
    if (output.exitCode != 0) {
      throw GitException(
        arguments,
        output.exitCode,
        output.stdout,
        output.stderr,
      );
    }
    return output;
  }

  /// Runs `git` like [run], returning the outcome whatever the exit code.
  Future<ProcessOutput> tryRun(
    List<String> arguments, {
    required String workingDirectory,
    List<int>? stdin,
    bool remote = false,
  }) async {
    try {
      return await runProcess(
        'git',
        [
          // Paths in a scratch repository can be longer than what Windows
          // allows by default.
          '-c', 'core.longpaths=true',
          // Hooks are looked for where every other invocation finds none: in
          // the scratch repository, not where the user configured them.
          if (remote) ...[
            '-c',
            'core.hooksPath=${p.absolute(workingDirectory, '.git', 'hooks')}',
            // No file system monitor is left watching the scratch repository.
            '-c', 'core.fsmonitor=',
          ],
          ...arguments,
        ],
        workingDirectory: workingDirectory,
        environment: {
          ...(remote ? _remote : _local),
          'GIT_DIR': p.absolute(workingDirectory, '.git'),
          'GIT_WORK_TREE': p.absolute(workingDirectory),
        },
        stdin: stdin,
      );
    } on ProcessException catch (e) {
      throw VendorFailure(
        ExitCode.unavailable,
        'Unable to run git, which package:vendor requires: ${e.message}',
      );
    }
  }
}

/// The bytes of ASCII whitespace: tab, line feed, vertical tab, form feed,
/// carriage return and space.
const _asciiWhitespace = [0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20];

/// A path in the form `git` expects in its arguments on all platforms.
String gitPath(String path) =>
    Platform.isWindows ? path.replaceAll(r'\', '/') : path;

/// Id of a tree in a [GitRepository].
///
/// A tree holds the files of a folder, as `git` stores them. Folders with
/// equal files have the same tree.
extension type const TreeId(String value) {}

/// Id of a commit in a [GitRepository].
///
/// A commit has one tree, which [GitRepository.treeOf] returns.
extension type const CommitId(String value) {}

/// An entry of a tree.
final class TreeEntry {
  /// Path relative to the root of the tree, with `/` as separator.
  final String path;

  /// Mode of the entry, which tells what [id] names:
  ///  * `100644` or `100755` -> a file,
  ///  * `120000` -> a symbolic link, the file holds the path it points to,
  ///  * `040000` -> a folder,
  ///  * `160000` -> a submodule.
  final String mode;

  /// Id of the object holding the entry.
  final String id;

  TreeEntry({required this.path, required this.mode, required this.id});

  bool get isFile => mode.startsWith('100');

  bool get isLink => mode == '120000';

  bool get isFolder => mode == '040000';
}

/// A scratch repository holding the trees of one vendored package.
///
/// Trees are moved between folders and the repository through the index,
/// which every operation sets up first. The working tree of the repository is
/// only used for merges.
///
/// Files are stored byte for byte, `git` converts no line endings. File modes
/// are ignored: every file of a tree that is created here has mode `100644`.
final class GitRepository {
  final Git git;

  /// Folder of the repository.
  final String folder;

  GitRepository._(this.git, this.folder);

  /// Opens the repository in [folder], creating it when missing.
  ///
  /// A repository that exists is never deleted, it can hold the only copy of
  /// a conflict in progress. When `git` does not accept it, the commands
  /// fail.
  ///
  /// Lock files in the repository are deleted. A command holds the lock of
  /// the root package while it runs, so they are what a command that was
  /// killed left behind.
  static Future<GitRepository> open(Git git, String folder) async {
    final repository = Directory(p.join(folder, '.git'));
    if (!File(p.join(repository.path, 'HEAD')).existsSync()) {
      Directory(folder).createSync(recursive: true);
      // Without the template of the installation, which can hold hooks. The
      // ids of objects are written to patch files, so their format is named.
      await git.run([
        'init',
        '--quiet',
        '--template=',
        '--object-format=sha1',
      ], workingDirectory: folder);
    }
    for (final entity in repository.listSync(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is File && entity.path.endsWith('.lock')) {
        entity.deleteSync();
      }
    }
    File(p.join(repository.path, 'info', 'attributes'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(_attributes);
    return GitRepository._(git, folder);
  }

  Future<String> _git(List<String> arguments, {List<int>? stdin}) =>
      git.run(arguments, workingDirectory: folder, stdin: stdin);

  /// Stores the index as a tree and returns its id.
  ///
  /// File modes are ignored: every file of the tree has mode `100644`,
  /// whatever the folder or the patch it comes from says. Every tree that
  /// is created in the repository is stored here.
  Future<TreeId> _writeTree() async {
    final entries = await _git(['ls-files', '--stage', '-z']);
    // An entry is `<mode> <id> <stage>\t<path>`.
    final executable = [
      for (final entry in entries.split('\x00'))
        if (entry.startsWith('100755 '))
          '100644 ${entry.substring('100755 '.length)}\x00',
    ];
    if (executable.isNotEmpty) {
      await _git([
        'update-index',
        '-z',
        '--index-info',
      ], stdin: utf8.encode(executable.join()));
    }
    return TreeId((await _git(['write-tree'])).trim());
  }

  /// Stores the files in [directory] as a tree and returns its id.
  Future<TreeId> importTree(String directory) async {
    await _git(['read-tree', '--empty']);
    await _git([
      '--work-tree=${gitPath(directory)}',
      'add',
      '--all',
      '--force',
      '.',
    ]);
    return await _writeTree();
  }

  /// Writes the files of [tree] into [directory], which is created.
  Future<void> exportTree(TreeId tree, String directory) async {
    Directory(directory).createSync(recursive: true);
    await _git(['read-tree', tree.value]);
    await _git([
      '--work-tree=${gitPath(directory)}',
      'checkout-index',
      '--all',
      '--force',
      '--prefix=${gitPath(directory)}/',
    ]);
  }

  /// Creates a commit of [tree] and returns its id.
  ///
  /// Equal arguments give the same commit id.
  Future<CommitId> commit(
    TreeId tree, {
    List<CommitId> parents = const [],
    required String message,
  }) async => CommitId(
    (await _git([
      'commit-tree',
      tree.value,
      for (final parent in parents) ...['-p', parent.value],
    ], stdin: utf8.encode(message))).trim(),
  );

  /// Returns the commit that [revision] names, or `null` if there is no such
  /// commit.
  ///
  /// The [revision] is the name of a ref, the id of a commit that the
  /// repository need not hold, or anything else `git` takes for a commit.
  Future<CommitId?> resolveCommit(String revision) async {
    final result = await git.tryRun([
      'rev-parse',
      '--verify',
      '--quiet',
      '--end-of-options',
      '$revision^{commit}',
    ], workingDirectory: folder);
    return result.exitCode == 0 ? CommitId(result.stdout.trim()) : null;
  }

  /// Reads the commit that [revision] names, or returns `null` if there is no
  /// such commit.
  Future<({CommitId commit, TreeId tree, String message})?> readCommit(
    String revision,
  ) async {
    final result = await git.tryRun([
      'log',
      '--max-count=1',
      '--format=%H%x00%T%x00%B',
      '--end-of-options',
      revision,
    ], workingDirectory: folder);
    if (result.exitCode != 0) {
      return null;
    }
    final [commit, tree, message] = result.stdout.split('\x00');
    return (
      commit: CommitId(commit),
      tree: TreeId(tree),
      message: message.trim(),
    );
  }

  /// Returns the tree of [commit].
  Future<TreeId> treeOf(CommitId commit) async =>
      TreeId((await _git(['rev-parse', '--verify', '$commit^{tree}'])).trim());

  /// Returns the tree of the parent of [commit].
  ///
  /// Throws [GitException] if [commit] has no parent.
  Future<TreeId> parentTreeOf(CommitId commit) async =>
      TreeId((await _git(['rev-parse', '--verify', '$commit^^{tree}'])).trim());

  /// Makes [ref] point to [commit].
  Future<void> updateRef(String ref, CommitId commit) =>
      _git(['update-ref', '--no-deref', ref, commit.value]);

  /// Deletes [ref], if it exists.
  Future<void> deleteRef(String ref) => _git(['update-ref', '-d', ref]);

  /// Returns the bytes of the file at [path] in [tree], or `null` if there is
  /// no such file.
  Future<Uint8List?> readFileBytes(TreeId tree, String path) async {
    final result = await git.tryRun([
      'cat-file',
      'blob',
      '$tree:$path',
    ], workingDirectory: folder);
    if (result.exitCode != 0) {
      return null;
    }
    return result.stdoutBytes;
  }

  /// Returns the text of the file at [path] in [tree], or `null` if there is
  /// no such file.
  ///
  /// The text is UTF-8, with U+FFFD in place of bytes that are not.
  Future<String?> readFileString(TreeId tree, String path) async {
    final bytes = await readFileBytes(tree, path);
    if (bytes == null) {
      return null;
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  /// Returns the contents of the file or symbolic link with the id [id].
  ///
  /// The contents of a symbolic link are the path it points to.
  Future<String> readBlob(String id) => _git(['cat-file', 'blob', id]);

  /// Lists the entries of [tree], or returns `null` if there is no such tree.
  ///
  /// With [recursive] the entries of folders are listed instead of the
  /// folders.
  Future<List<TreeEntry>?> entries(
    TreeId tree, {
    bool recursive = false,
  }) async {
    final result = await git.tryRun([
      'ls-tree',
      '-z',
      if (recursive) '-r',
      '--end-of-options',
      tree.value,
    ], workingDirectory: folder);
    if (result.exitCode != 0) {
      return null;
    }
    return [
      // An entry is `<mode> <type> <id>\t<path>`.
      for (final entry in result.stdout.split('\x00'))
        if (entry.split('\t') case [final fields, ...final path])
          if (fields.split(' ') case [final mode, _, final id])
            TreeEntry(path: path.join('\t'), mode: mode, id: id),
    ];
  }

  /// Returns [tree] with a file at each path in [files], which maps the path
  /// to the id of the contents of the file.
  ///
  /// An entry that is at such a path already is replaced.
  Future<TreeId> withFiles(TreeId tree, Map<String, String> files) async {
    await _git(['read-tree', tree.value]);
    await _git(
      ['update-index', '-z', '--index-info'],
      stdin: utf8.encode(
        [
          for (final MapEntry(key: path, value: id) in files.entries)
            '100644 $id\t$path\x00',
        ].join(),
      ),
    );
    return await _writeTree();
  }

  /// Fetches [refspecs] from the repository at [url], with the configuration
  /// of the user.
  ///
  /// A fetched ref that is not stored by its refspec is left in `FETCH_HEAD`.
  /// Returns the outcome whatever the exit code, the caller decides what a
  /// failure means.
  ///
  /// Nothing is collected afterwards: the trees of the command that is
  /// running have no ref.
  Future<ProcessOutput> fetch(String url, List<String> refspecs) => git.tryRun(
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

  /// Lists the commits from the first ancestor of [head] to [head] itself.
  ///
  /// The history must be linear. Returns an empty list if [head] does not
  /// name a commit.
  Future<List<({CommitId commit, TreeId tree, String subject})>> history(
    String head,
  ) async {
    final result = await git.tryRun([
      'log',
      '--reverse',
      '--format=%H%x09%T%x09%s',
      '--end-of-options',
      head,
    ], workingDirectory: folder);
    if (result.exitCode != 0) {
      return const [];
    }
    return [
      for (final line in const LineSplitter().convert(result.stdout))
        if (line.split('\t') case [final commit, final tree, ...final subject])
          (
            commit: CommitId(commit),
            tree: TreeId(tree),
            subject: subject.join('\t'),
          ),
    ];
  }

  /// Returns the difference between the trees [from] and [to] as a patch.
  ///
  /// The patch is the output of `git diff` with full object ids, binary
  /// patches and without rename detection. It is empty when the trees are
  /// equal.
  ///
  /// The patch is bytes, not text: the lines of a file in it need not be
  /// UTF-8.
  Future<Uint8List> diff(TreeId from, TreeId to) => git.runBytes([
    'diff',
    '--binary',
    '--full-index',
    '--no-renames',
    from.value,
    to.value,
  ], workingDirectory: folder);

  /// Applies the patch [diff], bytes like [GitRepository.diff] returns, to
  /// [tree] and returns the resulting tree, or `null` if the patch does not
  /// apply exactly.
  ///
  /// A patch that is empty, or has nothing but ASCII whitespace, changes
  /// nothing: the result is [tree].
  ///
  /// With [reverse] the patch is un-applied.
  Future<TreeId?> apply(
    TreeId tree,
    List<int> diff, {
    bool reverse = false,
  }) async {
    if (diff.every(_asciiWhitespace.contains)) {
      return tree;
    }
    await _git(['read-tree', tree.value]);
    final result = await git.tryRun(
      ['apply', '--cached', if (reverse) '--reverse', '-'],
      workingDirectory: folder,
      stdin: diff,
    );
    if (result.exitCode != 0) {
      return null;
    }
    return await _writeTree();
  }

  /// Applies the change that [commit] makes to its parent on top of the
  /// commit [onto], with a three-way merge.
  ///
  /// Returns the resulting tree. When the merge has conflicts, `conflicts`
  /// lists the files concerned and the tree holds them with conflict markers.
  ///
  /// This uses the working tree of the repository.
  Future<({TreeId tree, List<String> conflicts})> cherryPick(
    CommitId commit, {
    required CommitId onto,
  }) async {
    // The index may hold the files of a folder. From an empty one, every
    // file of [onto] is written to the working tree.
    await _git(['read-tree', '--empty']);
    await _git(['checkout', '--quiet', '--force', '--detach', onto.value]);
    await _git(['clean', '--quiet', '--force', '-d', '-x']);
    final arguments = [
      'cherry-pick',
      '--no-commit',
      '--allow-empty',
      commit.value,
    ];
    final result = await git.tryRun(arguments, workingDirectory: folder);
    try {
      var conflicts = const <String>[];
      if (result.exitCode != 0) {
        final unmerged = await _git([
          'diff',
          '--name-only',
          '--diff-filter=U',
          '-z',
        ]);
        conflicts = unmerged.split('\x00').where((f) => f.isNotEmpty).toList();
        if (conflicts.isEmpty) {
          throw GitException(
            arguments,
            result.exitCode,
            result.stdout,
            result.stderr,
          );
        }
        await _git(['add', '--all', '--force', '.']);
      }
      return (tree: await _writeTree(), conflicts: conflicts);
    } finally {
      await _git(['reset', '--quiet', '--hard']);
    }
  }

  /// Lists the files that differ between the trees [from] and [to].
  Future<List<FileChange>> changes(TreeId from, TreeId to) async {
    final output = await _git([
      'diff-tree',
      '-r',
      '-z',
      '--name-status',
      '--no-renames',
      from.value,
      to.value,
    ]);
    final fields = output.split('\x00');
    return [
      for (var i = 0; i + 1 < fields.length; i += 2)
        FileChange(fields[i + 1], switch (fields[i]) {
          'A' => FileChangeKind.added,
          'D' => FileChangeKind.deleted,
          _ => FileChangeKind.modified,
        }),
    ];
  }
}
