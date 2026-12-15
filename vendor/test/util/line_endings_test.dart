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
import 'dart:io' show Directory, File, Link, Platform;

import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/util/exceptions.dart';
import 'package:vendor/src/util/line_endings.dart';

import '../checks_ext.dart';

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
    String lf(String text) => utf8.decode(toLf(utf8.encode(text)));
    for (final MapEntry(key: text, value: converted) in texts.entries) {
      check(lf(text)).equals(converted);
      check(lf(converted)).equals(converted);
    }
    final run = '\r' * 300000;
    check(lf(run)).equals('');
    check(lf('x${run}y\n$run\nz$run')).equals('x${run}y\n\nz');
    // Bytes that are not UTF-8 are kept.
    check(toLf([0xE9, 13, 10, 0xFF, 13])).deepEquals([0xE9, 10, 0xFF]);
  });

  test('isBinary() looks for a NUL in the first 8000 bytes', () {
    List<int> nulAt(int offset) => [
      for (var i = 0; i < 9000; i++) i == offset ? 0 : 0x61,
    ];
    check(isBinary(nulAt(0))).isTrue();
    check(isBinary(nulAt(7999))).isTrue();
    check(isBinary(nulAt(8000))).isFalse();
    check(isBinary(utf8.encode('text\r\n'))).isFalse();
    check(isBinary([])).isFalse();
  });

  group('readFile()', () {
    List<int> read(List<int> bytes) {
      final file = File(d.path('file'))..writeAsBytesSync(bytes);
      return readFile(file, 'the file');
    }

    test('reads text with LF and binary files as they are', () {
      check(read(utf8.encode('a\r\nb\r\n'))).deepEquals(utf8.encode('a\nb\n'));
      check(read(utf8.encode('a\nb\rc'))).deepEquals(utf8.encode('a\nb\rc'));
      check(read(utf8.encode('a\r\r\nb\r'))).deepEquals(utf8.encode('a\nb'));
      check(read([0xE9, 13, 10, 0xFF])).deepEquals([0xE9, 10, 0xFF]);
      check(read([0, 13, 10])).deepEquals([0, 13, 10]);
      check(read([])).isEmpty();
    });

    test('refuses a file that is binary without its CRs only', () {
      // The NUL is at 8000 with the CR, and at 7999 without.
      final bytes = [
        13,
        10,
        for (var i = 0; i < 8100; i++) i == 7998 ? 0 : 0x61,
      ];
      check(isBinary(bytes)).isFalse();
      check(isBinary(toLf(bytes))).isTrue();
      check(() => read(bytes)).throws<VendorFailure>()
        ..exitCode.equals(ExitCode.data)
        ..message.startsWith(
          'Unable to tell whether the file is a text file: ',
        );
      // One byte later it is text either way.
      check(read([0x61, ...bytes])).length.equals(bytes.length);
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
      check(Link(d.path('to/link')).targetSync()).equals('a.txt');
    }

    // A file that cannot be read is named by its path in the folder.
    File(d.path('from/sub/dir/odd.txt')).writeAsBytesSync([
      13,
      10,
      for (var i = 0; i < 8100; i++) i == 7998 ? 0 : 0x61,
    ]);
    check(() => copyFolder(d.path('from'), d.path('again'), 'the folder'))
        .throws<VendorFailure>()
        .message
        .startsWith('Unable to tell whether the folder/sub/dir/odd.txt is ');
    File(d.path('from/sub/dir/odd.txt')).deleteSync();

    // A link to a path with a CR is refused.
    if (!Platform.isWindows) {
      Link(d.path('from/sub/bad')).createSync('a.txt\r');
      check(() => copyFolder(d.path('from'), d.path('third'), 'the folder'))
          .throws<VendorFailure>()
          .message
          .startsWith('the folder/sub/bad is a symbolic link to a path with');
    }
  });

  test('detectLineEnding() gives the line ending of most lines', () {
    const lf = LineEnding.lineFeed;
    const crlf = LineEnding.carriageReturnLineFeed;
    const texts = {
      '': lf,
      'a': lf,
      'a\rb': lf,
      'a\nb\n': lf,
      'a\r\nb\n': lf,
      'a\r\nb\nc\n': lf,
      'a\r\nb\r\n': crlf,
      'a\r\nb\r\nc\n': crlf,
      '\r\n': crlf,
    };
    for (final MapEntry(key: text, value: lineEnding) in texts.entries) {
      check(detectLineEnding(utf8.encode(text))).equals(lineEnding);
    }
  });

  test('writeTextFile() writes text with a line ending', () {
    final file = File(d.path('new/file.txt'));
    writeTextFile(file, utf8.encode('a\nb\n'));
    check(file.readAsStringSync()).equals('a\nb\n');
    check(lineEndingOf(file)).equals(LineEnding.lineFeed);
    check(lineEndingOf(File(d.path('missing')))).equals(LineEnding.lineFeed);

    writeTextFile(
      file,
      utf8.encode('a\ncafé\n'),
      lineEnding: LineEnding.carriageReturnLineFeed,
    );
    check(file.readAsStringSync()).equals('a\r\ncafé\r\n');
    check(lineEndingOf(file)).equals(LineEnding.carriageReturnLineFeed);

    // A file that holds the text already is not written, whatever its line
    // endings are.
    file.writeAsStringSync('a\r\ncafé\n\r');
    writeTextFile(
      file,
      utf8.encode('a\ncafé\n'),
      lineEnding: LineEnding.carriageReturnLineFeed,
    );
    check(file.readAsStringSync()).equals('a\r\ncafé\n\r');
    writeTextFile(file, utf8.encode('a\ncafé\n'));
    check(file.readAsStringSync()).equals('a\r\ncafé\n\r');

    // The line endings of the text do not matter either.
    writeTextFile(file, utf8.encode('a\r\ncafé\r\n'));
    check(file.readAsStringSync()).equals('a\r\ncafé\n\r');
    writeTextFile(file, utf8.encode('b\r\nc\n'));
    check(file.readAsStringSync()).equals('b\nc\n');
  });

  test(
    'keepLineEndings() gives new files the line endings of old ones',
    () async {
      await d.dir('old', [
        d.file('mixed.txt', 'a\r\nb\n'),
        d.file('stray.txt', 'a\r\r\nb\r'),
        d.file('same.txt', 'a\r\nb\r\n'),
        d.file('changed.txt', 'a\r\nb\r\n'),
        d.file('lf.txt', 'a\nb\n'),
        d.file('was-binary.txt', [0, 13, 10]),
        d.file('is-binary.dat', 'a\r\n'),
        d.dir('folder.txt'),
        d.dir('sub', [d.file('changed.txt', 'a\r\n')]),
      ]).create();
      await d.dir('new', [
        d.file('mixed.txt', 'a\nb\n'),
        d.file('stray.txt', 'a\nb'),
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
        // Files with the same text keep their bytes.
        d.file('mixed.txt', 'a\r\nb\n'),
        d.file('stray.txt', 'a\r\r\nb\r'),
        d.file('same.txt', 'a\r\nb\r\n'),
        d.file('changed.txt', 'a\r\nc\r\n'),
        d.file('lf.txt', 'a\nc\n'),
        d.file('was-binary.txt', 'a\n'),
        d.file('is-binary.dat', [0, 10]),
        d.file('folder.txt', 'a\n'),
        d.file('added.txt', 'a\n'),
        d.dir('sub', [d.file('changed.txt', 'b\r\n')]),
      ]).validate();
      check(Directory(d.path('old/folder.txt')).existsSync()).isTrue();
    },
  );
}
