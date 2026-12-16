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
import 'dart:typed_data';

import 'package:args/args.dart';
import 'package:cli_util/cli_util.dart' show sdkPath;
import 'package:path/path.dart' as p;
import 'package:re2dart/src/syntax/ast.dart';

/// The pinned Unicode Standard version matching Dart 3.14 VM `RegExp`.
const String unicodeVersion = '17.0.0';

/// Official Unicode Character Database base URL for [unicodeVersion].
const String ucdBaseUrl = 'https://www.unicode.org/Public/$unicodeVersion/ucd/';

/// Exact 10 UCD 17.0.0 files required for 100.000% bijective parity with
/// Dart 3.14 VM `RegExp(..., unicode: true)` and legacy `/i` case folding.
///
/// Note on `Changes_When_NFKC_Casefolded` (`CWKCF`): `DerivedNormalizationProps.txt`
/// is intentionally omitted because Dart VM Irregexp rejects `\p{CWKCF}` and
/// `\p{Changes_When_NFKC_Casefolded}`. Excluding it guarantees 100% bijective
/// parity with Dart VM `RegExp` and avoids runtime `FormatException` divergences
/// when emitting `ScannerMode.regexp`.
const List<String> requiredUcdFiles = <String>[
  'UnicodeData.txt',
  'SpecialCasing.txt',
  'CaseFolding.txt',
  'PropList.txt',
  'DerivedCoreProperties.txt',
  'emoji/emoji-data.txt',
  'Scripts.txt',
  'ScriptExtensions.txt',
  'PropertyAliases.txt',
  'PropertyValueAliases.txt',
];

const Map<String, String> _expectedVersionHeaders = <String, String>{
  'SpecialCasing.txt': '# SpecialCasing-$unicodeVersion.txt',
  'CaseFolding.txt': '# CaseFolding-$unicodeVersion.txt',
  'PropList.txt': '# PropList-$unicodeVersion.txt',
  'DerivedCoreProperties.txt': '# DerivedCoreProperties-$unicodeVersion.txt',
  'Scripts.txt': '# Scripts-$unicodeVersion.txt',
  'ScriptExtensions.txt': '# ScriptExtensions-$unicodeVersion.txt',
  'PropertyAliases.txt': '# PropertyAliases-$unicodeVersion.txt',
  'PropertyValueAliases.txt': '# PropertyValueAliases-$unicodeVersion.txt',
};

const Set<String> _propListBinaryProps = <String>{
  'ASCII_Hex_Digit',
  'Bidi_Control',
  'Dash',
  'Deprecated',
  'Diacritic',
  'Extender',
  'Hex_Digit',
  'IDS_Binary_Operator',
  'IDS_Trinary_Operator',
  'Ideographic',
  'Join_Control',
  'Logical_Order_Exception',
  'Noncharacter_Code_Point',
  'Pattern_Syntax',
  'Pattern_White_Space',
  'Quotation_Mark',
  'Radical',
  'Regional_Indicator',
  'Sentence_Terminal',
  'Soft_Dotted',
  'Terminal_Punctuation',
  'Unified_Ideograph',
  'Variation_Selector',
  'White_Space',
};

const Set<String> _derivedCoreBinaryProps = <String>{
  'Alphabetic',
  'Case_Ignorable',
  'Cased',
  'Changes_When_Casefolded',
  'Changes_When_Casemapped',
  'Changes_When_Lowercased',
  'Changes_When_Titlecased',
  'Changes_When_Uppercased',
  'Default_Ignorable_Code_Point',
  'Grapheme_Base',
  'Grapheme_Extend',
  'ID_Continue',
  'ID_Start',
  'Lowercase',
  'Math',
  'Uppercase',
  'XID_Continue',
  'XID_Start',
};

const Set<String> _emojiBinaryProps = <String>{
  'Emoji',
  'Emoji_Component',
  'Emoji_Modifier',
  'Emoji_Modifier_Base',
  'Emoji_Presentation',
  'Extended_Pictographic',
};

const Set<String> _unicodeDataBinaryProps = <String>{
  'Bidi_Mirrored',
};

final Set<String> _allUcdBinaryProps = <String>{
  ..._propListBinaryProps,
  ..._derivedCoreBinaryProps,
  ..._emojiBinaryProps,
  ..._unicodeDataBinaryProps,
};

const String _vlqAlphabet =
    'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';

Future<void> main(List<String> arguments) async {
  final argParser = ArgParser()
    ..addFlag(
      'check',
      negatable: false,
      help:
          'Verify that the generated file is up to date without modifying it.',
    )
    ..addOption(
      'ucd-dir',
      help: 'Directory for cached Unicode $unicodeVersion UCD files.',
    )
    ..addOption(
      'output',
      help: 'Output path for the generated Dart file.',
    )
    ..addFlag(
      'offline',
      negatable: false,
      help: 'Disallow HTTP downloads; fail if cached UCD files are missing.',
    )
    ..addFlag(
      'help',
      abbr: 'h',
      negatable: false,
      help: 'Print this usage information.',
    );

  final ArgResults args;
  try {
    args = argParser.parse(arguments);
  } on FormatException catch (e) {
    stderr.writeln('Error: ${e.message}');
    stderr.writeln(argParser.usage);
    exitCode = 2;
    return;
  }

  if (args.flag('help')) {
    stdout.writeln(
      'Generates lib/src/third_party/unicode/unicode_tables.g.dart from Unicode '
      '$unicodeVersion UCD files.',
    );
    stdout.writeln();
    stdout.writeln(argParser.usage);
    return;
  }

  if (args.rest.isNotEmpty) {
    stderr.writeln('Unexpected positional arguments: ${args.rest.join(', ')}');
    stderr.writeln(argParser.usage);
    exitCode = 2;
    return;
  }

  final packageRoot = await _resolvePackageRoot();
  final checkOnly = args.flag('check');
  final offline = args.flag('offline');
  final ucdDir =
      args.option('ucd-dir') ??
      p.join(packageRoot, '.dart_tool', 're2dart_ucd_$unicodeVersion');
  final defaultOutputPath = p.join(
    packageRoot,
    'lib',
    'src',
    'third_party',
    'unicode',
    'unicode_tables.g.dart',
  );
  final outputPath = args.option('output') ?? defaultOutputPath;

  final ucdContents = await _loadUcdFiles(ucdDir, offline: offline);
  if (ucdContents == null) {
    exitCode = 1;
    return;
  }

  final parsed = _parseUcd(ucdContents);
  _verifyParsedData(parsed);

  final rawSource = _emitDartSource(parsed);
  final formatted = await _formatDartSource(rawSource, defaultOutputPath);

  final outputFile = File(outputPath);
  if (checkOnly) {
    if (!outputFile.existsSync()) {
      stderr.writeln(
        'Generated file is missing: $outputPath\n'
        'Run: dart run tool/generate_unicode_tables.dart',
      );
      exitCode = 1;
      return;
    }
    final existing = outputFile.readAsStringSync().replaceAll('\r\n', '\n');
    if (existing != formatted) {
      stderr.writeln(
        'Generated file is out of date: $outputPath\n'
        'Run: dart run tool/generate_unicode_tables.dart',
      );
      exitCode = 1;
      return;
    }
    stdout.writeln('OK: $outputPath is up to date (Unicode $unicodeVersion).');
    return;
  }

  outputFile.parent.createSync(recursive: true);
  final tmpFile = File('$outputPath.tmp.$pid');
  try {
    tmpFile.writeAsStringSync(formatted);
    tmpFile.renameSync(outputPath);
  } catch (_) {
    if (tmpFile.existsSync()) {
      try {
        tmpFile.deleteSync();
      } on FileSystemException catch (_) {
        // Best-effort cleanup; preserve the original I/O failure.
      }
    }
    rethrow;
  }
  stdout.writeln(
    'Generated $outputPath (${formatted.length} bytes, '
    'Unicode $unicodeVersion).',
  );
}

