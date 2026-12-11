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

import 'dart:convert' show LineSplitter, utf8;
import 'dart:io' show Directory, File;

import 'package:glob/glob.dart' show Glob;
import 'package:path/path.dart' as p;
import 'package:pubspec_parse/pubspec_parse.dart' show Pubspec;

import '../context.dart';
import '../model/config.dart';
import '../root_package.dart';
import '../util/exceptions.dart';
import '../util/line_endings.dart';
import '../util/process.dart';
import 'rewrite.dart';

/// Builds the vendored form of a package from its pristine files.
///
/// This is the mechanical step, the part of vendoring that needs no human:
///  1. files matching [VendoredDependency.include] are copied from
///     [upstreamFolder] to [outputFolder], text files with LF line endings
///     and `pubspec.yaml` renamed to `vendored-pubspec.yaml`,
///  2. `analysis_options.yaml` is replaced by a generated one,
///  3. URIs of the package itself and of the packages in
///     [VendoredDependency.importRewrites] are rewritten in the directives of
///     all Dart files,
///  4. Dart files get a `// @dart=` marker, if
///     [VendoredDependency.languageVersion] asks for one,
///  5. Dart files are formatted with `dart format`, at the language version
///     [rootLanguageVersion].
///
/// The folder [outputFolder] is created, [name] is the name of the vendored
/// folder it will become in the package [rootPackageName]. The paths in
/// [links] are the symbolic links and submodules of the package, each with
/// what it is. [upstreamFolder] does not have what they lead to.
///
/// Throws [VendorFailure] if:
///  * a path in [links] matches [VendoredDependency.include],
///  * a file can be neither text nor binary, see [readFile],
///  * `language_version` is `upstream` and [upstreamPubspec] has no SDK
///    constraint,
///  * `dart format` cannot be run.
Future<void> buildVendoredPackage(
  VendorContext ctx, {
  required String upstreamFolder,
  required String outputFolder,
  required String name,
  required VendoredDependency dependency,
  required Pubspec upstreamPubspec,
  required Map<String, String> links,
  required String rootPackageName,
  required String rootLanguageVersion,
}) async {
  final include = [
    for (final pattern in dependency.include)
      Glob(pattern, context: p.posix, caseSensitive: true),
  ];
  final includedLinks = [
    for (final MapEntry(key: path, value: kind) in links.entries)
      if (include.any((glob) => glob.matches(path))) '  $path ($kind)\n',
  ];
  if (includedLinks.isNotEmpty) {
    throw VendorFailure(
      ExitCode.data,
      'Package ${dependency.package} has entries that are not files, which '
      'cannot be vendored:\n'
      '${includedLinks.join()}'
      'Leave them out with `include` in vendor.yaml.',
    );
  }
  final rewrite = prefixRewrite({
    'package:${dependency.package}/': vendoredPrefix(rootPackageName, name),
    for (final MapEntry(key: from, value: to)
        in dependency.importRewrites.entries)
      'package:$from/': vendoredPrefix(rootPackageName, to),
  });
  final languageVersion = switch (dependency.languageVersion) {
    InheritLanguageVersion() => null,
    ExactLanguageVersion(:final major, :final minor) => '$major.$minor',
    UpstreamLanguageVersion() => switch (sdkLowerBound(upstreamPubspec)) {
      final sdk? => '${sdk.major}.${sdk.minor}',
      null => throw VendorFailure(
        ExitCode.config,
        'Cannot use language_version: upstream for $name, package '
        '${dependency.package} has no SDK constraint.',
      ),
    },
  };

  String? upstreamAnalysisOptions;
  for (final path in _listFiles(upstreamFolder)) {
    if (!include.any((glob) => glob.matches(path))) {
      continue;
    }
    final bytes = readFile(
      File(p.joinAll([upstreamFolder, ...path.split('/')])),
      '$path of package ${dependency.package}',
    );
    if (path == 'analysis_options.yaml') {
      upstreamAnalysisOptions = _decodeText(bytes);
      continue;
    }
    final target = File(
      p.joinAll([
        outputFolder,
        ...(path == 'pubspec.yaml' ? 'vendored-pubspec.yaml' : path).split('/'),
      ]),
    )..parent.createSync(recursive: true);
    final text = path.endsWith('.dart') ? _decodeText(bytes) : null;
    if (text == null) {
      target.writeAsBytesSync(bytes);
      continue;
    }
    target.writeAsStringSync(
      rewriteDirectives(text, rewrite, languageVersion: languageVersion),
    );
  }
  File(p.join(outputFolder, 'analysis_options.yaml'))
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(generatedAnalysisOptions(upstreamAnalysisOptions));

  // Exit code 65 means that some files could not be parsed, these are left
  // unformatted.
  final result = await runProcess(
    ctx.dartExecutable,
    ['format', '--language-version=$rootLanguageVersion', outputFolder],
    workingDirectory: outputFolder,
    environment: ctx.environment,
  );
  if (result.exitCode != 0 && result.exitCode != 65) {
    throw VendorFailure(
      ExitCode.software,
      'Unable to format $name with dart format:\n${result.stderr}',
    );
  }
}

/// The `analysis_options.yaml` written to a vendored folder.
///
/// An options file without `include` and without `linter` section enables no
/// lints, and keeps the options of the root package from applying to the
/// vendored code. The contents of the options file of the vendored package are
/// kept as a comment in [upstream].
String generatedAnalysisOptions(String? upstream) {
  final buffer = StringBuffer(
    '# Generated by package:vendor. Lints are disabled for vendored code.\n',
  );
  if (upstream != null) {
    buffer.write('#\n# Upstream analysis_options.yaml:\n#\n');
    for (final line in const LineSplitter().convert(upstream)) {
      buffer.writeln(line.isEmpty ? '#' : '# $line');
    }
  }
  return buffer.toString();
}

/// Lists the files in [folder], relative to it and with `/` as separator.
///
/// Links are skipped.
List<String> _listFiles(String folder) => [
  for (final entity in Directory(
    folder,
  ).listSync(recursive: true, followLinks: false))
    if (entity is File)
      p.split(p.relative(entity.path, from: folder)).join('/'),
]..sort();

/// Decodes [bytes] as UTF-8, or returns `null` if they are not UTF-8.
String? _decodeText(List<int> bytes) {
  try {
    return utf8.decode(bytes);
  } on FormatException {
    return null;
  }
}
