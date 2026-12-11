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

import 'dart:async' show StreamTransformer, TimeoutException;
import 'dart:convert' show jsonDecode;
import 'dart:io' show Directory, File, FileSystemException, IOException, gzip;
import 'dart:typed_data' show BytesBuilder, Uint8List;

import 'package:crypto/crypto.dart' show sha256;
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart' show Version;
import 'package:retry/retry.dart' show retry;
import 'package:tar/tar.dart' show TarReader, TypeFlag;

import '../context.dart';
import '../util/exceptions.dart';
import '../version.dart';

const _userAgent =
    'package:vendor/$packageVersion '
    '(+https://github.com/google/dart-neats/tree/master/vendor)';

/// A version of a package, as listed by a package repository.
final class ListedVersion({
  /// Location of the archive of the version.
  required final Uri archiveUrl,

  /// SHA-256 of the archive as lowercase hexadecimal digits, or `null` if the
  /// repository does not provide one.
  required final String? archiveSha256,
});

/// The versions of a package in a package repository.
final class PackageListing({
  /// The version that the repository considers the latest.
  required final Version latest,
  required final Map<Version, ListedVersion> versions,
});

/// Requests [url], trying again when the server fails.
///
/// Throws [VendorFailure] with a message starting with [failure] if there is
/// no response.
Future<http.Response> _get(
  VendorContext ctx,
  Uri url, {
  String? accept,
  required String failure,
}) async {
  try {
    return await retry(
      () async {
        final response = await ctx.client.get(
          url,
          headers: {'User-Agent': _userAgent, 'Accept': ?accept},
        );
        if (response.statusCode >= 500) {
          throw http.ClientException('status ${response.statusCode}', url);
        }
        return response;
      },
      retryIf: (e) =>
          e is IOException ||
          e is http.ClientException ||
          e is TimeoutException,
    );
  } on Exception catch (e) {
    throw VendorFailure(ExitCode.tempFail, '$failure: $e');
  }
}

/// Lists the versions of [package] in the package repository at [hostedUrl].
///
/// Throws [VendorFailure] if the package does not exist or the repository
/// cannot be reached.
Future<PackageListing> listVersions(
  VendorContext ctx,
  Uri hostedUrl,
  String package,
) async {
  final base = hostedUrl.toString();
  final response = await _get(
    ctx,
    Uri.parse('${base.endsWith('/') ? base : '$base/'}api/packages/$package'),
    accept: 'application/vnd.pub.v2+json',
    failure: 'Unable to list the versions of $package from $hostedUrl',
  );
  if (response.statusCode == 404) {
    throw VendorFailure(
      ExitCode.data,
      'Package $package does not exist on $hostedUrl.',
    );
  }
  if (response.statusCode != 200) {
    throw VendorFailure(
      ExitCode.unavailable,
      'Unable to list the versions of $package from $hostedUrl: '
      'status ${response.statusCode}. Repositories that require '
      'authentication are not supported.',
    );
  }
  final failure = VendorFailure(
    ExitCode.data,
    'Unable to understand the versions of $package listed by $hostedUrl.',
  );
  try {
    final listing = jsonDecode(response.body);
    if (listing case {
      'latest': {'version': final String latest},
      'versions': final List<Object?> versions,
    }) {
      return PackageListing(
        latest: Version.parse(latest),
        versions: {
          for (final entry in versions)
            if (entry case {
              'version': final String version,
              'archive_url': final String archiveUrl,
            })
              Version.parse(version): ListedVersion(
                archiveUrl: _parseArchiveUrl(archiveUrl),
                archiveSha256: switch (entry) {
                  {'archive_sha256': final String hash} => hash.toLowerCase(),
                  _ => null,
                },
              ),
        },
      );
    }
    throw failure;
  } on FormatException {
    throw failure;
  }
}

Uri _parseArchiveUrl(String url) {
  final parsed = Uri.parse(url);
  if (!parsed.isScheme('http') && !parsed.isScheme('https')) {
    throw FormatException('Not a URL of an archive', url);
  }
  return parsed;
}

