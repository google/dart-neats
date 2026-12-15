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
import 'package:vendor/src/util/canonical_json.dart';

void main() {
  test('canonicalJsonString() does not depend on the order of keys', () {
    check(
      canonicalJsonString({
        'b': [1, true, null],
        'a': {'d': 'é "quoted"', 'c': 2},
      }),
    ).equals(
      canonicalJsonString({
        'a': {'c': 2, 'd': 'é "quoted"'},
        'b': [1, true, null],
      }),
    );
    check(canonicalJsonString({'b': 1, 'a': 'é'})).equals('{"a":"é","b":1}');
    check(() => canonicalJsonString(1.5)).throws<ArgumentError>();
  });
}
