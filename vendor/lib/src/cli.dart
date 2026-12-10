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
import 'dart:math' show max;

import 'package:args/args.dart' show ArgResults;
import 'package:args/command_runner.dart';
import 'package:http/http.dart' as http;
import 'package:io/ansi.dart' as ansi;
import 'package:package_config/package_config.dart' show findPackageConfig;
import 'package:pub_semver/pub_semver.dart' show Version;

import 'commands/add.dart';
import 'commands/patch.dart';
import 'commands/remove.dart';
import 'commands/resume.dart';
import 'commands/status.dart';
import 'commands/sync.dart';
import 'commands/upgrade.dart';
import 'commands/verify.dart';
import 'config.dart' show GitSource, isHostedUrl;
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
        runner.out.write(_describe(result));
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

final class _AddCommand extends _VendorCommand {
  _AddCommand() {
    argParser
      ..addOption(
        'name',
        help: 'Name of the folder in lib/src/third_party/.',
        valueHelp: 'name',
      )
      ..addOption(
        'git-url',
        help: 'Vendor the package from a git repository.',
        valueHelp: 'url',
      )
      ..addOption(
        'git-ref',
        help: 'Branch, tag or commit in the git repository.',
        valueHelp: 'ref',
      )
      ..addOption(
        'git-path',
        help: 'Folder of the package in the git repository.',
        valueHelp: 'path',
      )
      ..addFlag(
        'rewrite',
        defaultsTo: true,
        help:
            'Rewrite imports of the package in the root package and remove '
            'it from pubspec.yaml.',
      );
  }

  @override
  String get name => 'add';

  @override
  String get invocation =>
      super.invocation.replaceFirst('[arguments]', '<package>[@<version>]');

  @override
  String get description =>
      'Vendor a package.\n\n'
      'Adds the package to vendor.yaml, at the version the root package '
      'resolves to or else the latest, adds its dependencies to '
      'pubspec.yaml, and syncs.';

  @override
  Future<Result> execute(VendorContext ctx) {
    final arguments = argResults!;
    if (arguments.rest.length != 1) {
      usageException('Expected one package.');
    }
    final [package, ...version] = arguments.rest.single.split('@');
    final gitUrl = arguments.option('git-url');
    if (gitUrl == null &&
        (arguments.wasParsed('git-ref') || arguments.wasParsed('git-path'))) {
      usageException('--git-ref and --git-path need --git-url.');
    }
    if (gitUrl != null && version.isNotEmpty) {
      usageException('A version cannot be combined with --git-url.');
    }
    final Version? parsed;
    try {
      parsed = version.isEmpty ? null : Version.parse(version.join('@'));
    } on FormatException {
      usageException('"${version.join('@')}" is not a version.');
    }
    return add(
      ctx,
      package,
      version: parsed,
      git: gitUrl == null
          ? null
          : GitSource(
              gitUrl,
              ref: arguments.option('git-ref'),
              path: arguments.option('git-path') ?? '.',
            ),
      name: arguments.option('name'),
      rewrite: arguments.flag('rewrite'),
    );
  }
}

final class _RemoveCommand extends _PackageCommand {
  _RemoveCommand() {
    argParser.addFlag(
      'force',
      negatable: false,
      help: 'Discard changes in the vendored folder that are not in a patch.',
    );
  }

  @override
  String get name => 'remove';

  @override
  String get description =>
      'Stop vendoring a package.\n\n'
      'Removes the package from vendor.yaml, deletes its folder and patches, '
      'reverses the import rewrites and adds the package back to '
      'pubspec.yaml.';

  @override
  Future<Result> execute(VendorContext ctx) =>
      remove(ctx, positional(1).single, force: argResults!.flag('force'));
}

final class _UpgradeCommand extends _PackageCommand {
  _UpgradeCommand() {
    argParser.addFlag(
      'force',
      negatable: false,
      help: 'Discard changes in vendored folders that are not in a patch.',
    );
  }

