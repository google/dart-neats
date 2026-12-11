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
import 'dart:io' show Process;
import 'dart:typed_data' show BytesBuilder, Uint8List;

/// Outcome of a process started with [runProcess].
final class ProcessOutput {
  final int exitCode;

  /// The bytes that the process wrote to its standard output.
  final Uint8List stdoutBytes;

  /// What the process wrote to its standard error, as text like [stdout].
  final String stderr;

  ProcessOutput(this.exitCode, this.stdoutBytes, this.stderr);

  /// The text of [stdoutBytes]: UTF-8, with U+FFFD in place of bytes that are
  /// not.
  String get stdout => utf8.decode(stdoutBytes, allowMalformed: true);
}

/// Runs [executable] with [arguments] and waits for it to exit.
///
/// The process gets exactly the variables in [environment]. When [stdin] is
/// given, its bytes are written to the standard input of the process.
Future<ProcessOutput> runProcess(
  String executable,
  List<String> arguments, {
  required String workingDirectory,
  required Map<String, String> environment,
  List<int>? stdin,
}) async {
  final process = await Process.start(
    executable,
    arguments,
    workingDirectory: workingDirectory,
    environment: environment,
    includeParentEnvironment: false,
  );
  final stdout = _read(process.stdout);
  final stderr = _read(process.stderr);
  if (stdin != null) {
    process.stdin.add(stdin);
  }
  // The process may exit without reading its input.
  await process.stdin.close().catchError((_) {});
  final exitCode = await process.exitCode;
  return ProcessOutput(
    exitCode,
    await stdout,
    utf8.decode(await stderr, allowMalformed: true),
  );
}

/// Reads all bytes of [stream].
Future<Uint8List> _read(Stream<List<int>> stream) async {
  final bytes = BytesBuilder(copy: false);
  await stream.forEach(bytes.add);
  return bytes.takeBytes();
}
