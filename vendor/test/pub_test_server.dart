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

import 'dart:convert' show ascii, jsonDecode, jsonEncode, utf8;
import 'dart:io' show HttpServer, InternetAddress, gzip;
import 'dart:typed_data' show BytesBuilder, Uint8List;

import 'package:async/async.dart' show collectBytes;
import 'package:crypto/crypto.dart' show sha256;
import 'package:pub_semver/pub_semver.dart' show Version;
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:yaml/yaml.dart' show loadYaml;

/// A package repository on the loopback address for tests.
///
/// This implements the parts of the [repository specification][1] that
/// `dart pub` and `package:vendor` use to list versions and download archives.
///
/// [1]: https://github.com/dart-lang/pub/blob/master/doc/repository-spec-v2.md
final class PubTestServer {
  final HttpServer _server;
  final _packages = <_PackageVersion>[];

  /// Paths of the requests received, in order.
  final requests = <String>[];

  /// Whether version listings carry `archive_sha256`.
  bool provideHashes = true;

  /// The `archive_url` of every version in listings, when set.
  String? archiveUrl;

  /// Archives served in place of the published ones, by file name.
  ///
  /// Version listings keep the hash of the published archive.
  final replacedArchives = <String, Uint8List>{};

  PubTestServer._(this._server);

  static Future<PubTestServer> listen() async {
    // The address is given as an IP address: `localhost` may resolve to the
    // IPv6 loopback address, where another process can have the same port.
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final s = PubTestServer._(server);
    io.serveRequests(server, s._handle);
    return s;
  }

  Uri get url => Uri.parse('http://127.0.0.1:${_server.port}');

  Future<void> close() => _server.close(force: true);

  /// Publishes the package in [package], which must have a `pubspec.yaml`.
  ///
  /// A version that was published already is replaced.
  Future<void> add(d.DirectoryDescriptor package) async {
    final files = await _files(package.contents);
    final pubspec =
        jsonDecode(jsonEncode(loadYaml(utf8.decode(files['pubspec.yaml']!))))
            as Map<String, Object?>;
    final version = _PackageVersion(
      pubspec['name'] as String,
      Version.parse(pubspec['version'] as String),
      pubspec,
      await archiveOf(package),
    );
    _packages.removeWhere(
      (p) => p.name == version.name && p.version == version.version,
    );
    _packages.add(version);
  }

  /// The archive of [name] [version].
  Uint8List archive(String name, String version) => _packages
      .firstWhere((p) => p.name == name && p.version == Version.parse(version))
      .archive;

  /// SHA-256 of the archive of [name] [version], as hexadecimal digits.
  String archiveHash(String name, String version) =>
      sha256.convert(archive(name, version)).toString();

  /// Unpublishes all versions of [name].
  void remove(String name) => _packages.removeWhere((p) => p.name == name);

  Future<shelf.Response> _handle(shelf.Request request) async {
    requests.add(request.url.path);
    final segments = request.url.pathSegments;
    if (request.method != 'GET') {
      return shelf.Response.notFound('Not found');
    }
    if (segments.length == 3 &&
        segments[0] == 'api' &&
        segments[1] == 'packages') {
      final versions = _packages.where((p) => p.name == segments[2]).toList()
        ..sort((a, b) => a.version.compareTo(b.version));
      if (versions.isEmpty) {
        return shelf.Response.notFound(
          jsonEncode({
            'error': {'code': 'NotFound', 'message': 'Package not found'},
          }),
          headers: {'content-type': 'application/vnd.pub.v2+json'},
        );
      }
      Map<String, Object?> entry(_PackageVersion p) => {
        'version': p.version.toString(),
        'pubspec': p.pubspec,
        'archive_url':
            archiveUrl ??
            url.resolve('/archives/${p.name}-${p.version}.tar.gz').toString(),
        if (provideHashes)
          'archive_sha256': sha256.convert(p.archive).toString(),
      };
      return shelf.Response.ok(
        jsonEncode({
          'name': segments[2],
          'latest': entry(
            versions.lastWhere(
              (p) => !p.version.isPreRelease,
              orElse: () => versions.last,
            ),
          ),
          'versions': versions.map(entry).toList(),
        }),
        headers: {'content-type': 'application/vnd.pub.v2+json'},
      );
    }
    if (segments.length == 2 && segments[0] == 'archives') {
      for (final p in _packages) {
        if (segments[1] == '${p.name}-${p.version}.tar.gz') {
          return shelf.Response.ok(
            replacedArchives[segments[1]] ?? p.archive,
            headers: {'content-type': 'application/octet-stream'},
          );
        }
      }
    }
    return shelf.Response.notFound('Not found');
  }
}

/// Creates the archive of the package in [package].
Future<Uint8List> archiveOf(d.DirectoryDescriptor package) async =>
    Uint8List.fromList(gzip.encode(_tar(await _files(package.contents))));

final class _PackageVersion {
  final String name;
  final Version version;
  final Map<String, Object?> pubspec;
  final Uint8List archive;
  _PackageVersion(this.name, this.version, this.pubspec, this.archive);
}

/// Reads the files in [descriptors] into a map from path to contents.
Future<Map<String, Uint8List>> _files(
  Iterable<d.Descriptor> descriptors, [
  String parent = '',
]) async {
  final files = <String, Uint8List>{};
  for (final descriptor in descriptors) {
    final path = parent.isEmpty
        ? descriptor.name
        : '$parent/${descriptor.name}';
    if (descriptor is d.FileDescriptor) {
      files[path] = await collectBytes(descriptor.readAsBytes());
    } else if (descriptor is d.DirectoryDescriptor) {
      files.addAll(await _files(descriptor.contents, path));
    } else {
      throw UnsupportedError('Only files and directories can be archived');
    }
  }
  return files;
}

/// Creates a tar archive in ustar format with [files].
Uint8List _tar(Map<String, Uint8List> files) {
  final out = BytesBuilder();
  for (final MapEntry(key: name, value: data) in files.entries) {
    final header = Uint8List(512);
    void field(int offset, int length, String value) {
      final bytes = ascii.encode(value);
      if (bytes.length > length) {
        throw ArgumentError.value(value, 'value', 'does not fit in tar header');
      }
      header.setRange(offset, offset + bytes.length, bytes);
    }

    String octal(int value, int digits) =>
        value.toRadixString(8).padLeft(digits, '0');

    field(0, 100, name);
    field(100, 8, '${octal(420, 7)}\x00'); // mode 0644
    field(108, 8, '${octal(0, 7)}\x00'); // uid
    field(116, 8, '${octal(0, 7)}\x00'); // gid
    field(124, 12, '${octal(data.length, 11)}\x00');
    field(136, 12, '${octal(0, 11)}\x00'); // mtime
    field(148, 8, '        '); // checksum, computed below
    field(156, 1, '0'); // regular file
    field(257, 6, 'ustar\x00');
    field(263, 2, '00');
    final checksum = header.fold(0, (a, b) => a + b);
    field(148, 8, '${octal(checksum, 6)}\x00 ');
    out.add(header);
    out.add(data);
    out.add(Uint8List((512 - data.length % 512) % 512));
  }
  out.add(Uint8List(1024));
  return out.takeBytes();
}
