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

import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:vendor/src/util/source_edit.dart';

void main() {
  test('applyAll replaces, inserts and deletes', () {
    const source = '0123456789';
    check(SourceEdit.applyAll(source, [])).equals(source);
    check(
      SourceEdit.applyAll(source, [
        // Given out of order, and touching each other.
        SourceEdit(8, 10, ''),
        SourceEdit(0, 0, '<'),
        SourceEdit(2, 4, 'two-three'),
        SourceEdit(4, 5, 'F'),
        SourceEdit(10, 10, '>'),
      ]),
    ).equals('<01two-threeF567>');
  });

  test('an edit has offsets in order', () {
    check(() => SourceEdit(-1, 2, 'a')).throws<RangeError>();
    check(() => SourceEdit(5, 4, 'a')).throws<RangeError>();
  });

  test('applyAll refuses edits that overlap or end after the source', () {
    const source = '0123456789';
    for (final edits in [
      [SourceEdit(2, 5, 'a'), SourceEdit(4, 6, 'b')],
      [SourceEdit(2, 5, 'a'), SourceEdit(2, 3, 'b')],
      [SourceEdit(3, 3, 'a'), SourceEdit(3, 3, 'b')],
      [SourceEdit(5, 11, 'a')],
    ]) {
      check(() => SourceEdit.applyAll(source, edits)).throws<ArgumentError>();
    }
  });
}
