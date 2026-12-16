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

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/error/error.dart' show DiagnosticType;
import 'package:analyzer/file_system/overlay_file_system.dart';
import 'package:analyzer/file_system/physical_file_system.dart';
import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:source_gen/source_gen.dart';
import 'package:source_span/source_span.dart';

import '../../compiler.dart';
import 'format_dart.dart';
import 'generator.dart';
import 'scanner_analyzer.dart';

const List<String> _defaultScanDirs = <String>[
  'lib',
  'bin',
  'example',
  'test',
];

const List<String> _allCompileModes = <String>[
  'code',
  'table',
  'regexp',
  'json',
  'dot',
  'mermaid',
];

final RegExp _partOfUriPattern = RegExp(
  r'''^\s*part\s+of\s+['"]([^'"]+)['"]\s*;''',
  multiLine: true,
);

final RegExp _partOfNamePattern = RegExp(
  r'^\s*part\s+of\s+([a-zA-Z_$][\w$]*(?:\s*\.\s*[a-zA-Z_$][\w$]*)*)\s*;',
  multiLine: true,
);

/// Runs the `re2dart` command-line interface and returns a process exit code.
Future<int> runRe2dartCli(
  List<String> arguments, {
  StringSink? out,
  StringSink? err,
  String? workingDirectory,
}) async {
  final stdoutSink = out ?? stdout;
  final stderrSink = err ?? stderr;
  final cwd = p.normalize(
    p.absolute(workingDirectory ?? Directory.current.path),
  );

  final compileParser = _buildCompileArgParser();
  final rootParser = _buildRootArgParser(compileParser);

  final ArgResults rootResults;
  try {
    rootResults = rootParser.parse(arguments);
  } on FormatException catch (e) {
    stderrSink
      ..writeln('Error: ${e.message}')
      ..writeln()
      ..writeln(_rootUsage(rootParser));
    return 64;
  }

  final command = rootResults.command;
  if (command != null && command.name == 'compile') {
    if (command['help'] as bool) {
      stdoutSink.writeln(_compileUsage(compileParser));
      return 0;
    }
    return _runCompileCommand(
      command,
      compileParser: compileParser,
      cwd: cwd,
      stdoutSink: stdoutSink,
      stderrSink: stderrSink,
    );
  }

  if (rootResults['help'] as bool) {
    stdoutSink.writeln(_rootUsage(rootParser));
    return 0;
  }

  return _runGenerateOrCheckCommand(
    rootResults,
    cwd: cwd,
    stdoutSink: stdoutSink,
    stderrSink: stderrSink,
  );
}

ArgParser _buildRootArgParser(ArgParser compileParser) => ArgParser()
  ..addFlag(
    'help',
    abbr: 'h',
    negatable: false,
    help: 'Print usage information.',
  )
  ..addFlag(
    'check',
    negatable: false,
    help:
        'Verify that generated *.g.dart files are up to date without writing.',
  )
  ..addFlag(
    'dry-run',
    abbr: 'n',
    negatable: false,
    help: 'Report *.g.dart files that would be generated without writing.',
  )
  ..addOption(
    'mode',
    abbr: 'm',
    allowed: const <String>['code', 'table', 'regexp'],
    help: 'Override @ScannerConfig mode globally (code, table, regexp).',
  )
  ..addOption(
    'code-strategy',
    help:
        'Override CodeStrategy globally '
        '(loopSwitch, nestedIfs, classSwitch, stateFunctions).',
  )
  ..addOption(
    'table-layout',
    aliases: const <String>['table-compression'],
    help:
        'Override TableLayout globally '
        '(auto, equivalenceStride, rowDisplacement).',
  )
  ..addCommand('compile', compileParser);

