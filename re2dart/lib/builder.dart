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

/// Provides the `build_runner` [Builder] factory for `package:re2dart`.
library;

import 'dart:async';

import 'package:build/build.dart' show BuildStep, Builder, BuilderOptions;
import 'package:path/path.dart' as p;
import 'package:source_gen/source_gen.dart'
    show Generator, LibraryReader, SharedPartBuilder;

import 'src/codegen/generator.dart';
import 'src/codegen/scanner_analyzer.dart';

/// Creates the `build_runner` [SharedPartBuilder] for `package:re2dart`.
///
/// Supports global `build.yaml` option overrides:
/// * `mode`: `code` | `table` | `regexp`
/// * `code_strategy`: `loopSwitch` | `nestedIfs` | `classSwitch` |
///   `stateFunctions`
/// * `table_layout`: `auto` | `equivalenceStride` | `rowDisplacement`
Builder re2dartBuilder(BuilderOptions options) {
  final overrides = ScannerConfigOverrides.fromMap(options.config);
  return SharedPartBuilder(
    <Generator>[_Re2dartGenerator(overrides: overrides)],
    're2dart',
    formatOutput: (code, _) => code,
    allowSyntaxErrors: false,
  );
}

final class _Re2dartGenerator extends Generator {
  const _Re2dartGenerator({
    this.overrides = const ScannerConfigOverrides(),
  });

  final ScannerConfigOverrides overrides;

  @override
  Future<String?> generate(
    LibraryReader library,
    BuildStep buildStep,
  ) {
    final gDartPath = p.setExtension(buildStep.inputId.path, '.g.dart');
    return generateFormattedPartDeclarations(
      library.element,
      partFilePath: gDartPath,
      overrides: overrides,
    );
  }

  @override
  String toString() => 'Re2dartGenerator';
}
