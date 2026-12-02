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

import 'commands/status.dart';
import 'commands/sync.dart';
import 'commands/verify.dart';
import 'config.dart' show parseHostedUrl;
import 'context.dart';
import 'exceptions.dart';
import 'result.dart';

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
    addCommand(_SyncCommand());
    addCommand(_VerifyCommand());
    addCommand(_StatusCommand());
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
        runner.out.write(_describe(result));
      }
      return switch (result) {
        VerifyResult(:final problems) when problems.isNotEmpty => 1,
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
  try {
    return parseHostedUrl(url);
  } on FormatException catch (e) {
    throw VendorFailure(ExitCode.config, 'PUB_HOSTED_URL: ${e.message}');
  }
}

final class _SyncCommand extends _VendorCommand {
  _SyncCommand() {
    argParser.addFlag(
      'force',
      negatable: false,
      help: 'Discard changes in vendored folders that are not in vendor.lock.',
    );
  }

  @override
  String get name => 'sync';

  @override
  String get description =>
      'Make the vendored folders what vendor.yaml asks for.';

  @override
  Future<Result> execute(VendorContext ctx) =>
      sync(ctx, force: argResults!.flag('force'));
}

final class _VerifyCommand extends _VendorCommand {
  @override
  String get name => 'verify';

  @override
  String get description =>
      'Check that the vendored folders are what vendor.yaml asks for.\n\n'
      'Changes nothing and exits with 1 when something differs, for use in '
      'continuous integration.';

  @override
  Future<Result> execute(VendorContext ctx) => verify(ctx);
}

final class _StatusCommand extends _VendorCommand {
  @override
  String get name => 'status';

  @override
  String get description => 'Show the state of the vendored packages.';

  @override
  Future<Result> execute(VendorContext ctx) => status(ctx);
}

/// Describes [result] for a person.
String _describe(Result result) {
  final buffer = StringBuffer();
  switch (result) {
    case SyncResult(:final packages, :final rewrittenFiles):
      for (final package in packages) {
        switch (package) {
          case PackageAdded(:final name):
            buffer.writeln('Added $thirdPartyFolder/$name');
          case PackageUpdated(:final name):
            buffer.writeln('Updated $thirdPartyFolder/$name');
          case PackageRemoved(:final name):
            buffer.writeln('Removed $thirdPartyFolder/$name');
          case PackageUnchanged():
            break;
        }
      }
      for (final file in rewrittenFiles) {
        buffer.writeln('Rewrote imports in $file');
      }
      if (buffer.isEmpty) {
        buffer.writeln('Vendored packages are up to date.');
      }
    case VerifyResult(:final problems):
      for (final problem in problems) {
        buffer.writeln(problem.message);
        _describeFiles(buffer, problem.files);
      }
      buffer.writeln(
        problems.isEmpty
            ? 'Vendored packages are up to date.'
            : 'Run `dart run vendor sync` to update the vendored packages.',
      );
    case StatusResult(:final packages):
      for (final package in packages) {
        buffer.writeln(
          '${package.name} (package ${package.package}): '
          '${switch (package.state) {
            PackageState.notVendored => 'not vendored, run sync',
            PackageState.outOfDate => 'vendor.yaml has changed, run sync',
            PackageState.upToDate => 'up to date',
            PackageState.removed => 'not in vendor.yaml, run sync',
          }}',
        );
        if (package.editedFiles.isNotEmpty) {
          buffer.writeln('  changes that vendor.lock does not describe:');
          _describeFiles(buffer, package.editedFiles, indent: '    ');
        }
        for (final dependency in package.missingDependencies) {
          buffer.writeln(
            '  depends on $dependency, which is neither vendored nor a '
            'dependency of the root package',
          );
        }
      }
      if (packages.isEmpty) {
        buffer.writeln('No vendored packages.');
      }
  }
  return buffer.toString();
}

void _describeFiles(
  StringBuffer buffer,
  List<FileChange> files, {
  String indent = '  ',
}) {
  for (final file in files) {
    buffer.writeln('$indent$file');
  }
}
