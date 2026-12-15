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
import 'dart:io' show Directory, File;

import 'package:path/path.dart' as p;

import '../context.dart';
import '../model/lock.dart';
import '../model/operation.dart';
import '../model/result.dart';
import '../project.dart';
import '../stack.dart';
import '../util/exceptions.dart';
import 'patch.dart' show finishPatches;
import 'sync.dart';

/// Continues the command that stopped on a conflict, with the vendored folder
/// as the resolution.
///
/// The files of the folder become the result of the patch that had conflicts,
/// then the remaining patches are applied. A `sync` goes on with the packages
/// that were not synced yet.
///
/// Returns a [SyncResult] or a [PatchResult], depending on the command that is
/// continued. The result has a conflict when another patch does not apply.
///
/// Throws [VendorFailure] if no command is waiting, or a file that had
/// conflicts still has conflict markers.
Future<Result> continueOperation(VendorContext ctx) async {
  final project = Project.load(ctx, duringOperation: true);
  final operation = _requireOperation(ctx);
  final name = operation.name;
  final store = await project.store(name);
  final disk = await project.diskTree(store, name);
  if (disk == null) {
    throw VendorFailure(
      ExitCode.data,
      '$thirdPartyFolder/$name does not exist, run `dart run vendor abort`.',
    );
  }
  for (final path in operation.files) {
    final file = File(
      p.joinAll([ctx.vendoredFolder(name), ...path.split('/')]),
    );
    if (file.existsSync() && _hasConflictMarkers(file)) {
      throw VendorFailure(
        ExitCode.data,
        '$thirdPartyFolder/$name/$path still has conflict markers.',
      );
    }
  }

  final locked = LockedDependency.fromJson(operation.locked);
  final built = await store.loadStack(conflictStackName);
  if (built.isEmpty) {
    // The scratch repository was deleted since the command stopped.
    throw VendorFailure(
      ExitCode.data,
      'What the command "${operation.command}" built for '
      '$thirdPartyFolder/$name before the conflict is gone, run '
      '`dart run vendor abort`.',
    );
  }
  final applied = await store.loadStack(appliedStackName);
  final outcome = await project.applyPatches(
    store,
    name,
    Stack.fromLabeledTrees(built).push(operation.conflict, disk),
    operation.remaining,
    old: applied.isEmpty ? null : Stack.fromLabeledTrees(applied),
  );
  // The operation is forgotten once its result is in place: a conflict in a
  // later patch replaces it, a failure leaves it to be continued again.
  if (operation.command == 'push') {
    final result = await finishPatches(
      project,
      store,
      name,
      outcome,
      locked,
      disk: disk,
    );
    if (result.conflict == null) {
      Operation.clear(ctx);
    }
    return result;
  }
  switch (outcome) {
    case StackConflict(:final slug, :final files):
      await project.stopOnConflict(
        store,
        name,
        outcome,
        locked,
        command: 'sync',
      );
      return SyncResult(
        packages: const [],
        rewrittenFiles: const [],
        conflict: Conflict(name: name, patch: slug, files: files),
      );
    case StackBuilt(:final stack):
      await project.finishStack(store, name, stack, locked, disk: disk);
      Operation.clear(ctx);
      final result = await sync(ctx);
      return SyncResult(
        packages: [
          for (final package in result.packages)
            package.name == name ? PackageUpdated(name) : package,
        ],
        rewrittenFiles: result.rewrittenFiles,
        conflict: result.conflict,
      );
  }
}

/// Gives up the command that stopped on a conflict.
///
/// The vendored folder with the conflict gets the files it had before the
/// command. Packages that the command finished before the conflict stay as
/// they are.
///
/// Throws [VendorFailure] if no command is waiting.
Future<AbortResult> abortOperation(VendorContext ctx) async {
  final project = Project.load(ctx, duringOperation: true);
  final operation = _requireOperation(ctx);
  final name = operation.name;
  final store = await project.store(name);
  final applied = await store.loadStack(appliedStackName);
  Operation.clear(ctx);
  if (applied.isEmpty) {
    // The scratch repository was deleted since the command stopped.
    final folder = Directory(ctx.vendoredFolder(name));
    if (folder.existsSync()) {
      folder.deleteSync(recursive: true);
    }
    throw VendorFailure(
      ExitCode.data,
      'The files of $thirdPartyFolder/$name from before the conflict are '
      'gone, run `dart run vendor sync --force` to build them again.',
    );
  }
  await project.place(store, name, Stack.fromLabeledTrees(applied).tipTree);
  return AbortResult(name);
}

Operation _requireOperation(VendorContext ctx) =>
    Operation.read(ctx) ??
    (throw VendorFailure(
      ExitCode.usage,
      'No command is waiting to be continued or aborted.',
    ));

/// Whether [file] has a line that starts or ends a conflict.
bool _hasConflictMarkers(File file) => const LineSplitter()
    .convert(utf8.decode(file.readAsBytesSync(), allowMalformed: true))
    .any((line) => line.startsWith('<<<<<<< ') || line.startsWith('>>>>>>> '));
