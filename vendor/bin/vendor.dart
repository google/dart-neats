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

import 'dart:io' show exitCode, stderr;

import 'package:vendor/src/cli/cli.dart' show runVendor;
import 'package:vendor/src/util/exceptions.dart' show ExitCode;

Future<void> main(List<String> arguments) async {
  try {
    exitCode = await runVendor(arguments);
  } catch (e, st) {
    final report = Uri.https('github.com', '/google/dart-neats/issues/new', {
      'labels': 'pkg:vendor,pending-triage',
      'title': 'Internal error in package:vendor: $e',
      'body':
          'Running `dart run vendor ${arguments.join(' ')}` failed:\n'
          '```\n$e\n$st\n```\n',
    });
    stderr.writeln('Internal error in package:vendor:\n$e\n$st\n');
    stderr.writeln('Please report it at:\n$report');
    exitCode = ExitCode.software.code;
  }
}