ArgParser _buildCompileArgParser() => ArgParser()
  ..addFlag(
    'help',
    abbr: 'h',
    negatable: false,
    help: 'Print usage information for the compile subcommand.',
  )
  ..addOption(
    'mode',
    abbr: 'm',
    defaultsTo: 'code',
    allowed: _allCompileModes,
    help: 'Target output format (code, table, regexp, json, dot, mermaid).',
  )
  ..addOption(
    'output',
    abbr: 'o',
    valueHelp: 'file',
    help: 'Write compiled output to <file> instead of stdout.',
  )
  ..addOption(
    'scanner',
    abbr: 's',
    valueHelp: 'ClassName',
    help:
        'Select a specific Scanner<T> class when compiling a multi-scanner '
        '.dart file.',
  )
  ..addOption(
    'pattern',
    abbr: 'p',
    valueHelp: 'regex',
    help: 'Compile a single regular expression pattern directly.',
  )
  ..addOption(
    'name',
    defaultsTo: 'match',
    help: 'Rule name when compiling with --pattern.',
  )
  ..addOption(
    'class-name',
    defaultsTo: 'GeneratedScanner',
    help: 'Standalone generated Dart class name for --pattern or .json inputs.',
  )
  ..addOption(
    'code-strategy',
    help:
        'Select CodeStrategy for --mode=code '
        '(loopSwitch, nestedIfs, classSwitch, stateFunctions).',
  )
  ..addOption(
    'table-layout',
    aliases: const <String>['table-compression'],
    help:
        'Select TableLayout for --mode=table '
        '(auto, equivalenceStride, rowDisplacement).',
  )
  ..addOption(
    'match-policy',
    allowed: const <String>['longestMatch', 'leftmostFirst'],
    defaultsTo: 'longestMatch',
    help: 'Match disambiguation policy for --pattern or .json rule specs.',
  )
  ..addFlag(
    'unicode',
    defaultsTo: true,
    help: 'Compile patterns in Unicode (UTF-16 astral-safe /u) mode.',
  )
  ..addFlag(
    'case-sensitive',
    defaultsTo: true,
    help: 'Enable case-sensitive matching for --pattern.',
  )
  ..addFlag(
    'multi-line',
    negatable: false,
    help: 'Enable multiLine (^ and \$ at line terminators) for --pattern.',
  )
  ..addFlag(
    'dot-all',
    negatable: false,
    help: 'Enable dotAll (. matches line terminators) for --pattern.',
  );

String _rootUsage(ArgParser parser) =>
    'Usage:\n'
    '  dart run re2dart [--check] [--mode=<code|table|regexp>] [paths...]\n'
    '  dart run re2dart compile <input> '
    '--mode=<code|table|regexp|json|dot|mermaid> [-o <output>]\n'
    '  dart run re2dart compile --pattern=<regex> '
    '--mode=<code|table|regexp|json|dot|mermaid> [-o <output>]\n\n'
    'Options:\n'
    '${parser.usage}';

String _compileUsage(ArgParser parser) =>
    'Usage:\n'
    '  dart run re2dart compile <input.dart|input.json> '
    '--mode=<code|table|regexp|json|dot|mermaid> '
    '[--scanner=<ClassName>] [-o <output>]\n'
    '  dart run re2dart compile --pattern=<regex> '
    '--mode=<code|table|regexp|json|dot|mermaid> [-o <output>]\n\n'
    'Compile options:\n'
    '${parser.usage}';

ScannerConfigOverrides _parseCliOverrides(
  ArgResults args, {
  ScannerMode? explicitMode,
  bool parseModeOption = true,
}) {
  final modeStr = (parseModeOption && args.options.contains('mode'))
      ? args['mode'] as String?
      : null;
  final strategyStr = args['code-strategy'] as String?;
  final layoutStr = args['table-layout'] as String?;

  return ScannerConfigOverrides(
    mode:
        explicitMode ??
        (modeStr == null
            ? null
            : tryParseScannerModeOption(modeStr, optionName: '--mode')),
    codeStrategy: strategyStr == null
        ? null
        : tryParseCodeStrategyOption(
            strategyStr,
            optionName: '--code-strategy',
          ),
    tableLayout: layoutStr == null
        ? null
        : tryParseTableLayoutOption(layoutStr, optionName: '--table-layout'),
  );
}

