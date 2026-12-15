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

import 'package:pub_semver/pub_semver.dart' show Version;
import 'package:pubspec_parse/pubspec_parse.dart' show Pubspec;

import '../context.dart';
import '../model/config.dart';
import '../model/lock.dart';
import '../root_package.dart';
import '../store/tree_store.dart';
import '../util/exceptions.dart';
import 'git.dart';
import 'hosted.dart';
import 'model.dart';

/// Stores the files of [package] from [source] in [store], for the vendored
/// folder [name].
///
/// When [pin] is given, the files must be the ones that were pinned. Files
/// that [store] holds already are not fetched again.
///
/// A symbolic link in a git repository that leads to a file of the repository
/// is stored as that file.
///
/// Throws [VendorFailure] if the package cannot be fetched or differs from
/// [pin].
Future<Upstream> fetchUpstream(
  VendorContext ctx,
  TreeStore store, {
  required String name,
  required String package,
  required Source source,
  LockedSource? pin,
}) async {
  final (tree, locked, unsupportedEntries) = switch (source) {
    HostedSource() => await _fetchHosted(
      ctx,
      store,
      package,
      source,
      pin is LockedHostedSource ? pin : null,
    ),
    GitSource() => await _fetchGit(
      ctx,
      store,
      name,
      source,
      pin is LockedGitSource ? pin : null,
    ),
  };
  if (unsupportedEntries.at('pubspec.yaml') case final entry?) {
    throw VendorFailure(
      ExitCode.data,
      'The pubspec.yaml of package $package is a ${entry.reason}.',
    );
  }
  final pubspec = await store.readFile(tree, 'pubspec.yaml');
  if (pubspec == null) {
    throw VendorFailure(ExitCode.data, 'Package $package has no pubspec.yaml.');
  }
  final Pubspec parsed;
  try {
    parsed = parsePubspec(utf8.decode(pubspec, allowMalformed: true));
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
  return Upstream(
    tree: tree,
    source: locked,
    pubspec: parsed,
    unsupportedEntries: unsupportedEntries,
  );
}

/// Stores the files of the package that [source] names in the slot
/// `upstream` of [store].
///
/// The commit and the folder of the package decide what the files are, so
/// they are the key.
Future<(TreeId, LockedSource, List<UnsupportedEntry>)> _fetchGit(
  VendorContext ctx,
  TreeStore store,
  String name,
  GitSource source,
  LockedGitSource? pin,
) async {
  final package = await fetchGitPackage(ctx, name, source, commit: pin?.commit);
  final tree = await store.cachedGitPackageTree(
    commit: package.commit,
    path: source.path,
    build: package.exportTo,
  );
  return (
    tree,
    pin ??
        LockedGitSource(
          source.url,
          ref: source.ref,
          path: source.path,
          commit: package.commit,
        ),
    package.unsupportedEntries,
  );
}

Future<(TreeId, LockedSource, List<UnsupportedEntry>)> _fetchHosted(
  VendorContext ctx,
  TreeStore store,
  String package,
  HostedSource source,
  LockedHostedSource? pin,
) async {
  final hostedUrl = source.url ?? ctx.defaultHostedUrl;
  final (tree, locked) = pin == null
      ? await _fetchArchive(ctx, store, package, source.version, hostedUrl)
      : (await _fetchPinnedArchive(ctx, store, package, pin, hostedUrl), pin);
  // An archive is extracted to files and folders, or not at all.
  return (tree, locked, const <UnsupportedEntry>[]);
}

/// Downloads the archive of [package] [version] from [hostedUrl] and stores
/// its files in the slot `upstream` of [store].
///
/// Returns the tree of the files and the source pinned to the archive.
///
/// Throws [VendorFailure] if the version does not exist, the archive is not
/// the one that the package repository lists, or it cannot be extracted.
Future<(TreeId, LockedHostedSource)> _fetchArchive(
  VendorContext ctx,
  TreeStore store,
  String package,
  Version version,
  Uri hostedUrl,
) async {
  final listed = await _listedVersion(ctx, hostedUrl, package, version);
  ctx.log('Downloading $package $version from $hostedUrl');
  final archive = await downloadArchive(ctx, listed.archiveUrl);
  final sha256 = archiveSha256(archive);
  if (listed.archiveSha256 case final expected? when expected != sha256) {
    throw VendorFailure(
      ExitCode.data,
      'The archive of $package $version on $hostedUrl has sha256 $sha256, '
      'but the repository lists $expected.',
    );
  }
  final tree = await store.cachedArchiveTree(
    package: package,
    version: version,
    sha256: sha256,
    build: (folder) => unpackArchive(
      package: package,
      version: version,
      archive: archive,
      destination: folder,
    ),
  );
  return (tree, LockedHostedSource(version, url: hostedUrl, sha256: sha256));
}

/// Returns the files of the archive that [pin] names, from the slot
/// `upstream` of [store].
///
/// Nothing is requested when the slot holds them. Otherwise the archive is
/// downloaded from [hostedUrl].
///
/// Throws [VendorFailure] if the version does not exist, the archive is not
/// the pinned one, or it cannot be extracted.
Future<TreeId> _fetchPinnedArchive(
  VendorContext ctx,
  TreeStore store,
  String package,
  LockedHostedSource pin,
  Uri hostedUrl,
) => store.cachedArchiveTree(
  package: package,
  version: pin.version,
  sha256: pin.sha256,
  build: (folder) async {
    final version = pin.version;
    final listed = await _listedVersion(ctx, hostedUrl, package, version);
    ctx.log('Downloading $package $version from $hostedUrl');
    final archive = await downloadArchive(ctx, listed.archiveUrl);
    final sha256 = archiveSha256(archive);
    if (sha256 != pin.sha256) {
      throw VendorFailure(
        ExitCode.data,
        'The archive of $package $version on $hostedUrl has sha256 $sha256, '
        'but vendor.lock pins ${pin.sha256}.',
      );
    }
    await unpackArchive(
      package: package,
      version: version,
      archive: archive,
      destination: folder,
    );
  },
);

/// The slot `upstream` of a store, which holds the files of the package as
/// they were fetched.
extension on TreeStore {
  /// Returns the files of the archive of [package] [version] that has the
  /// hash [sha256], which [build] writes when the slot holds other files.
  Future<TreeId> cachedArchiveTree({
    required String package,
    required Version version,
    required String sha256,
    required Future<void> Function(String folder) build,
  }) => cachedTree(
    'upstream',
    key: {'package': package, 'version': version.toString(), 'sha256': sha256},
    build: build,
  );

  /// Returns the files of the package in the folder [path] of the commit
  /// [commit] of a git repository, which [build] writes when the slot holds
  /// other files.
  Future<TreeId> cachedGitPackageTree({
    required String commit,
    required String path,
    required Future<void> Function(String folder) build,
  }) => cachedTree(
    'upstream',
    key: {'source': 'git', 'commit': commit, 'path': path},
    build: build,
  );
}

/// Looks up [version] of [package] in the package repository at [hostedUrl].
///
/// Throws [VendorFailure] if the package has no such version.
Future<ListedVersion> _listedVersion(
  VendorContext ctx,
  Uri hostedUrl,
  String package,
  Version version,
) async {
  final listing = await listVersions(ctx, hostedUrl, package);
  return listing.versions[version] ??
      (throw VendorFailure(
        ExitCode.data,
        'Package $package has no version $version on $hostedUrl.',
      ));
}
