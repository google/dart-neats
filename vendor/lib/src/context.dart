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

import 'dart:io'
    show
        Directory,
        File,
        FileLock,
        FileMode,
        FileSystemEntity,
        FileSystemEntityType,
        Platform,
        RandomAccessFile;

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

/// Environment that the commands of `package:vendor` run in.
///
/// This holds the location of the root package and everything that reaches
/// outside the process, so that tests can replace it.
final class VendorContext {
  /// Absolute path to the folder of the root package.
  final String root;

  /// Package repository used for entries in `vendor.yaml` whose `hosted` has
  /// no `url`.
  final Uri defaultHostedUrl;

  /// Client for requests to package repositories.
  final http.Client client;

  /// Environment variables for the processes that are started.
  final Map<String, String> environment;

  final void Function(String message) _log;
  final void Function(String message) _warning;

  VendorContext({
    required String root,
    required this.defaultHostedUrl,
    required this.client,
    Map<String, String>? environment,
    required void Function(String message) log,
    required void Function(String message) warning,
  }) : root = p.normalize(p.absolute(root)),
       environment = environment ?? Platform.environment,
       _log = log,
       _warning = warning;

  /// Reports progress to the user.
  void log(String message) => _log(message);

  /// Reports something the user should look at, without failing.
  void warning(String message) => _warning(message);

  /// Path of the `dart` executable that runs this program.
  String get dartExecutable => Platform.resolvedExecutable;

  /// Absolute path of [path], which is relative to [root] and uses `/` as
  /// separator.
  String resolve(String path) => p.joinAll([root, ...path.split('/')]);

  /// Absolute path of the folder holding the vendored package [name].
  String vendoredFolder(String name) => resolve('$thirdPartyFolder/$name');

  /// Absolute path of the folder holding the scratch repository for [name].
  String cacheFolder(String name) => resolve('.dart_tool/vendor/cache/$name');

  /// Absolute path of the folder holding the repository that the commits of
  /// the git source of [name] are fetched into.
  String gitFolder(String name) => resolve('.dart_tool/vendor/git/$name');

  /// Waits until no other command runs in the root package, and makes other
  /// commands wait until the returned file is closed.
  ///
  /// This is a lock of the operating system on `.dart_tool/vendor/lock`,
  /// which is gone when the process is, however it ends.
  Future<RandomAccessFile> lock() async {
    final file = File(resolve('.dart_tool/vendor/lock'))
      ..createSync(recursive: true);
    final opened = await file.open(mode: FileMode.write);
    return await opened.lock(FileLock.blockingExclusive);
  }

  /// Runs [fn] with a new temporary folder that is deleted afterwards.
  ///
  /// The folder is `.dart_tool/vendor/git.tmp.<n>/`, on the same file system
  /// as the root package so that its contents can be renamed into place.
  Future<T> withTempFolder<T>(Future<T> Function(String folder) fn) async {
    final scratch = Directory(resolve('.dart_tool/vendor'))
      ..createSync(recursive: true);
    final folder = scratch.createTempSync('git.tmp.');
    try {
      return await fn(folder.path);
    } finally {
      folder.deleteSync(recursive: true);
    }
  }

  /// Deletes the temporary folders that commands that were killed left behind.
  ///
  /// The caller holds the [lock], so no folder belongs to a running command.
  void deleteTempFolders() {
    final scratch = Directory(resolve('.dart_tool/vendor'));
    for (final entity in scratch.listSync(followLinks: false)) {
      if (entity is Directory &&
          p.basename(entity.path).startsWith('git.tmp.')) {
        entity.deleteSync(recursive: true);
      }
    }
  }
}

/// Folder that vendored packages are placed in, relative to the root package.
const thirdPartyFolder = 'lib/src/third_party';

/// Whether there is a file, folder or link at [path].
bool exists(String path) =>
    FileSystemEntity.typeSync(path, followLinks: false) !=
    FileSystemEntityType.notFound;