Future<int> _runGenerateOrCheckCommand(
  ArgResults args, {
  required String cwd,
  required StringSink stdoutSink,
  required StringSink stderrSink,
}) async {
  final checkOnly = args['check'] as bool;
  final dryRun = args['dry-run'] as bool;

  final ScannerConfigOverrides overrides;
  try {
    overrides = _parseCliOverrides(args);
  } on FormatException catch (e) {
    stderrSink.writeln('Error: ${e.message}');
    return 64;
  }

  final rawTargets = args.rest;
  final targetPaths = <String>[];
  if (rawTargets.isEmpty) {
    for (final dirName in _defaultScanDirs) {
      final candidate = p.join(cwd, dirName);
      if (Directory(candidate).existsSync()) {
        targetPaths.add(candidate);
      }
    }
    if (targetPaths.isEmpty) {
      targetPaths.add(cwd);
    }
  } else {
    for (final raw in rawTargets) {
      final resolved = p.normalize(
        p.isAbsolute(raw) ? raw : p.join(cwd, raw),
      );
      if (!FileSystemEntity.isFileSync(resolved) &&
          !FileSystemEntity.isDirectorySync(resolved)) {
        stderrSink.writeln('Error: Path does not exist: $raw');
        return 64;
      }
      targetPaths.add(resolved);
    }
  }

  final candidateFiles = _discoverCandidateDartFiles(targetPaths, cwd: cwd);
  if (candidateFiles.isEmpty) {
    return 0;
  }

  try {
    return await _withAnalysisCollection(
      candidateFiles,
      maskGeneratedParts: true,
      body: (collection) async {
        final stalePaths = <String>[];
        final processedLibraries = <String>{};

        for (final filePath in candidateFiles) {
          final context = collection.contextFor(filePath);
          final resolved = await context.currentSession
              .getResolvedLibraryContaining(filePath);
          if (resolved is! ResolvedLibraryResult) {
            continue;
          }

          final libPath = p.normalize(
            p.absolute(resolved.element.firstFragment.source.fullName),
          );
          if (!processedLibraries.add(libPath)) {
            continue;
          }

          _throwOnSyntacticErrors(resolved);

          final scanners = extractScannersFromLibrary(
            resolved.element,
            overrides: overrides,
          );
          if (scanners.isEmpty) {
            continue;
          }

          final gDartPath = p.setExtension(libPath, '.g.dart');
          final expectedPartName = p.basename(gDartPath);
          if (!_hasPartDirective(resolved, libPath, expectedPartName)) {
            final rel = _displayPath(libPath, cwd);
            stderrSink.writeln(
              'Error: $rel declares Scanner subclass '
              '"${scanners.first.binding.className}" '
              "but is missing `part '$expectedPartName';`.",
            );
            return 1;
          }

          final expectedContent = await generatePartFileForLibrary(
            resolved.element,
            dartFilePath: libPath,
            outputFilePath: gDartPath,
            overrides: overrides,
          );
          if (expectedContent == null) {
            continue;
          }

          final outFile = File(gDartPath);
          final existing = outFile.existsSync()
              ? outFile.readAsStringSync().replaceAll('\r\n', '\n')
              : null;
          final displayOut = _displayPath(gDartPath, cwd);

          if (checkOnly) {
            if (existing != expectedContent) {
              stalePaths.add(displayOut);
              stderrSink.writeln('Out of date: $displayOut');
            }
          } else if (dryRun) {
            if (existing != expectedContent) {
              stdoutSink.writeln('Would generate $displayOut');
            }
          } else {
            if (existing != expectedContent) {
              outFile.parent.createSync(recursive: true);
              outFile.writeAsStringSync(expectedContent);
              stdoutSink.writeln('Generated $displayOut');
            }
          }
        }

        if (checkOnly && stalePaths.isNotEmpty) {
          stderrSink.writeln(
            '${stalePaths.length} generated file(s) out of date. '
            'Run `dart run re2dart` to update.',
          );
          return 1;
        }
        return 0;
      },
    );
  } on InvalidGenerationSource catch (e) {
    stderrSink.writeln('Error: $e');
    return 1;
  } on ScannerCompileException catch (e) {
    stderrSink.writeln('Error: $e');
    return 1;
  } on SourceSpanFormatException catch (e) {
    stderrSink.writeln('Error: $e');
    return 1;
  }
}