Future<String> _resolvePackageRoot() async {
  final pkgUri = await Isolate.resolvePackageUri(
    Uri.parse('package:re2dart/re2dart.dart'),
  );
  if (pkgUri != null) {
    // package:re2dart/re2dart.dart resolves to <packageRoot>/lib/re2dart.dart.
    return p.dirname(p.dirname(pkgUri.toFilePath()));
  }

  var dir = File.fromUri(Platform.script).parent.absolute;
  while (true) {
    final pubspec = File(p.join(dir.path, 'pubspec.yaml'));
    final ast = File(p.join(dir.path, 'lib', 'src', 'syntax', 'ast.dart'));
    if (pubspec.existsSync() && ast.existsSync()) {
      return dir.path;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) {
      throw StateError(
        'Unable to locate re2dart package root from ${Platform.script}',
      );
    }
    dir = parent;
  }
}

Future<Map<String, String>?> _loadUcdFiles(
  String ucdDir, {
  required bool offline,
}) async {
  final missing = <String>[];
  for (final relPath in requiredUcdFiles) {
    final file = File(p.join(ucdDir, relPath));
    if (!file.existsSync()) {
      missing.add(relPath);
    }
  }

  if (missing.isNotEmpty) {
    if (offline) {
      stderr.writeln(
        'Offline mode enabled and UCD $unicodeVersion files are missing in '
        '$ucdDir:\n  ${missing.join('\n  ')}',
      );
      return null;
    }
    final client = HttpClient();
    try {
      for (final relPath in missing) {
        final target = File(p.join(ucdDir, relPath));
        final url = Uri.parse('$ucdBaseUrl$relPath');
        stdout.writeln('Downloading $url ...');
        try {
          target.parent.createSync(recursive: true);
          final request = await client.getUrl(url);
          final response = await request.close();
          if (response.statusCode != HttpStatus.ok) {
            await response.drain<void>();
            stderr.writeln(
              'Failed to download $url (HTTP ${response.statusCode})',
            );
            return null;
          }
          final bytes = await response.fold<BytesBuilder>(
            BytesBuilder(copy: false),
            (builder, chunk) => builder..add(chunk),
          );
          final tmp = File('${target.path}.tmp.$pid');
          try {
            tmp.writeAsBytesSync(bytes.takeBytes());
            tmp.renameSync(target.path);
          } catch (_) {
            if (tmp.existsSync()) {
              try {
                tmp.deleteSync();
              } on FileSystemException catch (_) {
                // Best-effort cleanup; preserve the original I/O failure.
              }
            }
            rethrow;
          }
        } on IOException catch (e) {
          stderr.writeln(
            'Failed to download $url to ${target.path}: $e\n'
            'Check your network connection or supply a local cache with '
            '--ucd-dir=<dir> --offline.',
          );
          return null;
        }
      }
    } finally {
      client.close(force: true);
    }
  }

  final contents = <String, String>{};
  for (final relPath in requiredUcdFiles) {
    final file = File(p.join(ucdDir, relPath));
    final text = file.readAsStringSync().replaceAll('\r\n', '\n');
    final expectedHeader = _expectedVersionHeaders[relPath];
    if (expectedHeader != null) {
      final firstLine = text.split('\n').first.trim();
      if (firstLine != expectedHeader) {
        stderr.writeln(
          'Version mismatch in ${file.path}: expected header '
          '"$expectedHeader", got "$firstLine".',
        );
        return null;
      }
    } else if (relPath == 'emoji/emoji-data.txt') {
      final majorMinor = unicodeVersion.substring(
        0,
        unicodeVersion.lastIndexOf('.'),
      );
      final headerLines = text.split('\n').take(15);
      final hasVersion = headerLines.any(
        (line) => line.trim() == '# Version: $majorMinor',
      );
      if (!hasVersion) {
        stderr.writeln(
          'Version mismatch in ${file.path}: expected "# Version: $majorMinor" '
          'in header.',
        );
        return null;
      }
    }
    contents[relPath] = text;
  }
  return contents;
}

final class _ParsedUcd {
  _ParsedUcd({
    required this.gcLeaves,
    required this.gcAliases,
    required this.binaryData,
    required this.binaryAliases,
    required this.scriptData,
    required this.scriptAliases,
    required this.scxExplicitAll,
    required this.scxAdded,
    required this.unicodeFoldClasses,
    required this.legacyFoldClasses,
  });

  final Map<String, List<CodePointRange>> gcLeaves;
  final Map<String, String> gcAliases;
  final Map<String, List<CodePointRange>> binaryData;
  final Map<String, String> binaryAliases;
  final Map<String, List<CodePointRange>> scriptData;
  final Map<String, String> scriptAliases;
  final List<CodePointRange> scxExplicitAll;
  final Map<String, List<CodePointRange>> scxAdded;
  final List<List<int>> unicodeFoldClasses;
  final List<List<int>> legacyFoldClasses;
}