  @override
  String get name => 'upgrade';

  @override
  String get otherArguments => ' [<version>]';

  @override
  String get description =>
      'Vendor another version of a package.\n\n'
      'A hosted package gets <version>, or the latest version. A package '
      'from git gets the ref <version> when given, and the commit that its '
      'ref names now. Patches are merged into the new version.';

  @override
  Future<Result> execute(VendorContext ctx) {
    final rest = argResults!.rest;
    if (rest.isEmpty || rest.length > 2) {
      usageException('Expected a name and optionally a version.');
    }
    return upgrade(
      ctx,
      rest.first,
      target: rest.elementAtOrNull(1),
      force: argResults!.flag('force'),
    );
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

final class _PatchCommand extends Command<int> {
  _PatchCommand() {
    addSubcommand(_PatchListCommand());
    addSubcommand(_PatchNewCommand());
    addSubcommand(_PatchFixupCommand());
    addSubcommand(_PatchPopCommand());
    addSubcommand(_PatchPushCommand());
  }

  @override
  String get name => 'patch';

  @override
  String get description => 'Work with the patches of a vendored package.';

  @override
  void printUsage() => (runner as _VendorCommandRunner).out.writeln(usage);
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

final class _PatchListCommand extends _PackageCommand {
  @override
  String get name => 'list';

  @override
  String get description =>
      'List the patches of a vendored folder in the order they apply.';

  @override
  Future<Result> execute(VendorContext ctx) =>
      patchList(ctx, positional(1).single);
}

final class _PatchNewCommand extends _PackageCommand {
  _PatchNewCommand() {
    argParser.addOption(
      'message',
      abbr: 'm',
      help: 'Description to put at the top of the patch file.',
      valueHelp: 'text',
    );
  }

  @override
  String get name => 'new';

  @override
  String get otherArguments => ' <slug>';

  @override
  String get description =>
      'Capture the changes in a vendored folder that are not in a patch as '
      'a new patch.\n\n'
      'The patch <slug> is written to '
      'lib/src/third_party/patch/<name>-<slug>.patch and added to '
      'vendor.yaml after the last applied patch.';

  @override
  Future<Result> execute(VendorContext ctx) {
    final [name, slug] = positional(2);
    return patchNew(
      ctx,
      name,
      slug,
      description: argResults!.option('message'),
    );
  }
}

final class _PatchFixupCommand extends _PackageCommand {
  @override
  String get name => 'fixup';

  @override
  String get description =>
      'Fold the changes in a vendored folder that are not in a patch into '
      'the last applied patch.';

  @override
  Future<Result> execute(VendorContext ctx) =>
      patchFixup(ctx, positional(1).single);
}

final class _PatchPopCommand extends _PackageCommand {
  @override
  String get name => 'pop';

  @override
  String get description =>
      'Un-apply the last applied patch of a vendored folder.\n\n'
      'The patch stays in vendor.yaml, and vendor.lock records that it is '
      'not applied.';

  @override
  Future<Result> execute(VendorContext ctx) =>
      patchPop(ctx, positional(1).single);
}

final class _PatchPushCommand extends _PackageCommand {
  @override
  String get name => 'push';

  @override
  String get description =>
      'Apply the next patch of a vendored folder.\n\n'
      'Stops when the patch has conflicts: resolve them in the vendored '
      'folder and run "continue", or run "abort".';

  @override
  Future<Result> execute(VendorContext ctx) =>
      patchPush(ctx, positional(1).single);
}

final class _ContinueCommand extends _VendorCommand {
  @override
  String get name => 'continue';

  @override
  String get description =>
      'Continue the command that stopped on a conflict, after resolving it '
      'in the vendored folder.';

  @override
  Future<Result> execute(VendorContext ctx) => continueOperation(ctx);
}

final class _AbortCommand extends _VendorCommand {
  @override
  String get name => 'abort';

  @override
  String get description =>
      'Give up the command that stopped on a conflict and restore the '
      'vendored folder.';

  @override
  Future<Result> execute(VendorContext ctx) => abortOperation(ctx);
}

/// Describes [result] for a person.
String _describe(Result result) {
  final buffer = StringBuffer();
  switch (result) {
    case SyncResult(:final packages, :final rewrittenFiles, :final conflict):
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
      if (conflict != null) {
        _describeConflict(buffer, conflict);
      } else if (buffer.isEmpty) {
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
    case StatusResult(:final packages, :final conflict):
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
        _describePatches(buffer, package.patches, indent: '  ');
        if (package.unlistedPatches.isNotEmpty) {
          buffer.writeln(
            '  patch files that are not in vendor.yaml: '
            '${package.unlistedPatches.join(', ')}',
          );
        }
        if (package.editedFiles.isNotEmpty) {
          buffer.writeln('  changes that are not in a patch:');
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
      if (packages.any((package) => package.patches.isNotEmpty)) {
        buffer.writeln(_patchLegend);
      }
      if (conflict != null) {
        _describeConflict(buffer, conflict);
      }
    case PatchResult(:final name, :final applied, :final conflict):
      buffer.writeln(
        applied.isEmpty
            ? 'No patch of $name is applied.'
            : 'Applied patches of $name: ${applied.join(', ')}',
      );
      if (conflict != null) {
        _describeConflict(buffer, conflict);
      }
    case PatchListResult(:final name, :final patches):
      if (patches.isEmpty) {
        buffer.writeln('$name has no patches.');
      } else {
        _describePatches(buffer, patches);
        buffer.writeln(_patchLegend);
      }
    case AbortResult(:final name):
      buffer.writeln('Restored $thirdPartyFolder/$name');
    case AddResult(
      :final name,
      :final addedDependencies,
      :final sdkConstraint,
      :final rewrittenFiles,
    ):
      buffer.writeln('Added $thirdPartyFolder/$name');
      if (sdkConstraint != null) {
        buffer.writeln('Raised the SDK constraint to $sdkConstraint');
      }
      for (final dependency in addedDependencies) {
        buffer.writeln('Added $dependency to pubspec.yaml');
      }
      for (final file in rewrittenFiles) {
        buffer.writeln('Rewrote imports in $file');
      }
    case RemoveResult(
      :final name,
      :final addedDependency,
      :final rewrittenFiles,
      :final conflict,
    ):
      buffer.writeln('Removed $name from vendor.yaml');
      if (addedDependency != null) {
        buffer.writeln('Added $addedDependency to pubspec.yaml');
      }
      for (final file in rewrittenFiles) {
        buffer.writeln('Rewrote imports in $file');
      }
      if (conflict != null) {
        _describeConflict(buffer, conflict);
      }
  }
  return buffer.toString();
}

void _describeConflict(StringBuffer buffer, Conflict conflict) {
  buffer.writeln(
    'Patch ${conflict.patch} of ${conflict.name} has conflicts in:',
  );
  for (final file in conflict.files) {
    buffer.writeln('  $thirdPartyFolder/${conflict.name}/$file');
  }
  buffer.writeln(
    'Resolve them and run `dart run vendor continue`, or run '
    '`dart run vendor abort`.',
  );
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

const _patchLegend = '(+ applied, - not applied, * has conflicts)';

/// Writes a line for each of [patches]: a symbol for its state, its name and
/// the first line of its description.
void _describePatches(
  StringBuffer buffer,
  List<ListedPatch> patches, {
  String indent = '',
}) {
  final width = patches.fold(
    0,
    (width, patch) => max(width, patch.slug.length),
  );
  for (final patch in patches) {
    final symbol = switch (patch.state) {
      PatchState.applied => '+',
      PatchState.conflict => '*',
      PatchState.unapplied => '-',
    };
    buffer.writeln(
      '$indent$symbol ${patch.slug.padRight(width)}  ${patch.summary}'
          .trimRight(),
    );
  }
}