Future<int> _runCompileCommand(
  ArgResults args, {
  required ArgParser compileParser,
  required String cwd,
  required StringSink stdoutSink,
  required StringSink stderrSink,
}) async {
  final patternOpt = args['pattern'] as String?;
  final scannerOpt = args['scanner'] as String?;
  final positional = args.rest;

  if (patternOpt != null && positional.isNotEmpty) {
    stderrSink
      ..writeln('Error: Cannot specify both --pattern and an <input> file.')
      ..writeln()
      ..writeln(_compileUsage(compileParser));
    return 64;
  }
  if (patternOpt == null && positional.isEmpty) {
    stderrSink
      ..writeln('Error: Missing <input> file or --pattern=<regex>.')
      ..writeln()
      ..writeln(_compileUsage(compileParser));
    return 64;
  }
  if (positional.length > 1) {
    stderrSink
      ..writeln(
        'Error: Expected at most one <input> file, got ${positional.length}.',
      )
      ..writeln()
      ..writeln(_compileUsage(compileParser));
    return 64;
  }

  final modeName = args['mode'] as String;
  final outputRaw = args['output'] as String?;
  final outputPath = outputRaw == null
      ? null
      : p.normalize(
          p.isAbsolute(outputRaw) ? outputRaw : p.join(cwd, outputRaw),
        );
  final formatTargetPath = outputPath ?? p.join(cwd, 'generated_scanner.dart');
  final standaloneClassName = args['class-name'] as String;

  final dartMode = switch (modeName) {
    'code' => ScannerMode.code,
    'table' => ScannerMode.table,
    'regexp' => ScannerMode.regexp,
    _ => null,
  };

  final ScannerConfigOverrides overrides;
  try {
    overrides = _parseCliOverrides(
      args,
      explicitMode: dartMode,
      parseModeOption: false,
    );
  } on FormatException catch (e) {
    stderrSink.writeln('Error: ${e.message}');
    return 64;
  }

  final strategy = overrides.codeStrategy ?? CodeStrategy.loopSwitch;
  final layout = overrides.tableLayout ?? TableLayout.auto;

  try {
    final String rendered;
    if (patternOpt != null) {
      if (scannerOpt != null) {
        stderrSink.writeln(
          'Error: --scanner can only be used with a .dart input file.',
        );
        return 64;
      }
      final ruleName = args['name'] as String;
      final unicode = args['unicode'] as bool;
      final caseSensitive = args['case-sensitive'] as bool;
      final multiLine = args['multi-line'] as bool;
      final dotAll = args['dot-all'] as bool;
      final matchPolicy = _parseMatchPolicyOption(
        args['match-policy'] as String,
      );

      final compiled = compileScanner(
        <RuleSpec>[
          RuleSpec(
            ruleName,
            RulePattern.regexp(
              patternOpt,
              caseSensitive: caseSensitive,
              multiLine: multiLine,
              dotAll: dotAll,
            ),
          ),
        ],
        unicode: unicode,
        matchPolicy: matchPolicy,
        allowEmptyMatch: true,
        checkShadowing: true,
      );
      rendered = await _renderStandaloneCompiled(
        compiled,
        modeName: modeName,
        strategy: strategy,
        layout: layout,
        standaloneClassName: standaloneClassName,
        formatTargetPath: formatTargetPath,
      );
    } else {
      final rawInput = positional.single;
      final inputPath = p.normalize(
        p.isAbsolute(rawInput) ? rawInput : p.join(cwd, rawInput),
      );
      if (!File(inputPath).existsSync()) {
        stderrSink.writeln('Error: Input file does not exist: $rawInput');
        return 64;
      }

      final ext = p.extension(inputPath).toLowerCase();
      if (ext == '.json') {
        if (scannerOpt != null) {
          stderrSink.writeln(
            'Error: --scanner can only be used with a .dart input file.',
          );
          return 64;
        }
        rendered = await _compileJsonInput(
          inputPath: inputPath,
          args: args,
          modeName: modeName,
          strategy: strategy,
          layout: layout,
          standaloneClassName: standaloneClassName,
          formatTargetPath: formatTargetPath,
        );
      } else if (ext == '.dart') {
        rendered = await _compileDartInput(
          inputPath: inputPath,
          outputPath: outputPath,
          cwd: cwd,
          modeName: modeName,
          overrides: overrides,
          scannerClassName: scannerOpt,
        );
      } else {
        stderrSink.writeln(
          'Error: Unsupported input extension "$ext" for $rawInput '
          '(expected .dart or .json, or use --pattern).',
        );
        return 64;
      }
    }

    if (outputPath != null) {
      final outFile = File(outputPath);
      outFile.parent.createSync(recursive: true);
      outFile.writeAsStringSync(rendered);
    } else {
      stdoutSink.write(rendered);
      if (!rendered.endsWith('\n')) {
        stdoutSink.writeln();
      }
    }
    return 0;
  } on InvalidGenerationSource catch (e) {
    stderrSink.writeln('Error: $e');
    return 1;
  } on ScannerCompileException catch (e) {
    stderrSink.writeln('Error: $e');
    return 1;
  } on SourceSpanFormatException catch (e) {
    stderrSink.writeln('Error: $e');
    return 1;
  } on FormatException catch (e) {
    stderrSink.writeln('Error: ${e.message}');
    return 1;
  }
}

Future<String> _renderStandaloneCompiled(
  CompiledScanner compiled, {
  required String modeName,
  required CodeStrategy strategy,
  required TableLayout layout,
  required String standaloneClassName,
  required String formatTargetPath,
}) async {
  switch (modeName) {
    case 'code':
      final raw = compiled.toDartCode(
        strategy: strategy,
        standaloneClassName: standaloneClassName,
      );
      return formatDartSource(raw, path: formatTargetPath);
    case 'table':
      final raw = compiled.toDartTable(
        layout: layout,
        standaloneClassName: standaloneClassName,
      );
      return formatDartSource(raw, path: formatTargetPath);
    case 'regexp':
      final raw = compiled.toDartRegExp(
        standaloneClassName: standaloneClassName,
      );
      return formatDartSource(raw, path: formatTargetPath);
    case 'json':
      return '${compiled.toJson()}\n';
    case 'dot':
      return compiled.toDot();
    case 'mermaid':
      return compiled.toMermaid();
    default:
      throw StateError('Unhandled mode "$modeName".');
  }
}

