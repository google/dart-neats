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

import 'package:pub_semver/pub_semver.dart' show Version;
import 'package:pubspec_parse/pubspec_parse.dart'
    show
        Dependency,
        GitDependency,
        HostedDependency,
        HostedDetails,
        PathDependency,
        SdkDependency;

import '../config_editor.dart';
import '../context.dart';
import '../model/config.dart';
import '../model/result.dart';
import '../project.dart';
import '../pub.dart';
import '../root_package.dart';
import '../source/hosted.dart';
import '../source/upstream.dart';
import '../util/exceptions.dart';
import 'sync.dart';

/// Vendors [package] into the folder [name], which defaults to the name of
/// the package.
///
/// This edits `vendor.yaml` and `pubspec.yaml`, then syncs:
///  1. The package comes from [git] when given. Otherwise [version] is
///     vendored, which defaults to the version that the root package resolves
///     to, or else to the latest version.
///  2. The SDK constraint in `pubspec.yaml` is raised to what the package
///     requires.
///  3. A dependency of the package that is vendored already is rewritten to
///     the vendored folder. Other dependencies are added to `pubspec.yaml`,
///     unless they are there already. A dev dependency becomes a dependency,
///     as it is declared.
///  4. With [rewrite], imports of the package in the root package are
///     rewritten and the package is removed from `pubspec.yaml`, unless a
///     vendored package still takes it from pub.
///  5. If the vendored code has analysis errors at the language version of the
///     root package, which is newer than its own, it gets
///     `language_version: upstream`.
///
/// Both files are restored when this fails.
///
/// Throws [VendorFailure] if:
///  * [name] is vendored already,
///  * the package cannot be fetched,
///  * a dependency of the package conflicts with the dependencies of the root
///    package, in which case that dependency has to be vendored first,
///  * `vendor sync` fails.
Future<AddResult> add(
  VendorContext ctx,
  String package, {
  Version? version,
  GitSource? git,
  String? name,
  bool rewrite = true,
}) async {
  name ??= package;
  if (!isValidName(package)) {
    throw VendorFailure(ExitCode.usage, '"$package" is not a package name.');
  }
  if (!isValidName(name) || reservedNames.contains(name)) {
    throw VendorFailure(
      ExitCode.usage,
      '"$name" cannot be the name of a vendored package.',
    );
  }
  final configFile = File(ctx.resolve('vendor.yaml'));
  final savedConfig = configFile.existsSync()
      ? configFile.readAsStringSync()
      : null;
  if (savedConfig == null) {
    configFile.writeAsStringSync('');
  }
  final savedPubspec = ctx.savePubspec();
  var done = false;
  try {
    final result = await _add(
      ctx,
      package,
      version: version,
      git: git,
      name: name,
      rewrite: rewrite,
    );
    done = true;
    return result;
  } finally {
    if (!done) {
      if (savedConfig == null) {
        configFile.deleteSync();
      } else {
        configFile.writeAsStringSync(savedConfig);
      }
      ctx.restorePubspec(savedPubspec);
    }
  }
}

