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

import 'dart:io' show File;

import 'package:pub_semver/pub_semver.dart' show Version;

import '../config_editor.dart';
import '../context.dart';
import '../model/config.dart';
import '../model/result.dart';
import '../project.dart';
import '../source/hosted.dart';
import '../util/exceptions.dart';
import 'sync.dart';

/// Changes what the vendored folder [name] is pinned to, then syncs.
///
/// A hosted package gets the version [target], or the latest one. A package
/// from git gets the ref [target] when given, and the commit that its ref
/// names now.
///
/// The patches of the package are merged into the new source, see [sync].
/// `vendor.yaml` is restored when this fails.
///
/// Throws [VendorFailure] if [name] is not in `vendor.yaml`, [target] is not a
/// version of a hosted package, or `vendor sync` fails.
Future<SyncResult> upgrade(
  VendorContext ctx,
  String name, {
  String? target,
  bool force = false,
}) async {
  final project = Project.load(ctx);
  final dependency = project.config.dependencies[name];
  if (dependency == null) {
    throw VendorFailure(ExitCode.usage, '$name is not in vendor.yaml.');
  }
  final configFile = File(ctx.resolve('vendor.yaml'));
  final savedConfig = configFile.readAsStringSync();
  final editor = ConfigEditor.read(ctx);
  switch (dependency.source) {
    case HostedSource(:final url):
      final Version version;
      try {
        version = target != null
            ? Version.parse(target)
            : (await listVersions(
                ctx,
                url ?? ctx.defaultHostedUrl,
                dependency.package,
              )).latest;
      } on FormatException {
        throw VendorFailure(ExitCode.usage, '"$target" is not a version.');
      }
      editor.setEntry(name, ['hosted', 'version'], version.toString());
    case GitSource():
      if (target != null) {
        editor.setEntry(name, ['git', 'ref'], target);
      }
  }
  editor.save();

  final SyncResult result;
  var done = false;
  try {
    result = await sync(ctx, force: force, repin: {name});
    done = true;
  } finally {
    if (!done) {
      configFile.writeAsStringSync(savedConfig);
    }
  }
  if (result.conflict == null) {
    for (final missing in Project.load(ctx).missingDependencies(name)) {
      ctx.warning(
        '$name depends on $missing, which is neither vendored nor a '
        'dependency of the root package.',
      );
    }
  }
  return result;
}
