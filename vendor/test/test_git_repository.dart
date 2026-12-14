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
import 'dart:io' show Directory, Platform;

import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/store/git_repository.dart' show CommitId;
import 'package:vendor/src/util/git.dart';

/// A git repository in the sandbox to vendor packages from.
final class TestGitRepository {
  final Git _git = Git(Platform.environment, emptyFile: d.path('gitconfig'));

  /// Name of the folder of the repository in the sandbox.
  final String name;

  TestGitRepository._(this.name);

  /// Creates an empty repository in the folder [name] of the sandbox.
  static Future<TestGitRepository> create(String name) async {
    final repository = TestGitRepository._(name);
    Directory(repository.path).createSync(recursive: true);
    await repository.run(['init', '--quiet', '--initial-branch=main']);
    return repository;
  }

  /// Absolute path of the repository.
  String get path => d.path(name);

  /// Runs `git` with [arguments] in the repository and returns its output.
  Future<String> run(List<String> arguments) async =>
      (await _git.run(arguments, workingDirectory: path)).trim();

  /// Stages a symbolic link at [path] that points to [target].
  ///
  /// The link is not created in the working tree, so that this works on file
  /// systems without links. Commit it with [commitStaged].
  Future<void> stageLink(String path, String target) async {
    final id = await _git.run(
      ['hash-object', '-w', '--stdin'],
      workingDirectory: this.path,
      stdin: utf8.encode(target),
    );
    await run([
      'update-index',
      '--add',
      '--cacheinfo',
      '120000,${id.trim()},$path',
    ]);
  }

  /// Commits what is staged and returns the id of the commit.
  Future<CommitId> commitStaged({String message = 'commit'}) async {
    await run(['commit', '--quiet', '--allow-empty', '--message', message]);
    return CommitId(await run(['rev-parse', 'HEAD']));
  }

  /// Commits [files], added to the files of the previous commit, and returns
  /// the id of the commit.
  Future<CommitId> commit(
    List<d.Descriptor> files, {
    String message = 'commit',
  }) async {
    await d.dir(name, files).create();
    await run(['add', '--all']);
    await run(['commit', '--quiet', '--allow-empty', '--message', message]);
    return CommitId(await run(['rev-parse', 'HEAD']));
  }
}