Future<AddResult> _add(
  VendorContext ctx,
  String package, {
  required Version? version,
  required GitSource? git,
  required String name,
  required bool rewrite,
}) async {
  final project = Project.load(ctx);
  final config = project.config;
  final root = project.root;
  if (config.dependencies.containsKey(name) ||
      project.lock.dependencies.containsKey(name)) {
    throw VendorFailure(
      ExitCode.usage,
      '$name is vendored already. Use `dart run vendor upgrade $name` to '
      'change its version, or --name to vendor a second copy.',
    );
  }
  if (rewrite && config.importRewrites.containsKey(package)) {
    throw VendorFailure(
      ExitCode.usage,
      'Imports of package:$package in the root package are rewritten to '
      '${config.importRewrites[package]} already. Pass --no-rewrite to '
      'vendor a second copy.',
    );
  }

  final Source source =
      git ??
      HostedSource(
        version ??
            await ctx.resolvedVersion(package) ??
            (await listVersions(ctx, ctx.defaultHostedUrl, package)).latest,
      );
  final upstream = await fetchUpstream(
    ctx,
    await project.store(name),
    name: name,
    package: package,
    source: source,
  );

  String? sdkConstraint;
  final requiredSdk = sdkLowerBound(upstream.pubspec);
  if (requiredSdk != null && requiredSdk > root.sdk) {
    final current = root.pubspec.environment['sdk']!;
    sdkConstraint = ctx.raiseSdkConstraint(current, requiredSdk);
    if (sdkConstraint == null) {
      throw VendorFailure(
        ExitCode.config,
        'Package $package requires Dart SDK $requiredSdk, which the SDK '
        'constraint "$current" in pubspec.yaml does not allow.',
      );
    }
    ctx.log('Raised the SDK constraint in pubspec.yaml to $sdkConstraint');
  }

  final rewrites = <String, String>{};
  final missing = <String, String>{};
  for (final MapEntry(key: dependency, value: wanted)
      in upstream.pubspec.dependencies.entries) {
    final vendored = config.dependencies.containsKey(dependency)
        ? dependency
        : config.dependencies.entries
              .where((e) => e.value.package == dependency)
              .firstOrNull
              ?.key;
    if (vendored != null) {
      rewrites[dependency] = vendored;
      continue;
    }
    final regular = root.pubspec.dependencies[dependency];
    final provided = regular ?? root.pubspec.devDependencies[dependency];
    if (provided != null) {
      if (wanted is HostedDependency &&
          provided is HostedDependency &&
          !provided.version.allowsAny(wanted.version)) {
        throw VendorFailure(
          ExitCode.data,
          'Package $package depends on $dependency ${wanted.version}, and '
          'the root package depends on $dependency ${provided.version}. '
          'Vendor $dependency first, with '
          '`dart run vendor add $dependency --no-rewrite`.',
        );
      }
      if (regular == null) {
        // The vendored code is in `lib/`, which cannot use a dev dependency.
        missing[dependency] =
            _descriptor(dependency, provided) ??
            (throw VendorFailure(
              ExitCode.data,
              'Package $package depends on $dependency, which is a dev '
              'dependency of the root package from a git repository or a '
              'path. Move $dependency to the dependencies in pubspec.yaml '
              'or vendor it first.',
            ));
      }
      continue;
    }
    missing[dependency] =
        _descriptor(dependency, wanted) ??
        (throw VendorFailure(
          ExitCode.data,
          'Package $package depends on $dependency from a git repository or '
          'a path. Add $dependency to pubspec.yaml or vendor it first.',
        ));
  }

  final editor = ConfigEditor.read(ctx)
    ..addDependency(name, {
      'package': package,
      if (source is GitSource)
        'git': source.toJson()
      else
        'hosted': source.toJson(),
      if (rewrites.isNotEmpty) 'import_rewrites': rewrites,
    });
  if (rewrite) {
    editor.addRootRewrite(package, name);
  }
  editor.save();

  // A vendored package that takes the package from pub keeps needing it.
  final users = [
    for (final other in config.dependencies.keys)
      if (project.pubDependencies(other).contains(package)) other,
  ];
  if (rewrite && users.isNotEmpty) {
    ctx.warning(
      '${users.join(', ')} still ${users.length == 1 ? 'uses' : 'use'} '
      'package:$package from pub, which stays in pubspec.yaml. Add '
      '"$package: $name" to the import_rewrites of '
      '${users.length == 1 ? 'its entry' : 'their entries'} in vendor.yaml to '
      'use the vendored copy.',
    );
  }

  // Dependencies are resolved before analyzing, by one command or the other.
  var resolved = false;
  final removed =
      rewrite &&
      users.isEmpty &&
      (root.pubspec.dependencies.containsKey(package) ||
          root.pubspec.devDependencies.containsKey(package));
  if (removed) {
    await ctx.pubRemove([package]);
    resolved = true;
  }
  if (missing.isNotEmpty) {
    try {
      await ctx.pubAdd(missing.values.toList());
    } on VendorFailure catch (e) {
      throw VendorFailure(
        e.exitCode,
        '${e.message}\n\n'
        'The dependencies of $package cannot be added to pubspec.yaml. '
        'Vendor the dependency that conflicts first, with '
        '`dart run vendor add <package> --no-rewrite`.',
      );
    }
    resolved = true;
  }
  if (!resolved) {
    await ctx.pubGet();
  }

  final result = await sync(ctx);
  if (result.conflict case final conflict?) {
    throw VendorFailure(
      ExitCode.tempFail,
      'Patch ${conflict.patch} of ${conflict.name} has conflicts. Resolve '
      'them, run `dart run vendor continue`, then add $package again.',
    );
  }

  var errors = await ctx.analysisErrors('$thirdPartyFolder/$name');
  if (errors > 0) {
    final newRoot = RootPackage.read(ctx);
    if (requiredSdk != null &&
        Version(requiredSdk.major, requiredSdk.minor, 0) <
            Version(newRoot.sdk.major, newRoot.sdk.minor, 0)) {
      ctx.log(
        '$thirdPartyFolder/$name has analysis errors at language version '
        '${newRoot.languageVersion}, setting language_version: upstream',
      );
      ConfigEditor.read(ctx)
        ..setEntry(name, ['language_version'], 'upstream')
        ..save();
      await sync(ctx);
      errors = await ctx.analysisErrors('$thirdPartyFolder/$name');
    }
    if (errors > 0) {
      ctx.warning('$thirdPartyFolder/$name has $errors analysis errors.');
    }
  }

  return AddResult(
    name: name,
    entry: Project.load(ctx).lock.dependencies[name]!.toJson(),
    addedDependencies: missing.keys.toList(),
    removedDependency: removed,
    sdkConstraint: sdkConstraint,
    rewrittenFiles: result.rewrittenFiles,
  );
}

/// Returns the argument of `dart pub add` that declares [dependency] on the
/// package [name], or `null` if it comes from a git repository or a path.
String? _descriptor(String name, Dependency dependency) => switch (dependency) {
  HostedDependency(:final version, hosted: HostedDetails(:final url?)) =>
    '$name:${jsonEncode({'hosted': '$url', 'version': '$version'})}',
  HostedDependency(:final version) => '$name:$version',
  SdkDependency(:final sdk) => '$name:${jsonEncode({'sdk': sdk})}',
  GitDependency() || PathDependency() => null,
};
