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

import 'dart:convert' show jsonDecode;
import 'dart:io' show File;

import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart'
    show Version, VersionConstraint, VersionRange;
import 'package:yaml_edit/yaml_edit.dart' show YamlEditor;

import 'context.dart';
import 'util/exceptions.dart';
import 'util/process.dart';

/// The `dart pub` and `dart analyze` commands, run in the root package.
///
/// What the root package resolves to and what is in its `pubspec.yaml` is
/// read and changed through `dart pub`, so that it is done the way pub does
/// it.
extension PubCommands on VendorContext {
  Future<ProcessOutput> _dart(List<String> arguments) => runProcess(
    dartExecutable,
    arguments,
    workingDirectory: root,
    environment: environment,
  );

  /// Returns the version of the hosted package [package] that the root
  /// package resolves to, or `null` if it does not use it.
  ///
  /// This runs `dart pub deps --json`.
  Future<Version?> resolvedVersion(String package) async {
    final result = await _dart(['pub', 'deps', '--json']);
    if (result.exitCode != 0) {
      return null;
    }
    // Output before the JSON document comes from the implicit `pub get`.
    final start = result.stdout.indexOf('{');
    if (start < 0) {
      return null;
    }
    if (jsonDecode(result.stdout.substring(start)) case {
      'packages': final List<Object?> packages,
    }) {
      for (final entry in packages) {
        if (entry
            case {
              'name': final String name,
              'version': final String version,
              'source': 'hosted',
            }
            when name == package) {
          return Version.parse(version);
        }
      }
    }
    return null;
  }

  /// Removes [packages] from the dependencies in `pubspec.yaml` with
  /// `dart pub remove`.
  ///
  /// Throws [VendorFailure] if `dart pub remove` fails.
  Future<void> pubRemove(List<String> packages) =>
      _pub(['remove', ...packages]);

  /// Adds dependencies to `pubspec.yaml` with `dart pub add`.
  ///
  /// Each of [descriptors] is an argument of `dart pub add`, such as
  /// `foo:^1.0.0`.
  ///
  /// Throws [VendorFailure] if `dart pub add` fails, which it does when the
  /// dependencies cannot be resolved.
  Future<void> pubAdd(List<String> descriptors) =>
      _pub(['add', ...descriptors]);

  /// Resolves the dependencies of the root package with `dart pub get`.
  ///
  /// Throws [VendorFailure] if `dart pub get` fails.
  Future<void> pubGet() => _pub(['get']);

  Future<void> _pub(List<String> arguments) async {
    log('Running dart pub ${arguments.join(' ')}');
    final result = await _dart(['pub', ...arguments]);
    if (result.exitCode != 0) {
      throw VendorFailure(
        ExitCode.data,
        '`dart pub ${arguments.join(' ')}` failed:\n${result.stderr.trim()}',
      );
    }
  }

  /// Counts the errors that `dart analyze` reports for [folder], which is
  /// relative to the root package.
  Future<int> analysisErrors(String folder) async {
    final result = await _dart(['analyze', '--format=json', resolve(folder)]);
    final start = result.stdout.indexOf('{"version"');
    if (start < 0) {
      throw VendorFailure(
        ExitCode.software,
        'Unable to analyze $folder:\n${result.stderr}${result.stdout}',
      );
    }
    final end = result.stdout.indexOf('\n', start);
    final report = jsonDecode(
      end < 0
          ? result.stdout.substring(start)
          : result.stdout.substring(start, end),
    );
    if (report case {'diagnostics': final List<Object?> diagnostics}) {
      return diagnostics.where((d) {
        return d is Map && d['severity'] == 'ERROR';
      }).length;
    }
    return 0;
  }

  /// The contents of `pubspec.yaml` and `pubspec.lock`, to undo changes with
  /// [restorePubspec].
  Map<String, String?> savePubspec() => {
    for (final name in const ['pubspec.yaml', 'pubspec.lock'])
      name: switch (File(p.join(root, name))) {
        final file when file.existsSync() => file.readAsStringSync(),
        _ => null,
      },
  };

  /// Writes back what [savePubspec] returned.
  void restorePubspec(Map<String, String?> saved) {
    for (final MapEntry(key: name, value: contents) in saved.entries) {
      final file = File(p.join(root, name));
      if (contents != null) {
        file.writeAsStringSync(contents);
      } else if (file.existsSync()) {
        file.deleteSync();
      }
    }
  }

  /// Raises the lower bound of the SDK constraint in `pubspec.yaml` to [sdk].
  ///
  /// The upper bound of [current], the constraint in the file, is kept.
  /// Returns the new constraint, or `null` when the upper bound does not allow
  /// [sdk]. The file is left alone then.
  String? raiseSdkConstraint(VersionConstraint current, Version sdk) {
    if (current case VersionRange(:final max?, :final includeMax)
        when sdk > max || (sdk == max && !includeMax)) {
      return null;
    }
    final caret = VersionConstraint.compatibleWith(sdk) as VersionRange;
    final constraint = switch (current) {
      VersionRange(:final max, :final includeMax)
          when max != null && (max != caret.max || includeMax) =>
        VersionRange(
          min: sdk,
          includeMin: true,
          max: max,
          includeMax: includeMax,
        ).toString(),
      _ => caret.toString(),
    };
    final file = File(p.join(root, 'pubspec.yaml'));
    final editor = YamlEditor(file.readAsStringSync())
      ..update(['environment', 'sdk'], constraint);
    file.writeAsStringSync(editor.toString());
    return constraint;
  }
}