Future<String> _compileJsonInput({
  required String inputPath,
  required ArgResults args,
  required String modeName,
  required CodeStrategy strategy,
  required TableLayout layout,
  required String standaloneClassName,
  required String formatTargetPath,
}) async {
  final content = File(inputPath).readAsStringSync();
  final decoded = jsonDecode(content);

  if (decoded is Map<String, Object?> && decoded['format'] == 're2dart-ir') {
    final ir = ScannerIr.fromJson(decoded)..validate();
    switch (modeName) {
      case 'code':
        return formatDartSource(
          emitDartCode(
            ir,
            strategy: strategy,
            standaloneClassName: standaloneClassName,
          ),
          path: formatTargetPath,
        );
      case 'table':
        return formatDartSource(
          emitDartTable(
            ir,
            layout: layout,
            standaloneClassName: standaloneClassName,
          ),
          path: formatTargetPath,
        );
      case 'regexp':
        throw const ScannerCompileException(
          'Cannot emit ScannerMode.regexp from compiled re2dart-ir JSON '
          'because source regex ASTs are not retained; provide a JSON rule '
          'specification with "rules": [{"name": ..., "pattern": ...}] '
          'instead.',
        );
      case 'json':
        return '${emitJson(ir)}\n';
      case 'dot':
        return emitDot(ir);
      case 'mermaid':
        return emitMermaid(ir);
      default:
        throw StateError('Unhandled mode "$modeName".');
    }
  }

  final List<Object?> rawRules;
  var unicode = args['unicode'] as bool;
  var matchPolicy = _parseMatchPolicyOption(args['match-policy'] as String);
  var maxRepeat = 1000;
  var allowEmptyMatch = true;
  var checkShadowing = true;

  if (decoded is List<Object?>) {
    rawRules = decoded;
  } else if (decoded is Map<String, Object?>) {
    if (decoded.containsKey('rules')) {
      final rulesField = decoded['rules'];
      if (rulesField is! List<Object?>) {
        throw FormatException(
          'Expected "rules" to be a JSON array, got '
          '${rulesField.runtimeType}.',
        );
      }
      rawRules = rulesField;
    } else if (decoded.containsKey('pattern') ||
        decoded.containsKey('string')) {
      rawRules = <Object?>[decoded];
    } else {
      throw const FormatException(
        'JSON input must be a re2dart-ir object, a JSON array of rules, or an '
        'object containing a "rules" array.',
      );
    }

    final jsonUnicode = _optJsonBool(decoded, 'unicode', context: 'root');
    if (!args.wasParsed('unicode') && jsonUnicode != null) {
      unicode = jsonUnicode;
    }
    final jsonMatchPolicy = _optJsonString(
      decoded,
      'matchPolicy',
      context: 'root',
    );
    if (!args.wasParsed('match-policy') && jsonMatchPolicy != null) {
      matchPolicy = _parseMatchPolicyOption(jsonMatchPolicy);
    }
    final jsonMaxRepeat = _optJsonInt(decoded, 'maxRepeat', context: 'root');
    if (jsonMaxRepeat != null) {
      if (jsonMaxRepeat < 0) {
        throw FormatException(
          'Field "maxRepeat" in root must be non-negative, got $jsonMaxRepeat.',
        );
      }
      maxRepeat = jsonMaxRepeat;
    }
    final jsonAllowEmpty = _optJsonBool(
      decoded,
      'allowEmptyMatch',
      context: 'root',
    );
    if (jsonAllowEmpty != null) {
      allowEmptyMatch = jsonAllowEmpty;
    }
    final jsonCheckShadowing = _optJsonBool(
      decoded,
      'checkShadowing',
      context: 'root',
    );
    if (jsonCheckShadowing != null) {
      checkShadowing = jsonCheckShadowing;
    }
  } else {
    throw const FormatException(
      'JSON input must be a JSON object or JSON array.',
    );
  }

  final ruleSpecs = <RuleSpec>[];
  for (var i = 0; i < rawRules.length; i++) {
    final entry = rawRules[i];
    if (entry is! Map<String, Object?>) {
      throw FormatException(
        'Rule at index $i must be a JSON object, got ${entry.runtimeType}.',
      );
    }
    final ctx = 'rules[$i]';
    final name = _optJsonString(entry, 'name', context: ctx) ?? 'rule$i';
    final caseSensitive =
        _optJsonBool(entry, 'caseSensitive', context: ctx) ?? true;
    final ruleType = _optJsonString(entry, 'type', context: ctx);
    if (ruleType != null && ruleType != 'regexp' && ruleType != 'string') {
      throw FormatException(
        'Field "type" in $ctx must be "regexp" or "string", got "$ruleType".',
      );
    }
    final explicitIsLiteral = _optJsonBool(entry, 'isLiteral', context: ctx);
    final isLiteral =
        explicitIsLiteral ??
        (ruleType == 'string' || entry.containsKey('string'));

    if (isLiteral) {
      final strVal = _optJsonString(entry, 'string', context: ctx);
      final patVal = _optJsonString(entry, 'pattern', context: ctx);
      final literal = strVal ?? patVal;
      if (literal == null) {
        throw FormatException(
          'Literal rule "$name" ($ctx) must provide a "string" or "pattern" '
          'string field.',
        );
      }
      ruleSpecs.add(
        RuleSpec(
          name,
          RulePattern.string(literal, caseSensitive: caseSensitive),
        ),
      );
    } else {
      final pattern = _optJsonString(entry, 'pattern', context: ctx);
      if (pattern == null) {
        throw FormatException(
          'Rule "$name" ($ctx) must provide a "pattern" string field.',
        );
      }
      final multiLine = _optJsonBool(entry, 'multiLine', context: ctx) ?? false;
      final dotAll = _optJsonBool(entry, 'dotAll', context: ctx) ?? false;
      ruleSpecs.add(
        RuleSpec(
          name,
          RulePattern.regexp(
            pattern,
            caseSensitive: caseSensitive,
            multiLine: multiLine,
            dotAll: dotAll,
          ),
        ),
      );
    }
  }

  final compiled = compileScanner(
    ruleSpecs,
    unicode: unicode,
    matchPolicy: matchPolicy,
    maxRepeat: maxRepeat,
    allowEmptyMatch: allowEmptyMatch,
    checkShadowing: checkShadowing,
  );

  return _renderStandaloneCompiled(
    compiled,
    modeName: modeName,
    strategy: strategy,
    layout: layout,
    standaloneClassName: standaloneClassName,
    formatTargetPath: formatTargetPath,
  );
}

