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

import 'dart:io' show File;

import 'package:checks/checks.dart';
import 'package:pubspec_parse/pubspec_parse.dart' show Pubspec;
import 'package:test/test.dart';
import 'package:vendor/src/version.dart';

void main() {
  test('packageVersion is the version in pubspec.yaml', () {
    final pubspec = Pubspec.parse(File('pubspec.yaml').readAsStringSync());
    check(packageVersion).equals(pubspec.version.toString());
  });
}
