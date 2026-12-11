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
import 'dart:typed_data' show BytesBuilder;

import 'byte_string.dart';

/// Outcome of a process started with [runProcess].
final class ProcessOutput(
  final int exitCode,
  final String stdout,
  final String stderr,
);

/// Runs [executable] with [arguments] and waits for it to exit.
///
/// The process gets exactly the variables in [environment]. When [stdin] is
/// given it is written to the standard input of the process. Input and output
/// are UTF-8.
///
/// With [binary], [stdin] and the standard output are byte strings instead,
/// see [byteString], for data that need not be UTF-8.
Future<ProcessOutput> runProcess(
  String executable,
  List<String> arguments, {
  required String workingDirectory,
  required Map<String, String> environment,
  String? stdin,
  bool binary = false,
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
    process.stdin.add(binary ? bytesOf(stdin) : utf8.encode(stdin));
  }
  // The process may exit without reading its input.
  await process.stdin.close().catchError((_) {});
  final exitCode = await process.exitCode;
  final output = await stdout;
  return ProcessOutput(
    exitCode,
    binary ? byteString(output) : utf8.decode(output, allowMalformed: true),
    utf8.decode(await stderr, allowMalformed: true),
  );
}

/// Reads all bytes of [stream].
Future<List<int>> _read(Stream<List<int>> stream) async {
  final bytes = BytesBuilder(copy: false);
  await stream.forEach(bytes.add);
  return bytes.takeBytes();
}
