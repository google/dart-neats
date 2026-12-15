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

import 'package:canonical_json/canonical_json.dart';

/// Returns the canonical JSON encoding of [value] as a string.
///
/// Equal JSON values give equal strings, whatever the order of the keys of
/// their maps. This makes the string a key to compare and look up values by.
///
/// Throws if [value] is not made of maps with string keys, lists, strings,
/// integers, booleans and `null`.
String canonicalJsonString(Object? value) =>
    utf8.decode(canonicalJson.encode(value));
