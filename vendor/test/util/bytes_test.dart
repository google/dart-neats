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
import 'dart:typed_data' show Uint8List;

import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:vendor/src/util/bytes.dart';

void main() {
  test('linesOf() gives each line with its line feed', () {
    List<String> lines(String text) => [
      for (final line in linesOf(utf8.encode(text))) utf8.decode(line),
    ];

    check(lines('')).isEmpty();
    check(lines('a')).deepEquals(['a']);
    check(lines('a\n')).deepEquals(['a\n']);
    check(lines('\n\nab\r\nc')).deepEquals(['\n', '\n', 'ab\r\n', 'c']);

    // The lines are views of the bytes.
    final bytes = Uint8List.fromList([1, 10, 2]);
    linesOf(bytes).last[0] = 3;
    check(bytes).deepEquals([1, 10, 3]);
  });

  Uint8List bytes(List<int> values) => Uint8List.fromList(values);

  test('hasPrefix() compares the first bytes', () {
    check(hasPrefix(bytes([1, 2, 3]), bytes([1, 2]))).isTrue();
    check(hasPrefix(bytes([1, 2, 3]), bytes([1, 2, 3]))).isTrue();
    check(hasPrefix(bytes([1, 2, 3]), bytes([]))).isTrue();
    check(hasPrefix(bytes([]), bytes([]))).isTrue();
    check(hasPrefix(bytes([1, 2, 3]), bytes([2]))).isFalse();
    check(hasPrefix(bytes([1, 2]), bytes([1, 2, 3]))).isFalse();
  });

  test('sameBytes() compares all bytes', () {
    check(sameBytes(bytes([]), bytes([]))).isTrue();
    check(sameBytes(bytes([1, 2]), bytes([1, 2]))).isTrue();
    check(sameBytes(bytes([1, 2]), bytes([1, 3]))).isFalse();
    check(sameBytes(bytes([1, 2]), bytes([1, 2, 3]))).isFalse();
    check(sameBytes(bytes([1, 2, 3]), bytes([1, 2]))).isFalse();
  });
}