_ParsedUcd _parseUcd(Map<String, String> files) {
  // 1. Parse PropertyValueAliases.txt for gc and sc aliases (excluding Hrkt).
  final gcAliases = <String, String>{};
  final scriptAliases = <String, String>{};
  final scShortToLong = <String, String>{};
  for (final rawLine in files['PropertyValueAliases.txt']!.split('\n')) {
    final line = _stripComment(rawLine);
    if (line.isEmpty) {
      continue;
    }
    final fields = line.split(';').map((s) => s.trim()).toList();
    if (fields.length < 3) {
      continue;
    }
    final prop = fields[0];
    if (prop == 'gc') {
      final canonical = fields[1];
      for (var i = 1; i < fields.length; i++) {
        if (fields[i].isNotEmpty) {
          gcAliases[fields[i]] = canonical;
        }
      }
    } else if (prop == 'sc') {
      final shortCode = fields[1];
      // ECMA-262 & Dart VM Irregexp exclude Hrkt / Katakana_Or_Hiragana.
      if (shortCode == 'Hrkt') {
        continue;
      }
      final canonical = fields[2];
      scShortToLong[shortCode] = canonical;
      for (var i = 1; i < fields.length; i++) {
        if (fields[i].isNotEmpty) {
          scriptAliases[fields[i]] = canonical;
        }
      }
    }
  }

  // 2. Parse PropertyAliases.txt for the 49 UCD binary properties + 3 specials.
  final binaryAliases = <String, String>{
    'ASCII': 'ASCII',
    'Any': 'Any',
    'Assigned': 'Assigned',
  };
  for (final rawLine in files['PropertyAliases.txt']!.split('\n')) {
    final line = _stripComment(rawLine);
    if (line.isEmpty) {
      continue;
    }
    final fields = line.split(';').map((s) => s.trim()).toList();
    if (fields.length < 2) {
      continue;
    }
    final canonical = fields[1];
    if (_allUcdBinaryProps.contains(canonical)) {
      for (final alias in fields) {
        if (alias.isNotEmpty) {
          binaryAliases[alias] = canonical;
        }
      }
    }
  }

  // 3. Parse UnicodeData.txt (29 assigned GC leaves, 20 First/Last ranges,
  //    Bidi_Mirrored col 9 == 'Y', Simple_Uppercase_Mapping col 12).
  final gcRaw = <String, List<CodePointRange>>{};
  final bidiMirroredRaw = <CodePointRange>[];
  final simpleUpper = <int, int>{};

  final unicodeDataLines = files['UnicodeData.txt']!
      .split('\n')
      .where((line) => line.isNotEmpty)
      .toList();
  var rangeBlockCount = 0;
  for (var i = 0; i < unicodeDataLines.length; i++) {
    final fields = unicodeDataLines[i].split(';');
    if (fields.length != 15) {
      throw FormatException(
        'Unexpected UnicodeData.txt column count (${fields.length}) at line '
        '${i + 1}',
      );
    }
    final cp = int.parse(fields[0], radix: 16);
    final name = fields[1];
    final gc = fields[2];
    final bidiMirrored = fields[9] == 'Y';
    final upperHex = fields[12];

    if (name.endsWith(', First>')) {
      i++;
      if (i >= unicodeDataLines.length) {
        throw FormatException('Unclosed ", First>" range at U+${fields[0]}');
      }
      final nextFields = unicodeDataLines[i].split(';');
      if (nextFields.length != 15 || !nextFields[1].endsWith(', Last>')) {
        throw FormatException(
          'Expected ", Last>" after "$name" at line ${i + 1}',
        );
      }
      if (nextFields[2] != gc || nextFields[9] != fields[9]) {
        throw FormatException(
          'Mismatched First/Last metadata for "$name" at line ${i + 1}',
        );
      }
      final endCp = int.parse(nextFields[0], radix: 16);
      final range = CodePointRange(cp, endCp + 1);
      (gcRaw[gc] ??= <CodePointRange>[]).add(range);
      if (bidiMirrored) {
        bidiMirroredRaw.add(range);
      }
      rangeBlockCount++;
    } else {
      final range = CodePointRange.single(cp);
      (gcRaw[gc] ??= <CodePointRange>[]).add(range);
      if (bidiMirrored) {
        bidiMirroredRaw.add(range);
      }
      if (cp < maxBmpCodeUnit && upperHex.isNotEmpty) {
        simpleUpper[cp] = int.parse(upperHex, radix: 16);
      }
    }
  }
  if (rangeBlockCount != 20) {
    throw StateError(
      'Expected 20 First/Last blocks in UnicodeData.txt, got $rangeBlockCount',
    );
  }

  final gcLeaves = <String, List<CodePointRange>>{
    for (final entry in gcRaw.entries) entry.key: normalizeRanges(entry.value),
  };
  final assignedAll = normalizeRanges(gcLeaves.values.expand((r) => r));
  gcLeaves['Cn'] = complementRanges(assignedAll);

  // 4. Parse binary property files (PropList, DerivedCoreProperties, emoji-data).
  final binaryData = <String, List<CodePointRange>>{
    'Bidi_Mirrored': normalizeRanges(bidiMirroredRaw),
  };
  _parseRangePropertyFile(
    files['PropList.txt']!,
    allowlist: _propListBinaryProps,
    out: binaryData,
  );
  _parseRangePropertyFile(
    files['DerivedCoreProperties.txt']!,
    allowlist: _derivedCoreBinaryProps,
    out: binaryData,
  );
  _parseRangePropertyFile(
    files['emoji/emoji-data.txt']!,
    allowlist: _emojiBinaryProps,
    out: binaryData,
  );

  // 5. Parse Scripts.txt + Unknown complement.
  final scriptData = <String, List<CodePointRange>>{};
  _parseRangePropertyFile(files['Scripts.txt']!, out: scriptData);
  final knownScripts = normalizeRanges(scriptData.values.expand((r) => r));
  scriptData['Unknown'] = complementRanges(knownScripts);

  // 6. Parse ScriptExtensions.txt.
  final scxExplicitRaw = <CodePointRange>[];
  final scxAddedRaw = <String, List<CodePointRange>>{};
  for (final rawLine in files['ScriptExtensions.txt']!.split('\n')) {
    final line = _stripComment(rawLine);
    if (line.isEmpty) {
      continue;
    }
    final fields = line.split(';').map((s) => s.trim()).toList();
    if (fields.length < 2) {
      continue;
    }
    final range = _parseRangeToken(fields[0]);
    scxExplicitRaw.add(range);
    for (final abbr in fields[1].split(RegExp(r'\s+'))) {
      if (abbr.isEmpty) {
        continue;
      }
      final longName = scShortToLong[abbr];
      if (longName == null) {
        throw StateError('Unknown script abbreviation "$abbr" in scx');
      }
      (scxAddedRaw[longName] ??= <CodePointRange>[]).add(range);
    }
  }
  final scxExplicitAll = normalizeRanges(scxExplicitRaw);
  final scxAdded = <String, List<CodePointRange>>{
    for (final entry in scxAddedRaw.entries)
      entry.key: normalizeRanges(entry.value),
  };

  // 7. Parse CaseFolding.txt (statuses C and S ONLY; exclude F and T).
  final cfMap = <int, int>{};
  for (final rawLine in files['CaseFolding.txt']!.split('\n')) {
    final line = _stripComment(rawLine);
    if (line.isEmpty) {
      continue;
    }
    final fields = line.split(';').map((s) => s.trim()).toList();
    if (fields.length < 3) {
      continue;
    }
    final status = fields[1];
    if (status != 'C' && status != 'S') {
      continue;
    }
    final cp = int.parse(fields[0], radix: 16);
    final mapped = int.parse(fields[2], radix: 16);
    cfMap[cp] = mapped;
  }
  for (final entry in cfMap.entries) {
    if (cfMap.containsKey(entry.value)) {
      throw StateError(
        'Non-idempotent CaseFolding chain: U+${entry.key.toRadixString(16)} '
        '-> U+${entry.value.toRadixString(16)}',
      );
    }
  }
  final unicodeGroups = <int, List<int>>{};
  for (final entry in cfMap.entries) {
    final target = entry.value;
    final group = unicodeGroups.putIfAbsent(target, () => <int>[target]);
    group.add(entry.key);
  }
  final unicodeFoldClasses = <List<int>>[
    for (final group in unicodeGroups.values)
      if (group.length >= 2) (group..sort()),
  ]..sort((a, b) => a[0].compareTo(b[0]));

  // 8. Parse SpecialCasing.txt (unconditional BMP full uppercase) + legacy /i.
  final specialUpper = <int, List<int>>{};
  for (final rawLine in files['SpecialCasing.txt']!.split('\n')) {
    final line = _stripComment(rawLine);
    if (line.isEmpty) {
      continue;
    }
    final fields = line.split(';').map((s) => s.trim()).toList();
    if (fields.length < 4) {
      continue;
    }
    // Skip conditional entries (field 4 non-empty).
    if (fields.length > 4 && fields[4].isNotEmpty) {
      continue;
    }
    final cp = int.parse(fields[0], radix: 16);
    if (cp >= maxBmpCodeUnit) {
      continue;
    }
    final upperTokens = fields[3]
        .split(RegExp(r'\s+'))
        .where((s) => s.isNotEmpty);
    specialUpper[cp] = [
      for (final token in upperTokens) int.parse(token, radix: 16),
    ];
  }

  int canonicalLegacy(int cp) {
    final special = specialUpper[cp];
    final int u;
    if (special != null) {
      if (special.length != 1) {
        // Multi-code-unit unconditional uppercase -> unchanged per ECMA-262.
        return cp;
      }
      u = special[0];
    } else {
      final s = simpleUpper[cp];
      if (s == null) {
        return cp;
      }
      u = s;
    }
    if (u >= maxBmpCodeUnit || (cp >= 0x80 && u < 0x80)) {
      return cp;
    }
    return u;
  }

  final legacyGroups = <int, List<int>>{};
  for (var cp = 0; cp < maxBmpCodeUnit; cp++) {
    final canon = canonicalLegacy(cp);
    if (canon != cp && canonicalLegacy(canon) != canon) {
      throw StateError(
        'Non-idempotent legacy canonicalization for '
        'U+${cp.toRadixString(16)} -> U+${canon.toRadixString(16)}',
      );
    }
    (legacyGroups[canon] ??= <int>[]).add(cp);
  }
  final legacyFoldClasses = <List<int>>[
    for (final group in legacyGroups.values)
      if (group.length >= 2) (group..sort()),
  ]..sort((a, b) => a[0].compareTo(b[0]));

  return _ParsedUcd(
    gcLeaves: gcLeaves,
    gcAliases: gcAliases,
    binaryData: binaryData,
    binaryAliases: binaryAliases,
    scriptData: scriptData,
    scriptAliases: scriptAliases,
    scxExplicitAll: scxExplicitAll,
    scxAdded: scxAdded,
    unicodeFoldClasses: unicodeFoldClasses,
    legacyFoldClasses: legacyFoldClasses,
  );
}

