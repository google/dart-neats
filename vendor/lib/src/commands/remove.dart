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
import 'dart:io' show File;

import '../config.dart';
import '../config_editor.dart';
import '../context.dart';
import '../exceptions.dart';
import '../project.dart';
import '../pub.dart';
import '../result.dart';
import 'sync.dart';

/// Stops vendoring the package in the folder [name].
///
/// This removes the entry and the rewrites to it from `vendor.yaml`, then
/// syncs, which deletes the folder and its patch files and reverses the
/// rewrites. When imports were rewritten to the folder, the package is added
/// back to `pubspec.yaml`, unless it is a dependency or a dev dependency there
/// already, which is kept as it is.
///
/// Throws [VendorFailure] if:
///  * [name] is not in `vendor.yaml`,
///  * the folder has changes that are not in a patch, unless [force] is set,
///  * the package cannot be added to `pubspec.yaml`, after it was removed.
Future<RemoveResult> remove(
  VendorContext ctx,
  String name, {
  bool force = false,
}) async {
  final project = Project.load(ctx);
  final config = project.config;
  final dependency = config.dependencies[name];
  if (dependency == null) {
    throw VendorFailure(ExitCode.usage, '$name is not in vendor.yaml.');
  }
  final package = dependency.package;
  final wasImported =
      config.importRewrites.containsValue(name) ||
      config.dependencies.values.any(
        (other) => other.importRewrites.containsValue(name),
      );

  final configFile = File(ctx.resolve('vendor.yaml'));
  final savedConfig = configFile.readAsStringSync();
  (ConfigEditor.read(ctx)..removeDependency(name)).save();
  final SyncResult result;
  var done = false;
  try {
    result = await sync(ctx, force: force);
    done = true;
  } finally {
    if (!done) {
      configFile.writeAsStringSync(savedConfig);
    }
  }

  String? added;
  final pubspec = project.root.pubspec;
  if (wasImported &&
      !pubspec.dependencies.containsKey(package) &&
      !pubspec.devDependencies.containsKey(package)) {
    final descriptor = switch (dependency.source) {
      HostedSource(:final version, hostedUrl: null) => '$package:^$version',
      HostedSource(:final version, :final hostedUrl?) =>
        '$package:${jsonEncode({'hosted': '$hostedUrl', 'version': '^$version'})}',
      GitSource(:final url, :final ref, :final path) =>
        '$package:${jsonEncode({
          'git': {'url': url, 'ref': ?ref, 'path': path},
        })}',
    };
    try {
      await ctx.pubAdd([descriptor]);
    } on VendorFailure catch (e) {
      throw VendorFailure(
        e.exitCode,
        '$name is no longer vendored, but package $package could not be '
        'added to pubspec.yaml.\n${e.message}',
      );
    }
    added = descriptor;
  }
  return RemoveResult(
    name: name,
    addedDependency: added,
    rewrittenFiles: result.rewrittenFiles,
    conflict: result.conflict,
  );
}
