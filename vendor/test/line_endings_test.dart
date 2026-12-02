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

import 'dart:convert' show latin1, utf8;
import 'dart:io' show Directory, File, Link, Platform;

import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/exceptions.dart';
import 'package:vendor/src/line_endings.dart';

void main() {
  test('toLf() removes the CRs before a line end', () {
    const texts = {
      'a\r\nb\nc\rd\r\n': 'a\nb\nc\rd\n',
      'a\r\r\nb\r\r\r\n': 'a\nb\n',
      '\r\n\r\n': '\n\n',
      // The end of the text is a line end.
      'last\r': 'last',
      'a\nlast\r\r': 'a\nlast',
      'one\rtwo\rthree\r': 'one\rtwo\rthree',
      '\r': '',
      '': '',
    };
    for (final MapEntry(key: text, value: converted) in texts.entries) {
      expect(toLf(text), converted);
      expect(toLf(converted), converted);
    }
    // Long runs of CR, which a pattern like `\r+\n` is slow for.
    final run = '\r' * 300000;
    expect(toLf(run), '');
    expect(toLf('x${run}y\n$run\nz$run'), 'x${run}y\n\nz');
  });

  test('isBinary() looks for a NUL in the first 8000 bytes', () {
    List<int> nulAt(int offset) => [
      for (var i = 0; i < 9000; i++) i == offset ? 0 : 0x61,
    ];
    expect(isBinary(nulAt(0)), isTrue);
    expect(isBinary(nulAt(7999)), isTrue);
    expect(isBinary(nulAt(8000)), isFalse);
    expect(isBinary(utf8.encode('text\r\n')), isFalse);
    expect(isBinary([]), isFalse);
  });

  group('readFile()', () {
    List<int> read(List<int> bytes) {
      final file = File(d.path('file'))..writeAsBytesSync(bytes);
      return readFile(file, 'the file');
    }

    test('reads text with LF and binary files as they are', () {
      expect(read(utf8.encode('a\r\nb\r\n')), utf8.encode('a\nb\n'));
      expect(read(utf8.encode('a\nb\rc')), utf8.encode('a\nb\rc'));
      expect(read(utf8.encode('a\r\r\nb\r')), utf8.encode('a\nb'));
      expect(read([0xE9, 13, 10, 0xFF]), [0xE9, 10, 0xFF]);
      expect(read([0, 13, 10]), [0, 13, 10]);
      expect(read([]), isEmpty);
    });

    test('refuses a file that is binary without its CRs only', () {
      // The NUL is at 8000 with the CR, and at 7999 without.
      final bytes = [
        13,
        10,
        for (var i = 0; i < 8100; i++) i == 7998 ? 0 : 0x61,
      ];
      expect(isBinary(bytes), isFalse);
      expect(isBinary(latin1.encode(toLf(latin1.decode(bytes)))), isTrue);
      expect(
        () => read(bytes),
        throwsA(
          isA<VendorFailure>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.data)
              .having(
                (e) => e.message,
                'message',
                startsWith('Unable to tell whether the file is a text file: '),
              ),
        ),
      );
      // One byte later it is text either way.
      expect(read([0x61, ...bytes]), hasLength(bytes.length));
    });
  });

  test('copyFolder() copies files as readFile() reads them', () async {
    await d.dir('from', [
      d.file('a.txt', 'a\r\n'),
      d.file('.hidden', 'h\r\n'),
      d.dir('sub/dir', [
        d.file('binary.dat', [0, 13, 10]),
      ]),
      d.dir('empty'),
    ]).create();
    if (!Platform.isWindows) {
      Link(d.path('from/link')).createSync('a.txt');
    }

    copyFolder(d.path('from'), d.path('to'), 'the folder');
    await d.dir('to', [
      d.file('a.txt', 'a\n'),
      d.file('.hidden', 'h\n'),
      d.dir('sub/dir', [
        d.file('binary.dat', [0, 13, 10]),
      ]),
      d.nothing('empty'),
    ]).validate();
    if (!Platform.isWindows) {
      expect(Link(d.path('to/link')).targetSync(), 'a.txt');
    }

    // A file that cannot be read is named by its path in the folder.
    File(d.path('from/sub/dir/odd.txt')).writeAsBytesSync([
      13,
      10,
      for (var i = 0; i < 8100; i++) i == 7998 ? 0 : 0x61,
    ]);
    expect(
      () => copyFolder(d.path('from'), d.path('again'), 'the folder'),
      throwsA(
        isA<VendorFailure>().having(
          (e) => e.message,
          'message',
          startsWith('Unable to tell whether the folder/sub/dir/odd.txt is '),
        ),
      ),
    );
    File(d.path('from/sub/dir/odd.txt')).deleteSync();

    // A link to a path with a CR is refused.
    if (!Platform.isWindows) {
      Link(d.path('from/sub/bad')).createSync('a.txt\r');
      expect(
        () => copyFolder(d.path('from'), d.path('third'), 'the folder'),
        throwsA(
          isA<VendorFailure>().having(
            (e) => e.message,
            'message',
            startsWith('the folder/sub/bad is a symbolic link to a path with'),
          ),
        ),
      );
    }
  });

  test('withLineEndingsOf() keeps the line endings of a file', () {
    // Only the line endings differ: the file stays as it is.
    expect(withLineEndingsOf('a\r\nb\r\n', 'a\nb\n'), 'a\r\nb\r\n');
    expect(withLineEndingsOf('a\r\nb\n', 'a\nb\n'), 'a\r\nb\n');
    expect(withLineEndingsOf('a\nb\n', 'a\nb\n'), 'a\nb\n');
    // Other text is written with the line endings of the file.
    expect(withLineEndingsOf('a\r\nb\r\n', 'a\nc\n'), 'a\r\nc\r\n');
    expect(withLineEndingsOf('a\r\nb\n', 'a\nc\n'), 'a\r\nc\r\n');
    expect(withLineEndingsOf('a\nb\n', 'a\nc\n'), 'a\nc\n');
    expect(withLineEndingsOf('a\rb', 'a\nc\n'), 'a\nc\n');
    expect(withLineEndingsOf('', 'a\nc\n'), 'a\nc\n');
  });

  test('writeTextFile() keeps the line endings of a file', () {
    final file = File(d.path('new/file.txt'));
    writeTextFile(file, utf8.encode('a\nb\n'));
    expect(file.readAsStringSync(), 'a\nb\n');

    file.writeAsStringSync('a\r\nb\r\n');
    final modified = file.lastModifiedSync();
    writeTextFile(file, utf8.encode('a\nb\n'));
    expect(file.readAsStringSync(), 'a\r\nb\r\n');
    expect(file.lastModifiedSync(), modified);

    writeTextFile(file, utf8.encode('a\ncafé\n'));
    expect(file.readAsStringSync(), 'a\r\ncafé\r\n');
  });

  test(
    'keepLineEndings() gives new files the line endings of old ones',
    () async {
      await d.dir('old', [
        d.file('same.txt', 'a\r\nb\n'),
        d.file('changed.txt', 'a\r\nb\r\n'),
        d.file('lf.txt', 'a\nb\n'),
        d.file('was-binary.txt', [0, 13, 10]),
        d.file('is-binary.dat', 'a\r\n'),
        d.dir('folder.txt'),
        d.dir('sub', [d.file('changed.txt', 'a\r\n')]),
      ]).create();
      await d.dir('new', [
        d.file('same.txt', 'a\nb\n'),
        d.file('changed.txt', 'a\nc\n'),
        d.file('lf.txt', 'a\nc\n'),
        d.file('was-binary.txt', 'a\n'),
        d.file('is-binary.dat', [0, 10]),
        d.file('folder.txt', 'a\n'),
        d.file('added.txt', 'a\n'),
        d.dir('sub', [d.file('changed.txt', 'b\n')]),
      ]).create();

      keepLineEndings(d.path('new'), d.path('old'));
      await d.dir('new', [
        d.file('same.txt', 'a\r\nb\n'),
        d.file('changed.txt', 'a\r\nc\r\n'),
        d.file('lf.txt', 'a\nc\n'),
        d.file('was-binary.txt', 'a\n'),
        d.file('is-binary.dat', [0, 10]),
        d.file('folder.txt', 'a\n'),
        d.file('added.txt', 'a\n'),
        d.dir('sub', [d.file('changed.txt', 'b\r\n')]),
      ]).validate();
      expect(Directory(d.path('old/folder.txt')).existsSync(), isTrue);
    },
  );
}