void _parseRangePropertyFile(
  String content, {
  Set<String>? allowlist,
  required Map<String, List<CodePointRange>> out,
}) {
  final raw = <String, List<CodePointRange>>{};
  for (final rawLine in content.split('\n')) {
    final line = _stripComment(rawLine);
    if (line.isEmpty) {
      continue;
    }
    final fields = line.split(';').map((s) => s.trim()).toList();
    if (fields.length < 2) {
      continue;
    }
    final prop = fields[1];
    if (allowlist != null && !allowlist.contains(prop)) {
      continue;
    }
    (raw[prop] ??= <CodePointRange>[]).add(_parseRangeToken(fields[0]));
  }
  for (final entry in raw.entries) {
    out[entry.key] = normalizeRanges(entry.value);
  }
}

CodePointRange _parseRangeToken(String token) {
  final sep = token.indexOf('..');
  if (sep < 0) {
    return CodePointRange.single(int.parse(token, radix: 16));
  }
  final lo = int.parse(token.substring(0, sep), radix: 16);
  final hi = int.parse(token.substring(sep + 2), radix: 16);
  return CodePointRange(lo, hi + 1);
}

String _stripComment(String line) {
  final hash = line.indexOf('#');
  return (hash < 0 ? line : line.substring(0, hash)).trim();
}

void _verifyParsedData(_ParsedUcd data) {
  void check(bool condition, String message) {
    if (!condition) {
      throw StateError('UCD $unicodeVersion verification failed: $message');
    }
  }

  check(
    data.gcLeaves.length == 30,
    'Expected 30 General_Category leaves, got ${data.gcLeaves.length}',
  );
  check(
    data.gcAliases.length == 80,
    'Expected 80 General_Category aliases, got ${data.gcAliases.length}',
  );
  check(
    data.binaryData.length == 49,
    'Expected 49 UCD binary properties, got ${data.binaryData.length}',
  );
  for (final prop in _allUcdBinaryProps) {
    check(
      data.binaryData[prop]?.isNotEmpty ?? false,
      'Missing or empty binary property "$prop"',
    );
  }
  check(
    data.binaryAliases.length == 97,
    'Expected 97 binary property aliases, got ${data.binaryAliases.length}',
  );
  check(
    data.binaryAliases.values.toSet().length == 52,
    'Expected 52 canonical binary properties, got '
    '${data.binaryAliases.values.toSet().length}',
  );
  check(
    data.scriptData.length == 175,
    'Expected 175 Script properties, got ${data.scriptData.length}',
  );
  check(
    data.scriptAliases.length == 344,
    'Expected 344 unique Script aliases, got ${data.scriptAliases.length}',
  );
  check(
    data.scriptAliases.values.toSet().length == 175,
    'Expected 175 canonical Script values, got '
    '${data.scriptAliases.values.toSet().length}',
  );
  check(
    !data.scriptAliases.containsKey('Hrkt') &&
        !data.scriptAliases.containsKey('Katakana_Or_Hiragana'),
    'Hrkt / Katakana_Or_Hiragana must be excluded',
  );
  check(
    !data.binaryAliases.containsKey('CWKCF') &&
        !data.binaryAliases.containsKey('Changes_When_NFKC_Casefolded'),
    'CWKCF / Changes_When_NFKC_Casefolded must be excluded',
  );
  for (final alias in data.gcAliases.keys) {
    check(
      !data.binaryAliases.containsKey(alias),
      'Alias collision between General_Category and binary properties: "$alias"',
    );
  }

  final assignedCount = complementRanges(
    data.gcLeaves['Cn']!,
  ).fold<int>(0, (sum, r) => sum + r.length);
  check(
    assignedCount == 299382,
    'Expected Assigned code point count 299382, got $assignedCount',
  );
  check(
    data.unicodeFoldClasses.length == 1482,
    'Expected 1482 Unicode case-fold classes, got '
    '${data.unicodeFoldClasses.length}',
  );
  check(
    data.legacyFoldClasses.length == 1144,
    'Expected 1144 legacy case-fold classes, got '
    '${data.legacyFoldClasses.length}',
  );

  // Verify VLQ round-trip on every single range list & fold table.
  void verifyRangeRoundTrip(String label, List<CodePointRange> ranges) {
    final encoded = _encodeRanges(ranges);
    final decoded = _decodeRangesSelfCheck(encoded);
    if (decoded.length != ranges.length) {
      throw StateError('VLQ range round-trip length mismatch on $label');
    }
    for (var i = 0; i < ranges.length; i++) {
      if (decoded[i] != ranges[i]) {
        throw StateError('VLQ range round-trip value mismatch on $label[$i]');
      }
    }
  }

  for (final e in data.gcLeaves.entries) {
    verifyRangeRoundTrip('gc:${e.key}', e.value);
  }
  for (final e in data.binaryData.entries) {
    verifyRangeRoundTrip('bin:${e.key}', e.value);
  }
  for (final e in data.scriptData.entries) {
    verifyRangeRoundTrip('sc:${e.key}', e.value);
  }
  verifyRangeRoundTrip('scx:explicit', data.scxExplicitAll);
  for (final e in data.scxAdded.entries) {
    verifyRangeRoundTrip('scx:${e.key}', e.value);
  }

  _verifyFoldRoundTrip('unicodeFold', data.unicodeFoldClasses);
  _verifyFoldRoundTrip('legacyFold', data.legacyFoldClasses);
}

