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
  String get description => '''
Stop vendoring a package.

Removes the package from vendor.yaml, deletes its folder and patches,
reverses the import rewrites and adds the package back to pubspec.yaml.''';

  @override
  Future<Result> execute(VendorContext ctx) =>
      remove(ctx, positional(1).single, force: argResults!.flag('force'));
}
