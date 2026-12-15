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
import 'dart:io' show Directory, File;
import 'dart:typed_data' show BytesBuilder, Uint8List;

import 'package:path/path.dart' as p;

import 'context.dart';
import 'store/tree_store.dart';
import 'util/bytes.dart';
import 'util/line_endings.dart';

/// Folder holding the patch files, relative to the root package.
const patchFolder = '$thirdPartyFolder/patch';

/// Path of the file for the patch [slug] of the vendored folder [name],
/// relative to the root package.
///
/// Names of vendored folders have no hyphen, so the name ends at the first
/// one.
String patchPath(String name, String slug) => '$patchFolder/$name-$slug.patch';

/// A patch for a vendored folder.
///
/// The file is the output of `git diff` with paths relative to the vendored
/// folder, optionally preceded by text describing the patch.
final class PatchFile {
  /// Free text at the top of the file, without trailing blank lines.
  final String description;

  /// The output of `git diff`, empty for a patch that changes nothing.
  ///
  /// This is bytes, not text: the lines of a file in it need not be UTF-8.
  /// It has no CR LF: no line of a vendored text file ends in CR, and the
  /// contents of binary files are encoded.
  final Uint8List diff;

  PatchFile({this.description = '', required this.diff});

  /// Parses the bytes of a patch file, which may have CR LF line endings: it
  /// is read with [toLf].
  ///
  /// The description, which is UTF-8, ends at the first line that starts a
  /// diff.
  factory PatchFile.parse(List<int> bytes) {
    var contents = toLf(bytes);
    if (hasPrefix(contents, _byteOrderMark)) {
      contents = Uint8List.sublistView(contents, _byteOrderMark.length);
    }
    // The number of bytes before the first line that starts a diff.
    var start = 0;
    for (final line in linesOf(contents)) {
      if (hasPrefix(line, _diffHeaderBytes)) {
        break;
      }
      start += line.length;
    }
    return PatchFile(
      description: utf8
          .decode(
            Uint8List.sublistView(contents, 0, start),
            allowMalformed: true,
          )
          .trimRight(),
      diff: Uint8List.sublistView(contents, start),
    );
  }

  /// Applies this patch to [tree] in [store] and returns the resulting tree,
  /// or `null` if the patch cannot be used:
  ///  * it does not apply exactly,
  ///  * it gives a text file with a CR before a line end, which no vendored
  ///    folder is equal to: the text files of a folder are read with [toLf].
  Future<TreeId?> applyTo(TreeStore store, TreeId tree) async {
    final result = await store.apply(tree, diff);
    if (result == null || await _givesCr(store, tree, result)) {
      return null;
    }
    return result;
  }

  /// Un-applies this patch from [tree] in [store] and returns the resulting
  /// tree, or `null` if the patch cannot be used, as for [applyTo].
  Future<TreeId?> unapplyFrom(TreeStore store, TreeId tree) async {
    final result = await store.unapply(tree, diff);
    if (result == null || await _givesCr(store, tree, result)) {
      return null;
    }
    return result;
  }

  /// Whether applying or un-applying this patch gave a text file with a CR
  /// before a line end.
  ///
  /// The tree [result] is what the patch made of [tree].
  ///
  /// Such a tree is equal to no vendored folder: the text files of a folder
  /// are read with [toLf], so that it does not matter how a version control
  /// system checks out their line endings. A text file that has a CR before a
  /// line end in a tree differs from the file in the folder, whatever the
  /// folder holds.
  ///
  /// Only the contents of a file that `git diff` took for binary can give
  /// such a CR:
  ///  * the lines of [diff] have none, [PatchFile.parse] reads them with
  ///    [toLf],
  ///  * the contents of a binary file are encoded after a line
  ///    `GIT binary patch`, and can decode to a text file with any bytes.
  ///
  /// A patch that was made from two trees of a store never gives one. A patch
  /// file that was edited, or written by another program, can.
  Future<bool> _givesCr(TreeStore store, TreeId tree, TreeId result) async {
    // Without encoded contents the patch cannot give a CR.
    if (!linesOf(diff).any(_isBinaryHeader)) {
      return false;
    }
    for (final change in await store.changes(tree, result)) {
      final bytes = await store.readFile(result, change.path);
      // The patch deleted the file.
      if (bytes == null) {
        continue;
      }
      // A text file with a CR before a line end is one that [toLf] shortens.
      if (!isBinary(bytes) && toLf(bytes).length != bytes.length) {
        return true;
      }
    }
    return false;
  }

