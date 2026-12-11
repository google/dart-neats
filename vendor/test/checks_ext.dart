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

import 'package:checks/checks.dart';
import 'package:vendor/src/model/result.dart';
import 'package:vendor/src/store/tree_store.dart';
import 'package:vendor/src/util/exceptions.dart';

extension VendorFailureChecks on Subject<VendorFailure> {
  Subject<String> get message => has((e) => e.message, 'message');

  Subject<ExitCode> get exitCode => has((e) => e.exitCode, 'exitCode');
}

/// What `TestProject.run` returns.
extension RunResultChecks on Subject<({int exitCode, String out, String err})> {
  Subject<int> get exitCode => has((r) => r.exitCode, 'exitCode');

  Subject<String> get out => has((r) => r.out, 'out');

  Subject<String> get err => has((r) => r.err, 'err');
}

extension SyncResultChecks on Subject<SyncResult> {
  Subject<List<PackageChange>> get packages =>
      has((r) => r.packages, 'packages');

  Subject<List<String>> get rewrittenFiles =>
      has((r) => r.rewrittenFiles, 'rewrittenFiles');
}

extension ProblemChecks on Subject<Problem> {
  Subject<String> get message => has((p) => p.message, 'message');
}

extension MergeResultChecks on Subject<MergeResult> {
  Subject<TreeId> get tree => has((m) => m.tree, 'tree');
}

extension MergeConflictChecks on Subject<MergeConflict> {
  Subject<List<String>> get files => has((m) => m.files, 'files');
}

extension BytesChecks on Subject<List<int>> {
  /// The bytes as text: UTF-8, with U+FFFD in place of bytes that are not.
  Subject<String> get text =>
      has((bytes) => utf8.decode(bytes, allowMalformed: true), 'text');
}
