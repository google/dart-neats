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
import 'dart:io';

import 'package:cli_util/cli_util.dart' show sdkPath;
import 'package:path/path.dart' as p;

import '../../compiler.dart' show ScannerCompileException;

/// Resolves the active Dart SDK's `dart` CLI executable path.
///
/// Uses `sdkPath` from `package:cli_util` so it works both under `dart run` and
/// inside `build_runner` AOT snapshots (`dartaotruntime`), falling back to
/// `DART_SDK` and `PATH` when standalone.
String resolveDartExecutable() {
  final binaryName = Platform.isWindows ? 'dart.exe' : 'dart';

  final sdk = sdkPath;
  if (sdk != null) {
    final fromCliUtil = p.join(sdk, 'bin', binaryName);
    if (File(fromCliUtil).existsSync()) {
      return fromCliUtil;
    }
  }

  final envSdk = Platform.environment['DART_SDK'];
  if (envSdk != null && envSdk.isNotEmpty) {
    final fromEnv = p.join(envSdk, 'bin', binaryName);
    if (File(fromEnv).existsSync()) {
      return fromEnv;
    }
  }

  return binaryName;
}

/// Resolves the active Dart SDK directory path for `analyzer`.
///
/// Throws [ScannerCompileException] if no Dart SDK can be located.
String resolveDartSdkPath() {
  final sdk = sdkPath;
  if (sdk != null && Directory(sdk).existsSync()) {
    return sdk;
  }
  final envSdk = Platform.environment['DART_SDK'];
  if (envSdk != null && envSdk.isNotEmpty && Directory(envSdk).existsSync()) {
    return envSdk;
  }
  throw const ScannerCompileException('Unable to locate the Dart SDK.');
}

/// Formats [dartCode] using the active SDK's `dart format` CLI.
///
/// Passes `--stdin-name` with [path] so any `analysis_options.yaml` formatter
/// configuration (such as `page_width` or `trailing_commas`) in the target
/// directory is honored, normalizes `\r\n` to `\n`, and throws
/// [ScannerCompileException] if `dart format` exits with a non-zero code.
Future<String> formatDartSource(
  String dartCode, {
  required String path,
}) async {
  final executable = resolveDartExecutable();
  final absPath = p.absolute(path);
  final process = await Process.start(executable, <String>[
    'format',
    '--output=show',
    '--summary=none',
    '--stdin-name=$absPath',
  ]);

  final stdoutFuture = process.stdout.transform(utf8.decoder).join();
  final stderrFuture = process.stderr.transform(utf8.decoder).join();
  process.stdin.write(dartCode);
  await process.stdin.close();

  final exitCode = await process.exitCode;
  final stderrText = await stderrFuture;
  if (exitCode != 0) {
    throw ScannerCompileException(
      'dart format failed (exit $exitCode) for $absPath:\n$stderrText',
    );
  }
  final formatted = await stdoutFuture;
  return formatted.replaceAll('\r\n', '\n');
}
