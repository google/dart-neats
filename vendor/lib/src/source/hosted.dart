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

import 'dart:async' show TimeoutException;
import 'dart:convert' show jsonDecode, jsonEncode;
import 'dart:io'
    show ContentType, Directory, HttpServer, IOException, InternetAddress;
import 'dart:typed_data' show Uint8List;

import 'package:crypto/crypto.dart' show sha256;
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart' show Version;
import 'package:retry/retry.dart' show retry;

import '../context.dart';
import '../util/exceptions.dart';
import '../util/process.dart';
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
/// The archive is extracted by `dart pub unpack`. It gets these bytes, and
/// their hash to check them against, from a package repository that is served
/// on the loopback interface while it runs.
///
/// Throws if [destination] is not an empty folder. Throws [VendorFailure] if
/// `dart pub unpack` fails.
Future<void> unpackArchive(
  VendorContext ctx, {
  required String package,
  required Version version,
  required Uint8List archive,
  required String destination,
}) => ctx.withTempFolder((folder) async {
  if (Directory(destination).listSync().isNotEmpty) {
    throw ArgumentError.value(destination, 'destination', 'Must be empty');
  }
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final hostedUrl = 'http://${server.address.address}:${server.port}';
  final listed = {
    'version': version.toString(),
    'pubspec': {'name': package, 'version': version.toString()},
    'archive_url': '$hostedUrl/archive.tar.gz',
    'archive_sha256': archiveSha256(archive),
  };
  server.listen((request) async {
    final response = request.response;
    switch (request.uri.path) {
      case '/archive.tar.gz':
        response.headers.contentType = ContentType.binary;
        response.add(archive);
      case final path when path == '/api/packages/$package':
        response.headers.contentType = ContentType(
          'application',
          'vnd.pub.v2+json',
        );
        response.write(
          jsonEncode({
            'name': package,
            'latest': listed,
            'versions': [listed],
          }),
        );
      default:
        response.statusCode = 404;
    }
    await response.close();
  });
  try {
    // A proxy cannot reach the loopback interface of this machine.
    final noProxy = [
      ?(ctx.environment['no_proxy'] ?? ctx.environment['NO_PROXY']),
      server.address.address,
    ].join(',');
    final descriptor = jsonEncode({
      'hosted': hostedUrl,
      'version': version.toString(),
    });
    final result = await runProcess(
      ctx.dartExecutable,
      [
        'pub',
        'unpack',
        '$package:$descriptor',
        '--no-resolve',
        '--output',
        folder,
      ],
      workingDirectory: folder,
      environment: {
        ...ctx.environment,
        'no_proxy': noProxy,
        'NO_PROXY': noProxy,
        // Nothing about the repository on the loopback interface is kept in
        // the cache of the user.
        'PUB_CACHE': p.join(folder, 'pub-cache'),
      },
    );
    if (result.exitCode != 0) {
      throw VendorFailure(
        ExitCode.data,
        'Unable to extract the archive of $package $version:\n'
        '${result.stderr.trim()}',
      );
    }
  } finally {
    await server.close(force: true);
  }
  // Each entry is moved: a folder cannot be renamed to one that exists on
  // all platforms.
  final unpacked = Directory(p.join(folder, '$package-$version'));
  for (final entity in unpacked.listSync(followLinks: false)) {
    entity.renameSync(p.join(destination, p.basename(entity.path)));
  }
});
