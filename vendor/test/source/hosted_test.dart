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

import 'dart:convert' show ascii;
import 'dart:io' show Directory, File, ZLibEncoder, gzip;
import 'dart:typed_data' show BytesBuilder, Uint8List;

import 'package:checks/checks.dart';
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart' show Version;
import 'package:tar/tar.dart';
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/source/hosted.dart';
import 'package:vendor/src/util/exceptions.dart';

import '../checks_ext.dart';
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

  test('listVersions()', () async {
    for (final url in [
      project.server.url,
      Uri.parse('${project.server.url}/'),
    ]) {
      final listing = await listVersions(project.context, url, 'foo');
      check(listing.latest).equals(Version(1, 1, 0));
      check({
        for (final MapEntry(key: version, value: listed)
            in listing.versions.entries)
          '$version': (listed.archiveUrl.path, listed.archiveSha256),
      }).deepEquals({
        for (final version in ['1.0.0', '1.1.0', '2.0.0-dev'])
          version: (
            '/archives/foo-$version.tar.gz',
            project.server.archiveHash('foo', version),
          ),
      });
    }
    check(project.server.requests)
        .deepEquals(['api/packages/foo', 'api/packages/foo']);
  });

  test('listVersions() without archive hashes', () async {
    project.server.provideHashes = false;
    final listing = await listVersions(
      project.context,
      project.server.url,
      'foo',
    );
    check(listing.versions.values.map((v) => v.archiveSha256))
        .every((it) => it.isNull());
  });

  test('listVersions() with an archive that is not downloaded', () async {
    for (final archiveUrl in ['/archives/foo-1.0.0.tar.gz', 'file:///foo']) {
      project.server.archiveUrl = archiveUrl;
      await check(listVersions(project.context, project.server.url, 'foo'))
          .throws<VendorFailure>(
            (it) =>
                it.message.contains('Unable to understand the versions of foo'),
          );
    }
  });

  test('listVersions() of a package that does not exist', () async {
    await check(listVersions(project.context, project.server.url, 'missing'))
        .throws<VendorFailure>(
          (it) => it.message.contains(
            'Package missing does not exist on ${project.server.url}.',
          ),
        );
  });

  test('downloadArchive()', () async {
    final archive = await downloadArchive(
      project.context,
      project.server.url.resolve('/archives/foo-1.0.0.tar.gz'),
    );
    check(archive).deepEquals(project.server.archive('foo', '1.0.0'));
    check(archiveSha256(archive))
        .equals(project.server.archiveHash('foo', '1.0.0'));
  });

  test('downloadArchive() of an archive that does not exist', () async {
    final url = project.server.url.resolve('/archives/foo-9.9.9.tar.gz');
    await check(downloadArchive(project.context, url)).throws<VendorFailure>(
      (it) => it.message.contains('Unable to download $url: status 404'),
    );
  });

  /// Extracts [archive] as `foo` 1.0.0 into the new folder [name] of the
  /// sandbox.
  Future<void> unpack(List<int> archive, String name) async {
    await d.dir(name).create();
    await unpackArchive(
      package: 'foo',
      version: Version(1, 0, 0),
      archive: Uint8List.fromList(archive),
      destination: d.path(name),
    );
  }

  test('unpackArchive() extracts files and folders', () async {
    await unpack(project.server.archive('foo', '1.0.0'), 'out');
    await d.dir('out', [
      d.file('pubspec.yaml', contains('version: 1.0.0')),
      d.file('LICENSE', 'License of foo\n'),
      d.file('lib/foo.dart', '// 1.0.0\n'),
    ]).validate();

    // A folder with files is refused.
    await check(unpack(project.server.archive('foo', '1.0.0'), 'out'))
        .throws<ArgumentError>();

    final binary = [for (var i = 0; i < 3000; i++) i % 256];
    final archive = _zeroPadded(
      gzip.encode(
        await _tar([
          _folder('./'),
          _file('./pubspec.yaml', 'name: foo\n'.codeUnits),
          _folder('lib/src/'),
          _file('lib//src/./data.bin', binary),
          _folder('empty'),
          // A folder that exists.
          _folder('lib/'),
        ]),
      ),
    );
    check(archive.length).equals(10240);
    await unpack(archive, 'nested');
    await d.dir('nested', [
      d.file('pubspec.yaml', 'name: foo\n'),
      d.dir('lib/src', [d.file('data.bin', binary)]),
      d.dir('empty', []),
    ]).validate();
  });

  test('unpackArchive() reads up to the end-of-archive marker', () async {
    final large = [for (var i = 0; i < 2000000; i++) (i * 7 + i ~/ 1000) % 256];
    final shapes = {
      'no entries': <TarEntry>[],
      'one entry': [
        _file('a.txt', [1, 2, 3]),
      ],
      'many entries': [
        for (var i = 0; i < 300; i++) _file('lib/$i.txt', [i % 256]),
      ],
      'a large file': [
        _file('a.txt', [1]),
        _file('large.bin', large),
      ],
      // The contents fill their blocks.
      'full blocks': [_file('a.bin', large.sublist(0, 1024))],
    };
    var count = 0;
    for (final MapEntry(key: shape, value: entries) in shapes.entries) {
      final tar = await _tar(entries);
      // The marker is the last bytes.
      check(tar.sublist(tar.length - 1024)).every((it) => it.equals(0));
      final archives = {
        'marker at the end': gzip.encode(tar),
        'zero blocks after the marker': gzip.encode([
          ...tar,
          ...Uint8List(10240),
        ]),
        'zeros after the gzip data': _zeroPadded(gzip.encode(tar)),
        'not compressed': ZLibEncoder(gzip: true, level: 0).convert(tar),
      };
      for (final MapEntry(key: ending, value: archive) in archives.entries) {
        final out = 'out-${count++}';
        await unpack(archive, out);
        final files = Directory(d.path(out))
            .listSync(recursive: true)
            .whereType<File>();
        check(because: '$shape, $ending', files.length).equals(entries.length);
        for (final entry in entries) {
          final file = File(p.joinAll([d.path(out), ...entry.name.split('/')]));
          check(
            because: '$shape, $ending, ${entry.name}',
            file.lengthSync(),
          ).equals(entry.size);
        }
        if (shape == 'a large file') {
          check(File(p.join(d.path(out), 'large.bin')).readAsBytesSync())
              .deepEquals(large);
        }
      }
    }
  });

  test('unpackArchive() refuses what it cannot extract for certain', () async {
    final tar = await _tar([
      _file('a.txt', [1, 2, 3]),
      _file('b.bin', [for (var i = 0; i < 3000; i++) (i * 31) % 251]),
    ]);
    final compressed = gzip.encode(tar);
    final corrupt = [...compressed];
    for (var i = 20; i < 28; i++) {
      corrupt[i] ^= 0xFF;
    }
    // Stored gzip data is the tar stream after 15 bytes, so this is cut
    // after the first entry.
    final stored = ZLibEncoder(gzip: true, level: 0).convert(tar);
    const noMarker = 'the archive ends without an end-of-archive marker.';
    const notAPath = 'is not a path in the package.';
    final refused = {
      'empty input': (<int>[], noMarker),
      'no tar data': (gzip.encode([]), noMarker),
      'one zero block': (
        gzip.encode(tar.sublist(0, tar.length - 512)),
        noMarker,
      ),
      'no marker': (gzip.encode(tar.sublist(0, tar.length - 1024)), noMarker),
      'cut between entries': (gzip.encode(tar.sublist(0, 1024)), noMarker),
      'gzip data cut between entries': (stored.sublist(0, 15 + 1024), noMarker),
      'no marker, zeros after the gzip data': (
        _zeroPadded(gzip.encode(tar.sublist(0, 1024))),
        'Filter error, bad data.',
      ),
      'cut inside an entry': (
        gzip.encode(tar.sublist(0, 1024 + 512 + 700)),
        'Unexpected end of tar file.',
      ),
      'cut inside a header': (
        gzip.encode(tar.sublist(0, 1024 + 100)),
        'Unexpected end of file.',
      ),
      'gzip data cut': (
        compressed.sublist(0, compressed.length ~/ 2),
        'Unexpected end of',
      ),
      'corrupt gzip data': (corrupt, 'Filter error, bad data.'),
      'not gzip data': ([1, 2, 3], 'Filter error, bad data.'),
      'not tar data': (gzip.encode([1, 2, 3]), 'Unexpected end of file.'),
      'a name with ..': (
        gzip.encode(
          await _tar([
            _file('lib/../../a.txt', [1]),
          ]),
        ),
        'the entry lib/../../a.txt $notAPath',
      ),
      'a name with .. that stays inside': (
        gzip.encode(
          await _tar([
            _file('lib/../a.txt', [1]),
          ]),
        ),
        'the entry lib/../a.txt $notAPath',
      ),
      'an absolute name': (
        gzip.encode(
          await _tar([
            _file('/a.txt', [1]),
          ]),
        ),
        'the entry /a.txt $notAPath',
      ),
      'a file as the root': (
        gzip.encode(
          await _tar([
            _file('./', [1]),
          ]),
        ),
        'the entry ./ $notAPath',
      ),
      r'a name with \': (
        gzip.encode(
          await _tar([
            _file(r'lib\a.txt', [1]),
          ]),
        ),
        r'the entry lib\a.txt has a "\" or a ":" in its name.',
      ),
      r'a name with ..\': (
        gzip.encode(
          await _tar([
            _file(r'lib/..\a.txt', [1]),
          ]),
        ),
        r'the entry lib/..\a.txt has a "\" or a ":" in its name.',
      ),
      'a name with :': (
        gzip.encode(
          await _tar([
            _file('lib/a:b', [1]),
          ]),
        ),
        'the entry lib/a:b has a "\\" or a ":" in its name.',
      ),
      'a file in .git': (
        gzip.encode(
          await _tar([
            _file('lib/.git/HEAD', [1]),
          ]),
        ),
        'the entry lib/.git/HEAD has a .git segment.',
      ),
      'a folder .Git': (
        gzip.encode(await _tar([_folder('lib/.Git/')])),
        'the entry lib/.Git/ has a .git segment.',
      ),
      'two entries for a file': (
        gzip.encode(
          await _tar([
            _file('a.txt', [1]),
            _file('./a.txt', [2]),
          ]),
        ),
        'the entry ./a.txt is the second one for its path.',
      ),
      // A sparse file: one byte after a hole of 2^40 - 1 bytes.
      'files of more than 256 MiB': (
        gzip.encode([
          ..._blocks(
            'pax',
            'x',
            ascii.encode(
              [
                _paxRecord('GNU.sparse.size', '${1 << 40}'),
                _paxRecord('GNU.sparse.numblocks', '1'),
                _paxRecord('GNU.sparse.map', '${(1 << 40) - 1},1'),
                _paxRecord('GNU.sparse.name', 'large.bin'),
              ].join(),
            ),
          ),
          ..._blocks('large.bin', '0', [1]),
          ...Uint8List(1024),
        ]),
        'the files have more than 256 MiB together.',
      ),
      'a symbolic link': (
        gzip.encode(
          await _tar([
            _file('a.txt', [1]),
            _entry('link.txt', TypeFlag.symlink, linkName: 'a.txt'),
          ]),
        ),
        'the entry link.txt is a symbolic link.',
      ),
      'a hard link': (
        gzip.encode(
          await _tar([_entry('link.txt', TypeFlag.link, linkName: 'a.txt')]),
        ),
        'the entry link.txt is a hard link.',
      ),
      'a fifo': (
        gzip.encode(await _tar([_entry('pipe', TypeFlag.fifo)])),
        'the entry pipe is neither a file nor a folder (fifo).',
      ),
      'a file where a folder is': (
        gzip.encode(
          await _tar([
            _file('a', [1]),
            _file('a/b.txt', [1]),
          ]),
        ),
        'FileSystemException',
      ),
    };
    var count = 0;
    for (final MapEntry(key: what, value: (archive, reason))
        in refused.entries) {
      await check(
        because: what,
        unpack(archive, 'out-${count++}'),
      ).throws<VendorFailure>(
        (it) => it
          ..exitCode.equals(ExitCode.data)
          ..message.startsWith('Unable to extract the archive of foo 1.0.0: ')
          ..message.contains(reason),
      );
    }
  });
}