/// Downloads the archive of a package version from [url].
///
/// Throws [VendorFailure] if the archive cannot be downloaded.
Future<Uint8List> downloadArchive(VendorContext ctx, Uri url) async {
  final response = await _get(ctx, url, failure: 'Unable to download $url');
  if (response.statusCode != 200) {
    throw VendorFailure(
      ExitCode.unavailable,
      'Unable to download $url: status ${response.statusCode}. Repositories '
      'that require authentication are not supported.',
    );
  }
  return response.bodyBytes;
}

/// SHA-256 of [archive] as lowercase hexadecimal digits.
String archiveSha256(Uint8List archive) => sha256.convert(archive).toString();

/// Extracts the files of the [archive] of [package] [version] into
/// [destination], an empty folder.
///
/// The archive is a tar stream compressed with gzip, with the files of the
/// package at its root. It must end with the end-of-archive marker of the tar
/// stream, and what follows the marker is not read. File modes and times are
/// ignored.
///
/// Throws if [destination] is not an empty folder.
///
/// Throws [VendorFailure], with some of the files left in [destination], if:
///  * the gzip or tar data is malformed,
///  * the archive ends without the end-of-archive marker,
///  * an entry is neither a file nor a folder,
///  * the name of an entry is absolute, has a `..` segment, or leads to a
///    path outside of [destination],
///  * a file or folder cannot be created.
Future<void> unpackArchive({
  required String package,
  required Version version,
  required Uint8List archive,
  required String destination,
}) async {
  if (Directory(destination).listSync().isNotEmpty) {
    throw ArgumentError.value(destination, 'destination', 'Must be empty');
  }
  Never fail(String reason) => throw VendorFailure(
    ExitCode.data,
    'Unable to extract the archive of $package $version: $reason',
  );

  // Whether the reader was told that the decoded data has ended.
  var ended = false;
  final reader = TarReader(
    Stream<List<int>>.value(archive)
        .transform(gzip.decoder)
        .transform(
          StreamTransformer.fromHandlers(
            handleDone: (sink) {
              ended = true;
              sink.close();
            },
          ),
        ),
  );
  try {
    while (await reader.moveNext()) {
      final entry = reader.current;
      final name = entry.name;
      final segments = [
        for (final segment in name.split('/'))
          if (segment.isNotEmpty && segment != '.') segment,
      ];
      if (segments.isEmpty && entry.type == TypeFlag.dir) {
        // The root of the package.
        continue;
      }
      final path = p.joinAll([destination, ...segments]);
      // On Windows a segment can have a drive or a `\`, which lead elsewhere.
      if (name.startsWith('/') ||
          segments.contains('..') ||
          !p.isWithin(destination, path)) {
        fail('the entry $name is not a path in the package.');
      }
      switch (entry.type) {
        case TypeFlag.dir:
          Directory(path).createSync(recursive: true);
        case TypeFlag.reg || TypeFlag.regA:
          final contents = BytesBuilder();
          await entry.contents.forEach(contents.add);
          File(path)
            ..parent.createSync(recursive: true)
            ..writeAsBytesSync(contents.takeBytes());
        case TypeFlag.symlink:
          fail('the entry $name is a symbolic link.');
        case TypeFlag.link:
          fail('the entry $name is a hard link.');
        default:
          fail(
            'the entry $name is neither a file nor a folder '
            '(${entry.type.name}).',
          );
      }
    }
  } on FormatException catch (e) {
    fail('${e.message}.');
  } on FileSystemException catch (e) {
    fail('$e.');
  } finally {
    await reader.cancel();
  }
  // The reader stops at the end-of-archive marker, or when the data ends
  // between two entries. It learns that the data has ended from the done
  // event alone, which sets [ended] on its way to the reader. So when
  // [ended] is not set, the reader stopped at the marker.
  if (ended) {
    fail('the archive ends without an end-of-archive marker.');
  }
}
