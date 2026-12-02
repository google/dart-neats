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
///  * a file that exists is written with [withLineEndingsOf], it keeps the
///    line endings it has.
library;

import 'dart:convert' show latin1;
import 'dart:io' show Directory, File, FileSystemEntity, FileSystemEntityType;
import 'dart:io' show Link;
import 'dart:typed_data' show Uint8List;

import 'package:path/path.dart' as p;

import 'exceptions.dart';

/// Returns [text] without the CRs that directly precede a line end.
///
/// A line ends at an LF and at the end of [text]. Every run of CR that is
/// directly followed by one of the two is removed, every other CR is kept:
///  * `a\r\nb` -> `a\nb`
///  * `a\r\r\nb` -> `a\nb`
///  * `last\r` -> `last`
///  * `a\rb` -> `a\rb`
///
/// No line of the result ends in CR, so converting it again changes nothing.
String toLf(String text) {
  final lines = text.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    var end = line.length;
    while (end > 0 && line.codeUnitAt(end - 1) == _cr) {
      end--;
    }
    lines[i] = line.substring(0, end);
  }
  return lines.join('\n');
}

const _cr = 0x0D;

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
  final text = latin1.encode(toLf(latin1.decode(bytes)));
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
  final entities = Directory(
    from,
  ).listSync(recursive: true, followLinks: false);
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

/// Returns what to write to a file that holds [existing] and is to hold
/// [text], which is as [toLf] gives it.
///
/// The file keeps its line endings:
///  * [existing] is returned when it differs from [text] in line endings
///    only, that is when [toLf] gives [text] for it,
///  * [text] is returned with CR LF line endings when [existing] has a CR LF,
///  * [text] is returned as it is otherwise.
String withLineEndingsOf(String existing, String text) {
  if (toLf(existing) == text) {
    return existing;
  }
  return existing.contains('\r\n') ? text.replaceAll('\n', '\r\n') : text;
}

/// Writes [bytes], which are text as [toLf] gives it, to [file].
///
/// A file that exists keeps its line endings, see [withLineEndingsOf], and is
/// not written when it differs in line endings only.
void writeTextFile(File file, List<int> bytes) {
  var text = latin1.decode(bytes);
  if (file.existsSync()) {
    final existing = latin1.decode(file.readAsBytesSync());
    text = withLineEndingsOf(existing, text);
    if (text == existing) {
      return;
    }
  }
  file
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(latin1.encode(text));
}

/// Gives the text files in [folder], which are as [toLf] gives them, the
/// line endings of the files at the same paths in [existing], see
/// [withLineEndingsOf].
void keepLineEndings(String folder, String existing) {
  final entities = Directory(
    folder,
  ).listSync(recursive: true, followLinks: false);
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
    entity.writeAsBytesSync(
      latin1.encode(
        withLineEndingsOf(latin1.decode(oldBytes), latin1.decode(bytes)),
      ),
    );
  }
}
