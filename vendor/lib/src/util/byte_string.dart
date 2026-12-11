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

/// Strings with one character for each byte.
///
/// The output of `git diff` holds the lines of files in the encoding that the
/// files have, so it need not be UTF-8. It is handled as a string whose
/// characters are its bytes, so that it can be split into lines, searched and
/// compared like other text.
///
/// Latin-1 gives such strings: it decodes every byte to the character with
/// the same number, and encodes it back to the same byte. Nothing here says
/// that the bytes are Latin-1 text.
library;

import 'dart:convert' show latin1;
import 'dart:typed_data' show Uint8List;

/// Returns the string that has one character for each of [bytes].
String byteString(List<int> bytes) => latin1.decode(bytes);

/// Returns the bytes of [byteString], a string that [byteString] returned or
/// that was made from such strings.
Uint8List bytesOf(String byteString) => latin1.encode(byteString);