String? _optJsonString(
  Map<String, Object?> map,
  String key, {
  required String context,
}) {
  if (!map.containsKey(key) || map[key] == null) {
    return null;
  }
  final v = map[key];
  if (v is! String) {
    throw FormatException(
      'Field "$key" in $context must be a string, got ${v.runtimeType}.',
    );
  }
  return v;
}

bool? _optJsonBool(
  Map<String, Object?> map,
  String key, {
  required String context,
}) {
  if (!map.containsKey(key) || map[key] == null) {
    return null;
  }
  final v = map[key];
  if (v is! bool) {
    throw FormatException(
      'Field "$key" in $context must be a boolean, got ${v.runtimeType}.',
    );
  }
  return v;
}

int? _optJsonInt(
  Map<String, Object?> map,
  String key, {
  required String context,
}) {
  if (!map.containsKey(key) || map[key] == null) {
    return null;
  }
  final v = map[key];
  if (v is! int) {
    throw FormatException(
      'Field "$key" in $context must be an integer, got ${v.runtimeType}.',
    );
  }
  return v;
}

Future<String> _compileDartInput({
  required String inputPath,
  required String? outputPath,
  required String cwd,
  required String modeName,
  required ScannerConfigOverrides overrides,
  String? scannerClassName,
}) => _withAnalysisCollection(
  <String>[inputPath],
  maskGeneratedParts: true,
  body: (collection) async {
    final context = collection.contextFor(inputPath);
    final resolved = await context.currentSession.getResolvedLibraryContaining(
      inputPath,
    );
    if (resolved is! ResolvedLibraryResult) {
      throw ScannerCompileException(
        'Failed to resolve Dart library at ${_displayPath(inputPath, cwd)}.',
      );
    }
    _throwOnSyntacticErrors(resolved);

    final libPath = p.normalize(
      p.absolute(resolved.element.firstFragment.source.fullName),
    );
    var scanners = extractScannersFromLibrary(
      resolved.element,
      overrides: overrides,
    );
    if (scanners.isEmpty) {
      throw ScannerCompileException(
        'No Scanner<T> subclass found in ${_displayPath(inputPath, cwd)}.',
      );
    }

    if (scannerClassName != null) {
      final available = scanners.map((s) => s.binding.className).join(', ');
      scanners = <ExtractedScanner>[
        for (final s in scanners)
          if (s.binding.className == scannerClassName) s,
      ];
      if (scanners.isEmpty) {
        throw ScannerCompileException(
          'Scanner class "$scannerClassName" not found in '
          '${_displayPath(inputPath, cwd)} (available scanners: $available).',
        );
      }
    }

    switch (modeName) {
      case 'code' || 'table' || 'regexp':
        final partCode = await generatePartFileForLibrary(
          resolved.element,
          dartFilePath: libPath,
          outputFilePath: outputPath,
          overrides: overrides,
          scannerClassName: scannerClassName,
        );
        return partCode!;
      case 'json' || 'dot' || 'mermaid':
        if (scanners.length > 1) {
          final available = scanners.map((s) => s.binding.className).join(', ');
          throw ScannerCompileException(
            'Multiple Scanner subclasses found in '
            '${_displayPath(inputPath, cwd)} ($available); pass '
            '--scanner=<ClassName> when compiling with --mode=$modeName.',
          );
        }
        final single = scanners.single;
        return switch (modeName) {
          'json' => '${single.compiled.toJson()}\n',
          'dot' => single.compiled.toDot(graphName: single.binding.className),
          'mermaid' => single.compiled.toMermaid(),
          _ => throw StateError('Unhandled mode "$modeName".'),
        };
      default:
        throw StateError('Unhandled mode "$modeName".');
    }
  },
);