// --- URL-safe Base64-VLQ encoding & self-check decoding ---

void _writeVlq(StringBuffer out, int value) {
  if (value < 0) {
    throw ArgumentError.value(value, 'value', 'Must be non-negative');
  }
  var v = value;
  while (v >= 32) {
    out.writeCharCode(_vlqAlphabet.codeUnitAt((v & 31) | 32));
    v >>= 5;
  }
  out.writeCharCode(_vlqAlphabet.codeUnitAt(v));
}

String _encodeRanges(List<CodePointRange> ranges) {
  final out = StringBuffer();
  var prevEnd = -1;
  for (final r in ranges) {
    final gap = prevEnd < 0 ? r.start : r.start - prevEnd - 1;
    final span = r.end - r.start - 1;
    _writeVlq(out, gap);
    _writeVlq(out, span);
    prevEnd = r.end;
  }
  return out.toString();
}

(String pairsEncoded, String multiEncoded) _encodeFoldClasses(
  List<List<int>> classes,
) {
  final pairs = <(int, int)>[];
  final multis = <List<int>>[];
  for (final cls in classes) {
    if (cls.length == 2) {
      pairs.add((cls[0], cls[1]));
    } else {
      multis.add(cls);
    }
  }

  // Run-compress 2-element pairs (constant diff and step in {1, 2}).
  final pairsOut = StringBuffer();
  var prevStart = 0;
  var i = 0;
  while (i < pairs.length) {
    final (start, second) = pairs[i];
    final diff = second - start;
    var step = 1;
    var count = 1;
    if (i + 1 < pairs.length) {
      final (nextA, nextB) = pairs[i + 1];
      final candidateStep = nextA - start;
      if ((candidateStep == 1 || candidateStep == 2) && nextB - nextA == diff) {
        step = candidateStep;
        count = 2;
        while (i + count < pairs.length) {
          final (a, b) = pairs[i + count];
          if (a == start + count * step && b - a == diff) {
            count++;
          } else {
            break;
          }
        }
      }
    }
    _writeVlq(pairsOut, start - prevStart);
    _writeVlq(pairsOut, ((count - 1) << 1) | (step == 2 ? 1 : 0));
    _writeVlq(pairsOut, diff - 1);
    prevStart = start + (count - 1) * step;
    i += count;
  }

  // Delta-encode multi-element classes (length >= 3).
  final multiOut = StringBuffer();
  var prevFirst = 0;
  for (final cls in multis) {
    _writeVlq(multiOut, cls[0] - prevFirst);
    _writeVlq(multiOut, cls.length - 3);
    for (var j = 1; j < cls.length; j++) {
      _writeVlq(multiOut, cls[j] - cls[j - 1] - 1);
    }
    prevFirst = cls[0];
  }

  return (pairsOut.toString(), multiOut.toString());
}

int _vlqValueSelfCheck(int c) {
  if (c >= 0x41 && c <= 0x5A) {
    return c - 0x41;
  }
  if (c >= 0x61 && c <= 0x7A) {
    return c - 0x47;
  }
  if (c >= 0x30 && c <= 0x39) {
    return c + 4;
  }
  if (c == 0x2D) {
    return 62;
  }
  if (c == 0x5F) {
    return 63;
  }
  throw FormatException('Invalid VLQ character code: $c');
}

List<CodePointRange> _decodeRangesSelfCheck(String encoded) {
  final result = <CodePointRange>[];
  var i = 0;
  var prevEnd = -1;
  int readNext() {
    var value = 0;
    var shift = 0;
    while (true) {
      final digit = _vlqValueSelfCheck(encoded.codeUnitAt(i++));
      value |= (digit & 31) << shift;
      if ((digit & 32) == 0) {
        return value;
      }
      shift += 5;
    }
  }

  while (i < encoded.length) {
    final gap = readNext();
    final span = readNext();
    final start = prevEnd < 0 ? gap : prevEnd + 1 + gap;
    final end = start + 1 + span;
    result.add(CodePointRange(start, end));
    prevEnd = end;
  }
  return result;
}

