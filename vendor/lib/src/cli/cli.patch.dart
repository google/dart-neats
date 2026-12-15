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

part of 'cli.dart';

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
  String get description => '''
Capture the changes in a vendored folder that are not in a patch as a new patch.

The patch <slug> is written to lib/src/third_party/patch/<name>-<slug>.patch
and added to vendor.yaml after the last applied patch.''';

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
  String get description => '''
Un-apply the last applied patch of a vendored folder.

The patch stays in vendor.yaml, and vendor.lock records that it is not
applied.''';

  @override
  Future<Result> execute(VendorContext ctx) =>
      patchPop(ctx, positional(1).single);
}

final class _PatchPushCommand extends _PackageCommand {
  @override
  String get name => 'push';

  @override
  String get description => '''
Apply the next patch of a vendored folder.

Stops when the patch has conflicts: resolve them in the vendored folder and
run "continue", or run "abort".''';

  @override
  Future<Result> execute(VendorContext ctx) =>
      patchPush(ctx, positional(1).single);
}
