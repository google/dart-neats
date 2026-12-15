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
  String get description => '''
Vendor another version of a package.

A hosted package gets <version>, or the latest version. A package from git
gets the ref <version> when given, and the commit that its ref names now.
Patches are merged into the new version.''';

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
