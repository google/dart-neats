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

import 'dart:convert' show JsonEncoder;
import 'dart:io' as io;

import 'package:args/args.dart' show ArgResults;
import 'package:args/command_runner.dart';
import 'package:http/http.dart' as http;
import 'package:io/ansi.dart' as ansi;
import 'package:package_config/package_config.dart' show findPackageConfig;
import 'package:pub_semver/pub_semver.dart' show Version;

import '../commands/add.dart';
import '../commands/patch.dart';
import '../commands/remove.dart';
import '../commands/resume.dart';
import '../commands/status.dart';
import '../commands/sync.dart';
import '../commands/upgrade.dart';
import '../commands/verify.dart';
import '../context.dart';
import '../model/config.dart' show GitSource, isHostedUrl;
import '../model/result.dart';
import '../util/exceptions.dart';
import 'describe.dart';

part 'cli.add.dart';
part 'cli.patch.dart';
part 'cli.remove.dart';
part 'cli.resume.dart';
part 'cli.status.dart';
part 'cli.sync.dart';
part 'cli.upgrade.dart';
part 'cli.verify.dart';

/// Runs the `vendor` command line with [arguments] and returns the exit code.
///
/// Results are written to [out] and progress and errors to [err], which
/// default to the standard output and error of the process. Commands run in
/// [context] when it is given, otherwise in the folder named by `--directory`.
Future<int> runVendor(
  List<String> arguments, {
  VendorContext? context,
  StringSink? out,
  StringSink? err,
}) async {
  err ??= io.stderr;
  final runner = _VendorCommandRunner(context, out ?? io.stdout, err);
  try {
    return await runner.run(arguments) ?? ExitCode.success.code;
  } on UsageException catch (e) {
    err.writeln(e);
    return ExitCode.usage.code;
  } on VendorFailure catch (e) {
    err.writeln(e.message);
    return e.exitCode.code;
  } on io.FileSystemException catch (e) {
    // For example a vendored folder that another program keeps open.
    err.writeln(e);
    return ExitCode.ioError.code;
  }
}

final class _VendorCommandRunner extends CommandRunner<int> {
  final VendorContext? context;
  final StringSink out;
  final StringSink err;

  _VendorCommandRunner(this.context, this.out, this.err)
    : super(
        'dart run vendor',
        'Vendor packages into lib/src/third_party/ and rewrite imports.\n\n'
            'Without a command, this runs "sync".',
      ) {
    argParser.addOption(
      'directory',
      abbr: 'C',
      help: 'Run in the root package in <dir>.',
      valueHelp: 'dir',
      defaultsTo: '.',
    );
    addCommand(_AddCommand());
    addCommand(_RemoveCommand());
    addCommand(_UpgradeCommand());
    addCommand(_SyncCommand());
    addCommand(_VerifyCommand());
    addCommand(_StatusCommand());
    addCommand(_PatchCommand());
    addCommand(_ContinueCommand());
    addCommand(_AbortCommand());
  }

  @override
  String get invocation => '$executableName [command] [arguments]';

  @override
  void printUsage() => out.writeln(usage);

  @override
  Future<int?> runCommand(ArgResults topLevelResults) {
    if (topLevelResults.command == null &&
        topLevelResults.rest.isEmpty &&
        !topLevelResults.flag('help')) {
      return super.runCommand(parse([...topLevelResults.arguments, 'sync']));
    }
    return super.runCommand(topLevelResults);
  }
}

/// A command that runs in a [VendorContext] and produces a [Result].
abstract class _VendorCommand extends Command<int> {
  _VendorCommand() {
    argParser.addFlag(
      'json',
      negatable: false,
      help: 'Print the result as JSON.',
    );
  }

  @override
  _VendorCommandRunner get runner => super.runner as _VendorCommandRunner;

  @override
  void printUsage() => runner.out.writeln(usage);

  /// Runs the command in [ctx].
  Future<Result> execute(VendorContext ctx);

  @override
  Future<int> run() async {
    final client = http.Client();
    try {
      final ctx =
          runner.context ??
          VendorContext(
            root: globalResults!.option('directory')!,
            defaultHostedUrl: _defaultHostedUrl(),
            client: client,
            log: runner.err.writeln,
            warning: (message) => runner.err.writeln(
              ansi.wrapWith(message, [ansi.red, ansi.styleBold]),
            ),
          );
      final result = await _whileLocked(ctx, () => execute(ctx));
      if (argResults!.flag('json')) {
        runner.out.writeln(
          const JsonEncoder.withIndent('  ').convert(result.toJson()),
        );
      } else {
        runner.out.write(describe(result));
      }
      return switch (result) {
        VerifyResult(:final problems) when problems.isNotEmpty => 1,
        SyncResult(conflict: _?) ||
        PatchResult(conflict: _?) ||
        RemoveResult(conflict: _?) => 1,
        _ => ExitCode.success.code,
      };
    } finally {
      client.close();
    }
  }
}

/// Runs [command] while no other command runs in the root package of [ctx].
///
/// The lock is held until the command is done, the process ends right after.
///
/// Throws [VendorFailure] if the root package has no package configuration,
/// which `dart pub get` writes.
Future<Result> _whileLocked(
  VendorContext ctx,
  Future<Result> Function() command,
) async {
  final packageConfig = await findPackageConfig(
    io.Directory(ctx.root),
    onError: (_) {},
  );
  if (packageConfig == null) {
    throw VendorFailure(
      ExitCode.config,
      'There is no package configuration for ${ctx.root}, run "dart pub get".',
    );
  }
  final lock = await ctx.lock();
  try {
    ctx.deleteTempFolders();
    return await command();
  } finally {
    await lock.close();
  }
}

/// The package repository in `PUB_HOSTED_URL`, or `https://pub.dev`.
Uri _defaultHostedUrl() {
  final url = io.Platform.environment['PUB_HOSTED_URL'];
  if (url == null || url.isEmpty) {
    return Uri.https('pub.dev');
  }
  final uri = Uri.tryParse(url);
  if (uri == null || !isHostedUrl(uri)) {
    throw VendorFailure(
      ExitCode.config,
      'PUB_HOSTED_URL: "$url" must be an http:// or https:// URL',
    );
  }
  return uri;
}

/// A command whose arguments start with the name of a vendored folder.
abstract class _PackageCommand extends _VendorCommand {
  /// What follows the name of the vendored folder in [invocation].
  String get otherArguments => '';

  @override
  String get invocation => super.invocation.replaceFirst(
    '[arguments]',
    '<name>$otherArguments [arguments]',
  );

  /// The positional arguments, of which there must be [count].
  List<String> positional(int count) {
    final rest = argResults!.rest;
    if (rest.length != count) {
      usageException('Expected $count arguments and got ${rest.length}.');
    }
    return rest;
  }
}