/// A file entry of a tar stream.
TarEntry _file(String name, List<int> contents) =>
    TarEntry.data(TarHeader(name: name, mode: 420), contents);

/// A folder entry of a tar stream.
TarEntry _folder(String name) => _entry(name, TypeFlag.dir);

/// An entry of a tar stream without contents.
TarEntry _entry(String name, TypeFlag type, {String? linkName}) =>
    TarEntry.data(
      TarHeader(name: name, mode: 420, typeFlag: type, linkName: linkName),
      const [],
    );

/// The blocks of a tar stream for an entry [name] of the type [type] with
/// [contents]: its header, and the contents with zeros up to a full block.
List<int> _blocks(String name, String type, List<int> contents) {
  final header = Uint8List(512);
  void field(int offset, String value) =>
      header.setAll(offset, ascii.encode(value));

  field(0, name);
  field(100, '0000644\x00');
  field(124, '${contents.length.toRadixString(8).padLeft(11, '0')}\x00');
  field(148, '        ');
  field(156, type);
  field(257, 'ustar\x0000');
  final checksum = header.fold(0, (sum, byte) => sum + byte);
  field(148, '${checksum.toRadixString(8).padLeft(6, '0')}\x00 ');
  return [...header, ...contents, ...Uint8List(-contents.length % 512)];
}

/// A record of a PAX header: its length, [key] and [value].
String _paxRecord(String key, String value) {
  final record = ' $key=$value\n';
  // The length counts its own digits.
  for (var length = record.length; ; length++) {
    if ('$length$record'.length == length) {
      return '$length$record';
    }
  }
}

/// The tar stream with [entries], which ends with the end-of-archive marker:
/// two blocks of 512 zero bytes.
Future<Uint8List> _tar(List<TarEntry> entries) async {
  final bytes = BytesBuilder();
  await Stream.fromIterable(entries).transform(tarWriter).forEach(bytes.add);
  return bytes.takeBytes();
}

/// The bytes of [archive] followed by zero bytes, up to a multiple of 10240
/// bytes, like the archives of many packages on pub.dev.
Uint8List _zeroPadded(List<int> archive) =>
    Uint8List((archive.length ~/ 10240 + 1) * 10240)..setAll(0, archive);