MatchPolicy _parseMatchPolicyOption(String value) => switch (value) {
  'longestMatch' => MatchPolicy.longestMatch,
  'leftmostFirst' => MatchPolicy.leftmostFirst,
  _ => throw FormatException('Unknown matchPolicy "$value".'),
};

List<String> _discoverCandidateDartFiles(
  List<String> targetPaths, {
  required String cwd,
}) {
  final found = <String>{};
  for (final target in targetPaths) {
    if (FileSystemEntity.isFileSync(target)) {
      if (target.endsWith('.dart') &&
          !target.endsWith('.g.dart') &&
          !target.endsWith('.g.part')) {
        found.add(p.normalize(p.absolute(target)));
      }
      continue;
    }
    final dir = Directory(target);
    if (!dir.existsSync()) continue;

    final pkgRoot = _findAncestorPackageConfigRoot(target) ?? cwd;
    final topLevelBuildDir = p.normalize(p.join(pkgRoot, 'build'));
    final targetInsideBuild =
        p.equals(target, topLevelBuildDir) ||
        p.isWithin(topLevelBuildDir, target);

    for (final entity in dir.listSync(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final filePath = p.normalize(p.absolute(entity.path));
      if (!filePath.endsWith('.dart') ||
          filePath.endsWith('.g.dart') ||
          filePath.endsWith('.g.part')) {
        continue;
      }
      if (!targetInsideBuild && p.isWithin(topLevelBuildDir, filePath)) {
        continue;
      }
      final relSegments = p.split(p.relative(filePath, from: target));
      if (relSegments.any((seg) => seg.startsWith('.'))) {
        continue;
      }
      final source = entity.readAsStringSync();
      if (source.contains('Scanner') ||
          source.contains('ScanRule') ||
          source.contains('ScannerConfig') ||
          source.contains('re2dart') ||
          source.contains('.g.dart')) {
        found.add(filePath);
      }
    }
  }
  return found.toList()..sort();
}

bool _hasPartDirective(
  ResolvedLibraryResult resolved,
  String dartFilePath,
  String expectedPartName,
) {
  final normalizedTarget = p.normalize(p.absolute(dartFilePath));
  for (final unitResult in resolved.units) {
    if (p.normalize(p.absolute(unitResult.path)) != normalizedTarget) {
      continue;
    }
    for (final directive in unitResult.unit.directives) {
      if (directive is PartDirective &&
          directive.uri.stringValue == expectedPartName) {
        return true;
      }
    }
  }
  return false;
}

void _throwOnSyntacticErrors(ResolvedLibraryResult resolved) {
  for (final unit in resolved.units) {
    if (unit.path.endsWith('.g.dart') || unit.path.endsWith('.g.part')) {
      continue;
    }
    for (final diag in unit.diagnostics) {
      if (diag.diagnosticCode.type == DiagnosticType.SYNTACTIC_ERROR) {
        final file = SourceFile.fromString(
          unit.content,
          url: p.toUri(unit.path),
        );
        final end = (diag.offset + diag.length).clamp(
          diag.offset,
          unit.content.length,
        );
        throw SourceSpanFormatException(
          diag.message,
          file.span(diag.offset, end),
        );
      }
    }
  }
}

String _displayPath(String absPath, String cwd) {
  final rel = p.relative(absPath, from: cwd);
  return rel.startsWith('..') ? absPath : rel;
}

/// Resolves any enclosing defining library file if [dartPath] is a `part of`
/// compilation unit so its `.g.dart` part can be masked before analysis.
Iterable<String> _findEnclosingLibraryFilesForMasking(String dartPath) sync* {
  final file = File(dartPath);
  if (!file.existsSync()) return;
  final content = file.readAsStringSync();

  final uriMatch = _partOfUriPattern.firstMatch(content);
  if (uriMatch != null) {
    final parentPath = p.normalize(
      p.join(p.dirname(dartPath), uriMatch.group(1)!),
    );
    if (File(parentPath).existsSync()) {
      yield parentPath;
    }
    return;
  }

  final nameMatch = _partOfNamePattern.firstMatch(content);
  if (nameMatch != null) {
    final partBaseName = p.basename(dartPath);
    final searchDirs = <String>{
      p.dirname(dartPath),
      p.dirname(p.dirname(dartPath)),
    };
    for (final dirPath in searchDirs) {
      final dir = Directory(dirPath);
      if (!dir.existsSync()) continue;
      for (final entity in dir.listSync(followLinks: false)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final candidate = p.normalize(p.absolute(entity.path));
        if (candidate == dartPath || candidate.endsWith('.g.dart')) continue;
        final src = entity.readAsStringSync();
        if (src.contains(partBaseName)) {
          yield candidate;
        }
      }
    }
  }
}

Future<T> _withAnalysisCollection<T>(
  List<String> dartFilePaths, {
  required bool maskGeneratedParts,
  required Future<T> Function(AnalysisContextCollection collection) body,
}) async {
  final overlay = OverlayResourceProvider(PhysicalResourceProvider.INSTANCE);
  var stamp = DateTime.now().millisecondsSinceEpoch;

  String? fallbackPackageConfigContent;
  Future<String?> loadFallbackPackageConfig() async {
    if (fallbackPackageConfigContent != null) {
      return fallbackPackageConfigContent;
    }
    final configUri = await Isolate.packageConfig;
    if (configUri == null || configUri.scheme != 'file') {
      return null;
    }
    final configFile = File.fromUri(configUri);
    if (!configFile.existsSync()) {
      return null;
    }
    final decoded = jsonDecode(configFile.readAsStringSync());
    if (decoded is! Map<String, Object?>) {
      return null;
    }
    final baseDirUri = configFile.parent.uri;
    final packages = decoded['packages'];
    if (packages is List<Object?>) {
      for (final pkg in packages) {
        if (pkg is Map<String, Object?>) {
          final rootUriStr = pkg['rootUri'];
          if (rootUriStr is String) {
            final parsed = Uri.parse(rootUriStr);
            if (!parsed.hasScheme) {
              pkg['rootUri'] = baseDirUri.resolveUri(parsed).toString();
            }
          }
        }
      }
    }
    fallbackPackageConfigContent = const JsonEncoder.withIndent(
      '  ',
    ).convert(decoded);
    return fallbackPackageConfigContent;
  }

  final contextRoots = <String>{};
  final pathsToMask = <String>{};

  for (final rawPath in dartFilePaths) {
    final absPath = p.normalize(p.absolute(rawPath));
    pathsToMask.add(absPath);
    if (maskGeneratedParts) {
      pathsToMask.addAll(_findEnclosingLibraryFilesForMasking(absPath));
    }

    final existingRoot = _findAncestorPackageConfigRoot(absPath);
    if (existingRoot != null) {
      contextRoots.add(existingRoot);
    } else {
      final dir = p.dirname(absPath);
      contextRoots.add(dir);
      final pkgConfig = await loadFallbackPackageConfig();
      if (pkgConfig != null) {
        overlay.setOverlay(
          p.join(dir, '.dart_tool', 'package_config.json'),
          content: pkgConfig,
          modificationStamp: stamp++,
        );
      }
    }
  }

  if (maskGeneratedParts) {
    for (final libPath in pathsToMask) {
      final gDartPath = p.setExtension(libPath, '.g.dart');
      final baseName = p.basename(libPath);
      overlay.setOverlay(
        gDartPath,
        content: "part of '$baseName';\n",
        modificationStamp: stamp++,
      );
    }
  }

  final collection = AnalysisContextCollection(
    includedPaths: contextRoots.toList()..sort(),
    resourceProvider: overlay,
    sdkPath: resolveDartSdkPath(),
  );
  try {
    return await body(collection);
  } finally {
    await collection.dispose();
  }
}

String? _findAncestorPackageConfigRoot(String startPath) {
  var current = FileSystemEntity.isDirectorySync(startPath)
      ? p.normalize(p.absolute(startPath))
      : p.dirname(p.normalize(p.absolute(startPath)));
  while (true) {
    final cfg = p.join(current, '.dart_tool', 'package_config.json');
    if (File(cfg).existsSync()) {
      return current;
    }
    final parent = p.dirname(current);
    if (parent == current) {
      return null;
    }
    current = parent;
  }
}