void _verifyFoldRoundTrip(String label, List<List<int>> expectedClasses) {
  final (pairsEnc, multiEnc) = _encodeFoldClasses(expectedClasses);
  final decoded = <int, List<int>>{};

  int readFrom(String s, List<int> cursor) {
    var value = 0;
    var shift = 0;
    while (true) {
      final digit = _vlqValueSelfCheck(s.codeUnitAt(cursor[0]++));
      value |= (digit & 31) << shift;
      if ((digit & 32) == 0) {
        return value;
      }
      shift += 5;
    }
  }

  final pairCursor = <int>[0];
  var prevStart = 0;
  while (pairCursor[0] < pairsEnc.length) {
    final start = prevStart + readFrom(pairsEnc, pairCursor);
    final meta = readFrom(pairsEnc, pairCursor);
    final diff = readFrom(pairsEnc, pairCursor) + 1;
    final count = (meta >> 1) + 1;
    final step = (meta & 1) == 0 ? 1 : 2;
    for (var k = 0; k < count; k++) {
      final a = start + k * step;
      final b = a + diff;
      final cls = <int>[a, b];
      decoded[a] = cls;
      decoded[b] = cls;
    }
    prevStart = start + (count - 1) * step;
  }

  final multiCursor = <int>[0];
  var prevFirst = 0;
  while (multiCursor[0] < multiEnc.length) {
    final first = prevFirst + readFrom(multiEnc, multiCursor);
    final len = readFrom(multiEnc, multiCursor) + 3;
    final cls = List<int>.filled(len, 0);
    cls[0] = first;
    var prev = first;
    for (var j = 1; j < len; j++) {
      prev += readFrom(multiEnc, multiCursor) + 1;
      cls[j] = prev;
    }
    for (final cp in cls) {
      decoded[cp] = cls;
    }
    prevFirst = first;
  }

  var expectedCpCount = 0;
  for (final cls in expectedClasses) {
    expectedCpCount += cls.length;
    for (final cp in cls) {
      final got = decoded[cp];
      if (got == null || got.length != cls.length) {
        throw StateError(
          'Fold round-trip failed on $label U+${cp.toRadixString(16)}',
        );
      }
      for (var j = 0; j < cls.length; j++) {
        if (got[j] != cls[j]) {
          throw StateError(
            'Fold round-trip mismatch on $label U+${cp.toRadixString(16)}',
          );
        }
      }
    }
  }
  if (decoded.length != expectedCpCount) {
    throw StateError(
      'Fold round-trip count mismatch on $label: '
      '${decoded.length} != $expectedCpCount',
    );
  }
}

// --- Dart code emission ---

