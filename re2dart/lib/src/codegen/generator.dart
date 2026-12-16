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

import 'package:analyzer/dart/element/element.dart';
import 'package:path/path.dart' as p;
import 'package:source_gen/source_gen.dart';

import '../../compiler.dart';
import 'format_dart.dart';
import 'scanner_analyzer.dart';

/// Standard `source_gen` banner matching `Re2dartGenerator.toString()`.
const String re2dartGeneratorBanner =
    '// **************************************************************************\n'
    '// Re2dartGenerator\n'
    '// **************************************************************************';

/// Emits unformatted Dart class declarations for [scanners].
///
/// Wraps any backend [ScannerCompileException] (such as a loop-variable
/// `FileSpan` offset in `ScannerMode.regexp` or a 16-bit table overflow) into
/// an [InvalidGenerationSourceError] pointing at the offending scanner or rule
/// method.
String emitScannerClassesBody(List<ExtractedScanner> scanners) {
  final blocks = <String>[];
  for (final scanner in scanners) {
    final config = scanner.effectiveConfig;
    try {
      final code = switch (config.mode) {
        ScannerMode.code => scanner.compiled.toDartCode(
          strategy: config.codeStrategy,
          binding: scanner.binding,
        ),
        ScannerMode.table => scanner.compiled.toDartTable(
          layout: config.tableLayout,
          binding: scanner.binding,
        ),
        ScannerMode.regexp => scanner.compiled.toDartRegExp(
          binding: scanner.binding,
        ),
      };
      blocks.add(code.trim());
    } on ScannerCompileException catch (e) {
      final ruleIdx = e.ruleName == null
          ? -1
          : scanner.rules.indexWhere((r) => r.name == e.ruleName);
      if (ruleIdx >= 0) {
        throw InvalidGenerationSourceError(
          e.message,
          element: scanner.ruleMethods[ruleIdx],
        );
      }
      throw InvalidGenerationSourceError(
        e.message,
        element: scanner.classElement,
      );
    }
  }
  return blocks.join('\n\n');
}

/// Extracts all `Scanner<T>` classes in [library] (or a single class matching
/// [scannerClassName]) and emits their formatted class declarations for
/// `Re2dartGenerator` (`SharedPartBuilder`).
///
/// Honors any `// @dart=X.Y` language version override on [library] so
/// formatting matches `dart format --set-exit-if-changed` on the generated
/// `.g.dart` part file.
///
/// Returns `null` if [library] defines no `Scanner<T>` subclasses.
Future<String?> generateFormattedPartDeclarations(
  LibraryElement library, {
  required String partFilePath,
  ScannerConfigOverrides overrides = const ScannerConfigOverrides(),
  String? scannerClassName,
}) async {
  var scanners = extractScannersFromLibrary(library, overrides: overrides);
  if (scanners.isEmpty) {
    return null;
  }
  if (scannerClassName != null) {
    final available = scanners.map((s) => s.binding.className).join(', ');
    scanners = <ExtractedScanner>[
      for (final s in scanners)
        if (s.binding.className == scannerClassName) s,
    ];
    if (scanners.isEmpty) {
      throw ScannerCompileException(
        'Scanner class "$scannerClassName" not found '
        '(available scanners: $available).',
      );
    }
  }

  final rawBody = emitScannerClassesBody(scanners);
  final override = library.languageVersion.override;
  try {
    if (override == null) {
      final formatted = await formatDartSource(rawBody, path: partFilePath);
      return formatted.trim();
    }
    final versionHeader = '// @dart=${override.major}.${override.minor}';
    final formattedWithHeader = await formatDartSource(
      '$versionHeader\n\n$rawBody',
      path: partFilePath,
    );
    var stripped = formattedWithHeader.trim();
    if (stripped.startsWith(versionHeader)) {
      stripped = stripped.substring(versionHeader.length).trimLeft();
    }
    return stripped.trim();
  } on ScannerCompileException catch (e) {
    throw InvalidGenerationSourceError(e.message, element: library);
  }
}

/// Generates a complete `<name>.g.dart` part file for [library] with layout and
/// formatting byte-identical to `build_runner` (`SharedPartBuilder` +
/// `source_gen:combining_builder`).
///
/// Returns `null` if [library] defines no `Scanner<T>` subclasses.
Future<String?> generatePartFileForLibrary(
  LibraryElement library, {
  required String dartFilePath,
  String? outputFilePath,
  ScannerConfigOverrides overrides = const ScannerConfigOverrides(),
  String? scannerClassName,
}) async {
  final absInput = p.normalize(p.absolute(dartFilePath));
  final absOutput = outputFilePath == null
      ? p.setExtension(absInput, '.g.dart')
      : p.normalize(p.absolute(outputFilePath));

  final formattedBody = await generateFormattedPartDeclarations(
    library,
    partFilePath: absOutput,
    overrides: overrides,
    scannerClassName: scannerClassName,
  );
  if (formattedBody == null) {
    return null;
  }

  final inputUrl = p.posix.joinAll(p.split(absInput));
  final outputDirUrl = p.posix.joinAll(p.split(p.dirname(absOutput)));
  final partOfUri = p.posix.relative(inputUrl, from: outputDirUrl);

  final override = library.languageVersion.override;
  final headerBlock = override == null
      ? '// GENERATED CODE - DO NOT MODIFY BY HAND'
      : '// GENERATED CODE - DO NOT MODIFY BY HAND\n'
            '// @dart=${override.major}.${override.minor}';

  return '$headerBlock\n\n'
      "part of '$partOfUri';\n\n"
      '$re2dartGeneratorBanner\n\n'
      '$formattedBody\n';
}
