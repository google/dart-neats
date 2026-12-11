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
import 'dart:io' show Directory;
import 'dart:typed_data' show Uint8List;

import 'package:pubspec_parse/pubspec_parse.dart' show Pubspec;

import '../context.dart';
import '../model/config.dart';
import '../model/lock.dart';
import '../root_package.dart';
import '../store/tree_store.dart';
import '../util/exceptions.dart';
import 'hosted.dart';
import 'model.dart';

/// Stores the files of [package] from [source] in [store].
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
      store,
      source,
      pin is LockedGitSource ? pin : null,
    ),
  };
  for (final entry in unsupportedEntries) {
    if (entry.path == 'pubspec.yaml') {
      throw VendorFailure(
        ExitCode.data,
        'The pubspec.yaml of package $package is a ${entry.reason}.',
      );
    }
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

Future<(TreeId, LockedSource, List<UnsupportedEntry>)> _fetchGit(
  TreeStore store,
  GitSource source,
  LockedGitSource? pin,
) async {
  final package = await store.fetchGitPackage(
    source.url,
    ref: source.ref,
    path: source.path,
    commit: pin?.commit,
  );
  return (
    package.tree,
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
  final (tree, locked) = await _fetchArchive(ctx, store, package, source, pin);
  return (tree, locked, await store.unsupportedEntries(tree));
}

/// Stores the files of the archive of [package] from [source] in the slot
/// `upstream` of [store], with the hash of the archive in the key.
///
/// The hash is known before the archive is downloaded when [pin] or the
/// package repository has it. The archive is then only downloaded when the
/// slot holds another one, and must have that hash.
Future<(TreeId, LockedSource)> _fetchArchive(
  VendorContext ctx,
  TreeStore store,
  String package,
  HostedSource source,
  LockedHostedSource? pin,
) async {
  final hostedUrl = source.url ?? ctx.defaultHostedUrl;
  final version = source.version;

  Map<String, Object?> key(String sha256) => {
    'package': package,
    'version': version.toString(),
    'sha256': sha256,
  };

  Future<ListedVersion> list() async {
    final listing = await listVersions(ctx, hostedUrl, package);
    final listed = listing.versions[version];
    if (listed == null) {
      throw VendorFailure(
        ExitCode.data,
        'Package $package has no version $version on $hostedUrl.',
      );
    }
    return listed;
  }

  Future<Uint8List> download(ListedVersion listed) {
    ctx.log('Downloading $package $version from $hostedUrl');
    return downloadArchive(ctx, listed.archiveUrl);
  }

  Future<void> unpack(Uint8List archive, String folder) {
    // The archive is extracted to a folder that does not exist.
    Directory(folder).deleteSync();
    return unpackArchive(
      ctx,
      package: package,
      version: version,
      archive: archive,
      destination: folder,
    );
  }

  if (pin != null) {
    final tree = await store.cachedTree(
      'upstream',
      key: key(pin.sha256),
      build: (folder) async {
        final archive = await download(await list());
        final sha256 = archiveSha256(archive);
        if (sha256 != pin.sha256) {
          throw VendorFailure(
            ExitCode.data,
            'The archive of $package $version on $hostedUrl has sha256 '
            '$sha256, but vendor.lock pins ${pin.sha256}.',
          );
        }
        await unpack(archive, folder);
      },
    );
    return (tree, pin);
  }

  final listed = await list();
  final expected = listed.archiveSha256;
  if (expected == null) {
    // Only the archive tells its hash.
    final archive = await download(listed);
    final sha256 = archiveSha256(archive);
    final tree = await store.cachedTree(
      'upstream',
      key: key(sha256),
      build: (folder) => unpack(archive, folder),
    );
    return (tree, LockedHostedSource(version, url: hostedUrl, sha256: sha256));
  }
  final tree = await store.cachedTree(
    'upstream',
    key: key(expected),
    build: (folder) async {
      final archive = await download(listed);
      final sha256 = archiveSha256(archive);
      if (sha256 != expected) {
        throw VendorFailure(
          ExitCode.data,
          'The archive of $package $version on $hostedUrl has sha256 '
          '$sha256, but the repository lists $expected.',
        );
      }
      await unpack(archive, folder);
    },
  );
  return (tree, LockedHostedSource(version, url: hostedUrl, sha256: expected));
}
