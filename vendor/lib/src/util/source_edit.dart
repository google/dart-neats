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

/// A replacement of the text between two offsets of a string.
final class const SourceEdit(
  /// Offset of the first character that is replaced.
  final int offset,

  /// Offset after the last character that is replaced, equal to [offset] when
  /// text is only inserted.
  final int end,
  final String replacement,
) {
  /// Applies [edits] to [source] and returns the result.
  ///
  /// The offsets of all [edits] are offsets in [source], and the edits can be
  /// given in any order.
  ///
  /// Throws if:
  ///  * an edit is not within [source],
  ///  * two edits overlap or start at the same offset.
  static String applyAll(String source, List<SourceEdit> edits) {
    final sorted = [...edits]..sort((a, b) => a.offset.compareTo(b.offset));
    final result = StringBuffer();
    var offset = 0;
    SourceEdit? previous;
    for (final edit in sorted) {
      RangeError.checkValidRange(edit.offset, edit.end, source.length);
      if (edit.offset < offset || edit.offset == previous?.offset) {
        throw ArgumentError.value(
          edits,
          'edits',
          'Two edits overlap at offset ${edit.offset}',
        );
      }
      result
        ..write(source.substring(offset, edit.offset))
        ..write(edit.replacement);
      offset = edit.end;
      previous = edit;
    }
    result.write(source.substring(offset));
    return result.toString();
  }
}