  /// Reads the patch [slug] of [name], or returns `null` if it has no file.
  static PatchFile? read(VendorContext ctx, String name, String slug) {
    final file = File(ctx.resolve(patchPath(name, slug)));
    return file.existsSync() ? PatchFile.parse(file.readAsBytesSync()) : null;
  }

  /// Writes this patch as the patch [slug] of [name].
  ///
  /// The file keeps its line ending, and is left alone when it has the same
  /// contents already.
  void write(VendorContext ctx, String name, String slug) {
    final file = File(ctx.resolve(patchPath(name, slug)));
    writeTextFile(file, toBytes(), lineEnding: lineEndingOf(file));
  }

  /// The bytes of the patch file.
  Uint8List toBytes() => Uint8List.fromList([
    if (description.isNotEmpty) ...utf8.encode('$description\n\n'),
    ...diff,
  ]);
}

/// The bytes that some editors put at the start of a UTF-8 file.
final _byteOrderMark = Uint8List.fromList([0xEF, 0xBB, 0xBF]);

/// What the line that starts the diff of a file starts with.
const _diffHeader = 'diff --git ';

final _diffHeaderBytes = utf8.encode(_diffHeader);

/// The line of a diff that the encoded contents of a binary file follow.
final _binaryHeader = utf8.encode('GIT binary patch\n');

/// Whether [line], a line of a diff with its LF, is [_binaryHeader].
bool _isBinaryHeader(Uint8List line) => sameBytes(line, _binaryHeader);

/// Whether [description] can be the description of a patch file, which ends
/// at the first line that starts a diff.
bool isValidDescription(String description) =>
    !'\n$description'.contains('\n$_diffHeader');

/// Returns the output of `git diff` in [diff] without the contents of binary
/// files.
///
/// The contents of a binary file follow a line `GIT binary patch`, up to the
/// diff of the next file. They are compressed, and what a compression gives
/// differs between installations of `git`. The `index` line of the file, which
/// stays, has the ids of the contents.
Uint8List withoutBinaryContents(Uint8List diff) {
  final kept = BytesBuilder();
  var contents = false;
  for (final line in linesOf(diff)) {
    if (hasPrefix(line, _diffHeaderBytes)) {
      contents = false;
    }
    if (!contents) {
      kept.add(line);
    }
    if (_isBinaryHeader(line)) {
      contents = true;
    }
  }
  return kept.takeBytes();
}

/// Lists the names of the patches of [name] that have a file.
List<String> listPatchFiles(VendorContext ctx, String name) {
  final folder = Directory(ctx.resolve(patchFolder));
  if (!folder.existsSync()) {
    return const [];
  }
  return [
    for (final entity in folder.listSync(followLinks: false))
      if (entity is File)
        if (p.basename(entity.path) case final file
            when file.startsWith('$name-') && file.endsWith('.patch'))
          file.substring(name.length + 1, file.length - '.patch'.length),
  ]..sort();
}

/// Deletes the patch files of [name], and the patch folder when it is empty
/// afterwards.
void deletePatchFiles(VendorContext ctx, String name) {
  for (final slug in listPatchFiles(ctx, name)) {
    File(ctx.resolve(patchPath(name, slug))).deleteSync();
  }
  final folder = Directory(ctx.resolve(patchFolder));
  if (folder.existsSync() && folder.listSync().isEmpty) {
    folder.deleteSync();
  }
}
