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
  String get description => '''
Vendor a package.

Adds the package to vendor.yaml, at the version the root package resolves to
or else the latest, adds its dependencies to pubspec.yaml, and syncs.''';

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