String _emitDartSource(_ParsedUcd data) {
  final (uPairs, uMulti) = _encodeFoldClasses(data.unicodeFoldClasses);
  final (lPairs, lMulti) = _encodeFoldClasses(data.legacyFoldClasses);

  final out = StringBuffer()
    ..writeln('// Copyright 2026 Google LLC')
    ..writeln('//')
    ..writeln(
      '// Licensed under the Apache License, Version 2.0 (the "License");',
    )
    ..writeln(
      '// you may not use this file except in compliance with the License.',
    )
    ..writeln('// You may obtain a copy of the License at')
    ..writeln('//')
    ..writeln('//     https://www.apache.org/licenses/LICENSE-2.0')
    ..writeln('//')
    ..writeln(
      '// Unless required by applicable law or agreed to in writing, software',
    )
    ..writeln(
      '// distributed under the License is distributed on an "AS IS" BASIS,',
    )
    ..writeln(
      '// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.',
    )
    ..writeln(
      '// See the License for the specific language governing permissions and',
    )
    ..writeln('// limitations under the License.')
    ..writeln()
    ..writeln('// GENERATED CODE - DO NOT MODIFY BY HAND.')
    ..writeln(
      '// Generated by tool/generate_unicode_tables.dart from Unicode '
      '$unicodeVersion.',
    )
    ..writeln('//')
    ..writeln(
      '// The tables in this file are derived from the Unicode Character '
      'Database,',
    )
    ..writeln(
      '// Copyright (c) Unicode, Inc., and are licensed under the Unicode '
      'License V3;',
    )
    ..writeln('// see the LICENSE file in this directory.')
    ..writeln()
    ..writeln("import '../../syntax/ast.dart';")
    ..writeln()
    ..writeln(
      '/// The Unicode Standard version these tables were generated from.',
    )
    ..writeln("const String unicodeVersion = '$unicodeVersion';")
    ..writeln()
    ..writeln(
      '/// Looks up the canonical sorted, disjoint, unmodifiable [CodePointRange] list',
    )
    ..writeln(r'/// for an ECMA-262 Unicode property expression (`\p{name}` or')
    ..writeln(r'/// `\p{name=value}`).')
    ..writeln('///')
    ..writeln(
      '/// Matching is strict (case-sensitive, exact alias) per ECMA-262.',
    )
    ..writeln('/// Returns `null` if [name] or [value] is unsupported.')
    ..writeln(
      'List<CodePointRange>? lookupUnicodeProperty(String name, [String? value]) {',
    )
    ..writeln('  if (value == null) {')
    ..writeln('    final gc = _gcAliases[name];')
    ..writeln('    if (gc != null) {')
    ..writeln('      return _getGcRanges(gc);')
    ..writeln('    }')
    ..writeln('    final bin = _binaryAliases[name];')
    ..writeln('    if (bin != null) {')
    ..writeln('      return _getBinaryRanges(bin);')
    ..writeln('    }')
    ..writeln('    return null;')
    ..writeln('  }')
    ..writeln()
    ..writeln("  if (name == 'General_Category' || name == 'gc') {")
    ..writeln('    final gc = _gcAliases[value];')
    ..writeln('    return gc == null ? null : _getGcRanges(gc);')
    ..writeln('  }')
    ..writeln("  if (name == 'Script' || name == 'sc') {")
    ..writeln('    final script = _scriptAliases[value];')
    ..writeln('    return script == null ? null : _getScriptRanges(script);')
    ..writeln('  }')
    ..writeln("  if (name == 'Script_Extensions' || name == 'scx') {")
    ..writeln('    final script = _scriptAliases[value];')
    ..writeln('    return script == null ? null : _getScriptExtRanges(script);')
    ..writeln('  }')
    ..writeln('  return null;')
    ..writeln('}')
    ..writeln()
    ..writeln(
      '/// Returns `true` if [codePoint] has the Unicode `ID_Start` binary property.',
    )
    ..writeln('bool isUnicodeIdStart(int codePoint) =>')
    ..writeln("    rangesContain(_getBinaryRanges('ID_Start'), codePoint);")
    ..writeln()
    ..writeln(
      '/// Returns `true` if [codePoint] has the Unicode `ID_Continue` binary property.',
    )
    ..writeln('bool isUnicodeIdContinue(int codePoint) =>')
    ..writeln("    rangesContain(_getBinaryRanges('ID_Continue'), codePoint);")
    ..writeln()
    ..writeln(
      '/// Closes [ranges] under ECMA-262 Unicode (`unicode: true`,',
    )
    ..writeln(
      '/// `caseSensitive: false`) simple case-folding equivalence classes',
    )
    ..writeln('/// (`CaseFolding.txt` statuses `C` and `S`).')
    ..writeln('///')
    ..writeln(
      '/// Returns a fresh normalized (sorted, disjoint, coalesced) list.',
    )
    ..writeln(
      'List<CodePointRange> foldCodePointsUnicode(List<CodePointRange> ranges) =>',
    )
    ..writeln('    _foldWithTable(ranges, _unicodeFoldTable);')
    ..writeln()
    ..writeln(
      '/// Closes [ranges] under ECMA-262 legacy (`unicode: false`,',
    )
    ..writeln(
      '/// `caseSensitive: false`) BMP uppercase canonicalization',
    )
    ..writeln('/// (`UnicodeData.txt` overridden by `SpecialCasing.txt`).')
    ..writeln('///')
    ..writeln(
      '/// Returns a fresh normalized (sorted, disjoint, coalesced) list.',
    )
    ..writeln(
      'List<CodePointRange> foldCodePointsLegacy(List<CodePointRange> ranges) =>',
    )
    ..writeln('    _foldWithTable(ranges, _legacyFoldTable);')
    ..writeln();

  // Runtime decoding, caching, and folding helpers.
  out.write(r'''
const List<CodePointRange> _asciiRanges = <CodePointRange>[
  CodePointRange(0, 0x80),
];

const List<CodePointRange> _anyRanges = <CodePointRange>[
  CodePointRange(0, maxUnicodeCodePoint),
];

const Map<String, List<String>> _gcGroups = <String, List<String>>{
  'C': <String>['Cc', 'Cf', 'Cn', 'Co', 'Cs'],
  'L': <String>['Ll', 'Lm', 'Lo', 'Lt', 'Lu'],
  'LC': <String>['Ll', 'Lt', 'Lu'],
  'M': <String>['Mc', 'Me', 'Mn'],
  'N': <String>['Nd', 'Nl', 'No'],
  'P': <String>['Pc', 'Pd', 'Pe', 'Pf', 'Pi', 'Po', 'Ps'],
  'S': <String>['Sc', 'Sk', 'Sm', 'So'],
  'Z': <String>['Zl', 'Zp', 'Zs'],
};

final Map<String, List<CodePointRange>> _gcCache =
    <String, List<CodePointRange>>{};
final Map<String, List<CodePointRange>> _binaryCache =
    <String, List<CodePointRange>>{};
final Map<String, List<CodePointRange>> _scriptCache =
    <String, List<CodePointRange>>{};
final Map<String, List<CodePointRange>> _scriptExtCache =
    <String, List<CodePointRange>>{};
List<CodePointRange>? _scxExplicitCache;
_FoldTable? _unicodeFoldCache;
_FoldTable? _legacyFoldCache;

List<CodePointRange> _getGcRanges(String canonical) {
  final cached = _gcCache[canonical];
  if (cached != null) {
    return cached;
  }
  final members = _gcGroups[canonical];
  final List<CodePointRange> decoded;
  if (members != null) {
    final combined = <CodePointRange>[];
    for (final m in members) {
      combined.addAll(_getGcRanges(m));
    }
    decoded = List<CodePointRange>.unmodifiable(normalizeRanges(combined));
  } else {
    decoded = _decodeRanges(_gcLeafData[canonical]!);
  }
  _gcCache[canonical] = decoded;
  return decoded;
}

List<CodePointRange> _getBinaryRanges(String canonical) {
  final cached = _binaryCache[canonical];
  if (cached != null) {
    return cached;
  }
  final List<CodePointRange> decoded;
  if (canonical == 'ASCII') {
    decoded = _asciiRanges;
  } else if (canonical == 'Any') {
    decoded = _anyRanges;
  } else if (canonical == 'Assigned') {
    decoded = List<CodePointRange>.unmodifiable(
      complementRanges(_getGcRanges('Cn')),
    );
  } else {
    decoded = _decodeRanges(_binaryData[canonical]!);
  }
  _binaryCache[canonical] = decoded;
  return decoded;
}

List<CodePointRange> _getScriptRanges(String canonical) {
  final cached = _scriptCache[canonical];
  if (cached != null) {
    return cached;
  }
  final decoded = _decodeRanges(_scriptData[canonical]!);
  _scriptCache[canonical] = decoded;
  return decoded;
}

List<CodePointRange> _getScriptExtRanges(String canonical) {
  final cached = _scriptExtCache[canonical];
  if (cached != null) {
    return cached;
  }
  final explicitAll = _scxExplicitCache ??= _decodeRanges(_scxExplicitData);
  final base = subtractRanges(_getScriptRanges(canonical), explicitAll);
  final addedEncoded = _scxAddedData[canonical];
  final List<CodePointRange> decoded;
  if (addedEncoded == null) {
    decoded = List<CodePointRange>.unmodifiable(base);
  } else {
    decoded = List<CodePointRange>.unmodifiable(
      unionRanges(base, _decodeRanges(addedEncoded)),
    );
  }
  _scriptExtCache[canonical] = decoded;
  return decoded;
}

_FoldTable get _unicodeFoldTable =>
    _unicodeFoldCache ??= _decodeFoldTable(_unicodeFoldPairs, _unicodeFoldMulti);

_FoldTable get _legacyFoldTable =>
    _legacyFoldCache ??= _decodeFoldTable(_legacyFoldPairs, _legacyFoldMulti);

final class _FoldTable {
  _FoldTable(this.byCodePoint, this.sortedCodePoints);

  final Map<int, List<int>> byCodePoint;
  final List<int> sortedCodePoints;
}

int _vlqValue(int c) {
  if (c >= 0x41 && c <= 0x5A) {
    return c - 0x41;
  }
  if (c >= 0x61 && c <= 0x7A) {
    return c - 0x47;
  }
  if (c >= 0x30 && c <= 0x39) {
    return c + 4;
  }
  if (c == 0x2D) {
    return 62;
  }
  if (c == 0x5F) {
    return 63;
  }
  throw FormatException('Invalid VLQ character code: $c');
}

List<CodePointRange> _decodeRanges(String encoded) {
  final result = <CodePointRange>[];
  final len = encoded.length;
  var i = 0;
  var prevEnd = -1;
  while (i < len) {
    var gap = 0;
    var shift = 0;
    while (true) {
      final digit = _vlqValue(encoded.codeUnitAt(i++));
      gap |= (digit & 31) << shift;
      if ((digit & 32) == 0) {
        break;
      }
      shift += 5;
    }
    var span = 0;
    shift = 0;
    while (true) {
      final digit = _vlqValue(encoded.codeUnitAt(i++));
      span |= (digit & 31) << shift;
      if ((digit & 32) == 0) {
        break;
      }
      shift += 5;
    }
    final start = prevEnd < 0 ? gap : prevEnd + 1 + gap;
    final end = start + 1 + span;
    result.add(CodePointRange(start, end));
    prevEnd = end;
  }
  return List<CodePointRange>.unmodifiable(result);
}

_FoldTable _decodeFoldTable(String pairsEncoded, String multiEncoded) {
  final byCodePoint = <int, List<int>>{};

  var i = 0;
  int readVlq(String s) {
    var value = 0;
    var shift = 0;
    while (true) {
      final digit = _vlqValue(s.codeUnitAt(i++));
      value |= (digit & 31) << shift;
      if ((digit & 32) == 0) {
        return value;
      }
      shift += 5;
    }
  }

  var prevStart = 0;
  final pairsLen = pairsEncoded.length;
  while (i < pairsLen) {
    final start = prevStart + readVlq(pairsEncoded);
    final meta = readVlq(pairsEncoded);
    final diff = readVlq(pairsEncoded) + 1;
    final count = (meta >> 1) + 1;
    final step = (meta & 1) == 0 ? 1 : 2;
    for (var k = 0; k < count; k++) {
      final a = start + k * step;
      final b = a + diff;
      final cls = <int>[a, b];
      byCodePoint[a] = cls;
      byCodePoint[b] = cls;
    }
    prevStart = start + (count - 1) * step;
  }

  i = 0;
  var prevFirst = 0;
  final multiLen = multiEncoded.length;
  while (i < multiLen) {
    final first = prevFirst + readVlq(multiEncoded);
    final len = readVlq(multiEncoded) + 3;
    final cls = List<int>.filled(len, 0);
    cls[0] = first;
    var prev = first;
    for (var j = 1; j < len; j++) {
      prev += readVlq(multiEncoded) + 1;
      cls[j] = prev;
    }
    for (final cp in cls) {
      byCodePoint[cp] = cls;
    }
    prevFirst = first;
  }

  final sortedCodePoints = byCodePoint.keys.toList()..sort();
  return _FoldTable(byCodePoint, sortedCodePoints);
}

List<CodePointRange> _foldWithTable(
  List<CodePointRange> ranges,
  _FoldTable table,
) {
  final norm = normalizeRanges(ranges);
  if (norm.isEmpty) {
    return norm;
  }

  var totalCount = 0;
  for (final r in norm) {
    totalCount += r.length;
    if (totalCount > 64) {
      break;
    }
  }

  final extra = <CodePointRange>[];
  if (totalCount <= 64) {
    final byCp = table.byCodePoint;
    for (final r in norm) {
      for (var cp = r.start; cp < r.end; cp++) {
        final cls = byCp[cp];
        if (cls != null) {
          for (final m in cls) {
            if (m != cp) {
              extra.add(CodePointRange.single(m));
            }
          }
        }
      }
    }
  } else {
    final cps = table.sortedCodePoints;
    final byCp = table.byCodePoint;
    var i = 0;
    var j = 0;
    while (i < norm.length && j < cps.length) {
      final r = norm[i];
      final cp = cps[j];
      if (cp < r.start) {
        j++;
      } else if (cp >= r.end) {
        i++;
      } else {
        final cls = byCp[cp]!;
        for (final m in cls) {
          if (m != cp) {
            extra.add(CodePointRange.single(m));
          }
        }
        j++;
      }
    }
  }

  if (extra.isEmpty) {
    return norm;
  }
  return unionRanges(norm, normalizeRanges(extra));
}
''');

  out.writeln();
  _writeStringMap(out, '_gcAliases', data.gcAliases);
  out.writeln();
  _writeStringMap(out, '_binaryAliases', data.binaryAliases);
  out.writeln();
  _writeStringMap(out, '_scriptAliases', data.scriptAliases);
  out.writeln();
  _writeEncodedRangeMap(out, '_gcLeafData', data.gcLeaves);
  out.writeln();
  _writeEncodedRangeMap(out, '_binaryData', data.binaryData);
  out.writeln();
  _writeEncodedRangeMap(out, '_scriptData', data.scriptData);
  out.writeln();
  _writeEncodedStringConst(
    out,
    '_scxExplicitData',
    _encodeRanges(data.scxExplicitAll),
  );
  out.writeln();
  _writeEncodedRangeMap(out, '_scxAddedData', data.scxAdded);
  out.writeln();
  _writeEncodedStringConst(out, '_unicodeFoldPairs', uPairs);
  out.writeln();
  _writeEncodedStringConst(out, '_unicodeFoldMulti', uMulti);
  out.writeln();
  _writeEncodedStringConst(out, '_legacyFoldPairs', lPairs);
  out.writeln();
  _writeEncodedStringConst(out, '_legacyFoldMulti', lMulti);

  return out.toString();
}

