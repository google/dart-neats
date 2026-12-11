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

import 'dart:typed_data' show Uint8List;

/// Returns the lines of [bytes], each with the LF that ends it.
///
/// The last line has no LF when [bytes] does not end in one. The lines are
/// views of [bytes], not copies, and together they are all of [bytes].
List<Uint8List> linesOf(Uint8List bytes) {
  final lines = <Uint8List>[];
  var start = 0;
  for (var i = 0; i < bytes.length; i++) {
    if (bytes[i] == _lineFeed) {
      lines.add(Uint8List.sublistView(bytes, start, i + 1));
      start = i + 1;
    }
  }
  if (start < bytes.length) {
    lines.add(Uint8List.sublistView(bytes, start));
  }
  return lines;
}

/// Whether [bytes] starts with the bytes of [prefix].
bool hasPrefix(List<int> bytes, List<int> prefix) {
  if (bytes.length < prefix.length) {
    return false;
  }
  for (var i = 0; i < prefix.length; i++) {
    if (bytes[i] != prefix[i]) {
      return false;
    }
  }
  return true;
}

const _lineFeed = 0x0A;
