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

import 'dart:io' show Platform;

import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:vendor/src/util/sdk_version.dart';

void main() {
  test('sdkVersion is the first word of Platform.version', () {
    check(Platform.version).startsWith('$sdkVersion ');
  });
}
