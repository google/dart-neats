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
import 'dart:io' show File, Platform;

import 'package:checks/checks.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;
import 'package:vendor/src/cli.dart';
import 'package:vendor/src/context.dart';
import 'package:vendor/src/result.dart';

import 'pub_test_server.dart';

/// A root package in `app/` of the sandbox, with a package repository on
/// localhost.
final class TestProject {
  final PubTestServer server;
  final VendorContext context;

  /// Messages given to [VendorContext.log] and [VendorContext.warning].
  final List<String> log;
  final List<String> warnings;

  TestProject._(this.server, this.context, this.log, this.warnings);

  /// Starts a repository and creates the context, both torn down with the
  /// test.
  static Future<TestProject> start() async {
    final server = await PubTestServer.listen();
    final client = http.Client();
    addTearDown(() async {
      client.close();
      await server.close();
    });
    final log = <String>[];
    final warnings = <String>[];
    // What `dart pub get` writes, commands do not run without it.
    File(d.path('app/.dart_tool/package_config.json'))
      ..createSync(recursive: true)
      ..writeAsStringSync('{"configVersion": 2, "packages": []}');
    return TestProject._(
      server,
      VendorContext(
        root: d.path('app'),
        defaultHostedUrl: server.url,
        client: client,
        environment: {
          ...Platform.environment,
          'PUB_CACHE': d.path('pub-cache'),
          'PUB_HOSTED_URL': server.url.toString(),
        },
        log: (message) {
          printOnFailure(message);
          log.add(message);
        },
        warning: (message) {
          printOnFailure('WARNING: $message');
          warnings.add(message);
        },
      ),
      log,
      warnings,
    );
  }

  /// Runs the command line with [arguments] and returns the exit code with
  /// what was written to the standard output and error.
  Future<({int exitCode, String out, String err})> run(
    List<String> arguments,
  ) async {
    final out = StringBuffer();
    final err = StringBuffer();
    final exitCode = await runVendor(
      arguments,
      context: context,
      out: out,
      err: err,
    );
    printOnFailure('vendor ${arguments.join(' ')} -> $exitCode\n$out$err');
    return (exitCode: exitCode, out: out.toString(), err: err.toString());
  }

  /// Runs the command line with [arguments] and `--json`, and returns the
  /// result. The command must exit with [exitCode].
  Future<Result> runJson(List<String> arguments, {int exitCode = 0}) async {
    final result = await run([...arguments, '--json']);
    check(because: result.err, result.exitCode).equals(exitCode);
    return Result.fromJson(jsonDecode(result.out) as Map<String, Object?>);
  }

  /// Runs `verify` and returns the problems it reports.
  Future<List<Problem>> verify() async {
    final result = await run(['verify', '--json']);
    final problems =
        (Result.fromJson(jsonDecode(result.out) as Map<String, Object?>)
                as VerifyResult)
            .problems;
    check(result.exitCode).equals(problems.isEmpty ? 0 : 1);
    return problems;
  }

  /// Reads the file at [path], relative to the root package.
  String read(String path) => File(context.resolve(path)).readAsStringSync();

  /// Writes [contents] to the file at [path], relative to the root package.
  void write(String path, String contents) => File(context.resolve(path))
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(contents);
}

/// Describes a package to publish with [PubTestServer.add].
d.DirectoryDescriptor package(
  String name,
  String version, {
  String? sdk = '^3.0.0',
  Map<String, String> dependencies = const {},
  List<d.Descriptor> lib = const [],
  List<d.Descriptor> files = const [],
}) => d.dir(name, [
  d.file('pubspec.yaml', '''
name: $name
version: $version
${sdk == null ? '' : 'environment:\n  sdk: $sdk\n'}
dependencies:
${dependencies.entries.map((e) => '  ${e.key}: ${e.value}\n').join()}
'''),
  d.file('LICENSE', 'License of $name\n'),
  d.dir('lib', lib),
  ...files,
]);

/// Describes the root package `myapp` in `app/` of the sandbox.
d.DirectoryDescriptor app({
  String sdk = '^3.5.0',
  Map<String, String> dependencies = const {},
  String? vendorYaml,
  List<d.Descriptor> files = const [],
}) => d.dir('app', [
  d.file(
    'pubspec.yaml',
    '''
name: myapp
environment:
  sdk: $sdk
${dependencies.isEmpty ? '' : 'dependencies:\n'}${dependencies.entries.map((e) => '  ${e.key}: ${e.value}\n').join()}''',
  ),
  if (vendorYaml != null) d.file('vendor.yaml', vendorYaml),
  ...files,
]);
