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

import 'dart:io' show gzip;
import 'dart:typed_data' show Uint8List;

import 'package:pub_semver/pub_semver.dart' show Version;
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/context.dart';
import 'package:vendor/src/exceptions.dart';
import 'package:vendor/src/source/hosted.dart';

import '../test_project.dart';

void main() {
  late TestProject project;

  setUp(() async {
    project = await TestProject.start();
    await d.dir('app').create();
    await project.server.add(
      package('foo', '1.0.0', lib: [d.file('foo.dart', '// 1.0.0\n')]),
    );
    await project.server.add(
      package('foo', '1.1.0', lib: [d.file('foo.dart', '// 1.1.0\n')]),
    );
    await project.server.add(
      package('foo', '2.0.0-dev', lib: [d.file('foo.dart', '// dev\n')]),
    );
  });

  Matcher failsWith(String message) => throwsA(
    isA<VendorFailure>().having((e) => e.message, 'message', contains(message)),
  );

  test('listVersions()', () async {
    for (final url in [
      project.server.url,
      Uri.parse('${project.server.url}/'),
    ]) {
      final listing = await listVersions(project.context, url, 'foo');
      expect(listing.latest, Version(1, 1, 0));
      expect(
        {
          for (final MapEntry(key: version, value: listed)
              in listing.versions.entries)
            '$version': (listed.archiveUrl.path, listed.archiveSha256),
        },
        {
          for (final version in ['1.0.0', '1.1.0', '2.0.0-dev'])
            version: (
              '/archives/foo-$version.tar.gz',
              project.server.archiveHash('foo', version),
            ),
        },
      );
    }
    expect(project.server.requests, ['api/packages/foo', 'api/packages/foo']);
  });

  test('listVersions() without archive hashes', () async {
    project.server.provideHashes = false;
    final listing = await listVersions(
      project.context,
      project.server.url,
      'foo',
    );
    expect(
      listing.versions.values.map((v) => v.archiveSha256),
      everyElement(isNull),
    );
  });

  test('listVersions() with an archive that is not downloaded', () async {
    for (final archiveUrl in ['/archives/foo-1.0.0.tar.gz', 'file:///foo']) {
      project.server.archiveUrl = archiveUrl;
      await expectLater(
        listVersions(project.context, project.server.url, 'foo'),
        failsWith('Unable to understand the versions of foo'),
      );
    }
  });

  test('listVersions() of a package that does not exist', () async {
    expect(
      listVersions(project.context, project.server.url, 'missing'),
      failsWith('Package missing does not exist on ${project.server.url}.'),
    );
  });

  test('downloadArchive()', () async {
    final archive = await downloadArchive(
      project.context,
      project.server.url.resolve('/archives/foo-1.0.0.tar.gz'),
    );
    expect(archive, project.server.archive('foo', '1.0.0'));
    expect(archiveSha256(archive), project.server.archiveHash('foo', '1.0.0'));
  });

  test('downloadArchive() of an archive that does not exist', () async {
    final url = project.server.url.resolve('/archives/foo-9.9.9.tar.gz');
    expect(
      downloadArchive(project.context, url),
      failsWith('Unable to download $url: status 404'),
    );
  });

  test('unpackArchive()', () async {
    project.server.requests.clear();
    await unpackArchive(
      project.context,
      package: 'foo',
      version: Version(1, 0, 0),
      archive: project.server.archive('foo', '1.0.0'),
      destination: d.path('out'),
    );
    await d.dir('out', [
      d.file('pubspec.yaml', contains('version: 1.0.0')),
      d.file('LICENSE', 'License of foo\n'),
      d.file('lib/foo.dart', '// 1.0.0\n'),
      // The package is not resolved.
      d.nothing('pubspec.lock'),
      d.nothing('.dart_tool'),
    ]).validate();
    // The archive given is the one extracted.
    expect(project.server.requests, isEmpty);
    // The cache of the user is left alone.
    await d.nothing('pub-cache').validate();
  });

  test('unpackArchive() of a package that needs a newer SDK', () async {
    await project.server.add(package('foo', '3.0.0', sdk: '^99.0.0'));
    await unpackArchive(
      project.context,
      package: 'foo',
      version: Version(3, 0, 0),
      archive: project.server.archive('foo', '3.0.0'),
      destination: d.path('out'),
    );
    await d.file('out/pubspec.yaml', contains('sdk: ^99.0.0')).validate();
  });

  test('unpackArchive() when a proxy is configured', () async {
    final context = VendorContext(
      root: project.context.root,
      defaultHostedUrl: project.context.defaultHostedUrl,
      client: project.context.client,
      environment: {
        ...project.context.environment,
        // Nothing listens on the discard port.
        'http_proxy': 'http://127.0.0.1:9',
        'no_proxy': 'example.com',
      },
      log: (_) {},
      warning: (_) {},
    );
    await unpackArchive(
      context,
      package: 'foo',
      version: Version(1, 0, 0),
      archive: project.server.archive('foo', '1.0.0'),
      destination: d.path('out'),
    );
    await d.file('out/lib/foo.dart', '// 1.0.0\n').validate();
  });

  test('unpackArchive() of bytes that are not an archive', () async {
    expect(
      unpackArchive(
        project.context,
        package: 'foo',
        version: Version(1, 0, 0),
        archive: Uint8List.fromList(gzip.encode([1, 2, 3])),
        destination: d.path('out'),
      ),
      failsWith('Unable to extract the archive of foo 1.0.0'),
    );
  });
}
