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

import 'package:path/path.dart' as p;
import 'package:pubspec_parse/pubspec_parse.dart' show Pubspec;

import '../config.dart';
import '../context.dart';
import '../exceptions.dart';
import '../git.dart';
import '../lock.dart';
import '../root_package.dart';
import 'git.dart';
import 'hosted.dart';

/// Ref of the commit holding the upstream files in a scratch repository.
///
/// The ref keeps the commit from being collected.
const _upstreamRef = 'refs/vendor/upstream';

/// The pristine files of a package, stored in a scratch repository.
final class Upstream {
  /// Id of the tree holding the files of the package.
  final String tree;

  /// The source the files came from, pinned.
  final LockedSource source;

  /// The `pubspec.yaml` of the package.
  final Pubspec pubspec;

  /// What the entries of [tree] that are not files are, by path: symbolic
  /// links and submodules. These cannot be vendored.
  final Map<String, String> links;

  Upstream({
    required this.tree,
    required this.source,
    required this.pubspec,
    required this.links,
  });
}

/// Stores the files of [package] from [source] in [repository].
///
/// When [pin] is given, the files must be the ones that were pinned. Files
/// that [repository] holds already are not fetched again.
///
/// A symbolic link in a git repository that leads to a file of the repository
/// is stored as that file.
///
/// Throws [VendorFailure] if the package cannot be fetched or differs from
/// [pin].
Future<Upstream> fetchUpstream(
  VendorContext ctx,
  Repository repository, {
  required String package,
  required Source source,
  LockedSource? pin,
}) async {
  final (tree, locked, links) = switch (source) {
    HostedSource() => await _fetchHosted(
      ctx,
      repository,
      package,
      source,
      pin is LockedHostedSource ? pin : null,
    ),
    GitSource() => await _fetchGit(
      ctx,
      repository,
      package,
      source,
      pin is LockedGitSource ? pin : null,
    ),
  };
  if (links['pubspec.yaml'] case final kind?) {
    throw VendorFailure(
      ExitCode.data,
      'The pubspec.yaml of package $package is a $kind.',
    );
  }
  final pubspec = await repository.readFile(tree, 'pubspec.yaml');
  if (pubspec == null) {
    throw VendorFailure(ExitCode.data, 'Package $package has no pubspec.yaml.');
  }
  final Pubspec parsed;
  try {
    parsed = parsePubspec(pubspec);
  } on FormatException catch (e) {
    throw VendorFailure(
      ExitCode.data,
      'Unable to read the pubspec.yaml of $package: ${e.message}',
    );
  }
  if (parsed.name != package) {
    throw VendorFailure(
      ExitCode.data,
      'Expected package $package and found package ${parsed.name}.',
    );
  }
  return Upstream(tree: tree, source: locked, pubspec: parsed, links: links);
}

Future<(String, LockedSource, Map<String, String>)> _fetchGit(
  VendorContext ctx,
  Repository repository,
  String package,
  GitSource source,
  LockedGitSource? pin,
) async {
  final commit = await fetchGitCommit(
    ctx,
    repository,
    source,
    commit: pin?.commit,
  );
  await repository.updateRef(_upstreamRef, commit);
  final read = await readPackage(repository, commit: commit, path: source.path);
  if (read == null) {
    throw VendorFailure(
      ExitCode.data,
      'There is no folder ${source.path} in ${source.url} at $commit.',
    );
  }
  final (tree, links) = read;
  return (
    tree,
    pin ??
        LockedGitSource(
          source.url,
          ref: source.ref,
          path: source.path,
          commit: commit,
        ),
    links,
  );
}

Future<(String, LockedSource, Map<String, String>)> _fetchHosted(
  VendorContext ctx,
  Repository repository,
  String package,
  HostedSource source,
  LockedHostedSource? pin,
) async {
  final (tree, locked) = await _fetchArchive(
    ctx,
    repository,
    package,
    source,
    pin,
  );
  return (
    tree,
    locked,
    {
      for (final entry in (await repository.entries(tree, recursive: true))!)
        if (!entry.isFile)
          entry.path: entry.isLink ? 'symbolic link' : 'submodule',
    },
  );
}

Future<(String, LockedSource)> _fetchArchive(
  VendorContext ctx,
  Repository repository,
  String package,
  HostedSource source,
  LockedHostedSource? pin,
) async {
  final hostedUrl = source.hostedUrl ?? ctx.defaultHostedUrl;
  final version = source.version;
  final cached = await repository.resolve(_upstreamRef);
  final cachedPin = cached == null
      ? null
      : (await repository.messageOf(cached)).trim();
  String describe(String sha256) => jsonEncode({
    'package': package,
    'version': version.toString(),
    'sha256': sha256,
  });

  if (pin != null && cached != null && cachedPin == describe(pin.sha256)) {
    return (await repository.treeOf(cached), pin);
  }

  final listing = await listVersions(ctx, hostedUrl, package);
  final listed = listing.versions[version];
  if (listed == null) {
    throw VendorFailure(
      ExitCode.data,
      'Package $package has no version $version on $hostedUrl.',
    );
  }
  if (listed.archiveSha256 case final sha256?
      when pin == null && cached != null && cachedPin == describe(sha256)) {
    return (
      await repository.treeOf(cached),
      LockedHostedSource(version, hostedUrl: hostedUrl, sha256: sha256),
    );
  }

  ctx.log('Downloading $package $version from $hostedUrl');
  final archive = await downloadArchive(ctx, listed.archiveUrl);
  final sha256 = archiveSha256(archive);
  if (pin != null && pin.sha256 != sha256) {
    throw VendorFailure(
      ExitCode.data,
      'The archive of $package $version on $hostedUrl has sha256 $sha256, '
      'but vendor.lock pins ${pin.sha256}.',
    );
  }
  if (listed.archiveSha256 case final expected?
      when pin == null && expected != sha256) {
    throw VendorFailure(
      ExitCode.data,
      'The archive of $package $version on $hostedUrl has sha256 $sha256, '
      'but the repository lists $expected.',
    );
  }
  final tree = await ctx.withTempFolder((folder) async {
    final destination = p.join(folder, package);
    await unpackArchive(
      ctx,
      package: package,
      version: version,
      archive: archive,
      destination: destination,
    );
    return await repository.importTree(destination);
  });
  final commit = await repository.commit(tree, message: describe(sha256));
  await repository.updateRef(_upstreamRef, commit);
  return (
    tree,
    pin ?? LockedHostedSource(version, hostedUrl: hostedUrl, sha256: sha256),
  );
}
