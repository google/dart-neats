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

import 'dart:convert';

import '../dfa/ir.dart';

const JsonEncoder _prettyJsonEncoder = JsonEncoder.withIndent('  ');

/// Serializes canonical [ir] into `re2dart-ir` v1 JSON text.
///
/// Validates [ir] via [ScannerIr.validate] before encoding and throws
/// [FormatException] if any IR invariant is violated.
///
/// When [pretty] is `true` (default), formats with 2-space indentation via
/// `JsonEncoder.withIndent('  ')`. When `false`, emits compact single-line
/// JSON via [jsonEncode].
String emitJson(ScannerIr ir, {bool pretty = true}) {
  ir.validate();
  final jsonMap = ir.toJson();
  return pretty ? _prettyJsonEncoder.convert(jsonMap) : jsonEncode(jsonMap);
}
