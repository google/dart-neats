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

import 'dart:io' show Directory, File, Platform, ProcessException;
import 'dart:typed_data' show Uint8List;

import 'package:path/path.dart' as p;

import '../context.dart';
import 'exceptions.dart';
import 'process.dart';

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

  /// Creates the runner for the commands of [ctx].
  ///
  /// The file that `git` reads in place of the configuration of the user is
  /// `.dart_tool/vendor/gitconfig` in the root package.
  Git.forContext(VendorContext ctx)
    : this(
        ctx.environment,
        emptyFile: ctx.resolve('.dart_tool/vendor/gitconfig'),
      );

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

  /// Creates the repository in [folder] when it is missing, and prepares it
  /// for use.
  ///
  /// A repository that exists is never deleted, it can hold the only copy of
  /// a conflict in progress. When `git` does not accept it, the commands
  /// fail.
  ///
  /// Lock files in the repository are deleted. A command holds the lock of
  /// the root package while it runs, so they are what a command that was
  /// killed left behind.
  Future<void> openRepository(String folder) async {
    final repository = Directory(p.join(folder, '.git'));
    if (!File(p.join(repository.path, 'HEAD')).existsSync()) {
      Directory(folder).createSync(recursive: true);
      // Without the template of the installation, which can hold hooks. The
      // ids of objects are written to patch files, so their format is named.
      await run([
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
  }
}

/// A path in the form `git` expects in its arguments on all platforms.
String gitPath(String path) =>
    Platform.isWindows ? path.replaceAll(r'\', '/') : path;
