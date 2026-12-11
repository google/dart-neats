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