void _writeStringMap(
  StringBuffer out,
  String name,
  Map<String, String> map,
) {
  final keys = map.keys.toList()..sort();
  out.writeln('const Map<String, String> $name = <String, String>{');
  for (final k in keys) {
    out.writeln("  '$k': '${map[k]}',");
  }
  out.writeln('};');
}

void _writeEncodedRangeMap(
  StringBuffer out,
  String name,
  Map<String, List<CodePointRange>> map,
) {
  final keys = map.keys.toList()..sort();
  out.writeln('const Map<String, String> $name = <String, String>{');
  for (final k in keys) {
    final encoded = _encodeRanges(map[k]!);
    if (encoded.length <= 64 && k.length + encoded.length + 10 <= 78) {
      out.writeln("  '$k': '$encoded',");
    } else if (encoded.length <= 64) {
      out.writeln("  '$k':");
      out.writeln("      '$encoded',");
    } else {
      out.writeln("  '$k':");
      _writeWrappedChunks(out, encoded, indent: '      ', suffix: ',');
    }
  }
  out.writeln('};');
}

void _writeEncodedStringConst(StringBuffer out, String name, String value) {
  if (value.length <= 64 && name.length + value.length + 18 <= 78) {
    out.writeln("const String $name = '$value';");
  } else if (value.length <= 64) {
    out.writeln('const String $name =');
    out.writeln("    '$value';");
  } else {
    out.writeln('const String $name =');
    _writeWrappedChunks(out, value, indent: '    ', suffix: ';');
  }
}

void _writeWrappedChunks(
  StringBuffer out,
  String value, {
  required String indent,
  required String suffix,
}) {
  const chunkSize = 66;
  for (var i = 0; i < value.length; i += chunkSize) {
    final end = i + chunkSize < value.length ? i + chunkSize : value.length;
    final chunk = value.substring(i, end);
    final isLast = end == value.length;
    out.writeln("$indent'$chunk'${isLast ? suffix : ''}");
  }
}

Future<String> _formatDartSource(String rawSource, String outputPath) async {
  final sdk = sdkPath;
  if (sdk == null) {
    throw StateError('Unable to locate the Dart SDK.');
  }
  final dartExe = p.join(sdk, 'bin', Platform.isWindows ? 'dart.exe' : 'dart');
  final process = await Process.start(
    dartExe,
    <String>['format', '--output=show', '--stdin-name=$outputPath'],
  );
  final stdoutFuture = process.stdout.transform(utf8.decoder).join();
  final stderrFuture = process.stderr.transform(utf8.decoder).join();
  process.stdin.write(rawSource);
  await process.stdin.close();
  final code = await process.exitCode;
  final formatted = (await stdoutFuture).replaceAll('\r\n', '\n');
  final errText = await stderrFuture;
  if (code != 0) {
    throw StateError('dart format failed (exit $code): $errText');
  }
  return formatted;
}
