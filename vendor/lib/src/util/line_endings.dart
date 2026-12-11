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

/// Line endings of the files that `package:vendor` reads and writes.
///
/// A version control system may convert the line endings of any file that is
/// checked in, in either direction. So a CR that directly precedes a line end
/// is noise:
///  * text is read with [toLf], the scratch repositories and the patch files
///    hold text as it gives it,
///  * a file that exists is written with the line ending that most of its
///    lines have, see [detectLineEnding].
///
/// Text is handled as bytes, whatever its encoding: a file is text when it is
/// not binary, see [isBinary].
library;

import 'dart:io' show Directory, File, FileSystemEntity, FileSystemEntityType;
import 'dart:io' show Link;
import 'dart:typed_data' show BytesBuilder, Uint8List;

import 'package:collection/collection.dart' show ListEquality;
import 'package:path/path.dart' as p;

import 'exceptions.dart';

const _cr = 0x0D;
const _lf = 0x0A;

/// Returns [bytes] without the CRs that directly precede a line end.
///
/// A line ends at an LF and at the end of [bytes]. Every run of CR that is
/// directly followed by one of the two is removed, every other CR is kept:
///  * `a\r\nb` -> `a\nb`
///  * `a\r\r\nb` -> `a\nb`
///  * `last\r` -> `last`
///  * `a\rb` -> `a\rb`
///
/// No line of the result ends in CR, so converting it again changes nothing.
Uint8List toLf(List<int> bytes) {
  final result = BytesBuilder(copy: false);
  // The CRs that were read after the last byte that was written.
  var pending = 0;
  for (final byte in bytes) {
    if (byte == _cr) {
      pending++;
      continue;
    }
    if (byte != _lf) {
      for (var i = 0; i < pending; i++) {
        result.addByte(_cr);
      }
    }
    pending = 0;
    result.addByte(byte);
  }
  return result.takeBytes();
}

/// Whether [bytes] are the contents of a binary file: one with a NUL among
/// its first 8000 bytes.
///
/// This is how `git diff` tells binary files from text files.
bool isBinary(List<int> bytes) {
  final nul = bytes.indexOf(0);
  return nul != -1 && nul < 8000;
}

/// Reads [file]: a text file as [toLf] gives it, a binary file as it is.
///
/// Messages call the file [name].
///
/// Throws [VendorFailure] if `git diff` can take the file for the other kind:
///  * the file is larger than 512 MiB, `git diff` takes such a file for
///    binary whatever it holds,
///  * the file has a NUL among its first 8000 bytes only as [toLf] gives it.
Uint8List readFile(File file, String name) {
  if (file.lengthSync() > 512 * 1024 * 1024) {
    throw VendorFailure(
      ExitCode.data,
      '$name is larger than 512 MiB, such a file cannot be vendored.',
    );
  }
  final bytes = file.readAsBytesSync();
  if (isBinary(bytes)) {
    return bytes;
  }
  final text = toLf(bytes);
  if (isBinary(text)) {
    throw VendorFailure(
      ExitCode.data,
      'Unable to tell whether $name is a text file: it has a NUL among its '
      'first 8000 bytes without the CRs before its line ends, and not with '
      'them. Such a file cannot be vendored.',
    );
  }
  return text;
}

/// Copies the files in [from] to the folder [to], as [readFile] reads them.
///
/// Links are copied as links. Messages call the folder [name].
///
/// Throws [VendorFailure] if [readFile] does, or if a link points to a path
/// with a CR.
void copyFolder(String from, String to, String name) {
  Directory(to).createSync(recursive: true);
  final entities = Directory(from)
      .listSync(recursive: true, followLinks: false);
  for (final entity in entities) {
    final path = p.relative(entity.path, from: from);
    final target = p.join(to, path);
    final entityName = [name, ...p.split(path)].join('/');
    if (entity is File) {
      File(target)
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(readFile(entity, entityName));
    }
    if (entity is Link) {
      final linkTarget = entity.targetSync();
      if (linkTarget.contains('\r')) {
        throw VendorFailure(
          ExitCode.data,
          '$entityName is a symbolic link to a path with a CR, such a link '
          'cannot be vendored.',
        );
      }
      Link(target)
        ..parent.createSync(recursive: true)
        ..createSync(linkTarget);
    }
  }
}

/// How the lines of a text file end.
enum LineEnding { lineFeed, carriageReturnLineFeed }

/// Returns the line ending that most lines of the text [bytes] have.
///
/// This is [LineEnding.lineFeed] when as many lines end in LF as in CR LF,
/// and when [bytes] have no line end.
LineEnding detectLineEnding(List<int> bytes) {
  var lf = 0;
  var crlf = 0;
  for (var i = 0; i < bytes.length; i++) {
    if (bytes[i] != _lf) {
      continue;
    }
    if (i > 0 && bytes[i - 1] == _cr) {
      crlf++;
    } else {
      lf++;
    }
  }
  return crlf > lf ? LineEnding.carriageReturnLineFeed : LineEnding.lineFeed;
}

/// Returns the line ending that most lines of [file] have.
///
/// This is [LineEnding.lineFeed] when [file] does not exist.
LineEnding lineEndingOf(File file) => file.existsSync()
    ? detectLineEnding(file.readAsBytesSync())
    : LineEnding.lineFeed;

/// Writes [text], which is as [toLf] gives it, to [file] with [lineEnding].
///
/// The file is not written when it holds [text] already, whatever its line
/// endings are: when [toLf] gives [text] for it.
void writeTextFile(
  File file,
  List<int> text, {
  LineEnding lineEnding = LineEnding.lineFeed,
}) {
  if (file.existsSync() &&
      const ListEquality<int>().equals(toLf(file.readAsBytesSync()), text)) {
    return;
  }
  file
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(_withLineEnding(text, lineEnding));
}

/// Returns [text], which is as [toLf] gives it, with [lineEnding] at the end
/// of its lines.
Uint8List _withLineEnding(List<int> text, LineEnding lineEnding) {
  final bytes = BytesBuilder(copy: false);
  for (final byte in text) {
    if (byte == _lf && lineEnding == LineEnding.carriageReturnLineFeed) {
      bytes.addByte(_cr);
    }
    bytes.addByte(byte);
  }
  return bytes.takeBytes();
}

/// Gives the text files in [folder], which are as [toLf] gives them, the
/// line endings of the files at the same paths in [existing].
///
/// A file that differs from the existing one in line endings only gets the
/// bytes of the existing file. Other files get the line ending that most
/// lines of the existing file have, see [detectLineEnding].
void keepLineEndings(String folder, String existing) {
  final entities = Directory(folder)
      .listSync(recursive: true, followLinks: false);
  for (final entity in entities) {
    final old = p.join(existing, p.relative(entity.path, from: folder));
    if (entity is! File ||
        FileSystemEntity.typeSync(old, followLinks: false) !=
            FileSystemEntityType.file) {
      continue;
    }
    final bytes = entity.readAsBytesSync();
    final oldBytes = File(old).readAsBytesSync();
    if (isBinary(bytes) || isBinary(oldBytes)) {
      continue;
    }
    const sameBytes = ListEquality<int>();
    final kept = sameBytes.equals(toLf(oldBytes), bytes)
        ? oldBytes
        : _withLineEnding(bytes, detectLineEnding(oldBytes));
    if (!sameBytes.equals(kept, bytes)) {
      entity.writeAsBytesSync(kept);
    }
  }
}
