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
