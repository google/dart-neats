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

import 'dart:convert' show JsonEncoder, jsonDecode;
import 'dart:io' show File;

import 'context.dart';

/// A command that stopped on a conflict and is waiting for `vendor continue`
/// or `vendor abort`.
///
/// The state is kept in `.dart_tool/vendor/operation.json`. The vendored
/// folder of [name] holds the files of the stack built so far, with conflict
/// markers from applying the patch [conflict].
final class Operation {
  /// The command that stopped, `sync` or `push`.
  final String command;

  /// Name of the vendored folder.
  final String name;

  /// The entry to write to `vendor.lock` when all patches have been applied,
  /// as JSON and without its patches.
  final Map<String, Object?> locked;

  /// Commit that the stack being built ends in.
  final String tip;

  /// Names of the patches applied in the stack being built.
  final List<String> applied;

  /// Name of the patch that did not apply.
  final String conflict;

  /// Files with conflicts, relative to the vendored folder.
  final List<String> files;

  /// Names of the patches to apply after [conflict].
  final List<String> remaining;

  Operation({
    required this.command,
    required this.name,
    required this.locked,
    required this.tip,
    required this.applied,
    required this.conflict,
    required this.files,
    required this.remaining,
  });

  factory Operation.fromJson(Map<String, Object?> json) => Operation(
    command: json['command'] as String,
    name: json['name'] as String,
    locked: json['locked'] as Map<String, Object?>,
    tip: json['tip'] as String,
    applied: (json['applied'] as List<Object?>).cast(),
    conflict: json['conflict'] as String,
    files: (json['files'] as List<Object?>).cast(),
    remaining: (json['remaining'] as List<Object?>).cast(),
  );

  Map<String, Object?> toJson() => {
    'command': command,
    'name': name,
    'locked': locked,
    'tip': tip,
    'applied': applied,
    'conflict': conflict,
    'files': files,
    'remaining': remaining,
  };

  static File _file(VendorContext ctx) =>
      File(ctx.resolve('.dart_tool/vendor/operation.json'));

  /// Reads the operation in progress, or returns `null` if there is none.
  static Operation? read(VendorContext ctx) {
    final file = _file(ctx);
    return file.existsSync()
        ? Operation.fromJson(
            jsonDecode(file.readAsStringSync()) as Map<String, Object?>,
          )
        : null;
  }

  /// Makes this the operation in progress.
  void save(VendorContext ctx) => _file(ctx)
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(const JsonEncoder.withIndent('  ').convert(toJson()));

  /// Forgets the operation in progress, if there is one.
  static void clear(VendorContext ctx) {
    final file = _file(ctx);
    if (file.existsSync()) {
      file.deleteSync();
    }
  }
}
